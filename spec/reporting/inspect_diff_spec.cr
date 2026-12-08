require "../spec_helper"

describe "Geode inspect snapshots and diff" do
  it "writes snapshots, diffs added/removed/changed assets, and loads baselines from git refs" do
    with_temp_dir do |dir|
      models_dir = File.join(dir, "raw", "models")
      sfx_dir = File.join(dir, "raw", "sfx")
      res_dir = File.join(dir, "game")
      FileUtils.mkdir_p(models_dir)
      FileUtils.mkdir_p(sfx_dir)
      FileUtils.mkdir_p(res_dir)
      File.write(File.join(res_dir, "project.godot"), "config_version=5\n")

      write_grid_gltf(File.join(models_dir, "ship.gltf"), cols: 2, rows: 2)
      File.write(File.join(sfx_dir, "old.wav"), "12345")
      File.write(File.join(sfx_dir, "mod.wav"), "12345")

      manifest_path = File.join(dir, "geode.yml")
      File.write(manifest_path, <<-YAML)
        version: 1
        target: godot4
        source_root: ./raw
        res_root: ./game
        snapshot_path: ./baseline.json
        pipelines:
          - name: ships
            provider: facet.3d
            source: models
            output: assets/models
          - name: sfx
            provider: exec
            source: sfx
            output: assets/sfx
            match: ["**/*.wav"]
            options:
              output_ext: ".ogg"
              cook_cmd: "cp {input} {output}"
        YAML

      stdout_io = IO::Memory.new
      stderr_io = IO::Memory.new
      snapshot_file = File.join(dir, "baseline.json")

      Geode::CLI.run(["build", "-m", manifest_path], stdout_io, stderr_io).should eq(0)
      stdout_io.clear
      Geode::CLI.run(["inspect", "-m", manifest_path, "--snapshot", snapshot_file, "--json"], stdout_io, stderr_io).should eq(0)
      File.file?(snapshot_file).should be_true

      # Commit baseline.json to a temp git repo so we can test --git-ref.
      Process.run("git", ["-C", dir, "init"]).success?.should be_true
      Process.run("git", ["-C", dir, "config", "user.email", "test@example.com"]).success?.should be_true
      Process.run("git", ["-C", dir, "config", "user.name", "Test"]).success?.should be_true
      Process.run("git", ["-C", dir, "add", "baseline.json", "geode.yml"]).success?.should be_true
      Process.run("git", ["-C", dir, "commit", "-m", "baseline"]).success?.should be_true

      # Mutate assets: remove old.wav (+ clean stale), modify mod.wav, add new.wav, add denser ship2.gltf.
      File.delete(File.join(sfx_dir, "old.wav"))
      File.write(File.join(sfx_dir, "mod.wav"), "1234567890")
      File.write(File.join(sfx_dir, "new.wav"), "added-audio")
      write_grid_gltf(File.join(models_dir, "ship2.gltf"), cols: 3, rows: 3)

      stdout_io.clear
      Geode::CLI.run(["build", "-m", manifest_path], stdout_io, stderr_io).should eq(0)
      stdout_io.clear
      Geode::CLI.run(["clean", "-m", manifest_path, "--stale"], stdout_io, stderr_io).should eq(0)

      stdout_io.clear
      Geode::CLI.run(["diff", "-m", manifest_path, snapshot_file, "--json"], stdout_io, stderr_io).should eq(0)
      diff_json = JSON.parse(stdout_io.to_s)
      diff_json["added_count"].as_i.should eq(2)
      diff_json["removed_count"].as_i.should eq(1)
      diff_json["changed_count"].as_i.should eq(1)
      diff_json["unchanged_count"].as_i.should eq(1)
      diff_json["triangles_delta"].as_i64.should eq(18_i64)

      # Verify --git-ref reads baseline.json from git HEAD and produces the same counts.
      stdout_io.clear
      Geode::CLI.run(["diff", "-m", manifest_path, "--git-ref", "HEAD", "--json"], stdout_io, stderr_io).should eq(0)
      git_diff_json = JSON.parse(stdout_io.to_s)
      git_diff_json["added_count"].as_i.should eq(2)
      git_diff_json["removed_count"].as_i.should eq(1)
      git_diff_json["changed_count"].as_i.should eq(1)
    end
  end

  it "deserializes legacy snapshots missing audio rollup fields with zero defaults" do
    legacy_json = <<-JSON
      {
        "version": 1,
        "profile": null,
        "target": "godot4",
        "vram_format": "bc7",
        "generated_at": "2026-01-01T00:00:00Z",
        "total_assets": 1,
        "total_disk_bytes": 100,
        "total_vram_bytes": 200,
        "total_triangles": 10,
        "total_draw_calls": 1,
        "by_pipeline": [
          {
            "pipeline": "ships",
            "provider": "facet.3d",
            "asset_count": 1,
            "disk_bytes": 100,
            "vram_bytes": 200,
            "triangles": 10,
            "draw_calls": 1
          }
        ],
        "assets": [
          {
            "path": "/tmp/ship.glb",
            "logical_path": "res://assets/ship.glb",
            "provider": "facet.3d",
            "pipeline": "ships",
            "category": "3d",
            "disk_bytes": 100,
            "vram_bytes": 200,
            "meta": {}
          }
        ]
      }
      JSON

    snap = Geode::Reporting::InventorySnapshot.from_json(legacy_json)
    snap.total_audio_ram_bytes.should eq(0_i64)
    snap.total_audio_duration_sec.should eq(0.0)
    snap.by_pipeline[0].audio_ram_bytes.should eq(0_i64)
    snap.assets[0].audio_ram_bytes.should be_nil
    snap.assets[0].duration_sec.should be_nil
  end

  it "gates regressions with exit code 2 when geode diff thresholds are exceeded" do
    with_temp_dir do |dir|
      models_dir = File.join(dir, "raw", "models")
      sfx_dir = File.join(dir, "raw", "sfx")
      res_dir = File.join(dir, "game")
      [models_dir, sfx_dir, res_dir].each { |path| FileUtils.mkdir_p(path) }
      File.write(File.join(res_dir, "project.godot"), "config_version=5\n")

      write_grid_gltf(File.join(models_dir, "ship.gltf"), cols: 2, rows: 2)
      buf1 = Chime::AudioBuffer.sine(frames: 22050, sample_rate: 44100, channels: 1, frequency: 220.0, amplitude: 0.2_f32)
      Chime.write(File.join(sfx_dir, "hit.wav"), buf1, format: Chime::Format::WAV, bit_depth: 16)

      manifest_path = File.join(dir, "geode.yml")
      File.write(manifest_path, <<-YAML)
        version: 1
        target: godot4
        source_root: ./raw
        res_root: ./game
        pipelines:
          - name: ships
            provider: facet.3d
            source: models
            output: assets/models
          - name: sfx
            provider: chime.audio
            source: sfx
            output: assets/sfx
            options:
              format: ogg
        YAML

      stdout_io = IO::Memory.new
      stderr_io = IO::Memory.new
      snapshot_file = File.join(dir, "baseline.json")

      Geode::CLI.run(["build", "-m", manifest_path], stdout_io, stderr_io).should eq(0)
      Geode::CLI.run(["inspect", "-m", manifest_path, "--snapshot", snapshot_file], stdout_io, stderr_io).should eq(0)

      # Add a new 3x3 mesh (+18 tris) and a longer audio clip
      write_grid_gltf(File.join(models_dir, "fighter.gltf"), cols: 3, rows: 3)
      buf2 = Chime::AudioBuffer.sine(frames: 44100, sample_rate: 44100, channels: 1, frequency: 440.0, amplitude: 0.2_f32)
      Chime.write(File.join(sfx_dir, "boom.wav"), buf2, format: Chime::Format::WAV, bit_depth: 16)
      Geode::CLI.run(["build", "-m", manifest_path], stdout_io, stderr_io).should eq(0)

      # Within generous limits -> exit 0
      stdout_io.clear
      code_ok = Geode::CLI.run(
        [
          "diff", "-m", manifest_path, snapshot_file,
          "--max-disk-delta", "1MB",
          "--max-triangles-delta", "1k",
          "--max-audio-ram-delta", "1MB",
          "--json",
        ],
        stdout_io,
        stderr_io
      )
      code_ok.should eq(0)
      JSON.parse(stdout_io.to_s)["passed"].as_bool.should be_true

      # Exceeded limits -> exit 2 with violation rules
      stdout_io.clear
      code_fail = Geode::CLI.run(
        [
          "diff", "-m", manifest_path, snapshot_file,
          "--max-disk-delta", "1B",
          "--max-triangles-delta", "5",
          "--max-audio-ram-delta", "1KB",
          "--fail-on-added",
          "--json",
        ],
        stdout_io,
        stderr_io
      )
      code_fail.should eq(2)
      fail_json = JSON.parse(stdout_io.to_s)
      fail_json["passed"].as_bool.should be_false
      rules = fail_json["violations"].as_a.map(&.["rule"].as_s)
      rules.should contain("diff.max_disk_delta")
      rules.should contain("diff.max_triangles_delta")
      rules.should contain("diff.max_audio_ram_delta")
      rules.should contain("diff.added_assets")
    end
  end
end
