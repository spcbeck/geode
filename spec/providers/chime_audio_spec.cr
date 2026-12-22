require "../spec_helper"

describe Geode::Providers::ChimeAudio do
  it "discovers, cooks, checks, and inspects audio assets and Godot 4 .import sidecars" do
    with_temp_dir do |dir|
      raw_dir = File.join(dir, "raw", "sfx")
      res_dir = File.join(dir, "game")
      FileUtils.mkdir_p(raw_dir)
      FileUtils.mkdir_p(res_dir)
      File.write(File.join(res_dir, "project.godot"), "config_version=5\n")

      # Write a 48kHz stereo WAV loop with quiet amplitude
      src_wav = File.join(raw_dir, "thruster_loop.wav")
      buf = Chime::AudioBuffer.sine(frames: 48000, sample_rate: 48000, channels: 2, frequency: 110.0, amplitude: 0.1_f32)
      Chime.write(src_wav, buf, format: Chime::Format::WAV, bit_depth: 16)

      manifest_path = File.join(dir, "geode.yml")
      File.write(manifest_path, <<-YAML)
        version: 1
        target: godot4
        source_root: ./raw
        res_root: ./game
        pipelines:
          - name: sfx
            provider: chime.audio
            source: sfx
            output: assets/audio/sfx
            options:
              format: ogg
              quality: 0.6
              sample_rate: 44100
              mono: true
              auto_loop_crossfade_ms: 50.0
              target_lufs: -16.0
              ceiling_db: -1.0
            budgets:
              sample_rate: 44100
              require_mono: true
              forbid_clipping: true
              max_peak_db: -0.5
              min_lufs: -18.0
              max_lufs: -14.0
        YAML

      cfg = Geode.load_manifest(manifest_path)
      ctx = Geode::Core::BuildContext.new(cfg, manifest_path)
      provider = Geode::Providers::ChimeAudio.new

      units = provider.discover(cfg.pipelines[0], ctx)
      units.size.should eq(1)
      units[0].id.should eq("sfx:thruster_loop.wav")

      outcome = provider.cook(units[0], ctx)
      outcome.artifacts.size.should eq(1)
      outcome.artifacts[0].logical_path.should eq("res://assets/audio/sfx/thruster_loop.ogg")
      out_ogg = outcome.artifacts[0].path
      File.file?(out_ogg).should be_true

      provider.check(units[0], ctx).should be_empty

      # Adding a .ogg.import with loop=false triggers godot4.loop_disabled
      File.write("#{out_ogg}.import", <<-IMPORT)
        [remap]
        importer="oggvorbisstr"

        [params]
        loop=false
        IMPORT

      diags = provider.check(units[0], ctx)
      diags.any? { |diag| diag.rule == "godot4.loop_disabled" }.should be_true

      records = provider.inspect(units[0], ctx)
      records.size.should eq(1)
      records[0].category.should eq("audio")
      records[0].format.should eq("ogg")
      records[0].meta["sample_rate"].should eq("44100")
      records[0].meta["channels"].should eq("1")
      records[0].meta["has_loop"].should eq("true")
    end
  end

  it "supports AIFF inputs, new DSP/budget options, chime.randomizer, and imports.chime_manifests" do
    with_temp_dir do |dir|
      raw_sfx = File.join(dir, "raw", "sfx")
      res_dir = File.join(dir, "game")
      FileUtils.mkdir_p(raw_sfx)
      FileUtils.mkdir_p(res_dir)
      File.write(File.join(res_dir, "project.godot"), "config_version=5\n")

      # Dual-mono AIFF variation pair
      tone = Chime::AudioBuffer.sine(frames: 22050, sample_rate: 44100, channels: 2, frequency: 440.0, amplitude: 0.25_f32)
      Chime.write(File.join(raw_sfx, "step_01.aiff"), tone, format: Chime::Format::AIFF, bit_depth: 16)
      Chime.write(File.join(raw_sfx, "step_02.aiff"), tone, format: Chime::Format::AIFF, bit_depth: 16)

      chime_yml = File.join(dir, "chime.yml")
      File.write(chime_yml, <<-YAML)
        version: 1
        target: godot4
        res_root: ./game
        sets:
          - name: footsteps
            source: raw/sfx
            output: game/assets/audio/steps
            format: ogg
            auto_mono: true
            highpass_hz: 40.0
            no_limiter: true
            emit_randomizer: true
            random_pitch: 1.15
            budgets:
              require_mono: true
              forbid_fake_stereo: true
              max_true_peak_dbtp: 0.0
        YAML

      manifest_path = File.join(dir, "geode.yml")
      File.write(manifest_path, <<-YAML)
        version: 1
        target: godot4
        source_root: ./raw
        res_root: ./game
        imports:
          chime_manifests:
            - ./chime.yml
        YAML

      stdout_io = IO::Memory.new
      stderr_io = IO::Memory.new
      Geode::CLI.run(["build", "-m", manifest_path, "--json"], stdout_io, stderr_io).should eq(0)

      tres_path = File.join(res_dir, "assets", "audio", "steps", "step.tres")
      File.file?(tres_path).should be_true
      tres = File.read(tres_path)
      tres.should contain("[gd_resource type=\"AudioStreamRandomizer\" load_steps=3 format=3]")
      tres.should contain("res://assets/audio/steps/step_01.ogg")
      tres.should contain("random_pitch = 1.15")

      stdout_io.clear
      Geode::CLI.run(["check", "-m", manifest_path, "--json"], stdout_io, stderr_io).should eq(0)
    end
  end

  it "discovers and transcodes MP3 inputs by default when mpg123 is enabled" do
    {% unless flag?(:without_mpg123) %}
      if lame_bin = Process.find_executable("lame")
        with_temp_dir do |dir|
          raw_sfx = File.join(dir, "raw", "sfx")
          res_dir = File.join(dir, "game")
          FileUtils.mkdir_p(raw_sfx)
          FileUtils.mkdir_p(res_dir)
          File.write(File.join(res_dir, "project.godot"), "config_version=5\n")

          wav_tmp = File.join(dir, "tone.wav")
          mp3_in = File.join(raw_sfx, "alert.mp3")
          tone = Chime::AudioBuffer.sine(frames: 22050, sample_rate: 44100, channels: 2, frequency: 440.0, amplitude: 0.4_f32)
          Chime.write(wav_tmp, tone, format: Chime::Format::WAV)
          Process.run(lame_bin, ["--silent", wav_tmp, mp3_in]).success?.should be_true

          manifest_path = File.join(dir, "geode.yml")
          File.write(manifest_path, <<-YAML)
            version: 1
            target: godot4
            source_root: ./raw
            res_root: ./game
            pipelines:
              - name: sfx
                provider: chime.audio
                source: sfx
                output: assets/audio/sfx
                options:
                  format: ogg
                  target_lufs: -16.0
                budgets:
                  forbid_clipping: true
            YAML

          stdout_io = IO::Memory.new
          stderr_io = IO::Memory.new
          Geode::CLI.run(["build", "-m", manifest_path, "--json"], stdout_io, stderr_io).should eq(0)
          File.file?(File.join(res_dir, "assets", "audio", "sfx", "alert.ogg")).should be_true

          stdout_io.clear
          Geode::CLI.run(["check", "-m", manifest_path, "--json"], stdout_io, stderr_io).should eq(0)
        end
      end
    {% end %}
  end

  it "emits multiple formats via options.formats and skips same-stem sibling duplicate warnings on target web" do
    with_temp_dir do |dir|
      raw_sfx = File.join(dir, "raw", "sfx")
      FileUtils.mkdir_p(raw_sfx)

      tone = Chime::AudioBuffer.sine(frames: 22050, sample_rate: 44100, channels: 1, frequency: 440.0, amplitude: 0.25_f32)
      Chime.write(File.join(raw_sfx, "laser.wav"), tone, format: Chime::Format::WAV, bit_depth: 16)

      manifest_path = File.join(dir, "geode.yml")
      File.write(manifest_path, <<-YAML)
        version: 1
        target: web
        source_root: ./raw
        res_root: ./dist
        pipelines:
          - name: sfx
            provider: chime.audio
            source: sfx
            output: audio
            options:
              formats: ["ogg", "wav"]
        budgets:
          forbid_duplicates: true
        YAML

      stdout_io = IO::Memory.new
      stderr_io = IO::Memory.new
      Geode::CLI.run(["build", "-m", manifest_path, "--json"], stdout_io, stderr_io).should eq(0)

      File.file?(File.join(dir, "dist", "audio", "laser.ogg")).should be_true
      File.file?(File.join(dir, "dist", "audio", "laser.wav")).should be_true

      stdout_io.clear
      Geode::CLI.run(["inspect", "-m", manifest_path, "--json"], stdout_io, stderr_io).should eq(0)
      insp = JSON.parse(stdout_io.to_s)
      insp["total_assets"].as_i.should eq(2)
      insp["assets"].as_a.map(&.["logical_path"].as_s).should eq(["audio/laser.ogg", "audio/laser.wav"])

      stdout_io.clear
      Geode::CLI.run(["check", "-m", manifest_path, "--json"], stdout_io, stderr_io).should eq(0)
      chk = JSON.parse(stdout_io.to_s)
      chk["duplicate_audio_groups"].as_i.should eq(0)
    end
  end

  it "wires range slicing, snap_zero_crossing, skip_crossfade_if_looped, chime tags, loop_find, max_loop_seam_rms_db, and godot audio create_missing" do
    with_temp_dir do |dir|
      raw_dir = File.join(dir, "raw")
      sfx_dir = File.join(raw_dir, "sfx")
      res_dir = File.join(dir, "game")
      FileUtils.mkdir_p(sfx_dir)
      FileUtils.mkdir_p(res_dir)
      File.write(File.join(res_dir, "project.godot"), "; dummy\n")

      # Write a 2.5s clean sine wave (440 Hz @ 22050 Hz) for range slicing and loop-find.
      sr = 22_050
      frames = (sr * 2.5).to_i32
      samples = Slice(Float32).new(frames) do |i|
        (Math.sin(2.0 * Math::PI * 440.0 * i.to_f64 / sr.to_f64) * 0.5).to_f32
      end
      buf = Chime::AudioBuffer.new(samples, 1, sr)
      Chime.write(File.join(sfx_dir, "hum.wav"), buf, format: Chime::Format::WAV)

      manifest_path = File.join(dir, "geode.yml")
      File.write(manifest_path, <<-YAML)
        version: 1
        target: godot4
        source_root: ./raw
        res_root: ./game
        godot:
          enforce_imports_on_build: true
          audio_import_rules:
            create_missing: true
        pipelines:
          - name: sliced
            provider: chime.audio
            source: sfx
            output: audio/sliced
            options:
              format: wav
              start_sec: 0.2
              duration_sec: 0.5
              snap_zero_crossing: true
              snap_window_ms: 10.0
              skip_crossfade_if_looped: true
              respect_chime_tags: true
              write_chime_tags: true
              mp3_quality: 3
            budgets:
              max_loop_seam_rms_db: -6.0
          - name: looped
            provider: chime.audio
            source: sfx
            output: audio/looped
            options:
              format: wav
              loop_find: true
              loop_find_min_duration: 0.3
              loop_find_max_duration: 1.0
        YAML

      cfg = Geode.load_manifest(manifest_path)
      ctx = Geode::Core::BuildContext.new(cfg, manifest_path)
      registry = Geode.default_registry
      target = Geode::Targets.resolve(cfg.target)
      cache = Geode::Engine::CacheStore.new(ctx.cache_dir)

      plan = Geode::Engine::Planner.plan(ctx, registry)
      report = Geode::Engine::Executor.run(plan, ctx, registry, target, cache)
      report.failed_units.should eq(0)

      sliced_wav = File.join(res_dir, "audio", "sliced", "hum.wav")
      looped_wav = File.join(res_dir, "audio", "looped", "hum.wav")
      File.file?(sliced_wav).should be_true
      File.file?(looped_wav).should be_true

      sliced_info = Chime.inspect_file(sliced_wav)
      (sliced_info.duration_sec > 0.4 && sliced_info.duration_sec < 0.6).should be_true

      looped_info = Chime.inspect_file(looped_wav)
      (looped_info.duration_sec >= 0.25 && looped_info.duration_sec <= 1.05).should be_true

      # godot.audio_import_rules.create_missing should have generated .import sidecars for cooked WAVs
      File.file?("#{sliced_wav}.import").should be_true
      File.file?("#{looped_wav}.import").should be_true

      audio_prov = Geode::Providers::ChimeAudio.new
      sliced_unit = audio_prov.discover(cfg.pipelines[0], ctx)[0]
      audio_prov.check(sliced_unit, ctx).select(&.error?).should be_empty
    end
  end
end
