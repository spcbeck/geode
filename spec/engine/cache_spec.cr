require "../spec_helper"

describe Geode::Engine::CacheStore do
  it "stores artifacts, restores missing outputs from blobs, and cleans stale files" do
    with_temp_dir do |dir|
      cache = Geode::Engine::CacheStore.new(File.join(dir, ".geode-cache"))
      out_a = File.join(dir, "out", "a.txt")
      out_b = File.join(dir, "out", "b.txt")
      FileUtils.mkdir_p(File.dirname(out_a))
      File.write(out_a, "cooked-a")
      File.write(out_b, "cooked-b")

      art_a = Geode::Core::Artifact.new(
        path: out_a,
        logical_path: "out/a.txt",
        provider: "exec",
        pipeline: "p",
        sha256: Geode::Engine::CacheStore.hash_file(out_a),
        byte_size: File.size(out_a).to_i64
      )
      key = "abcdef123456"
      cache.store(key, "p:a", [art_a])
      cache.record_outputs({"p:a" => [out_a], "p:b" => [out_b]})

      File.delete(out_a)
      restored = cache.restore_if_valid(key)
      restored.should_not be_nil
      File.read(out_a).should eq("cooked-a")

      active = Set{File.expand_path(out_a)}
      preview = cache.clean(clean_cache: false, clean_stale: true, active_outputs: active, dry_run: true)
      preview.stale_files_removed.should eq([File.expand_path(out_b)])
      File.file?(out_b).should be_true

      cleaned = cache.clean(clean_cache: true, clean_stale: true, active_outputs: active, dry_run: false)
      cleaned.cache_entries_removed.should eq(1)
      cleaned.blobs_removed.should eq(1)
      cleaned.stale_files_removed.should eq([File.expand_path(out_b)])
      File.file?(out_b).should be_false
      File.file?(out_a).should be_true
    end
  end

  it "removes sibling .import sidecars when remove_godot_imports is true" do
    with_temp_dir do |dir|
      cache = Geode::Engine::CacheStore.new(File.join(dir, ".geode-cache"))
      out_a = File.join(dir, "out", "a.png")
      out_b = File.join(dir, "out", "b.png")
      FileUtils.mkdir_p(File.dirname(out_a))
      File.write(out_a, "png-a")
      File.write("#{out_a}.import", "imp-a")
      File.write(out_b, "png-b")
      File.write("#{out_b}.import", "imp-b")

      cache.record_outputs({"p:a" => [out_a], "p:b" => [out_b]})
      active = Set{File.expand_path(out_a)}

      # Dry-run lists both b.png and b.png.import without deleting
      preview = cache.clean(
        clean_cache: false,
        clean_stale: true,
        active_outputs: active,
        dry_run: true,
        remove_godot_imports: true
      )
      preview.stale_files_removed.should eq([File.expand_path(out_b), File.expand_path("#{out_b}.import")])
      File.file?(out_b).should be_true
      File.file?("#{out_b}.import").should be_true

      # Real clean deletes stale output and its .import while keeping active output + .import
      cleaned = cache.clean(
        clean_cache: false,
        clean_stale: true,
        active_outputs: active,
        dry_run: false,
        remove_godot_imports: true
      )
      cleaned.stale_files_removed.should eq([File.expand_path(out_b), File.expand_path("#{out_b}.import")])
      File.file?(out_b).should be_false
      File.file?("#{out_b}.import").should be_false
      File.file?(out_a).should be_true
      File.file?("#{out_a}.import").should be_true
    end
  end

  it "shares portable cache keys across different workspace directories and restores into the new res_root" do
    with_temp_dir do |dir|
      shared_cache = File.join(dir, "shared-cache")
      ws_a = File.join(dir, "workspace_a")
      ws_b = File.join(dir, "workspace_b")

      [ws_a, ws_b].each do |workspace|
        FileUtils.mkdir_p(File.join(workspace, "raw", "tex"))
        FileUtils.mkdir_p(File.join(workspace, "raw", "models"))
        FileUtils.mkdir_p(File.join(workspace, "raw", "sfx"))
        FileUtils.mkdir_p(File.join(workspace, "raw", "ui"))
        FileUtils.mkdir_p(File.join(workspace, "game"))
        File.write(File.join(workspace, "game", "project.godot"), "config_version=5\n")

        write_solid_png(File.join(workspace, "raw", "tex", "hull_albedo.png"), 8, 8, 0.4_f32, 0.5_f32, 0.6_f32)
        write_grid_gltf(File.join(workspace, "raw", "models", "ship.gltf"), cols: 2, rows: 2)
        buf = Chime::AudioBuffer.sine(frames: 4410, sample_rate: 44100, channels: 1, frequency: 440.0, amplitude: 0.2_f32)
        Chime.write(File.join(workspace, "raw", "sfx", "ping.wav"), buf, format: Chime::Format::WAV, bit_depth: 16)
        write_solid_png(File.join(workspace, "raw", "ui", "badge.png"), 8, 8, 0.9_f32, 0.1_f32, 0.1_f32)

        File.write(File.join(workspace, "geode.yml"), <<-YAML)
          version: 1
          target: godot4
          source_root: ./raw
          res_root: ./game
          cache_dir: #{shared_cache}
          pipelines:
            - name: tex
              provider: luster.pbr
              source: tex
              output: assets/tex
            - name: models
              provider: facet.3d
              depends_on: [tex]
              source: models
              output: assets/models
            - name: sfx
              provider: chime.audio
              source: sfx
              output: assets/sfx
              options:
                format: wav
            - name: ui
              provider: strata.sprite
              source: ui
              output: assets/ui
          YAML
      end

      stdout_io = IO::Memory.new
      stderr_io = IO::Memory.new

      Geode::CLI.run(["build", "-m", File.join(ws_a, "geode.yml"), "--json"], stdout_io, stderr_io).should eq(0)
      rep_a = JSON.parse(stdout_io.to_s)
      rep_a["cooked_units"].as_i.should eq(4)
      rep_a["cached_units"].as_i.should eq(0)

      stdout_io.clear
      Geode::CLI.run(["build", "-m", File.join(ws_b, "geode.yml"), "--json"], stdout_io, stderr_io).should eq(0)
      rep_b = JSON.parse(stdout_io.to_s)
      rep_b["cooked_units"].as_i.should eq(0)
      rep_b["cached_units"].as_i.should eq(4)

      File.file?(File.join(ws_b, "game", "assets", "tex", "hull.tres")).should be_true
      File.file?(File.join(ws_b, "game", "assets", "models", "ship.glb")).should be_true
      File.file?(File.join(ws_b, "game", "assets", "sfx", "ping.wav")).should be_true
      File.file?(File.join(ws_b, "game", "assets", "ui", "badge.png")).should be_true
      rep_b["artifacts"].as_a.all? { |art| art["path"].as_s.starts_with?(File.realpath(ws_b)) || art["path"].as_s.starts_with?(File.expand_path(ws_b)) }.should be_true
    end
  end

  it "prunes removed unit outputs from tracked_files when a unit shrinks unless another unit still owns them" do
    with_temp_dir do |dir|
      cache = Geode::Engine::CacheStore.new(File.join(dir, ".geode-cache"))
      out_a = File.join(dir, "out", "a.png")
      out_b = File.join(dir, "out", "b.png")
      shared = File.join(dir, "out", "shared_normal.png")
      FileUtils.mkdir_p(File.dirname(out_a))
      File.write(out_a, "a")
      File.write(out_b, "b")
      File.write(shared, "n")

      cache.record_outputs({
        "p:u1" => [out_a, out_b, shared],
        "p:u2" => [shared],
      })
      tracked = cache.load_ledger.tracked_files
      tracked.should contain(File.expand_path(out_b))
      tracked.should contain(File.expand_path(shared))

      # Unit u1 shrinks to only out_a, while u2 still owns shared
      cache.record_outputs({"p:u1" => [out_a]})
      tracked_after = cache.load_ledger.tracked_files
      tracked_after.should contain(File.expand_path(out_a))
      tracked_after.should contain(File.expand_path(shared))
      tracked_after.should_not contain(File.expand_path(out_b))
    end
  end

  it "persists stat_cache.json, invalidates on mutation, removes it on clean, and isolates CoW blobs" do
    with_temp_dir do |dir|
      cache_dir = File.join(dir, ".geode-cache")
      cache = Geode::Engine::CacheStore.new(cache_dir)
      src_file = File.join(dir, "raw.txt")
      out_file = File.join(dir, "out", "cooked.txt")
      FileUtils.mkdir_p(File.dirname(out_file))
      File.write(src_file, "alpha-payload")
      File.write(out_file, "cooked-payload")

      h1 = cache.hash_file(src_file)
      h1.should eq(Geode::Engine::CacheStore.hash_file(src_file))
      cache.flush_stat_cache
      File.file?(cache.stat_cache_path).should be_true

      # Reload into a fresh CacheStore instance and verify stat-cache lookup and mutation invalidation.
      cache2 = Geode::Engine::CacheStore.new(cache_dir)
      cache2.hash_file(src_file).should eq(h1)

      future = Time.utc + 5.seconds
      File.write(src_file, "beta-payload-changed")
      File.utime(future, future, src_file)
      h2 = cache2.hash_file(src_file)
      h2.should_not eq(h1)
      h2.should eq(Geode::Engine::CacheStore.hash_file(src_file))

      # CoW blob isolation: mutating restored output must not corrupt the cached blob.
      out_sha = Geode::Engine::CacheStore.hash_file(out_file)
      art = Geode::Core::Artifact.new(
        path: out_file,
        logical_path: "out/cooked.txt",
        provider: "exec",
        pipeline: "p",
        sha256: out_sha,
        byte_size: File.size(out_file).to_i64
      )
      cache2.store("cowkey123", "p:cooked", [art])
      File.delete(out_file)
      cache2.restore_if_valid("cowkey123").should_not be_nil
      File.write(out_file, "tampered-output")
      File.utime(future + 2.seconds, future + 2.seconds, out_file)

      # Re-restoring after tampering (or deletion) must still yield the original blob content.
      cache2.restore_if_valid("cowkey123").should_not be_nil
      File.read(out_file).should eq("cooked-payload")

      cache2.flush_stat_cache
      File.file?(cache2.stat_cache_path).should be_true
      cleaned = cache2.clean(clean_cache: true, clean_stale: false, active_outputs: Set(String).new)
      cleaned.cache_entries_removed.should be >= 1
      File.file?(cache2.stat_cache_path).should be_false
    end
  end
end
