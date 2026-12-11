require "digest/sha256"
require "file_utils"
require "json"
require "random/secure"

module Geode
  module Engine
    # Cached metadata record for a cooked `WorkUnit`.
    struct CacheEntry
      include JSON::Serializable

      getter key : String
      getter unit_id : String
      getter artifacts : Array(Core::Artifact)

      def initialize(
        @key : String,
        @unit_id : String,
        @artifacts : Array(Core::Artifact),
      )
      end
    end

    # Persistent ledger tracking active units and every cooked output path written by `geode`.
    struct Ledger
      include JSON::Serializable

      property version : Int32
      property units : Hash(String, Array(String))
      property tracked_files : Array(String)
      property pipeline_hashes : Hash(String, String) = {} of String => String

      def initialize(
        @version : Int32 = 1,
        @units : Hash(String, Array(String)) = {} of String => Array(String),
        @tracked_files : Array(String) = [] of String,
        @pipeline_hashes : Hash(String, String) = {} of String => String,
      )
      end
    end

    # Summary returned by `CacheStore#clean`.
    struct CleanReport
      include JSON::Serializable

      getter cache_entries_removed : Int32
      getter blobs_removed : Int32
      getter stale_files_removed : Array(String)
      getter staging_files_removed : Array(String) = [] of String
      getter bytes_freed : Int64
      getter? dry_run : Bool

      def initialize(
        @cache_entries_removed : Int32 = 0,
        @blobs_removed : Int32 = 0,
        @stale_files_removed : Array(String) = [] of String,
        @staging_files_removed : Array(String) = [] of String,
        @bytes_freed : Int64 = 0_i64,
        @dry_run : Bool = false,
      )
      end
    end

    # Unified content-addressed SHA-256 build cache and stale-output ledger under `.geode-cache/`.
    class CacheStore
      getter cache_dir : String

      def initialize(@cache_dir : String)
      end

      def self.hash_file(path : String) : String
        raise ProviderError.new("Input file not found for hashing: #{path}") unless File.file?(path)

        digest = Digest::SHA256.new
        buf = Bytes.new(65_536)
        File.open(path, "rb") do |file_io|
          while (count = file_io.read(buf)) > 0
            digest.update(buf[0, count])
          end
        end
        digest.final.hexstring
      end

      def compute_key(
        unit : Core::WorkUnit,
        provider : Provider,
        ctx : Core::BuildContext,
        upstream_hashes : Hash(String, String),
      ) : String
        digest = Digest::SHA256.new
        digest.update("geode=#{Geode::VERSION}|")
        digest.update("target=#{ctx.manifest.target}|")
        digest.update("provider=#{provider.name}@#{provider.version}|")
        digest.update("fp=#{provider.fingerprint(unit, ctx)}|")
        digest.update("out=#{portable_path(unit.output_dir, ctx.res_root, ctx.base_dir)}|")
        digest.update("pre=#{unit.pipeline.pre_hooks.to_json}|")
        digest.update("post=#{unit.pipeline.post_hooks.to_json}|")

        portable_inputs = unit.inputs.map do |input_path|
          {portable_path(input_path, ctx.source_root, ctx.base_dir), input_path}
        end
        portable_inputs.sort_by!(&.[0]).each do |(rel_in, abs_in)|
          digest.update("in:#{rel_in}=#{self.class.hash_file(abs_in)}|")
        end

        unit.depends_on_pipelines.uniq.sort!.each do |dep_name|
          dep_hash = upstream_hashes[dep_name]? || ""
          digest.update("dep:#{dep_name}=#{dep_hash}|")
        end

        digest.final.hexstring
      end

      def restore_if_valid(key : String, ctx : Core::BuildContext? = nil) : Array(Core::Artifact)?
        entry_file = entry_path(key)
        return unless File.file?(entry_file)

        entry = CacheEntry.from_json(File.read(entry_file))
        return unless entry.key == key

        restored = [] of Core::Artifact
        entry.artifacts.each do |artifact|
          dest = resolve_artifact_dest(artifact, ctx)
          unless File.file?(dest) && self.class.hash_file(dest) == artifact.sha256
            blob = blob_path(artifact.sha256)
            return unless File.file?(blob)
            atomic_copy(blob, dest)
          end

          restored << Core::Artifact.new(
            path: dest,
            logical_path: artifact.logical_path,
            provider: artifact.provider,
            pipeline: artifact.pipeline,
            sha256: artifact.sha256,
            byte_size: artifact.byte_size,
            kind: artifact.kind
          )
        end

        restored
      rescue
        nil
      end

      def store(key : String, unit_id : String, artifacts : Array(Core::Artifact)) : Nil
        artifacts.each do |artifact|
          next unless File.file?(artifact.path)
          blob = blob_path(artifact.sha256)
          atomic_copy(artifact.path, blob) unless File.file?(blob)
        end

        entry = CacheEntry.new(key: key, unit_id: unit_id, artifacts: artifacts)
        atomic_write(entry_path(key), entry.to_json.to_slice)
      end

      def ledger_path : String
        File.join(@cache_dir, "ledger.json")
      end

      def load_ledger : Ledger
        path = ledger_path
        return Ledger.new unless File.file?(path)
        Ledger.from_json(File.read(path))
      rescue
        Ledger.new
      end

      def save_ledger(ledger : Ledger) : Nil
        atomic_write(ledger_path, ledger.to_json.to_slice)
      end

      def record_outputs(
        unit_outputs : Hash(String, Array(String)),
        pipeline_hashes : Hash(String, String)? = nil,
      ) : Nil
        ledger = load_ledger
        tracked = Set(String).new(ledger.tracked_files)
        removed_candidates = Set(String).new

        unit_outputs.each do |unit_id, paths|
          expanded = paths.map { |path| File.expand_path(path) }.uniq!
          if old_paths = ledger.units[unit_id]?
            expanded_set = expanded.to_set
            old_paths.each do |old_path|
              norm_old = File.expand_path(old_path)
              removed_candidates << norm_old unless expanded_set.includes?(norm_old)
            end
          end
          ledger.units[unit_id] = expanded
          expanded.each { |path| tracked << path }
        end

        unless removed_candidates.empty?
          still_owned = Set(String).new
          ledger.units.each_value do |unit_paths|
            unit_paths.each { |path| still_owned << File.expand_path(path) }
          end
          removed_candidates.each do |candidate|
            tracked.delete(candidate) unless still_owned.includes?(candidate)
          end
        end

        if hashes = pipeline_hashes
          hashes.each { |k, v| ledger.pipeline_hashes[k] = v }
        end

        ledger.tracked_files = tracked.to_a.sort!
        save_ledger(ledger)
      end

      # Prunes stale files in a `cache://` staging directory that are no longer emitted
      # by the producing pipeline in the current wave.
      def prune_pipeline_staging(
        pipeline_name : String,
        staging_dir : String,
        active_outputs : Set(String),
        shared_dir : Bool = false,
      ) : Array(String)
        return [] of String unless Dir.exists?(staging_dir)

        staging_abs = File.expand_path(staging_dir)
        removed = [] of String
        unit_prefix = "#{pipeline_name}:"
        ledger = load_ledger

        if shared_dir
          ledger.units.each do |uid, unit_paths|
            next unless uid.starts_with?(unit_prefix)
            unit_paths.each do |raw_path|
              file_abs = File.expand_path(raw_path)
              next if active_outputs.includes?(file_abs)
              next unless file_abs == staging_abs || file_abs.starts_with?(staging_abs + File::SEPARATOR)
              if File.file?(file_abs)
                File.delete(file_abs)
                removed << file_abs
              end
            end
          end
        else
          subdirs = [] of String

          collect_staging_entries(staging_abs, subdirs) do |file_abs|
            next if active_outputs.includes?(file_abs)
            File.delete(file_abs)
            removed << file_abs
          end

          subdirs.sort_by! { |dir| -dir.size }.each do |dir|
            Dir.delete(dir) if Dir.exists?(dir) && Dir.empty?(dir)
          rescue File::Error
            # Ignore non-empty or already removed directories
          end
        end

        return removed if removed.empty?

        removed_set = removed.to_set
        ledger.tracked_files.reject! { |path| removed_set.includes?(path) }
        ledger.units.keys.each do |unit_id|
          next unless unit_id.starts_with?(unit_prefix)
          remaining = ledger.units[unit_id].reject { |path| removed_set.includes?(path) || !File.file?(path) }
          if remaining.empty?
            ledger.units.delete(unit_id)
          else
            ledger.units[unit_id] = remaining
          end
        end
        save_ledger(ledger)

        removed.sort!
      end

      private def collect_staging_entries(
        dir : String,
        subdirs : Array(String),
        &block : String ->
      ) : Nil
        Dir.children(dir).sort!.each do |entry|
          full = File.join(dir, entry)
          next if File.symlink?(full)
          if File.directory?(full)
            subdirs << full
            collect_staging_entries(full, subdirs, &block)
          elsif File.file?(full)
            yield File.expand_path(full)
          end
        end
      end

      def self.remap_path(path : String, origin_root : String?, output_root : String?) : String
        exp_path = File.expand_path(path)
        return exp_path unless origin_root && output_root

        exp_orig = File.expand_path(origin_root).rstrip('/')
        exp_out = File.expand_path(output_root)
        return exp_out if exp_path == exp_orig

        if exp_path.starts_with?("#{exp_orig}/")
          rel = exp_path[(exp_orig.size + 1)..]
          return File.expand_path(rel, exp_out)
        end

        exp_path
      end

      def find_stale_outputs(
        active_outputs : Set(String),
        remap_origin_root : String? = nil,
        remap_output_root : String? = nil,
      ) : Array(String)
        ledger = load_ledger
        ledger.tracked_files
          .map { |path| self.class.remap_path(path, remap_origin_root, remap_output_root) }
          .uniq!
          .reject { |path| active_outputs.includes?(path) }
          .select { |path| File.file?(path) }
          .sort!
      end

      def clean(
        clean_cache : Bool,
        clean_stale : Bool,
        active_outputs : Set(String),
        dry_run : Bool = false,
        remove_godot_imports : Bool = false,
        clean_staging : Bool = false,
        staging_dirs : Array(String) = [] of String,
        remap_origin_root : String? = nil,
        remap_output_root : String? = nil,
      ) : CleanReport
        entries_removed = 0
        blobs_removed = 0
        stale_removed = [] of String
        staging_removed = [] of String
        bytes_freed = 0_i64

        if clean_cache
          entries_dir = File.join(@cache_dir, "entries")
          if Dir.exists?(entries_dir)
            Dir.glob(File.join(entries_dir, "**", "*")).each do |path|
              next unless File.file?(path)
              entries_removed += 1
              bytes_freed += File.size(path).to_i64
              File.delete(path) unless dry_run
            end
            FileUtils.rm_rf(entries_dir) unless dry_run
          end

          blobs_dir = File.join(@cache_dir, "blobs")
          if Dir.exists?(blobs_dir)
            Dir.glob(File.join(blobs_dir, "**", "*")).each do |path|
              next unless File.file?(path)
              blobs_removed += 1
              bytes_freed += File.size(path).to_i64
              File.delete(path) unless dry_run
            end
            FileUtils.rm_rf(blobs_dir) unless dry_run
          end

          glb_sync_cache = File.join(@cache_dir, "glb_sync_cache.json")
          if File.file?(glb_sync_cache)
            bytes_freed += File.size(glb_sync_cache).to_i64
            File.delete(glb_sync_cache) unless dry_run
          end
        end

        if clean_staging
          seen_staging = Set(String).new
          staging_dirs.each do |raw_dir|
            exp_dir = File.expand_path(raw_dir)
            next if File.symlink?(exp_dir) || !Dir.exists?(exp_dir)

            subdirs = [] of String
            collect_staging_entries(exp_dir, subdirs) do |path|
              next if seen_staging.includes?(path)
              seen_staging << path
              bytes_freed += File.size(path).to_i64 if File.file?(path)
              File.delete(path) unless dry_run
              staging_removed << path
            end

            unless dry_run
              subdirs.sort_by!(&.size).reverse!.each do |sub|
                Dir.delete(sub) if Dir.exists?(sub) && Dir.empty?(sub)
              end
              if exp_dir != File.expand_path(@cache_dir) && Dir.exists?(exp_dir) && Dir.empty?(exp_dir)
                Dir.delete(exp_dir)
              end
            end
          end
          staging_removed.sort!
        end

        if clean_stale
          stale = find_stale_outputs(
            active_outputs,
            remap_origin_root: remap_origin_root,
            remap_output_root: remap_output_root
          )
          stale_set = Set(String).new(stale)
          stale.each do |path|
            bytes_freed += File.size(path).to_i64 if File.file?(path)
            File.delete(path) unless dry_run
            stale_removed << path

            if remove_godot_imports
              import_path = "#{path}.import"
              if !stale_set.includes?(import_path) && File.file?(import_path)
                stale_set << import_path
                bytes_freed += File.size(import_path).to_i64
                File.delete(import_path) unless dry_run
                stale_removed << import_path
              end
            end
          end

          if !dry_run && !stale.empty? && remap_output_root.nil?
            ledger = load_ledger
            ledger.tracked_files.reject! { |path| stale_set.includes?(path) || !File.file?(path) }
            ledger.units.keys.each do |unit_id|
              paths = ledger.units[unit_id]
              remaining = paths.reject { |path| stale_set.includes?(path) }
              if remaining.empty?
                ledger.units.delete(unit_id)
              else
                ledger.units[unit_id] = remaining
              end
            end
            save_ledger(ledger)
          end
        end

        CleanReport.new(
          cache_entries_removed: entries_removed,
          blobs_removed: blobs_removed,
          stale_files_removed: stale_removed,
          staging_files_removed: staging_removed,
          bytes_freed: bytes_freed,
          dry_run: dry_run
        )
      end

      private def portable_path(path : String, primary_root : String, fallback_root : String) : String
        rel = Providers::Helpers.relative_posix(path, primary_root)
        return rel unless rel.starts_with?("..")
        Providers::Helpers.relative_posix(path, fallback_root)
      end

      private def resolve_artifact_dest(artifact : Core::Artifact, ctx : Core::BuildContext?) : String
        return artifact.path unless ctx
        lpath = artifact.logical_path
        if lpath.starts_with?("cache://")
          File.expand_path(lpath.lchop("cache://"), ctx.cache_dir)
        elsif lpath.starts_with?("res://")
          File.expand_path(lpath.lchop("res://"), ctx.res_root)
        elsif !Path[lpath].absolute?
          File.expand_path(lpath, ctx.res_root)
        else
          artifact.path
        end
      end

      private def entry_path(key : String) : String
        shard = key.size >= 2 ? key[0, 2] : "00"
        File.join(@cache_dir, "entries", shard, "#{key}.json")
      end

      private def blob_path(sha256 : String) : String
        shard = sha256.size >= 2 ? sha256[0, 2] : "00"
        File.join(@cache_dir, "blobs", shard, "#{sha256}.blob")
      end

      private def atomic_write(dest : String, bytes : Bytes) : Nil
        dir = File.dirname(dest)
        Providers::Helpers.ensure_dir(dir)
        tmp = "#{dest}.tmp.#{Random::Secure.hex(6)}"
        begin
          File.write(tmp, bytes)
          File.rename(tmp, dest)
        rescue ex
          File.delete?(tmp)
          raise ex
        end
      end

      private def atomic_copy(src : String, dest : String) : Nil
        dir = File.dirname(dest)
        Providers::Helpers.ensure_dir(dir)
        tmp = "#{dest}.tmp.#{Random::Secure.hex(6)}"
        begin
          File.copy(src, tmp)
          File.rename(tmp, dest)
        rescue ex
          File.delete?(tmp)
          raise ex
        end
      end
    end
  end
end
