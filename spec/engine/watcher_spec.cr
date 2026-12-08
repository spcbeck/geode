require "../spec_helper"

describe Geode::Engine::Watcher do
  it "computes transitive affected pipelines on source changes" do
    with_temp_dir do |dir|
      manifest_path = File.join(dir, "geode.yml")
      File.write(manifest_path, <<-YAML)
        version: 1
        target: generic
        source_root: ./raw
        res_root: ./dist
        pipelines:
          - name: textures
            provider: luster.pbr
            source: tex
            output: tex
          - name: models
            provider: facet.3d
            depends_on: [textures]
            source: models
            output: models
          - name: sfx
            provider: exec
            source: sfx
            output: sfx
        YAML

      cfg = Geode.load_manifest(manifest_path)
      ctx = Geode::Core::BuildContext.new(cfg, manifest_path)

      changed_tex = [File.join(dir, "raw", "tex", "hull_albedo.png")]
      affected = Geode::Engine::Watcher.affected_pipelines(cfg, ctx, changed_tex)
      affected.should eq(Set{"textures", "models"})

      changed_sfx = [File.join(dir, "raw", "sfx", "hit.wav")]
      Geode::Engine::Watcher.affected_pipelines(cfg, ctx, changed_sfx).should eq(Set{"sfx"})
    end
  end

  it "runs initial build, detects live file edits, and executes CLI watch --max-cycles" do
    with_temp_dir do |dir|
      raw_tex = File.join(dir, "raw", "tex")
      raw_sfx = File.join(dir, "raw", "sfx")
      raw_other = File.join(dir, "raw", "other")
      FileUtils.mkdir_p(raw_tex)
      FileUtils.mkdir_p(raw_sfx)
      FileUtils.mkdir_p(raw_other)

      tex_file = File.join(raw_tex, "panel_albedo.png")
      write_solid_png(tex_file, 4, 4, 0.2_f32, 0.4_f32, 0.8_f32)
      File.write(File.join(raw_sfx, "ping.wav"), "wav1")
      File.write(File.join(raw_other, "note.txt"), "note1")

      manifest_path = File.join(dir, "geode.yml")
      File.write(manifest_path, <<-YAML)
        version: 1
        target: generic
        source_root: ./raw
        res_root: ./dist
        pipelines:
          - name: textures
            provider: luster.pbr
            source: tex
            output: tex
            options:
              emit_material: false
          - name: audio
            provider: exec
            depends_on: [textures]
            source: sfx
            output: sfx
            match: ["**/*.wav"]
            options:
              output_ext: ".ogg"
              cook_cmd: "cp {input} {output}"
          - name: other
            provider: exec
            source: other
            output: other
            match: ["**/*.txt"]
            options:
              cook_cmd: "cp {input} {output}"
        YAML

      stdout_io = IO::Memory.new
      stderr_io = IO::Memory.new

      initial_done_a = File.join(dir, "dist", "sfx", "ping.ogg")
      initial_done_b = File.join(dir, "dist", "other", "note.txt")
      spawn do
        deadline = Time.instant + 5.seconds
        until (File.file?(initial_done_a) && File.file?(initial_done_b)) || Time.instant >= deadline
          sleep 5.milliseconds
        end
        sleep 40.milliseconds
        write_solid_png(tex_file, 8, 8, 0.9_f32, 0.1_f32, 0.1_f32)
      end

      report = Geode::Engine::Watcher.run(
        manifest_path: manifest_path,
        options: Geode::Engine::WatchOptions.new(debounce_ms: 25, max_cycles: 20),
        stdout: stdout_io,
        stderr: stderr_io
      )

      stderr_io.to_s.should be_empty
      report.failures.should eq(0)
      report.rebuilds.should be >= 1
      # Initial build cooked 3 units; rebuild after texture edit only checks textures + downstream audio (not other).
      report.cooked_units.should be >= 4

      # CLI watch smoke test with --max-cycles 1 --json.
      cli_out = IO::Memory.new
      cli_err = IO::Memory.new
      code = Geode::CLI.run(["watch", "-m", manifest_path, "--debounce-ms", "15", "--max-cycles", "1", "--no-initial-build", "--json"], cli_out, cli_err)
      code.should eq(0)
      cli_json = JSON.parse(cli_out.to_s)
      cli_json["cycles"].as_i.should eq(1)
      cli_json["failures"].as_i.should eq(0)
    end
  end

  it "supports graceful stop_flag shutdown, --clean-stale on source deletion, transient manifest error recovery, and --include-deps" do
    with_temp_dir do |dir|
      raw_tex = File.join(dir, "raw", "tex")
      raw_sfx = File.join(dir, "raw", "sfx")
      res_dir = File.join(dir, "game")
      [raw_tex, raw_sfx, res_dir].each { |path| FileUtils.mkdir_p(path) }
      File.write(File.join(res_dir, "project.godot"), "config_version=5\n")

      write_solid_png(File.join(raw_tex, "hull_albedo.png"), 4, 4, 0.2_f32, 0.4_f32, 0.8_f32)
      sfx_a = File.join(raw_sfx, "a.wav")
      sfx_b = File.join(raw_sfx, "b.wav")
      File.write(sfx_a, "wav-a")
      File.write(sfx_b, "wav-b")

      manifest_path = File.join(dir, "geode.yml")
      valid_manifest = <<-YAML
        version: 1
        target: godot4
        source_root: ./raw
        res_root: ./game
        pipelines:
          - name: textures
            provider: luster.pbr
            source: tex
            output: assets/tex
            options:
              emit_material: false
          - name: audio
            provider: exec
            depends_on: [textures]
            source: sfx
            output: assets/sfx
            match: ["**/*.wav"]
            options:
              output_ext: ".ogg"
              cook_cmd: "cp {input} {output}"
        YAML
      File.write(manifest_path, valid_manifest)

      stdout_io = IO::Memory.new
      stderr_io = IO::Memory.new
      stop_signal = Geode::Engine::StopSignal.new
      out_b = File.join(res_dir, "assets", "sfx", "b.ogg")
      imp_b = "#{out_b}.import"

      spawn do
        deadline = Time.instant + 5.seconds
        until stdout_io.to_s.includes?("[watch] Monitoring") || Time.instant >= deadline
          sleep 5.milliseconds
        end
        File.write(imp_b, "[remap]\nimporter=\"oggvorbisstr\"\n")

        # 1. Transient broken YAML edit -> watcher logs error without crashing, then recovers
        File.write(manifest_path, "version: 1\npipelines: [\n")
        deadline = Time.instant + 5.seconds
        until stderr_io.to_s.includes?("[watch] Error:") || Time.instant >= deadline
          sleep 5.milliseconds
        end

        File.write(manifest_path, valid_manifest)
        deadline = Time.instant + 5.seconds
        until stdout_io.to_s.includes?("[watch] Rebuild #1") || Time.instant >= deadline
          sleep 5.milliseconds
        end

        # 2. Delete source file -> clean_stale removes out_b + imp_b
        File.delete(sfx_b)
        deadline = Time.instant + 5.seconds
        while File.file?(out_b) && Time.instant < deadline
          sleep 5.milliseconds
        end

        stop_signal.stop!
      end

      report = Geode::Engine::Watcher.run(
        manifest_path: manifest_path,
        options: Geode::Engine::WatchOptions.new(
          debounce_ms: 20,
          settle_ms: 10,
          max_cycles: 200,
          trap_signals: false,
          clean_stale: true
        ),
        stdout: stdout_io,
        stderr: stderr_io,
        stop_signal: stop_signal
      )

      report.cycles.should be < 200
      report.failures.should be >= 1
      report.stale_files_removed.should eq(2)
      File.file?(out_b).should be_false
      File.file?(imp_b).should be_false
      stdout_io.to_s.should contain("[watch] Stopped after")

      # CLI watch --only audio --include-deps --no-initial-build --max-cycles 1
      cli_out = IO::Memory.new
      cli_err = IO::Memory.new
      code = Geode::CLI.run(
        ["watch", "-m", manifest_path, "--only", "audio", "--include-deps", "--debounce-ms", "15", "--max-cycles", "1", "--no-initial-build", "--json"],
        cli_out,
        cli_err
      )
      code.should eq(0)
      cli_err.to_s.should be_empty
    end
  end
end
