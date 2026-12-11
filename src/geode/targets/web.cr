require "chime"
require "json"
require "random/secure"

module Geode
  module Targets
    # Web/browser game target emitting asset manifests, optional content-hashed filenames,
    # and browser-compatibility / payload-hygiene diagnostics.
    class Web < Target
      DEFAULT_MAX_WAV_DURATION_SEC = 3.0
      DEFAULT_MAX_WAV_BYTES        = 256_i64 * 1024_i64
      SKIP_DIRS                    = Set{".git", ".godot", ".geode-cache", ".cache", "node_modules", ".shards"}
      OGG_EXTS                     = Set{".ogg", ".oga"}
      WAV_EXTS                     = Set{".wav", ".wave"}
      FALLBACK_AUDIO_EXTS          = [".mp3", ".m4a"]
      HASHED_FILENAME_REGEX        = /\.[0-9a-f]{8}\z/

      def name : String
        "web"
      end

      def validate_project(ctx : Core::BuildContext) : Array(Core::Diagnostic)
        [] of Core::Diagnostic
      end

      def post_build(ctx : Core::BuildContext, cooked : Array(Core::Artifact)) : TargetBuildReport
        web_cfg = ctx.manifest.web
        manifest_rel = web_cfg.try(&.emit_manifest).try(&.strip)
        manifest_rel = nil if manifest_rel && manifest_rel.empty?
        use_hashes = web_cfg.try(&.content_hash_filenames) == true

        return TargetBuildReport.new if manifest_rel.nil? && !use_hashes

        staging_pipelines = ctx.manifest.pipelines.select(&.staging?).map(&.name).to_set
        by_logical = {} of String => Core::Artifact
        cooked.each do |art|
          next if staging_pipelines.includes?(art.pipeline)
          next unless File.file?(art.path)
          by_logical[art.logical_path] = art
        end

        hashed_count = 0
        manifest_entries = {} of String => ManifestAssetEntry
        manifest_abs = manifest_rel ? File.expand_path(manifest_rel, ctx.res_root) : nil

        if manifest_abs && ctx.only && File.file?(manifest_abs)
          load_existing_manifest_entries(manifest_abs, ctx.res_root, manifest_entries)
        end

        by_logical.keys.sort!.each do |logical|
          art = by_logical[logical]
          emitted_rel = logical
          if use_hashes
            hashed_abs = hashed_output_path(art.path, art.sha256)
            unless ctx.dry_run?
              emit_hashed_copy(art.path, hashed_abs)
              prune_old_hashed_siblings(art.path, hashed_abs)
            end
            emitted_rel = ctx.logical_path(hashed_abs)
            hashed_count += 1
          end

          gzip_bytes = Providers::Helpers.gzip_file_size(art.path)
          manifest_entries[logical] = ManifestAssetEntry.new(
            path: emitted_rel,
            sha256: art.sha256,
            bytes: art.byte_size,
            gzip_bytes: gzip_bytes,
            pipeline: art.pipeline,
            provider: art.provider,
            kind: art.kind
          )
        end

        written_manifest_path : String? = nil
        if dest = manifest_abs
          unless ctx.dry_run?
            write_manifest_atomic(dest, use_hashes, manifest_entries)
          end
          written_manifest_path = dest
        end

        TargetBuildReport.new(
          manifest_path: written_manifest_path,
          hashed_files_emitted: hashed_count
        )
      end

      def audit(ctx : Core::BuildContext, strict : Bool) : Array(Core::Diagnostic)
        web_cfg = ctx.manifest.web
        diagnostics = [] of Core::Diagnostic

        warn_ogg = web_cfg.try(&.warn_ogg_without_fallback) != false
        max_wav_dur = web_cfg.try(&.max_wav_duration_sec).try(&.to_f64) || DEFAULT_MAX_WAV_DURATION_SEC
        max_wav_bytes = web_cfg.try(&.max_wav_bytes).try { |val| Core::Units.parse_bytes(val) } || DEFAULT_MAX_WAV_BYTES
        check_stale = web_cfg.try(&.check_stale_files) == true

        files = collect_shipped_files(ctx)
        files.each do |path|
          ext = File.extname(path).downcase

          if warn_ogg && OGG_EXTS.includes?(ext)
            unless has_safari_audio_fallback?(path)
              diagnostics << Core::Diagnostic.new(
                severity: Core::Severity::Warning,
                provider: "target.web",
                pipeline: "*",
                path: path,
                rule: "web.ogg_without_fallback",
                message: "OGG audio '#{ctx.logical_path(path)}' has no sibling .mp3 or .m4a Safari/iOS fallback"
              )
            end
          end

          if WAV_EXTS.includes?(ext)
            byte_size = File.size(path).to_i64
            dur_sec = begin
              ctx.inspect_audio(path).duration_sec
            rescue Chime::Error
              nil
            end

            over_bytes = byte_size > max_wav_bytes
            over_dur = dur_sec ? (dur_sec > max_wav_dur) : false
            if over_bytes || over_dur
              reasons = [] of String
              if over_bytes
                reasons << "size #{Reporting::Formatters.format_bytes(byte_size)} > #{Reporting::Formatters.format_bytes(max_wav_bytes)}"
              end
              if over_dur && dur_sec
                reasons << "duration #{dur_sec.round(2)}s > #{max_wav_dur.round(2)}s"
              end
              diagnostics << Core::Diagnostic.new(
                severity: Core::Severity::Warning,
                provider: "target.web",
                pipeline: "*",
                path: path,
                rule: "web.large_uncompressed_wav",
                message: "Uncompressed WAV '#{ctx.logical_path(path)}' exceeds web threshold (#{reasons.join(", ")}); consider compressing to ogg/mp3"
              )
            end
          end
        end

        if check_stale
          check_stale_cooked_files(ctx, files, diagnostics)
        end

        diagnostics
      end

      private struct ManifestAssetEntry
        include JSON::Serializable

        getter path : String
        getter sha256 : String
        getter bytes : Int64
        getter gzip_bytes : Int64
        getter pipeline : String
        getter provider : String
        getter kind : String

        def initialize(
          @path : String,
          @sha256 : String,
          @bytes : Int64,
          @gzip_bytes : Int64,
          @pipeline : String,
          @provider : String,
          @kind : String,
        )
        end
      end

      private def hashed_output_path(path : String, sha256 : String) : String
        dir = File.dirname(path)
        ext = File.extname(path)
        stem = File.basename(path, ext)
        File.join(dir, "#{stem}.#{sha256[0, 8]}#{ext}")
      end

      private def emit_hashed_copy(src : String, dest : String) : Nil
        return if File.file?(dest) && File.size(dest) == File.size(src) && Engine::CacheStore.hash_file(dest) == Engine::CacheStore.hash_file(src)
        Providers::Helpers.ensure_dir(File.dirname(dest))
        tmp = "#{dest}.tmp.#{Random::Secure.hex(6)}"
        begin
          File.copy(src, tmp)
          File.rename(tmp, dest)
        rescue ex
          File.delete(tmp) if File.file?(tmp)
          raise ex
        end
      end

      private def prune_old_hashed_siblings(canonical_path : String, keep_hashed_path : String) : Nil
        dir = File.dirname(canonical_path)
        return unless Dir.exists?(dir)
        ext = File.extname(canonical_path)
        stem = File.basename(canonical_path, ext)
        keep_name = File.basename(keep_hashed_path)
        prefix = "#{stem}."

        Dir.children(dir).each do |entry|
          next if entry == keep_name || entry == File.basename(canonical_path)
          next unless entry.ends_with?(ext) && entry.starts_with?(prefix)
          middle = entry[prefix.size...(entry.size - ext.size)]
          next unless middle.size == 8 && middle.each_char.all?(&.hex?)
          full = File.join(dir, entry)
          File.delete(full) if File.file?(full)
        end
      end

      private def load_existing_manifest_entries(
        manifest_abs : String,
        res_root : String,
        out_entries : Hash(String, ManifestAssetEntry),
      ) : Nil
        parsed = JSON.parse(File.read(manifest_abs))
        assets = parsed["assets"]?.try(&.as_h?)
        return unless assets

        assets.each do |logical, val|
          entry = ManifestAssetEntry.from_json(val.to_json)
          abs_file = File.expand_path(entry.path, res_root)
          out_entries[logical] = entry if File.file?(abs_file)
        end
      rescue JSON::ParseException | JSON::SerializableError | File::Error
        # Ignore malformed or unreadable previous manifest and regenerate cleanly.
      end

      private def write_manifest_atomic(
        dest : String,
        content_hashed : Bool,
        entries : Hash(String, ManifestAssetEntry),
      ) : Nil
        Providers::Helpers.ensure_dir(File.dirname(dest))
        tmp = "#{dest}.tmp.#{Random::Secure.hex(6)}"
        payload = JSON.build(indent: "  ") do |json|
          json.object do
            json.field "version", 1
            json.field "target", "web"
            json.field "content_hashed", content_hashed
            json.field "assets" do
              json.object do
                entries.keys.sort!.each do |logical|
                  json.field logical do
                    entries[logical].to_json(json)
                  end
                end
              end
            end
          end
        end
        begin
          File.write(tmp, "#{payload}\n")
          File.rename(tmp, dest)
        rescue ex
          File.delete(tmp) if File.file?(tmp)
          raise ex
        end
      end

      private def collect_shipped_files(ctx : Core::BuildContext) : Array(String)
        only = ctx.only
        shippable_pipelines = ctx.manifest.pipelines.reject do |pipeline|
          pipeline.staging? || (only && !only.includes?(pipeline.name))
        end

        scan_roots = if ctx.manifest.pipelines.empty?
                       Dir.exists?(ctx.res_root) ? [File.expand_path(ctx.res_root)] : [] of String
                     else
                       shippable_pipelines.compact_map do |pipeline|
                         out_dir = File.expand_path(ctx.resolve_output(pipeline.output))
                         Dir.exists?(out_dir) ? out_dir : nil
                       end.uniq!
                     end

        source_abs = File.expand_path(ctx.source_root)
        cache_abs = File.expand_path(ctx.cache_dir)
        exclude_source = ctx.manifest.pipelines.empty? && source_abs != File.expand_path(ctx.res_root)

        found = Set(String).new
        scan_roots.each do |root|
          walk_dir(root, source_abs, cache_abs, exclude_source, found)
        end

        found.reject do |path|
          hashed_duplicate_of_canonical?(path, found)
        end.to_a.sort!
      end

      private def walk_dir(
        dir : String,
        source_abs : String,
        cache_abs : String,
        exclude_source : Bool,
        found : Set(String),
      ) : Nil
        return unless Dir.exists?(dir)
        Dir.children(dir).sort!.each do |entry|
          next if SKIP_DIRS.includes?(entry)
          full = File.expand_path(File.join(dir, entry))
          next if File.symlink?(full)
          next if full == cache_abs || full.starts_with?(cache_abs + File::SEPARATOR)
          if exclude_source && (full == source_abs || full.starts_with?(source_abs + File::SEPARATOR))
            next
          end
          if File.directory?(full)
            walk_dir(full, source_abs, cache_abs, exclude_source, found)
          elsif File.file?(full)
            found << full
          end
        end
      end

      private def hashed_duplicate_of_canonical?(path : String, all_files : Set(String)) : Bool
        ext = File.extname(path)
        stem = File.basename(path, ext)
        return false unless stem.matches?(HASHED_FILENAME_REGEX)
        canonical_stem = stem[0...(stem.size - 9)]
        canonical = File.join(File.dirname(path), "#{canonical_stem}#{ext}")
        all_files.includes?(canonical)
      end

      private def has_safari_audio_fallback?(ogg_path : String) : Bool
        dir = File.dirname(ogg_path)
        stem = File.basename(ogg_path, File.extname(ogg_path))
        FALLBACK_AUDIO_EXTS.any? do |fb_ext|
          File.file?(File.join(dir, "#{stem}#{fb_ext}"))
        end
      end

      private def check_stale_cooked_files(
        ctx : Core::BuildContext,
        shipped_files : Array(String),
        diagnostics : Array(Core::Diagnostic),
      ) : Nil
        cache = Engine::CacheStore.new(ctx.cache_dir)
        ledger = cache.load_ledger
        registry = Geode.default_registry
        active_outputs = Set(String).new

        ctx.manifest.pipelines.each do |pipeline|
          next if pipeline.staging?
          provider = registry.fetch?(pipeline.provider)
          if provider
            begin
              provider.discover(pipeline, ctx).each do |unit|
                unit.expected_outputs.each { |out_p| active_outputs << File.expand_path(out_p) }
                if recorded = ledger.units[unit.id]?
                  recorded.each { |rec_p| active_outputs << File.expand_path(rec_p) }
                end
              end
              next
            rescue ProviderError
              # Fallback to ledger prefix when upstream source/output isn't available yet.
            end
          end

          prefix = "#{pipeline.name}:"
          ledger.units.each do |uid, paths|
            next unless uid.starts_with?(prefix)
            paths.each { |rec_p| active_outputs << File.expand_path(rec_p) }
          end
        end

        if manifest_rel = ctx.manifest.web.try(&.emit_manifest).try(&.strip)
          unless manifest_rel.empty?
            manifest_abs = File.expand_path(manifest_rel, ctx.res_root)
            active_outputs << manifest_abs
            if File.file?(manifest_abs)
              add_manifest_referenced_paths(manifest_abs, ctx.res_root, active_outputs)
            end
          end
        end

        cache_abs = File.expand_path(ctx.cache_dir)
        flagged = Set(String).new

        if ctx.manifest.web.try(&.content_hash_filenames) == true
          hashed_siblings = Set(String).new
          active_outputs.each do |act_p|
            next unless File.file?(act_p)
            dir = File.dirname(act_p)
            ext = File.extname(act_p)
            stem = File.basename(act_p, ext)
            Dir.glob(File.join(dir, "#{stem}.*#{ext}")).each do |cand|
              cand_abs = File.expand_path(cand)
              next unless HASHED_FILENAME_REGEX.matches?(File.basename(cand_abs, ext))
              hashed_siblings << cand_abs
            end
          end
          active_outputs.concat(hashed_siblings)
        end

        only = ctx.only
        unless ctx.staged_output?
          selected_tracked = if sel = only
                               allowed = Set(String).new
                               sel.each do |pipe_name|
                                 prefix = "#{pipe_name}:"
                                 ledger.units.each do |uid, paths|
                                   next unless uid.starts_with?(prefix)
                                   paths.each { |rec_p| allowed << File.expand_path(rec_p) }
                                 end
                               end
                               cache.find_stale_outputs(active_outputs).select { |stale_p| allowed.includes?(File.expand_path(stale_p)) }
                             else
                               cache.find_stale_outputs(active_outputs)
                             end
          selected_tracked.each do |stale_path|
            expanded = File.expand_path(stale_path)
            next if expanded.starts_with?(cache_abs + File::SEPARATOR)
            flagged << expanded
          end
        end

        base_abs = File.expand_path(ctx.base_dir)
        res_abs = File.expand_path(ctx.res_root)

        ctx.manifest.pipelines.each do |pipeline|
          next if pipeline.staging?
          next if only && !only.includes?(pipeline.name)
          out_dir = File.expand_path(ctx.resolve_output(pipeline.output))
          next if out_dir == base_abs || out_dir == res_abs

          shipped_files.each do |file_path|
            next unless file_path == out_dir || file_path.starts_with?(out_dir + File::SEPARATOR)
            next if active_outputs.includes?(file_path)
            flagged << file_path
          end
        end

        flagged.to_a.sort!.each do |stale_path|
          diagnostics << Core::Diagnostic.new(
            severity: Core::Severity::Warning,
            provider: "target.web",
            pipeline: "*",
            path: stale_path,
            rule: "web.stale_cooked_file",
            message: "Unreferenced or stale cooked file '#{ctx.logical_path(stale_path)}' is not tracked by any active pipeline"
          )
        end
      end

      private def add_manifest_referenced_paths(
        manifest_abs : String,
        res_root : String,
        active_outputs : Set(String),
      ) : Nil
        parsed = JSON.parse(File.read(manifest_abs))
        assets = parsed["assets"]?.try(&.as_h?)
        return unless assets

        assets.each_value do |entry|
          if rel = entry["path"]?.try(&.as_s?)
            active_outputs << File.expand_path(rel, res_root)
          end
        end
      rescue JSON::ParseException | File::Error
        # Ignore malformed manifest during audit.
      end
    end
  end
end
