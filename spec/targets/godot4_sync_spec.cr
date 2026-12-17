require "../spec_helper"

private def write_fake_godot_script(path : String, log_path : String, exit_code : Int32 = 0, write_noncompliant_import : String? = nil) : Nil
  script = <<-SH
    #!/bin/sh
    echo "$@" >> "#{log_path}"
    #{write_noncompliant_import ? "cat > \"#{write_noncompliant_import}\" <<'EOF'\n[remap]\nimporter=\"texture\"\n\n[params]\ncompress/mode=0\nmipmaps/generate=false\nEOF\n" : ""}
    exit #{exit_code}
    SH
  File.write(path, script)
  File.chmod(path, 0o755)
end

describe "Godot 4 one-shot sync and initial .import seeding" do
  it "seeds valid initial .import sidecars on cook without overwriting existing .import files" do
    with_temp_dir do |dir|
      raw_tex = File.join(dir, "raw", "textures")
      raw_ui = File.join(dir, "raw", "ui")
      raw_sfx = File.join(dir, "raw", "sfx")
      res_dir = File.join(dir, "game")
      FileUtils.mkdir_p(raw_tex)
      FileUtils.mkdir_p(raw_ui)
      FileUtils.mkdir_p(raw_sfx)
      FileUtils.mkdir_p(res_dir)
      File.write(File.join(res_dir, "project.godot"), "config_version=5\n")

      write_solid_png(File.join(raw_tex, "crate_albedo.png"), 64, 64, 0.7_f32, 0.5_f32, 0.3_f32)
      write_solid_png(File.join(raw_tex, "crate_normal.png"), 64, 64, 0.5_f32, 0.5_f32, 1.0_f32, color_space: Luster::ColorSpace::Linear)
      write_solid_png(File.join(raw_ui, "hud_icon.png"), 64, 64, 0.2_f32, 0.6_f32, 0.9_f32)

      loop_buf = Chime::AudioBuffer.sine(frames: 44_100, sample_rate: 44_100, channels: 1, frequency: 220.0, amplitude: 0.1_f32)
      Chime.write(File.join(raw_sfx, "engine_loop.wav"), loop_buf, format: Chime::Format::WAV, bit_depth: 16)
      oneshot_buf = Chime::AudioBuffer.sine(frames: 22_050, sample_rate: 44_100, channels: 1, frequency: 440.0, amplitude: 0.1_f32)
      Chime.write(File.join(raw_sfx, "click.wav"), oneshot_buf, format: Chime::Format::WAV, bit_depth: 16)

      # Pre-populate an existing custom .import file to verify seeding never clobbers it.
      pre_imp_dir = File.join(res_dir, "assets", "ui")
      FileUtils.mkdir_p(pre_imp_dir)
      custom_ui_imp = File.join(pre_imp_dir, "hud_icon.png.import")
      File.write(custom_ui_imp, "# custom user import\n[remap]\nimporter=\"texture\"\n\n[params]\ncompress/mode=0\ncompress/normal_map=0\nmipmaps/generate=false\nprocess/size_limit=0\ndetect_3d/compress_to=0\nprocess/fix_alpha_border=true\n")

      manifest_path = File.join(dir, "geode.yml")
      File.write(manifest_path, <<-YAML)
        version: 1
        target: godot4
        source_root: ./raw
        res_root: ./game
        pipelines:
          - name: tex
            provider: luster.pbr
            source: textures
            output: assets/textures
            options:
              format: png
          - name: ui
            provider: strata.sprite
            source: ui
            output: assets/ui
            options:
              format: png
          - name: sfx
            provider: chime.audio
            source: sfx
            output: assets/audio
            options:
              format: ogg
        godot:
          seed_imports: true
          import_rules:
            defaults:
              kind: auto
              compress_mode: 2
              mipmaps: true
              max_size: 2048
            rules:
              - match: "**/*_normal.png.import"
                kind: normal
                normal_map: 1
        YAML

      stdout_io = IO::Memory.new
      stderr_io = IO::Memory.new
      Geode::CLI.run(["build", "-m", manifest_path, "--json"], stdout_io, stderr_io).should eq(0)
      build_json = JSON.parse(stdout_io.to_s)
      build_json["target_report"]["imports_seeded"].as_i.should eq(4)

      # Existing .import was preserved untouched.
      File.read(custom_ui_imp).should start_with("# custom user import")

      # Seeded normal map has VRAM compression + normal_map=1 + invert_y=false.
      normal_imp = File.read(File.join(res_dir, "assets", "textures", "crate_normal.png.import"))
      normal_imp.should contain("compress/mode=2")
      normal_imp.should contain("compress/normal_map=1")
      normal_imp.should contain("process/normal_map_invert_y=false")

      # Seeded audio files have loop=true vs loop=false.
      File.read(File.join(res_dir, "assets", "audio", "engine_loop.ogg.import")).should contain("loop=true")
      File.read(File.join(res_dir, "assets", "audio", "click.ogg.import")).should contain("loop=false")

      # geode imports --check --strict passes cleanly with zero modifications needed.
      stdout_io.clear
      Geode::CLI.run(["imports", "-m", manifest_path, "--check", "--strict", "--json"], stdout_io, stderr_io).should eq(0)
      imp_json = JSON.parse(stdout_io.to_s)
      imp_json["modified_files"].as_i.should eq(0)
    end
  end

  it "runs single-pass Godot sync when seeded imports are compliant and two-pass when imports are modified" do
    with_temp_dir do |dir|
      raw_ui = File.join(dir, "raw", "ui")
      res_dir = File.join(dir, "game")
      FileUtils.mkdir_p(raw_ui)
      FileUtils.mkdir_p(res_dir)
      File.write(File.join(res_dir, "project.godot"), "config_version=5\n")
      write_solid_png(File.join(raw_ui, "badge.png"), 64, 64, 0.2_f32, 0.8_f32, 0.4_f32)

      manifest_path = File.join(dir, "geode.yml")
      File.write(manifest_path, <<-YAML)
        version: 1
        target: godot4
        source_root: ./raw
        res_root: ./game
        pipelines:
          - name: ui
            provider: strata.sprite
            source: ui
            output: assets/ui
            options:
              format: png
        YAML

      log_pass1 = File.join(dir, "godot_pass1.log")
      fake_godot = File.join(dir, "fake_godot.sh")
      write_fake_godot_script(fake_godot, log_pass1, exit_code: 0)

      stdout_io = IO::Memory.new
      stderr_io = IO::Memory.new
      code = Geode::CLI.run(["build", "-m", manifest_path, "--sync-godot", "--godot-bin", fake_godot, "--json"], stdout_io, stderr_io)
      code.should eq(0)

      build_json = JSON.parse(stdout_io.to_s)
      sync_obj = build_json["godot_sync"]
      sync_obj["passed"].as_bool.should be_true
      sync_obj["godot_passes"].as_i.should eq(1)
      sync_obj["imports_seeded"].as_i.should eq(1)
      sync_obj["imports_modified"].as_i.should eq(0)
      File.read(log_pass1).lines.size.should eq(1)

      # Now simulate an asset whose .import had non-compliant settings (e.g. Godot generated compress/mode=2 on 2d_ui).
      badge_imp = File.join(res_dir, "assets", "ui", "badge.png.import")
      File.write(badge_imp, <<-IMP)
        [remap]
        importer="texture"

        [params]
        compress/mode=2
        mipmaps/generate=true
        IMP

      log_pass2 = File.join(dir, "godot_pass2.log")
      File.write(manifest_path, <<-YAML)
        version: 1
        target: godot4
        source_root: ./raw
        res_root: ./game
        pipelines:
          - name: ui
            provider: strata.sprite
            source: ui
            output: assets/ui
            options:
              format: png
        godot:
          godot_bin: "#{fake_godot}"
        YAML

      File.delete(log_pass1)
      stdout_io.clear
      code = Geode::CLI.run(["sync", "-m", manifest_path, "--json"], stdout_io, stderr_io)
      code.should eq(0)

      sync_json = JSON.parse(stdout_io.to_s)
      sync_json["passed"].as_bool.should be_true
      sync_json["sync"]["godot_passes"].as_i.should eq(2)
      sync_json["sync"]["imports_modified"].as_i.should eq(1)
      sync_json["check"]["passed"].as_bool.should be_true
      File.read(log_pass1).lines.size.should eq(2)
      File.read(badge_imp).should contain("compress/mode=0")

      # Dry-run invokes 0 Godot passes.
      File.delete(log_pass1)
      stdout_io.clear
      dry_code = Geode::CLI.run(["sync", "-m", manifest_path, "--dry-run", "--json"], stdout_io, stderr_io)
      dry_code.should eq(0)
      dry_json = JSON.parse(stdout_io.to_s)
      dry_json["sync"]["godot_passes"].as_i.should eq(0)
      File.exists?(log_pass1).should be_false

      # Non-zero Godot exit reports failure with exit code 1.
      bad_godot = File.join(dir, "bad_godot.sh")
      write_fake_godot_script(bad_godot, log_pass2, exit_code: 3)
      stdout_io.clear
      fail_code = Geode::CLI.run(["sync", "-m", manifest_path, "--no-build", "--godot-bin", bad_godot, "--json"], stdout_io, stderr_io)
      fail_code.should eq(1)
      fail_json = JSON.parse(stdout_io.to_s)
      fail_json["passed"].as_bool.should be_false
      fail_json["sync"]["diagnostics"].as_a.map(&.["rule"].as_s).should contain("godot4.sync.godot_failed")
    end
  end
end
