require "../spec_helper"

describe "Cache garbage collection and max_cache_size pruning" do
  it "prunes unreferenced entries and blobs with geode clean --gc while keeping live cache hits" do
    with_temp_dir do |dir|
      raw_dir = File.join(dir, "raw", "data")
      FileUtils.mkdir_p(raw_dir)
      input_file = File.join(raw_dir, "item.txt")
      File.write(input_file, "version-1-payload-" + ("x" * 256))

      manifest_path = File.join(dir, "geode.yml")
      File.write(manifest_path, <<-YAML)
        version: 1
        target: generic
        source_root: ./raw
        res_root: ./dist
        pipelines:
          - name: data
            provider: exec
            source: data
            output: out
            match: ["**/*.txt"]
            options:
              cook_cmd: "cp {input} {output}"
        YAML

      stdout_io = IO::Memory.new
      stderr_io = IO::Memory.new

      # Build v1 then modify source and build v2 -> creates 1 dead entry/blob and 1 live entry/blob.
      Geode::CLI.run(["build", "-m", manifest_path, "--json"], stdout_io, stderr_io).should eq(0)
      File.write(input_file, "version-2-payload-" + ("y" * 256))
      stdout_io.clear
      Geode::CLI.run(["build", "-m", manifest_path, "--json"], stdout_io, stderr_io).should eq(0)

      cache_dir = File.join(dir, ".geode-cache")
      Dir.glob(File.join(cache_dir, "entries", "**", "*.json")).size.should eq(2)
      Dir.glob(File.join(cache_dir, "blobs", "**", "*.blob")).size.should eq(2)

      # Dry-run GC reports 1 dead entry and 1 orphaned blob without deleting.
      stdout_io.clear
      Geode::CLI.run(["clean", "-m", manifest_path, "--gc", "--dry-run", "--json"], stdout_io, stderr_io).should eq(0)
      dry_json = JSON.parse(stdout_io.to_s)
      dry_json["dry_run"].as_bool.should be_true
      dry_json["cache_entries_removed"].as_i.should eq(1)
      dry_json["blobs_removed"].as_i.should eq(1)
      Dir.glob(File.join(cache_dir, "entries", "**", "*.json")).size.should eq(2)

      # Real GC removes dead entry/blob while keeping live entry/blob.
      stdout_io.clear
      Geode::CLI.run(["clean", "-m", manifest_path, "--gc", "--json"], stdout_io, stderr_io).should eq(0)
      gc_json = JSON.parse(stdout_io.to_s)
      gc_json["cache_entries_removed"].as_i.should eq(1)
      gc_json["blobs_removed"].as_i.should eq(1)
      gc_json["bytes_freed"].as_i64.should be > 0_i64
      Dir.glob(File.join(cache_dir, "entries", "**", "*.json")).size.should eq(1)
      Dir.glob(File.join(cache_dir, "blobs", "**", "*.blob")).size.should eq(1)

      # Subsequent build is still a 100% cache hit even after deleting cooked output.
      File.delete(File.join(dir, "dist", "out", "item.txt"))
      stdout_io.clear
      Geode::CLI.run(["build", "-m", manifest_path, "--json"], stdout_io, stderr_io).should eq(0)
      warm_json = JSON.parse(stdout_io.to_s)
      warm_json["cached_units"].as_i.should eq(1)
      warm_json["cooked_units"].as_i.should eq(0)

      # Legacy ledger fallback (without unit_keys) still preserves live entry on --gc.
      ledger_path = File.join(cache_dir, "ledger.json")
      ledger_data = JSON.parse(File.read(ledger_path)).as_h
      ledger_data.delete("unit_keys")
      File.write(ledger_path, ledger_data.to_json)

      stdout_io.clear
      Geode::CLI.run(["clean", "-m", manifest_path, "--gc", "--json"], stdout_io, stderr_io).should eq(0)
      legacy_gc = JSON.parse(stdout_io.to_s)
      legacy_gc["cache_entries_removed"].as_i.should eq(0)
      legacy_gc["blobs_removed"].as_i.should eq(0)
    end
  end

  it "supports --max-age, --max-size LRU eviction, and post-build max_cache_size" do
    with_temp_dir do |dir|
      cache_dir = File.join(dir, ".geode-cache")
      cache = Geode::Engine::CacheStore.new(cache_dir)

      # Create 3 blobs/entries: 1 live recent, 1 dead old, 1 live older.
      f1 = File.join(dir, "out", "f1.bin")
      f2 = File.join(dir, "out", "f2.bin")
      f3 = File.join(dir, "out", "f3.bin")
      FileUtils.mkdir_p(File.dirname(f1))
      File.write(f1, "a" * 1024)
      File.write(f2, "b" * 1024)
      File.write(f3, "c" * 1024)

      a1 = Geode::Core::Artifact.new(f1, "out/f1.bin", "exec", "p", Geode::Engine::CacheStore.hash_file(f1), 1024_i64)
      a2 = Geode::Core::Artifact.new(f2, "out/f2.bin", "exec", "p", Geode::Engine::CacheStore.hash_file(f2), 1024_i64)
      a3 = Geode::Core::Artifact.new(f3, "out/f3.bin", "exec", "p", Geode::Engine::CacheStore.hash_file(f3), 1024_i64)

      cache.store("key1_live_old", "p:f1", [a1])
      cache.store("key2_dead_old", "p:f2", [a2])
      cache.store("key3_live_new", "p:f3", [a3])
      cache.record_outputs({"p:f1" => [f1], "p:f3" => [f3]}, unit_keys: {"p:f1" => "key1_live_old", "p:f3" => "key3_live_new"})

      old_time = Time.utc - 48.hours
      mid_time = Time.utc - 2.hours
      e1_path = Dir.glob(File.join(cache_dir, "entries", "**", "key1_live_old.json")).first
      e2_path = Dir.glob(File.join(cache_dir, "entries", "**", "key2_dead_old.json")).first
      File.utime(mid_time, mid_time, e1_path)
      File.utime(old_time, old_time, e2_path)

      # --max-age 24h removes only key2_dead_old (48h old), keeping key1_live_old (2h old) and key3_live_new.
      age_rep = cache.gc(gc_unreferenced: false, max_age: 24.hours, dry_run: false)
      age_rep.cache_entries_removed.should eq(1)
      age_rep.blobs_removed.should eq(1)
      File.file?(e1_path).should be_true
      File.file?(e2_path).should be_false

      # --max-size 1500 evicts oldest live entry (key1_live_old, 2h old) while keeping key3_live_new.
      size_rep = cache.gc(gc_unreferenced: false, max_size: 1500_i64, dry_run: false)
      size_rep.cache_entries_removed.should eq(1)
      size_rep.blobs_removed.should eq(1)
      File.file?(e1_path).should be_false
      Dir.glob(File.join(cache_dir, "entries", "**", "key3_live_new.json")).size.should eq(1)

      # Test max_cache_size automatic post-build pruning via CLI.
      raw_dir = File.join(dir, "raw", "big")
      FileUtils.mkdir_p(raw_dir)
      File.write(File.join(raw_dir, "p1.bin"), "1" * 2048)
      File.write(File.join(raw_dir, "p2.bin"), "2" * 2048)

      manifest_path = File.join(dir, "geode.yml")
      File.write(manifest_path, <<-YAML)
        version: 1
        target: generic
        source_root: ./raw
        res_root: ./dist
        cache_dir: ./.auto-cache
        max_cache_size: "3KB"
        pipelines:
          - name: big
            provider: exec
            source: big
            output: big
            match: ["**/*.bin"]
            options:
              cook_cmd: "cp {input} {output}"
        YAML

      stdout_io = IO::Memory.new
      stderr_io = IO::Memory.new
      Geode::CLI.run(["build", "-m", manifest_path, "--json"], stdout_io, stderr_io).should eq(0)
      build_json = JSON.parse(stdout_io.to_s)
      build_json["cache_pruned_bytes"].as_i64.should be > 0_i64

      auto_cache_bytes = Dir.glob(File.join(dir, ".auto-cache", "entries", "**", "*"))
        .select { |path| File.file?(path) }
        .sum { |path| File.size(path).to_i64 } +
                         Dir.glob(File.join(dir, ".auto-cache", "blobs", "**", "*"))
                           .select { |path| File.file?(path) }
                           .sum { |path| File.size(path).to_i64 }
      auto_cache_bytes.should be <= 3072_i64
    end
  end
end
