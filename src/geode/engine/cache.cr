require "digest/sha256"
require "file_utils"
require "json"
require "random/secure"

{% if flag?(:darwin) %}
  private lib LibGeodeClone
    fun clonefile(src : LibC::Char*, dst : LibC::Char*, flags : UInt32) : Int32
  end
{% elsif flag?(:linux) %}
  private lib LibGeodeClone
    FICLONE = 0x40049409_u64
    fun ioctl(fd : Int32, request : LibC::ULong, ...) : Int32
  end
{% end %}

module Geode
  module Engine
    # Cached stat fingerprint (`mtime_ns`, `size`, `sha256`) for fast warm-build validation.
    struct StatEntry
      include JSON::Serializable

      getter mtime_ns : Int64
      getter size : Int64
      getter sha256 : String

      def initialize(
        @mtime_ns : Int64,
        @size : Int64,
        @sha256 : String,
      )
      end
    end

    # Persistent stat-cache index stored under `.geode-cache/stat_cache.json`.
    struct StatCacheFile
      include JSON::Serializable

      property version : Int32 = 1
      property saved_at_ns : Int64 = 0_i64
      property entries : Hash(String, StatEntry) = {} of String => StatEntry

      def initialize(
        @version : Int32 = 1,
        @saved_at_ns : Int64 = 0_i64,
        @entries : Hash(String, StatEntry) = {} of String => StatEntry,
      )
      end
    end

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
      property unit_keys : Hash(String, String) = {} of String => String

      def initialize(
        @version : Int32 = 1,
        @units : Hash(String, Array(String)) = {} of String => Array(String),
        @tracked_files : Array(String) = [] of String,
        @pipeline_hashes : Hash(String, String) = {} of String => String,
        @unit_keys : Hash(String, String) = {} of String => String,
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

      @stat_mutex = Sync::Mutex.new
      @stat_loaded = false
      @stat_dirty = false
      @stat_saved_at_ns = 0_i64
      @stat_entries = {} of String => StatEntry

      def initialize(@cache_dir : String)
      end

      def stat_cache_path : String
        File.join(@cache_dir, "stat_cache.json")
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

      def hash_file(path : String) : String
        expanded = File.expand_path(path)
        info = File.info?(expanded)
        raise ProviderError.new("Input file not found for hashing: #{path}") unless info && info.file?

        mtime_ns = info.modification_time.to_unix_ns.to_i64
        fsize = info.size

        cached_sha : String? = nil
        @stat_mutex.synchronize do
          ensure_stat_loaded_locked
          if entry = @stat_entries[expanded]?
            if stat_entry_trustworthy?(entry, mtime_ns, fsize)
              cached_sha = entry.sha256
            end
          end
        end
        return cached_sha if cached_sha

        sha = self.class.hash_file(expanded)
        @stat_mutex.synchronize do
          ensure_stat_loaded_locked
          @stat_entries[expanded] = StatEntry.new(mtime_ns: mtime_ns, size: fsize, sha256: sha)
          @stat_dirty = true
        end
        sha
      end

      def record_stat(path : String, sha256 : String) : Nil
        expanded = File.expand_path(path)
        info = File.info?(expanded)
        return unless info && info.file?

        mtime_ns = info.modification_time.to_unix_ns.to_i64
        fsize = info.size
        @stat_mutex.synchronize do
          ensure_stat_loaded_locked
          @stat_entries[expanded] = StatEntry.new(mtime_ns: mtime_ns, size: fsize, sha256: sha256)
          @stat_dirty = true
        end
      end

      def flush_stat_cache : Nil
        payload_bytes : Bytes? = nil
        now_ns = 0_i64
        @stat_mutex.synchronize do
          return unless @stat_dirty
          now_ns = Time.utc.to_unix_ns.to_i64
          payload = StatCacheFile.new(version: 1, saved_at_ns: now_ns, entries: @stat_entries.dup)
          payload_bytes = payload.to_json.to_slice
          @stat_saved_at_ns = now_ns
          @stat_dirty = false
        end

        if bytes = payload_bytes
          atomic_write(stat_cache_path, bytes)
        end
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
          digest.update("in:#{rel_in}=#{hash_file(abs_in)}|")
        end

        unit.depends_on_pipelines.uniq.sort!.each do |dep_name|
          if direct_file_dependency?(unit, dep_name, ctx)
            digest.update("dep_direct:#{dep_name}|")
          else
            dep_hash = upstream_hashes[dep_name]? || ""
            digest.update("dep:#{dep_name}=#{dep_hash}|")
          end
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
          unless File.file?(dest) && hash_file(dest) == artifact.sha256
            blob = blob_path(artifact.sha256)
            return unless File.file?(blob)
            atomic_copy(blob, dest)
            record_stat(dest, artifact.sha256)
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

        touch_file(entry_file)
        restored
      rescue
        nil
      end

      def store(key : String, unit_id : String, artifacts : Array(Core::Artifact)) : Nil
        artifacts.each do |artifact|
          next unless File.file?(artifact.path)
          blob = blob_path(artifact.sha256)
          atomic_copy(artifact.path, blob) unless File.file?(blob)
          record_stat(artifact.path, artifact.sha256)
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
        unit_keys : Hash(String, String)? = nil,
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

        if ukeys = unit_keys
          ukeys.each { |uid, cache_key| ledger.unit_keys[uid] = cache_key }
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
            ledger.unit_keys.delete(unit_id)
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

          stat_path = stat_cache_path
          if File.file?(stat_path)
            bytes_freed += File.size(stat_path).to_i64
            File.delete(stat_path) unless dry_run
          end

          unless dry_run
            @stat_mutex.synchronize do
              @stat_entries.clear
              @stat_dirty = false
              @stat_saved_at_ns = 0_i64
              @stat_loaded = true
            end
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
                ledger.unit_keys.delete(unit_id)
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

      private struct ScannedCacheEntry
        getter key : String
        getter path : String
        getter unit_id : String
        getter blob_shas : Array(String)
        getter size : Int64
        getter mtime : Time
        getter? valid : Bool

        def initialize(
          @key : String,
          @path : String,
          @unit_id : String,
          @blob_shas : Array(String),
          @size : Int64,
          @mtime : Time,
          @valid : Bool = true,
        )
        end
      end

      private struct ScannedBlob
        getter sha : String
        getter path : String
        getter size : Int64

        def initialize(@sha : String, @path : String, @size : Int64)
        end
      end

      # Garbage-collects unreferenced, expired (`max_age`), and LRU excess (`max_size`) cache entries and blobs.
      def gc(
        gc_unreferenced : Bool = true,
        max_age : Time::Span? = nil,
        max_size : Int64? = nil,
        dry_run : Bool = false,
        now : Time = Time.utc,
      ) : CleanReport
        entries_dir = File.join(@cache_dir, "entries")
        blobs_dir = File.join(@cache_dir, "blobs")

        scanned_entries = [] of ScannedCacheEntry
        corrupt_entries = [] of {String, Int64}

        if Dir.exists?(entries_dir)
          Dir.glob(File.join(entries_dir, "**", "*.json")).each do |epath|
            info = File.info?(epath)
            next unless info && info.file?
            fsize = info.size.to_i64
            mtime = info.modification_time.to_utc
            begin
              entry = CacheEntry.from_json(File.read(epath))
              shas = entry.artifacts.map(&.sha256).uniq!
              scanned_entries << ScannedCacheEntry.new(
                key: entry.key,
                path: epath,
                unit_id: entry.unit_id,
                blob_shas: shas,
                size: fsize,
                mtime: mtime,
                valid: true
              )
            rescue
              corrupt_entries << {epath, fsize}
            end
          end
        end

        blobs_by_sha = {} of String => ScannedBlob
        if Dir.exists?(blobs_dir)
          Dir.glob(File.join(blobs_dir, "**", "*.blob")).each do |bpath|
            info = File.info?(bpath)
            next unless info && info.file?
            sha = File.basename(bpath, ".blob")
            blobs_by_sha[sha] = ScannedBlob.new(sha: sha, path: bpath, size: info.size.to_i64)
          end
        end

        ledger = load_ledger
        live_keys = compute_live_cache_keys(ledger, scanned_entries)

        evicted_entry_paths = [] of String
        bytes_freed = 0_i64
        corrupt_entries.each do |(epath, fsize)|
          evicted_entry_paths << epath
          bytes_freed += fsize
        end

        cutoff = max_age ? (now - max_age) : nil
        surviving_entries = [] of ScannedCacheEntry

        scanned_entries.each do |entry|
          drop_unreferenced = gc_unreferenced && !live_keys.includes?(entry.key)
          drop_expired = cutoff ? (entry.mtime < cutoff) : false
          if drop_unreferenced || drop_expired
            evicted_entry_paths << entry.path
            bytes_freed += entry.size
          else
            surviving_entries << entry
          end
        end

        refcounts = Hash(String, Int32).new(0)
        surviving_entries.each do |entry|
          entry.blob_shas.each { |sha| refcounts[sha] += 1 }
        end

        evicted_blob_paths = [] of String
        surviving_blob_bytes = 0_i64
        blobs_by_sha.each do |sha, blob|
          if refcounts[sha] == 0
            evicted_blob_paths << blob.path
            bytes_freed += blob.size
          else
            surviving_blob_bytes += blob.size
          end
        end

        if max_cap = max_size
          surviving_entry_bytes = surviving_entries.sum(&.size)
          current_bytes = surviving_entry_bytes + surviving_blob_bytes

          if current_bytes > max_cap
            # Evict unreferenced entries oldest-first, then live entries oldest-first.
            ordered = surviving_entries.sort_by do |entry|
              {live_keys.includes?(entry.key) ? 1 : 0, entry.mtime.to_unix_ns}
            end

            ordered.each do |entry|
              break if current_bytes <= max_cap
              evicted_entry_paths << entry.path
              bytes_freed += entry.size
              current_bytes -= entry.size

              entry.blob_shas.each do |sha|
                count = refcounts[sha]
                next if count <= 0
                count -= 1
                refcounts[sha] = count
                if count == 0
                  if blob = blobs_by_sha[sha]?
                    evicted_blob_paths << blob.path
                    bytes_freed += blob.size
                    current_bytes -= blob.size
                  end
                end
              end
            end
          end
        end

        unless dry_run
          evicted_entry_paths.each { |path| File.delete?(path) }
          evicted_blob_paths.each { |path| File.delete?(path) }
          prune_empty_shard_dirs(entries_dir)
          prune_empty_shard_dirs(blobs_dir)
          prune_stat_cache_missing!
        end

        CleanReport.new(
          cache_entries_removed: evicted_entry_paths.size,
          blobs_removed: evicted_blob_paths.size,
          bytes_freed: bytes_freed,
          dry_run: dry_run
        )
      end

      # Lightweight post-build LRU cache cap check; skips JSON scanning when total size is already within `max_size`.
      def prune_to_max_size(max_size : Int64) : CleanReport?
        total = directory_files_bytes(File.join(@cache_dir, "entries")) +
                directory_files_bytes(File.join(@cache_dir, "blobs"))
        return if total <= max_size
        gc(gc_unreferenced: false, max_size: max_size, dry_run: false)
      end

      private def compute_live_cache_keys(ledger : Ledger, scanned_entries : Array(ScannedCacheEntry)) : Set(String)
        live_keys = Set(String).new
        missing_unit_ids = Set(String).new

        ledger.units.each_key do |uid|
          if key = ledger.unit_keys[uid]?
            live_keys << key
          else
            missing_unit_ids << uid
          end
        end

        unless missing_unit_ids.empty?
          newest_by_uid = {} of String => ScannedCacheEntry
          scanned_entries.each do |entry|
            next unless missing_unit_ids.includes?(entry.unit_id)
            prev = newest_by_uid[entry.unit_id]?
            if prev.nil? || entry.mtime > prev.mtime
              newest_by_uid[entry.unit_id] = entry
            end
          end
          newest_by_uid.each_value { |entry| live_keys << entry.key }
        end

        live_keys
      end

      private def directory_files_bytes(dir : String) : Int64
        return 0_i64 unless Dir.exists?(dir)
        total = 0_i64
        Dir.glob(File.join(dir, "**", "*")).each do |path|
          if info = File.info?(path)
            total += info.size.to_i64 if info.file?
          end
        end
        total
      end

      private def prune_empty_shard_dirs(root : String) : Nil
        return unless Dir.exists?(root)
        Dir.children(root).each do |child|
          sub = File.join(root, child)
          if !File.directory?(sub) || File.symlink?(sub)
            next
          end
          Dir.delete(sub) if Dir.empty?(sub)
        rescue File::Error
          # Ignore concurrent modifications
        end
      end

      private def prune_stat_cache_missing! : Nil
        removed_any = false
        @stat_mutex.synchronize do
          ensure_stat_loaded_locked
          @stat_entries.reject! do |path, _|
            missing = !File.file?(path)
            removed_any = true if missing
            missing
          end
          @stat_dirty = true if removed_any
        end
        flush_stat_cache if removed_any
      end

      private def touch_file(path : String) : Nil
        now_t = Time.utc
        File.utime(now_t, now_t, path)
      rescue File::Error
        # Ignore permission or transient races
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

      private def direct_file_dependency?(
        unit : Core::WorkUnit,
        dep_name : String,
        ctx : Core::BuildContext,
      ) : Bool
        return false if unit.inputs.empty?

        dep_pipeline = ctx.manifest.pipelines.find { |pipe| pipe.name == dep_name }
        return false unless dep_pipeline

        dep_out_dir = File.expand_path(ctx.resolve_output(dep_pipeline.output))
        dep_prefix = dep_out_dir + File::SEPARATOR
        unit_src_dir = File.expand_path(ctx.resolve_pipeline_source(unit.pipeline))
        return false unless unit_src_dir == dep_out_dir || unit_src_dir.starts_with?(dep_prefix)

        unit.inputs.all? do |inp|
          exp = File.expand_path(inp)
          exp == dep_out_dir || exp.starts_with?(dep_prefix)
        end
      end

      private def ensure_stat_loaded_locked : Nil
        return if @stat_loaded
        @stat_loaded = true
        path = stat_cache_path
        return unless File.file?(path)

        loaded = StatCacheFile.from_json(File.read(path))
        if loaded.version == 1
          @stat_entries = loaded.entries
          @stat_saved_at_ns = loaded.saved_at_ns
        end
      rescue
        @stat_entries = {} of String => StatEntry
        @stat_saved_at_ns = 0_i64
      end

      private def stat_entry_trustworthy?(entry : StatEntry, mtime_ns : Int64, fsize : Int64) : Bool
        return false unless entry.size == fsize && entry.mtime_ns == mtime_ns

        now_ns = Time.utc.to_unix_ns.to_i64
        if (mtime_ns % 1_000_000_000_i64) == 0
          mtime_ns < now_ns - 2_000_000_000_i64
        else
          mtime_ns < now_ns - 5_000_000_i64 || (@stat_saved_at_ns > 0_i64 && mtime_ns < @stat_saved_at_ns)
        end
      end

      private def atomic_copy(src : String, dest : String) : Nil
        dir = File.dirname(dest)
        Providers::Helpers.ensure_dir(dir)
        tmp = "#{dest}.tmp.#{Random::Secure.hex(6)}"
        begin
          unless cow_copy_file(src, tmp)
            File.delete?(tmp)
            File.copy(src, tmp)
          end
          File.rename(tmp, dest)
        rescue ex
          File.delete?(tmp)
          raise ex
        end
      end

      private def cow_copy_file(src : String, dst : String) : Bool
        {% if flag?(:darwin) %}
          LibGeodeClone.clonefile(src, dst, 0_u32) == 0
        {% elsif flag?(:linux) %}
          File.open(src, "rb") do |src_io|
            File.open(dst, "wb") do |dst_io|
              return LibGeodeClone.ioctl(dst_io.fd, LibGeodeClone::FICLONE, src_io.fd) == 0
            end
          end
        {% else %}
          false
        {% end %}
      rescue
        false
      end
    end
  end
end
