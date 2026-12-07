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

      spawn do
        sleep 25.milliseconds
        write_solid_png(tex_file, 8, 8, 0.9_f32, 0.1_f32, 0.1_f32)
      end

      report = Geode::Engine::Watcher.run(
        manifest_path: manifest_path,
        options: Geode::Engine::WatchOptions.new(debounce_ms: 20, max_cycles: 8),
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
end
