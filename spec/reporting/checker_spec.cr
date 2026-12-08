require "../spec_helper"

describe Geode::Reporting::Checker do
  it "passes valid budgets and fails with exit code 2 on per-pipeline, aggregate, and duplicate violations" do
    with_temp_dir do |dir|
      tex_a = File.join(dir, "raw", "tex_a")
      tex_b = File.join(dir, "raw", "tex_b")
      res_dir = File.join(dir, "game")
      FileUtils.mkdir_p(tex_a)
      FileUtils.mkdir_p(tex_b)
      FileUtils.mkdir_p(res_dir)
      File.write(File.join(res_dir, "project.godot"), "config_version=5\n")

      # Write identical >1KB PNGs into two sets so duplicate detection triggers reliably.
      write_noisy_png(File.join(tex_a, "panel_albedo.png"), 64, 64)
      write_noisy_png(File.join(tex_b, "clone_albedo.png"), 64, 64)

      manifest_ok = File.join(dir, "geode_ok.yml")
      File.write(manifest_ok, <<-YAML)
        version: 1
        target: godot4
        source_root: ./raw
        res_root: ./game
        pipelines:
          - name: tex_a
            provider: luster.pbr
            source: tex_a
            output: assets/tex_a
            options:
              emit_material: false
            budgets:
              max_size: 64
              require_pot: true
        budgets:
          vram_format: bc7
          max_total_vram: "1MB"
          max_total_disk: "1MB"
        YAML

      stdout_io = IO::Memory.new
      stderr_io = IO::Memory.new
      Geode::CLI.run(["build", "-m", manifest_ok], stdout_io, stderr_io).should eq(0)

      stdout_io.clear
      Geode::CLI.run(["check", "-m", manifest_ok, "--json"], stdout_io, stderr_io).should eq(0)
      ok_json = JSON.parse(stdout_io.to_s)
      ok_json["passed"].as_bool.should be_true

      # Per-pipeline max_size failure (32 < 64) + aggregate max_total_disk failure (100B).
      manifest_budget_fail = File.join(dir, "geode_fail_budget.yml")
      File.write(manifest_budget_fail, <<-YAML)
        version: 1
        target: godot4
        source_root: ./raw
        res_root: ./game
        pipelines:
          - name: tex_a
            provider: luster.pbr
            source: tex_a
            output: assets/tex_a
            options:
              emit_material: false
            budgets:
              max_size: 32
        budgets:
          vram_format: bc7
          max_total_disk: "100B"
        YAML

      stdout_io.clear
      Geode::CLI.run(["check", "-m", manifest_budget_fail, "--json"], stdout_io, stderr_io).should eq(2)
      fail_json = JSON.parse(stdout_io.to_s)
      rules = fail_json["diagnostics"].as_a.map(&.["rule"].as_s)
      rules.should contain("budget.max_size")
      rules.should contain("budget.max_total_disk")

      # Duplicate detection across cooked texture outputs.
      manifest_dup = File.join(dir, "geode_dup.yml")
      File.write(manifest_dup, <<-YAML)
        version: 1
        target: godot4
        source_root: ./raw
        res_root: ./game
        pipelines:
          - name: tex_a
            provider: luster.pbr
            source: tex_a
            output: assets/tex_a
            options:
              emit_material: false
          - name: tex_b
            provider: luster.pbr
            source: tex_b
            output: assets/tex_b
            options:
              emit_material: false
        budgets:
          forbid_duplicates: true
        YAML

      stdout_io.clear
      Geode::CLI.run(["build", "-m", manifest_dup], stdout_io, stderr_io).should eq(0)
      stdout_io.clear
      Geode::CLI.run(["check", "-m", manifest_dup, "--json"], stdout_io, stderr_io).should eq(2)
      dup_json = JSON.parse(stdout_io.to_s)
      dup_json["duplicate_image_groups"].as_i.should eq(1)
      dup_rules = dup_json["diagnostics"].as_a.map(&.["rule"].as_s)
      dup_rules.should contain("budget.duplicate_image")
    end
  end

  it "detects duplicate strata.sprite images and chime.audio outputs when forbid_duplicates is true" do
    with_temp_dir do |dir|
      ui_a = File.join(dir, "raw", "ui_a")
      ui_b = File.join(dir, "raw", "ui_b")
      sfx_a = File.join(dir, "raw", "sfx_a")
      sfx_b = File.join(dir, "raw", "sfx_b")
      res_dir = File.join(dir, "game")
      [ui_a, ui_b, sfx_a, sfx_b, res_dir].each { |path| FileUtils.mkdir_p(path) }
      File.write(File.join(res_dir, "project.godot"), "config_version=5\n")

      write_noisy_png(File.join(ui_a, "icon.png"), 64, 64)
      write_noisy_png(File.join(ui_b, "icon_copy.png"), 64, 64)

      buf = Chime::AudioBuffer.sine(frames: 44100, sample_rate: 44100, channels: 1, frequency: 440.0, amplitude: 0.25_f32)
      Chime.write(File.join(sfx_a, "beep.wav"), buf, format: Chime::Format::WAV, bit_depth: 16)
      Chime.write(File.join(sfx_b, "beep_dup.wav"), buf, format: Chime::Format::WAV, bit_depth: 16)

      manifest_path = File.join(dir, "geode.yml")
      File.write(manifest_path, <<-YAML)
        version: 1
        target: godot4
        source_root: ./raw
        res_root: ./game
        pipelines:
          - name: ui_a
            provider: strata.sprite
            source: ui_a
            output: assets/ui_a
            options:
              format: png
          - name: ui_b
            provider: strata.sprite
            source: ui_b
            output: assets/ui_b
            options:
              format: png
          - name: sfx_a
            provider: chime.audio
            source: sfx_a
            output: assets/sfx_a
            options:
              format: wav
          - name: sfx_b
            provider: chime.audio
            source: sfx_b
            output: assets/sfx_b
            options:
              format: wav
        budgets:
          forbid_duplicates: true
        YAML

      stdout_io = IO::Memory.new
      stderr_io = IO::Memory.new
      Geode::CLI.run(["build", "-m", manifest_path], stdout_io, stderr_io).should eq(0)

      stdout_io.clear
      Geode::CLI.run(["check", "-m", manifest_path, "--json"], stdout_io, stderr_io).should eq(2)
      dup_json = JSON.parse(stdout_io.to_s)
      dup_json["duplicate_image_groups"].as_i.should eq(1)
      dup_json["duplicate_audio_groups"].as_i.should eq(1)
      rules = dup_json["diagnostics"].as_a.map(&.["rule"].as_s)
      rules.should contain("budget.duplicate_image")
      rules.should contain("budget.duplicate_audio")
    end
  end

  it "detects cross-format acoustic duplicate audio (WAV vs OGG) when forbid_duplicates is true" do
    with_temp_dir do |dir|
      sfx_wav = File.join(dir, "raw", "sfx_wav")
      sfx_ogg = File.join(dir, "raw", "sfx_ogg")
      res_dir = File.join(dir, "game")
      [sfx_wav, sfx_ogg, res_dir].each { |path| FileUtils.mkdir_p(path) }
      File.write(File.join(res_dir, "project.godot"), "config_version=5\n")

      buf = Chime::AudioBuffer.sine(frames: 22050, sample_rate: 44100, channels: 1, frequency: 440.0, amplitude: 0.25_f32)
      Chime.write(File.join(sfx_wav, "ping.wav"), buf, format: Chime::Format::WAV, bit_depth: 16)
      Chime.write(File.join(sfx_ogg, "ping_copy.wav"), buf, format: Chime::Format::WAV, bit_depth: 16)

      manifest_path = File.join(dir, "geode.yml")
      File.write(manifest_path, <<-YAML)
        version: 1
        target: godot4
        source_root: ./raw
        res_root: ./game
        pipelines:
          - name: sfx_wav
            provider: chime.audio
            source: sfx_wav
            output: assets/sfx_wav
            options:
              format: wav
          - name: sfx_ogg
            provider: chime.audio
            source: sfx_ogg
            output: assets/sfx_ogg
            options:
              format: ogg
        budgets:
          forbid_duplicates: true
        YAML

      stdout_io = IO::Memory.new
      stderr_io = IO::Memory.new
      Geode::CLI.run(["build", "-m", manifest_path], stdout_io, stderr_io).should eq(0)

      stdout_io.clear
      Geode::CLI.run(["check", "-m", manifest_path, "--json"], stdout_io, stderr_io).should eq(2)
      dup_json = JSON.parse(stdout_io.to_s)
      dup_json["duplicate_audio_groups"].as_i.should eq(1)
      dup_json["diagnostics"].as_a.map(&.["rule"].as_s).should contain("budget.duplicate_audio")
    end
  end

  it "rolls up audio RAM and duration in inspect and enforces max_total_audio_ram / max_total_audio_duration" do
    with_temp_dir do |dir|
      sfx_dir = File.join(dir, "raw", "sfx")
      res_dir = File.join(dir, "game")
      FileUtils.mkdir_p(sfx_dir)
      FileUtils.mkdir_p(res_dir)
      File.write(File.join(res_dir, "project.godot"), "config_version=5\n")

      # 1.0s @ 44.1kHz mono 16-bit = 88,200 decoded PCM bytes; 2 files = 176,400 bytes, 2.0s
      buf = Chime::AudioBuffer.sine(frames: 44100, sample_rate: 44100, channels: 1, frequency: 330.0, amplitude: 0.2_f32)
      Chime.write(File.join(sfx_dir, "clip_a.wav"), buf, format: Chime::Format::WAV, bit_depth: 16)
      Chime.write(File.join(sfx_dir, "clip_b.wav"), buf, format: Chime::Format::WAV, bit_depth: 16)

      manifest_ok = File.join(dir, "geode_ok.yml")
      File.write(manifest_ok, <<-YAML)
        version: 1
        target: godot4
        source_root: ./raw
        res_root: ./game
        pipelines:
          - name: sfx
            provider: chime.audio
            source: sfx
            output: assets/sfx
            options:
              format: ogg
        budgets:
          max_total_audio_ram: "256KB"
          max_total_audio_duration: 5
        YAML

      stdout_io = IO::Memory.new
      stderr_io = IO::Memory.new
      Geode::CLI.run(["build", "-m", manifest_ok], stdout_io, stderr_io).should eq(0)

      stdout_io.clear
      Geode::CLI.run(["inspect", "-m", manifest_ok, "--json"], stdout_io, stderr_io).should eq(0)
      insp = JSON.parse(stdout_io.to_s)
      insp["total_audio_ram_bytes"].as_i64.should eq(176_400_i64)
      insp["total_audio_duration_sec"].as_f.should be_close(2.0, 0.05)
      insp["by_pipeline"][0]["audio_ram_bytes"].as_i64.should eq(176_400_i64)

      stdout_io.clear
      Geode::CLI.run(["check", "-m", manifest_ok, "--json"], stdout_io, stderr_io).should eq(0)

      manifest_fail = File.join(dir, "geode_fail.yml")
      File.write(manifest_fail, <<-YAML)
        version: 1
        target: godot4
        source_root: ./raw
        res_root: ./game
        pipelines:
          - name: sfx
            provider: chime.audio
            source: sfx
            output: assets/sfx
            options:
              format: ogg
        budgets:
          max_total_audio_ram: "100KB"
          max_total_audio_duration: 1.5
        YAML

      stdout_io.clear
      Geode::CLI.run(["check", "-m", manifest_fail, "--json"], stdout_io, stderr_io).should eq(2)
      fail_json = JSON.parse(stdout_io.to_s)
      fail_rules = fail_json["diagnostics"].as_a.map(&.["rule"].as_s)
      fail_rules.should contain("budget.max_total_audio_ram")
      fail_rules.should contain("budget.max_total_audio_duration")
    end
  end

  it "produces identical deterministic check and inspect results with --jobs 4 and --jobs 1" do
    with_temp_dir do |dir|
      tex_dir = File.join(dir, "raw", "tex")
      models_dir = File.join(dir, "raw", "models")
      sfx_dir = File.join(dir, "raw", "sfx")
      ui_dir = File.join(dir, "raw", "ui")
      res_dir = File.join(dir, "game")
      [tex_dir, models_dir, sfx_dir, ui_dir, res_dir].each { |path| FileUtils.mkdir_p(path) }
      File.write(File.join(res_dir, "project.godot"), "config_version=5\n")

      write_solid_png(File.join(tex_dir, "metal_albedo.png"), 16, 16, 0.5_f32, 0.5_f32, 0.5_f32)
      write_grid_gltf(File.join(models_dir, "crate.gltf"), cols: 2, rows: 2)
      write_grid_gltf(File.join(models_dir, "barrel.gltf"), cols: 3, rows: 3)
      buf = Chime::AudioBuffer.sine(frames: 4410, sample_rate: 44100, channels: 1, frequency: 440.0, amplitude: 0.2_f32)
      Chime.write(File.join(sfx_dir, "click.wav"), buf, format: Chime::Format::WAV, bit_depth: 16)
      write_solid_png(File.join(ui_dir, "icon.png"), 16, 16, 0.9_f32, 0.2_f32, 0.1_f32)

      manifest_path = File.join(dir, "geode.yml")
      File.write(manifest_path, <<-YAML)
        version: 1
        target: godot4
        source_root: ./raw
        res_root: ./game
        pipelines:
          - name: tex
            provider: luster.pbr
            source: tex
            output: assets/tex
          - name: models
            provider: facet.3d
            source: models
            output: assets/models
            budgets:
              max_triangles: 10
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

      stdout_io = IO::Memory.new
      stderr_io = IO::Memory.new
      Geode::CLI.run(["build", "-m", manifest_path, "--jobs", "4"], stdout_io, stderr_io).should eq(0)

      stdout_io.clear
      Geode::CLI.run(["inspect", "-m", manifest_path, "--jobs", "1", "--json"], stdout_io, stderr_io).should eq(0)
      insp1 = JSON.parse(stdout_io.to_s)

      stdout_io.clear
      Geode::CLI.run(["inspect", "-m", manifest_path, "--jobs", "4", "--json"], stdout_io, stderr_io).should eq(0)
      insp4 = JSON.parse(stdout_io.to_s)

      insp4["total_assets"].should eq(insp1["total_assets"])
      insp4["total_disk_bytes"].should eq(insp1["total_disk_bytes"])
      insp4["total_vram_bytes"].should eq(insp1["total_vram_bytes"])
      insp4["total_triangles"].should eq(insp1["total_triangles"])
      insp4["total_audio_ram_bytes"].should eq(insp1["total_audio_ram_bytes"])
      insp4["assets"].as_a.map(&.["logical_path"]).should eq(insp1["assets"].as_a.map(&.["logical_path"]))

      stdout_io.clear
      Geode::CLI.run(["check", "-m", manifest_path, "--jobs", "1", "--json"], stdout_io, stderr_io).should eq(2)
      chk1 = JSON.parse(stdout_io.to_s)

      stdout_io.clear
      Geode::CLI.run(["check", "-m", manifest_path, "--jobs", "4", "--json"], stdout_io, stderr_io).should eq(2)
      chk4 = JSON.parse(stdout_io.to_s)

      chk4["error_count"].should eq(chk1["error_count"])
      chk4["warning_count"].should eq(chk1["warning_count"])
      chk4["diagnostics"].as_a.map(&.["path"].as_s).sort!.should eq(chk1["diagnostics"].as_a.map(&.["path"].as_s).sort!)
    end
  end
end
