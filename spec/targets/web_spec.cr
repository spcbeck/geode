require "../spec_helper"

describe Geode::Targets::Web do
  it "emits assets_manifest.json, supports content_hash_filenames cache busting, and reports gzip_bytes in inspect/diff" do
    with_temp_dir do |dir|
      raw_sprites = File.join(dir, "raw", "sprites")
      raw_ui = File.join(dir, "raw", "ui")
      FileUtils.mkdir_p(raw_sprites)
      FileUtils.mkdir_p(raw_ui)

      write_solid_png(File.join(raw_sprites, "ship.png"), 32, 32, 0.3_f32, 0.6_f32, 0.9_f32)
      write_solid_png(File.join(raw_ui, "icon.png"), 16, 16, 0.9_f32, 0.2_f32, 0.2_f32)

      manifest_path = File.join(dir, "geode.yml")
      File.write(manifest_path, <<-YAML)
        version: 1
        target: web
        source_root: ./raw
        res_root: ./dist
        web:
          emit_manifest: "assets_manifest.json"
          content_hash_filenames: true
        pipelines:
          - name: staged
            provider: strata.sprite
            source: ui
            output: cache://staged_ui
            options:
              format: png
          - name: sprites
            provider: strata.sprite
            source: sprites
            output: assets/sprites
            options:
              format: png
        YAML

      stdout_io = IO::Memory.new
      stderr_io = IO::Memory.new
      Geode::CLI.run(["build", "-m", manifest_path, "--json"], stdout_io, stderr_io).should eq(0)
      build_json = JSON.parse(stdout_io.to_s)
      build_json["target"].as_s.should eq("web")
      build_json["target_report"]["hashed_files_emitted"].as_i.should eq(1)

      assets_manifest = File.join(dir, "dist", "assets_manifest.json")
      File.file?(assets_manifest).should be_true
      parsed = JSON.parse(File.read(assets_manifest))
      parsed["target"].as_s.should eq("web")
      parsed["content_hashed"].as_bool.should be_true

      assets_map = parsed["assets"].as_h
      assets_map.has_key?("assets/sprites/ship.png").should be_true
      assets_map.keys.any?(&.includes?("staged_ui")).should be_false

      ship_entry = assets_map["assets/sprites/ship.png"]
      first_hashed_rel = ship_entry["path"].as_s
      first_sha = ship_entry["sha256"].as_s
      first_hashed_rel.should eq("assets/sprites/ship.#{first_sha[0, 8]}.png")
      first_hashed_abs = File.join(dir, "dist", first_hashed_rel)
      File.file?(first_hashed_abs).should be_true
      ship_entry["gzip_bytes"].as_i64.should be > 0_i64

      # Inspect and diff report gzip_bytes when target: web is active
      snap_path = File.join(dir, "web_baseline.json")
      stdout_io.clear
      Geode::CLI.run(["inspect", "-m", manifest_path, "--snapshot", snap_path, "--json"], stdout_io, stderr_io).should eq(0)
      insp = JSON.parse(stdout_io.to_s)
      insp["total_gzip_bytes"].as_i64.should eq(ship_entry["gzip_bytes"].as_i64)
      insp["by_pipeline"][0]["gzip_bytes"].as_i64.should eq(ship_entry["gzip_bytes"].as_i64)
      insp["assets"][0]["gzip_bytes"].as_i64.should eq(ship_entry["gzip_bytes"].as_i64)

      # Modify ship.png and rebuild -> old hashed copy is pruned and diff shows gzip_delta
      write_noisy_png(File.join(raw_sprites, "ship.png"), 64, 64)
      stdout_io.clear
      Geode::CLI.run(["build", "-m", manifest_path], stdout_io, stderr_io).should eq(0)

      parsed2 = JSON.parse(File.read(assets_manifest))
      second_hashed_rel = parsed2["assets"]["assets/sprites/ship.png"]["path"].as_s
      second_hashed_rel.should_not eq(first_hashed_rel)
      File.file?(first_hashed_abs).should be_false
      File.file?(File.join(dir, "dist", second_hashed_rel)).should be_true

      stdout_io.clear
      Geode::CLI.run(["diff", "-m", manifest_path, snap_path, "--json"], stdout_io, stderr_io).should eq(0)
      diff = JSON.parse(stdout_io.to_s)
      diff["gzip_delta"].as_i64.should be > 0_i64
      diff["deltas"][0]["gzip_delta"].as_i64.should be > 0_i64
    end
  end

  it "runs web-specific checks for ogg Safari fallbacks, large WAVs, and stale cooked files" do
    with_temp_dir do |dir|
      raw_sfx = File.join(dir, "raw", "sfx")
      raw_music = File.join(dir, "raw", "music")
      FileUtils.mkdir_p(raw_sfx)
      FileUtils.mkdir_p(raw_music)

      # 0.2s click and 2.5s music WAV (> 1.0s threshold)
      click = Chime::AudioBuffer.sine(frames: 8820, sample_rate: 44100, channels: 1, frequency: 880.0, amplitude: 0.2_f32)
      long_wav = Chime::AudioBuffer.sine(frames: 44100 * 3, sample_rate: 44100, channels: 1, frequency: 220.0, amplitude: 0.2_f32)
      Chime.write(File.join(raw_sfx, "click.wav"), click, format: Chime::Format::WAV, bit_depth: 16)
      Chime.write(File.join(raw_music, "theme.wav"), long_wav, format: Chime::Format::WAV, bit_depth: 16)

      manifest_path = File.join(dir, "geode.yml")
      File.write(manifest_path, <<-YAML)
        version: 1
        target: web
        source_root: ./raw
        res_root: ./dist
        web:
          emit_manifest: "assets_manifest.json"
          content_hash_filenames: true
          max_wav_duration_sec: 1.0
          max_wav_bytes: "64KB"
          check_stale_files: true
        pipelines:
          - name: sfx_ogg
            provider: chime.audio
            source: sfx
            output: audio/sfx
            options:
              format: ogg
          - name: music_wav
            provider: chime.audio
            source: music
            output: audio/music
            options:
              format: wav
        YAML

      stdout_io = IO::Memory.new
      stderr_io = IO::Memory.new
      Geode::CLI.run(["build", "-m", manifest_path], stdout_io, stderr_io).should eq(0)

      # Drop an unreferenced stale file into an output directory
      stale_file = File.join(dir, "dist", "audio", "sfx", "orphan.ogg")
      File.write(stale_file, "stale-bytes")

      stdout_io.clear
      Geode::CLI.run(["check", "-m", manifest_path, "--strict", "--json"], stdout_io, stderr_io).should eq(2)
      chk = JSON.parse(stdout_io.to_s)
      rules = chk["diagnostics"].as_a.map(&.["rule"].as_s)
      rules.should contain("web.ogg_without_fallback")
      rules.should contain("web.large_uncompressed_wav")
      rules.should contain("web.stale_cooked_file")

      # Ensure neither assets_manifest.json nor the hashed copy is flagged as stale
      stale_paths = chk["diagnostics"].as_a
        .select { |diag| diag["rule"].as_s == "web.stale_cooked_file" }
        .map(&.["path"].as_s)
      stale_paths.should eq([File.expand_path(stale_file)])

      # Remove stale file and verify web.stale_cooked_file clears; add sibling .m4a fallback via an active pipeline
      File.delete(stale_file)
      File.write(manifest_path, <<-YAML)
        version: 1
        target: web
        source_root: ./raw
        res_root: ./dist
        web:
          emit_manifest: "assets_manifest.json"
          content_hash_filenames: true
          max_wav_duration_sec: 1.0
          max_wav_bytes: "64KB"
          check_stale_files: true
        pipelines:
          - name: sfx_ogg
            provider: chime.audio
            source: sfx
            output: audio/sfx
            options:
              format: ogg
          - name: sfx_m4a
            provider: exec
            source: sfx
            output: audio/sfx
            match: ["**/*.wav"]
            options:
              category: audio
              output_ext: ".m4a"
              cook_cmd: "cp {input} {output}"
          - name: music_wav
            provider: chime.audio
            source: music
            output: audio/music
            options:
              format: wav
        YAML

      stdout_io.clear
      Geode::CLI.run(["build", "-m", manifest_path], stdout_io, stderr_io).should eq(0)

      stdout_io.clear
      Geode::CLI.run(["check", "-m", manifest_path, "--json"], stdout_io, stderr_io).should eq(0)
      chk2 = JSON.parse(stdout_io.to_s)
      rules2 = chk2["diagnostics"].as_a.map(&.["rule"].as_s)
      rules2.should_not contain("web.ogg_without_fallback")
      rules2.should_not contain("web.stale_cooked_file")
      rules2.should contain("web.large_uncompressed_wav")

      # Profile override can disable warn_ogg_without_fallback
      File.write(manifest_path, <<-YAML)
        version: 1
        target: web
        source_root: ./raw
        res_root: ./dist
        profiles:
          relaxed:
            web:
              warn_ogg_without_fallback: false
              max_wav_duration_sec: 10.0
              max_wav_bytes: "1MB"
        pipelines:
          - name: sfx_ogg
            provider: chime.audio
            source: sfx
            output: audio/sfx
            options:
              format: ogg
          - name: music_wav
            provider: chime.audio
            source: music
            output: audio/music
            options:
              format: wav
        YAML
      File.delete(File.join(dir, "dist", "audio", "sfx", "click.m4a"))

      stdout_io.clear
      Geode::CLI.run(["check", "-m", manifest_path, "--profile", "relaxed", "--strict", "--json"], stdout_io, stderr_io).should eq(0)
    end
  end
end
