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

      def initialize(
        @version : Int32 = 1,
        @units : Hash(String, Array(String)) = {} of String => Array(String),
        @tracked_files : Array(String) = [] of String,
      )
      end
    end

    # Summary returned by `CacheStore#clean`.
    struct CleanReport
      include JSON::Serializable

      getter cache_entries_removed : Int32
      getter blobs_removed : Int32
      getter stale_files_removed : Array(String)
      getter bytes_freed : Int64
      getter? dry_run : Bool

      def initialize(
        @cache_entries_removed : Int32 = 0,
        @blobs_removed : Int32 = 0,
        @stale_files_removed : Array(String) = [] of String,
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
        digest.update("provider=#{provider.name}@#{provider.version}|")
        digest.update("fp=#{provider.fingerprint(unit, ctx)}|")
        digest.update("out=#{unit.output_dir}|")
        digest.update("pre=#{unit.pipeline.pre_hooks.to_json}|")
        digest.update("post=#{unit.pipeline.post_hooks.to_json}|")

        unit.inputs.sort.each do |input_path|
          digest.update("in:#{input_path}=#{self.class.hash_file(input_path)}|")
        end

        unit.depends_on_pipelines.uniq.sort!.each do |dep_name|
          dep_hash = upstream_hashes[dep_name]? || ""
          digest.update("dep:#{dep_name}=#{dep_hash}|")
        end

        digest.final.hexstring
      end

      def restore_if_valid(key : String) : Array(Core::Artifact)?
        entry_file = entry_path(key)
        return unless File.file?(entry_file)

        entry = CacheEntry.from_json(File.read(entry_file))
        return unless entry.key == key

        entry.artifacts.each do |artifact|
          if File.file?(artifact.path) && self.class.hash_file(artifact.path) == artifact.sha256
            next
          end

          blob = blob_path(artifact.sha256)
          return unless File.file?(blob)

          atomic_copy(blob, artifact.path)
        end

        entry.artifacts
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

      def record_outputs(unit_outputs : Hash(String, Array(String))) : Nil
        ledger = load_ledger
        tracked = Set(String).new(ledger.tracked_files)

        unit_outputs.each do |unit_id, paths|
          expanded = paths.map { |path| File.expand_path(path) }.uniq!
          ledger.units[unit_id] = expanded
          expanded.each { |path| tracked << path }
        end

        ledger.tracked_files = tracked.to_a.sort!
        save_ledger(ledger)
      end

      def find_stale_outputs(active_outputs : Set(String)) : Array(String)
        ledger = load_ledger
        ledger.tracked_files
          .reject { |path| active_outputs.includes?(path) }
          .select { |path| File.file?(path) }
          .sort!
      end

      def clean(
        clean_cache : Bool,
        clean_stale : Bool,
        active_outputs : Set(String),
        dry_run : Bool = false,
      ) : CleanReport
        entries_removed = 0
        blobs_removed = 0
        stale_removed = [] of String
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
        end

        if clean_stale
          stale = find_stale_outputs(active_outputs)
          stale.each do |path|
            bytes_freed += File.size(path).to_i64 if File.file?(path)
            File.delete(path) unless dry_run
            stale_removed << path
          end

          unless dry_run || stale.empty?
            stale_set = Set(String).new(stale)
            ledger = load_ledger
            ledger.tracked_files.reject! { |path| stale_set.includes?(path) || !File.file?(path) }
            ledger.units.each do |unit_id, paths|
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
          bytes_freed: bytes_freed,
          dry_run: dry_run
        )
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
        File.write(tmp, bytes)
        File.rename(tmp, dest)
      end

      private def atomic_copy(src : String, dest : String) : Nil
        dir = File.dirname(dest)
        Providers::Helpers.ensure_dir(dir)
        tmp = "#{dest}.tmp.#{Random::Secure.hex(6)}"
        File.copy(src, tmp)
        File.rename(tmp, dest)
      end
    end
  end
end
