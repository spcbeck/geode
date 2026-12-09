require "../spec_helper"

describe Geode::Providers::ExecCLI do
  it "discovers, cooks via template variables, parses JSON diagnostics, and checks exit codes" do
    with_temp_dir do |dir|
      src_dir = File.join(dir, "raw", "sfx")
      FileUtils.mkdir_p(src_dir)
      File.write(File.join(src_dir, "laser.wav"), "raw-wav")

      manifest_path = File.join(dir, "geode.yml")
      File.write(manifest_path, <<-YAML)
        version: 1
        target: generic
        source_root: ./raw
        res_root: ./dist
        pipelines:
          - name: sfx
            provider: exec
            source: sfx
            output: audio/sfx
            match: ["**/*.wav"]
            options:
              output_ext: ".ogg"
              cook_cmd: "cp {input} {output} && printf '{\\"diagnostics\\":[{\\"severity\\":\\"warning\\",\\"rule\\":\\"sfx.loud\\",\\"message\\":\\"peak -0.5dB\\"}]}'"
              check_cmd: "exit 2"
        YAML

      cfg = Geode.load_manifest(manifest_path)
      ctx = Geode::Core::BuildContext.new(cfg, manifest_path)
      provider = Geode::Providers::ExecCLI.new

      units = provider.discover(cfg.pipelines[0], ctx)
      units.size.should eq(1)
      unit = units[0]

      outcome = provider.cook(unit, ctx)
      outcome.artifacts.size.should eq(1)
      File.file?(outcome.artifacts[0].path).should be_true
      outcome.artifacts[0].logical_path.should eq("audio/sfx/laser.ogg")
      outcome.warnings.size.should eq(1)
      outcome.warnings[0].rule.should eq("sfx.loud")

      diags = provider.check(unit, ctx)
      diags.size.should eq(1)
      diags[0].severity.should eq(Geode::Core::Severity::Error)
      diags[0].rule.should eq("exec.check_failed")

      records = provider.inspect(unit, ctx)
      records.size.should eq(1)
      records[0].disk_bytes.should eq(7_i64)
    end
  end

  it "safely quotes paths containing spaces and shell metacharacters in exec commands and hooks" do
    with_temp_dir do |dir|
      src_dir = File.join(dir, "raw", "my sfx")
      FileUtils.mkdir_p(src_dir)
      File.write(File.join(src_dir, "my laser (v1).wav"), "raw-wav-spaces")

      manifest_path = File.join(dir, "geode.yml")
      File.write(manifest_path, <<-YAML)
        version: 1
        target: generic
        source_root: ./raw
        res_root: ./dist
        pipelines:
          - name: sfx_unquoted
            provider: exec
            source: "my sfx"
            output: "audio out/unquoted"
            match: ["**/*.wav"]
            pre_hooks:
              - "touch {output_dir}/.pre_ran"
            options:
              output_ext: ".ogg"
              cook_cmd: "cp {input} {output}"
              check_cmd: "test -f {output}"
          - name: sfx_quoted
            provider: exec
            source: "my sfx"
            output: "audio out/quoted"
            match: ["**/*.wav"]
            pre_hooks:
              - 'touch "{output_dir}/.pre_ran"'
            options:
              output_ext: ".ogg"
              cook_cmd: 'cp "{input}" "{output}"'
              check_cmd: "test -f '{output}'"
        YAML

      stdout_io = IO::Memory.new
      stderr_io = IO::Memory.new
      Geode::CLI.run(["build", "-m", manifest_path], stdout_io, stderr_io).should eq(0)
      stderr_io.to_s.should be_empty

      File.file?(File.join(dir, "dist", "audio out", "unquoted", ".pre_ran")).should be_true
      File.file?(File.join(dir, "dist", "audio out", "unquoted", "my laser (v1).ogg")).should be_true
      File.file?(File.join(dir, "dist", "audio out", "quoted", ".pre_ran")).should be_true
      File.file?(File.join(dir, "dist", "audio out", "quoted", "my laser (v1).ogg")).should be_true

      Geode::CLI.run(["check", "-m", manifest_path], stdout_io, stderr_io).should eq(0)
    end
  end

  it "auto-inspects sprite/audio exec outputs and enforces native sprite and audio budgets alongside check_cmd" do
    with_temp_dir do |dir|
      img_dir = File.join(dir, "raw", "sprites")
      sfx_dir = File.join(dir, "raw", "audio")
      FileUtils.mkdir_p(img_dir)
      FileUtils.mkdir_p(sfx_dir)

      # Non-POT 100x50 sprite and 1.0s stereo 44.1kHz WAV
      write_solid_png(File.join(img_dir, "ship.png"), 100, 50, 0.2_f32, 0.7_f32, 0.9_f32)
      tone = Chime::AudioBuffer.sine(frames: 44100, sample_rate: 44100, channels: 2, frequency: 440.0, amplitude: 0.25_f32)
      Chime.write(File.join(sfx_dir, "laser.wav"), tone, format: Chime::Format::WAV, bit_depth: 16)

      manifest_ok = File.join(dir, "geode_ok.yml")
      File.write(manifest_ok, <<-YAML)
        version: 1
        target: generic
        source_root: ./raw
        res_root: ./dist
        pipelines:
          - name: sprites_cat
            provider: exec
            source: sprites
            output: assets/sprites_cat
            match: ["**/*.png"]
            options:
              category: sprite
              output_ext: ".png"
              cook_cmd: "cp {input} {output}"
            budgets:
              max_width: 128
          - name: sprites_inferred
            provider: exec
            source: sprites
            output: assets/sprites_inferred
            match: ["**/*.png"]
            options:
              output_ext: ".png"
              cook_cmd: "cp {input} {output}"
          - name: sfx_inferred
            provider: exec
            source: audio
            output: assets/audio
            match: ["**/*.wav"]
            options:
              output_ext: ".wav"
              cook_cmd: "cp {input} {output}"
            budgets:
              max_duration: 2.0
        YAML

      stdout_io = IO::Memory.new
      stderr_io = IO::Memory.new
      Geode::CLI.run(["build", "-m", manifest_ok], stdout_io, stderr_io).should eq(0)

      stdout_io.clear
      Geode::CLI.run(["inspect", "-m", manifest_ok, "--json"], stdout_io, stderr_io).should eq(0)
      insp = JSON.parse(stdout_io.to_s)
      assets = insp["assets"].as_a

      cat_rec = assets.find! { |item| item["pipeline"].as_s == "sprites_cat" }
      cat_rec["category"].as_s.should eq("sprite")
      cat_rec["width"].as_i.should eq(100)
      cat_rec["height"].as_i.should eq(50)
      cat_rec["vram_bytes"].as_i64.should eq(20_000_i64)

      inf_sprite = assets.find! { |item| item["pipeline"].as_s == "sprites_inferred" }
      inf_sprite["category"].as_s.should eq("sprite")
      inf_sprite["width"].as_i.should eq(100)
      inf_sprite["vram_bytes"].as_i64.should eq(20_000_i64)

      inf_audio = assets.find! { |item| item["pipeline"].as_s == "sfx_inferred" }
      inf_audio["category"].as_s.should eq("audio")
      inf_audio["audio_ram_bytes"].as_i64.should eq(176_400_i64)
      inf_audio["duration_sec"].as_f.should be_close(1.0, 0.02)

      stdout_io.clear
      Geode::CLI.run(["check", "-m", manifest_ok, "--json"], stdout_io, stderr_io).should eq(0)

      # Failing budgets alongside check_cmd
      manifest_fail = File.join(dir, "geode_fail.yml")
      File.write(manifest_fail, <<-YAML)
        version: 1
        target: generic
        source_root: ./raw
        res_root: ./dist
        pipelines:
          - name: sprites_cat
            provider: exec
            source: sprites
            output: assets/sprites_cat
            match: ["**/*.png"]
            options:
              category: sprite
              output_ext: ".png"
              cook_cmd: "cp {input} {output}"
              check_cmd: "printf '{\\"diagnostics\\":[{\\"severity\\":\\"warning\\",\\"rule\\":\\"custom.note\\",\\"message\\":\\"from check_cmd\\"}]}'"
            budgets:
              max_width: 64
              require_pot: true
          - name: sfx_inferred
            provider: exec
            source: audio
            output: assets/audio
            match: ["**/*.wav"]
            options:
              output_ext: ".wav"
              cook_cmd: "cp {input} {output}"
            budgets:
              max_duration: 0.5
              require_mono: true
        YAML

      stdout_io.clear
      Geode::CLI.run(["check", "-m", manifest_fail, "--json"], stdout_io, stderr_io).should eq(2)
      chk = JSON.parse(stdout_io.to_s)
      rules = chk["diagnostics"].as_a.map(&.["rule"].as_s)
      rules.should contain("custom.note")
      rules.should contain("strata.max_width")
      rules.should contain("strata.require_pot")
      rules.should contain("chime.max_duration")
      rules.should contain("chime.require_mono")
    end
  end
end
