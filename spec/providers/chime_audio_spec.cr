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
    end
  end
end
