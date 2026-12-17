require "./spec_helper"

private PHASE4_QOA_QUANT_FACTORS = [0.75, -0.75, 2.5, -2.5, 4.5, -4.5, 7.0, -7.0]

private def write_test_qoa_file(path : String, buffer : Chime::AudioBuffer) : Nil
  FileUtils.mkdir_p(File.dirname(path))
  channels = buffer.channels
  sample_rate = buffer.sample_rate
  total_frames = buffer.frames
  dequant = Array(Array(Int32)).new(16) do |sf_idx|
    sf = ((sf_idx + 1).to_f64 ** 2.75).round.to_i32
    Array(Int32).new(8) do |q_idx|
      val = PHASE4_QOA_QUANT_FACTORS[q_idx] * sf
      val >= 0.0 ? (val + 0.5).floor.to_i32 : -((-val) + 0.5).floor.to_i32
    end
  end

  io = IO::Memory.new
  io.write("qoaf".to_slice)
  io.write_bytes(total_frames.to_u32, IO::ByteFormat::BigEndian)

  history = Array.new(channels) { [0, 0, 0, 0] }
  weights = Array.new(channels) { [0, 0, -8192, 16384] }

  fsamples = Math.min(5120, total_frames)
  slices = (fsamples + 19) // 20
  fsize = 8 + channels * 16 + slices * channels * 8

  io.write_byte(channels.to_u8)
  io.write_byte(((sample_rate >> 16) & 0xFF).to_u8)
  io.write_byte(((sample_rate >> 8) & 0xFF).to_u8)
  io.write_byte((sample_rate & 0xFF).to_u8)
  io.write_bytes(fsamples.to_u16, IO::ByteFormat::BigEndian)
  io.write_bytes(fsize.to_u16, IO::ByteFormat::BigEndian)

  channels.times do |ch|
    4.times { |tap| io.write_bytes(history[ch][tap].to_i16, IO::ByteFormat::BigEndian) }
    4.times { |tap| io.write_bytes(weights[ch][tap].to_i16, IO::ByteFormat::BigEndian) }
  end

  slice_start = 0
  while slice_start < fsamples
    block_len = Math.min(20, fsamples - slice_start)
    channels.times do |ch|
      best_err = Int64::MAX
      best_packed = 0_u64
      best_hist = history[ch]
      best_wt = weights[ch]

      16.times do |sf_idx|
        h_try = history[ch].dup
        w_try = weights[ch].dup
        packed = sf_idx.to_u64 << 60
        err_acc = 0_i64

        block_len.times do |step|
          smp_idx = (slice_start + step) * channels + ch
          target = (buffer.samples[smp_idx].to_f64 * 32767.0).round.to_i32.clamp(-32768, 32767)
          pred = ((w_try[0] * h_try[0] + w_try[1] * h_try[1] + w_try[2] * h_try[2] + w_try[3] * h_try[3]) >> 13)

          best_q = 0
          best_q_err = Int64::MAX
          best_rec = 0
          best_deq = 0
          8.times do |q_idx|
            deq = dequant[sf_idx][q_idx]
            rec = (pred + deq).clamp(-32768, 32767)
            diff = (target - rec).to_i64
            sq = diff * diff
            if sq < best_q_err
              best_q_err = sq
              best_q = q_idx
              best_rec = rec
              best_deq = deq
            end
          end

          err_acc += best_q_err
          break if err_acc >= best_err
          packed |= (best_q.to_u64 << ((19 - step) * 3))
          delta = best_deq >> 4
          4.times { |tap| w_try[tap] += h_try[tap] < 0 ? -delta : delta }
          3.times { |tap| h_try[tap] = h_try[tap + 1] }
          h_try[3] = best_rec
        end

        if err_acc < best_err
          best_err = err_acc
          best_packed = packed
          best_hist = h_try
          best_wt = w_try
        end
      end

      history[ch] = best_hist
      weights[ch] = best_wt
      io.write_bytes(best_packed, IO::ByteFormat::BigEndian)
    end
    slice_start += 20
  end

  File.write(path, io.to_slice)
end

private def write_test_wav_file(path : String, buffer : Chime::AudioBuffer) : Nil
  FileUtils.mkdir_p(File.dirname(path))
  File.open(path, "wb") { |file| Chime::Codec::WAV.encode(buffer, file) }
end

describe "Phase 4 integration: Opus, QOA, and chime.interactive" do
  it "cooks WAV to Ogg Opus with voice profile and reads QOA inputs in chime.audio" do
    with_temp_dir do |dir|
      raw_voice = File.join(dir, "raw", "voice")
      raw_qoa = File.join(dir, "raw", "qoa_sfx")
      res_dir = File.join(dir, "game")
      FileUtils.mkdir_p(res_dir)
      File.write(File.join(res_dir, "project.godot"), "config_version=5\n")

      voice_buf = Chime::AudioBuffer.sine(16000, 44100, 1, 330.0, 0.4_f32)
      write_test_wav_file(File.join(raw_voice, "greeting.wav"), voice_buf)

      qoa_buf = Chime::AudioBuffer.sine(4410, 44100, 2, 520.0, 0.45_f32)
      write_test_qoa_file(File.join(raw_qoa, "chime.qoa"), qoa_buf)

      manifest_path = File.join(dir, "geode.yml")
      File.write(manifest_path, <<-YAML)
          version: 1
          target: godot4
          source_root: ./raw
          res_root: ./game
          pipelines:
            - name: dialogue_opus
              provider: chime.audio
              source: voice
              output: audio/voice
              options:
                format: opus
                opus_profile: voice
                bitrate: 48
              budgets:
                sample_rate: 48000
                channels: 1
            - name: qoa_sfx
              provider: chime.audio
              source: qoa_sfx
              output: audio/sfx
              options:
                format: ogg
              budgets:
                sample_rate: 44100
                channels: 2
        YAML

      stdout_io = IO::Memory.new
      stderr_io = IO::Memory.new
      Geode::CLI.run(["build", "-m", manifest_path, "--json"], stdout_io, stderr_io).should eq(0)

      opus_out = File.join(res_dir, "audio", "voice", "greeting.opus")
      ogg_out = File.join(res_dir, "audio", "sfx", "chime.ogg")
      File.file?(opus_out).should be_true
      File.file?(ogg_out).should be_true

      stdout_io.clear
      Geode::CLI.run(["check", "-m", manifest_path, "--json"], stdout_io, stderr_io).should eq(0)

      stdout_io.clear
      Geode::CLI.run(["inspect", "-m", manifest_path, "--json"], stdout_io, stderr_io).should eq(0)
      assets = JSON.parse(stdout_io.to_s)["assets"].as_a
      opus_asset = assets.find! { |entry| entry["pipeline"].as_s == "dialogue_opus" }
      opus_asset["format"].as_s.should eq("opus")
    end
  end

  it "generates Godot 4 AudioStreamInteractive .tres resources via chime.interactive and checks clip budgets" do
    with_temp_dir do |dir|
      raw_music = File.join(dir, "raw", "music_stems")
      raw_inter = File.join(dir, "raw", "interactive")
      res_dir = File.join(dir, "game")
      FileUtils.mkdir_p(raw_inter)
      FileUtils.mkdir_p(res_dir)
      File.write(File.join(res_dir, "project.godot"), "config_version=5\n")

      tone = Chime::AudioBuffer.sine(4800, 48000, 1, 220.0, 0.35_f32)
      write_test_wav_file(File.join(raw_music, "explore.wav"), tone)
      write_test_wav_file(File.join(raw_music, "combat.wav"), tone)

      File.write(File.join(raw_inter, "battle.interactive.yml"), <<-YAML)
          initial_clip: explore
          clips:
            - name: explore
              stream: res://audio/music/explore.ogg
              auto_advance: disabled
            - name: combat
              stream: res://audio/music/combat.ogg
              auto_advance: enabled
              next_clip: explore
          transitions:
            - from: explore
              to: combat
              from_time: next_beat
              to_time: start
              fade_mode: cross
              fade_beats: 2.0
        YAML

      manifest_path = File.join(dir, "geode.yml")
      File.write(manifest_path, <<-YAML)
          version: 1
          target: godot4
          source_root: ./raw
          res_root: ./game
          pipelines:
            - name: music_stems
              provider: chime.audio
              source: music_stems
              output: audio/music
              options:
                format: ogg
            - name: music_interactive
              provider: chime.interactive
              depends_on: [music_stems]
              source: interactive
              output: audio/interactive
              budgets:
                min_clips: 2
                require_transitions: true
        YAML

      stdout_io = IO::Memory.new
      stderr_io = IO::Memory.new
      Geode::CLI.run(["build", "-m", manifest_path, "--json"], stdout_io, stderr_io).should eq(0)

      tres_path = File.join(res_dir, "audio", "interactive", "battle.tres")
      File.file?(tres_path).should be_true
      tres = File.read(tres_path)
      tres.should contain("[gd_resource type=\"AudioStreamInteractive\"")
      tres.should contain("clip_count = 2")
      tres.should contain("Vector2i(0, 1):")

      stdout_io.clear
      Geode::CLI.run(["check", "-m", manifest_path, "--json"], stdout_io, stderr_io).should eq(0)

      stdout_io.clear
      Geode::CLI.run(["inspect", "-m", manifest_path, "--json"], stdout_io, stderr_io).should eq(0)
      assets = JSON.parse(stdout_io.to_s)["assets"].as_a
      inter_asset = assets.find! { |entry| entry["provider"].as_s == "chime.interactive" }
      inter_asset["meta"]["clips"].as_s.should eq("2")
      inter_asset["meta"]["transitions"].as_s.should eq("1")

      strict_manifest = File.join(dir, "geode_fail.yml")
      File.write(strict_manifest, <<-YAML)
          version: 1
          target: godot4
          source_root: ./raw
          res_root: ./game
          pipelines:
            - name: music_stems
              provider: chime.audio
              source: music_stems
              output: audio/music
              options:
                format: ogg
            - name: music_interactive
              provider: chime.interactive
              depends_on: [music_stems]
              source: interactive
              output: audio/interactive
              budgets:
                min_clips: 4
        YAML

      stdout_io.clear
      Geode::CLI.run(["check", "-m", strict_manifest, "--json"], stdout_io, stderr_io).should eq(2)
    end
  end

  it "enforces beat-sync BPM metadata across chime.audio, godot4 imports, and chime.interactive require_beat_sync_bpm" do
    with_temp_dir do |dir|
      raw_music = File.join(dir, "raw", "music")
      raw_inter = File.join(dir, "raw", "interactive")
      res_dir = File.join(dir, "game")
      FileUtils.mkdir_p(raw_music)
      FileUtils.mkdir_p(raw_inter)
      FileUtils.mkdir_p(res_dir)
      File.write(File.join(res_dir, "project.godot"), "config_version=5\n")

      # 2.0s @ 120 BPM = 4 beats
      tone = Chime::AudioBuffer.sine(88200, 44100, 2, 220.0, 0.3_f32)
      write_test_wav_file(File.join(raw_music, "theme_loop.wav"), tone)
      write_test_wav_file(File.join(raw_music, "battle_loop.wav"), tone)

      theme_imp_path = File.join(res_dir, "audio", "music", "theme_loop.ogg.import")
      FileUtils.mkdir_p(File.dirname(theme_imp_path))
      File.write(theme_imp_path, <<-IMPORT)
        [remap]
        importer="oggvorbisstr"

        [params]
        loop=false
        bpm=0
        beat_count=0
        bar_beats=4
        IMPORT
      File.write(File.join(res_dir, "audio", "music", "battle_loop.ogg.import"), <<-IMPORT)
        [remap]
        importer="oggvorbisstr"

        [params]
        loop=false
        bpm=0
        beat_count=0
        bar_beats=4
        IMPORT

      File.write(File.join(raw_inter, "score.interactive.yml"), <<-YAML)
          initial_clip: theme
          clips:
            - name: theme
              stream: res://audio/music/theme_loop.ogg
            - name: battle
              stream: res://audio/music/battle_loop.ogg
          transitions:
            - from: theme
              to: battle
              from_time: next_bar
              to_time: start
              fade_mode: cross
              fade_beats: 2.0
              hold_previous: true
            - from: battle
              to: theme
              from_time: next_beat
              to_time: previous_position
              fade_mode: cross
              fade_beats: 2.0
        YAML

      manifest_path = File.join(dir, "geode.yml")
      File.write(manifest_path, <<-YAML)
          version: 1
          target: godot4
          source_root: ./raw
          res_root: ./game
          pipelines:
            - name: music
              provider: chime.audio
              source: music
              output: audio/music
              options:
                format: ogg
                bpm: 120
                bar_beats: 4
            - name: music_interactive
              provider: chime.interactive
              depends_on: [music]
              source: interactive
              output: audio/interactive
              budgets:
                min_clips: 2
                require_transitions: true
                require_beat_sync_bpm: true
          godot:
            enforce_imports_on_build: true
            audio_import_rules:
              loop_globs: ["*_loop.*"]
        YAML

      stdout_io = IO::Memory.new
      stderr_io = IO::Memory.new
      Geode::CLI.run(["build", "-m", manifest_path, "--json"], stdout_io, stderr_io).should eq(0)

      theme_imp = File.read(File.join(res_dir, "audio", "music", "theme_loop.ogg.import"))
      theme_imp.should contain("loop=true")
      theme_imp.should contain("bpm=120")
      theme_imp.should contain("beat_count=4")
      theme_imp.should contain("bar_beats=4")

      tres = File.read(File.join(res_dir, "audio", "interactive", "score.tres"))
      tres.should contain("\"to_time\": 2")

      stdout_io.clear
      Geode::CLI.run(["check", "-m", manifest_path, "--json"], stdout_io, stderr_io).should eq(0)
    end
  end
end
