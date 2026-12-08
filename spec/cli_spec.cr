require "./spec_helper"

describe Geode::CLI do
  it "prints version and help" do
    stdout_io = IO::Memory.new
    stderr_io = IO::Memory.new

    Geode::CLI.run(["--version"], stdout_io, stderr_io).should eq(0)
    stdout_io.to_s.strip.should eq("geode #{Geode::VERSION}")
    stderr_io.to_s.should be_empty

    stdout_io.clear
    Geode::CLI.run(["--help"], stdout_io, stderr_io).should eq(0)
    stdout_io.to_s.should contain("Commands:")

    Geode::CLI::COMMANDS.each do |cmd|
      stdout_io.clear
      Geode::CLI.run([cmd, "--help"], stdout_io, stderr_io).should eq(0)
      stdout_io.to_s.should contain("Usage: geode #{cmd}")
    end
  end

  it "returns exit code 1 for unknown commands and missing manifests" do
    stdout_io = IO::Memory.new
    stderr_io = IO::Memory.new

    Geode::CLI.run(["bogus"], stdout_io, stderr_io).should eq(1)
    stderr_io.to_s.should contain("Unknown command 'bogus'")

    stderr_io.clear
    Geode::CLI.run(["build", "-m", "/nonexistent/geode.yml", "--dry-run"], stdout_io, stderr_io).should eq(1)
    stderr_io.to_s.should contain("Manifest file not found")
  end

  it "runs build --dry-run with profile and json output" do
    with_temp_dir do |dir|
      manifest_path = File.join(dir, "geode.yml")
      File.write(manifest_path, <<-YAML)
        version: 1
        target: godot4
        source_root: ./raw
        res_root: ./game
        pipelines:
          - name: textures
            provider: luster.pbr
            source: tex
            output: assets/tex
          - name: ships
            provider: facet.3d
            depends_on: [textures]
            source: models
            output: assets/models
        profiles:
          dev:
            pipelines:
              "*":
                options:
                  compress: false
        YAML

      stdout_io = IO::Memory.new
      stderr_io = IO::Memory.new
      code = Geode::CLI.run(["build", "-m", manifest_path, "--profile", "dev", "--dry-run", "--json"], stdout_io, stderr_io)
      code.should eq(0)
      stderr_io.to_s.should be_empty

      parsed = JSON.parse(stdout_io.to_s)
      parsed["target"].as_s.should eq("godot4")
      parsed["profile"].as_s.should eq("dev")
      waves = parsed["waves"].as_a
      waves.size.should eq(2)
      waves[0]["pipelines"][0]["name"].as_s.should eq("textures")
      waves[1]["pipelines"][0]["name"].as_s.should eq("ships")
    end
  end

  it "runs end-to-end geode build and geode clean --stale" do
    with_temp_dir do |dir|
      raw_sfx = File.join(dir, "raw", "sfx")
      FileUtils.mkdir_p(raw_sfx)
      wav_a = File.join(raw_sfx, "a.wav")
      wav_b = File.join(raw_sfx, "b.wav")
      File.write(wav_a, "audio-a")
      File.write(wav_b, "audio-b")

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
            output: audio
            match: ["**/*.wav"]
            options:
              output_ext: ".ogg"
              cook_cmd: "cp {input} {output}"
        YAML

      stdout_io = IO::Memory.new
      stderr_io = IO::Memory.new
      Geode::CLI.run(["build", "-m", manifest_path, "--json"], stdout_io, stderr_io).should eq(0)
      stderr_io.to_s.should be_empty

      build_json = JSON.parse(stdout_io.to_s)
      build_json["cooked_units"].as_i.should eq(2)
      build_json["cached_units"].as_i.should eq(0)

      File.delete(wav_b)

      stdout_io.clear
      Geode::CLI.run(["clean", "-m", manifest_path, "--stale", "--json"], stdout_io, stderr_io).should eq(0)
      clean_json = JSON.parse(stdout_io.to_s)
      clean_json["stale_files_removed"].as_a.map(&.as_s).should eq([File.expand_path(File.join(dir, "dist", "audio", "b.ogg"))])
      File.file?(File.join(dir, "dist", "audio", "b.ogg")).should be_false
      File.file?(File.join(dir, "dist", "audio", "a.ogg")).should be_true
    end
  end

  it "supports --profile on geode clean" do
    with_temp_dir do |dir|
      manifest_path = File.join(dir, "geode.yml")
      File.write(manifest_path, <<-YAML)
        version: 1
        target: generic
        source_root: ./raw
        res_root: ./dist
        pipelines: []
        profiles:
          dev:
            godot:
              prune_orphans: false
        YAML

      stdout_io = IO::Memory.new
      stderr_io = IO::Memory.new
      Geode::CLI.run(["clean", "-m", manifest_path, "--profile", "dev", "--dry-run", "--json"], stdout_io, stderr_io).should eq(0)
      stderr_io.to_s.should be_empty

      Geode::CLI.run(["clean", "-m", manifest_path, "--profile", "bogus", "--dry-run"], stdout_io, stderr_io).should eq(1)
      stderr_io.to_s.should contain("Unknown profile 'bogus'")
    end
  end

  it "removes sibling .import sidecars on geode clean --stale only for godot4 targets" do
    with_temp_dir do |dir|
      raw_sfx = File.join(dir, "raw", "sfx")
      res_dir = File.join(dir, "game")
      FileUtils.mkdir_p(raw_sfx)
      FileUtils.mkdir_p(res_dir)
      File.write(File.join(res_dir, "project.godot"), "config_version=5\n")

      wav_a = File.join(raw_sfx, "a.wav")
      wav_b = File.join(raw_sfx, "b.wav")
      File.write(wav_a, "audio-a")
      File.write(wav_b, "audio-b")

      godot_manifest = File.join(dir, "geode_godot.yml")
      File.write(godot_manifest, <<-YAML)
        version: 1
        target: godot4
        source_root: ./raw
        res_root: ./game
        pipelines:
          - name: sfx
            provider: exec
            source: sfx
            output: assets/audio
            match: ["**/*.wav"]
            options:
              output_ext: ".ogg"
              cook_cmd: "cp {input} {output}"
        YAML

      stdout_io = IO::Memory.new
      stderr_io = IO::Memory.new
      Geode::CLI.run(["build", "-m", godot_manifest], stdout_io, stderr_io).should eq(0)

      out_b = File.expand_path(File.join(res_dir, "assets", "audio", "b.ogg"))
      imp_b = "#{out_b}.import"
      File.write(imp_b, "[remap]\nimporter=\"oggvorbisstr\"\n")
      File.delete(wav_b)

      stdout_io.clear
      Geode::CLI.run(["clean", "-m", godot_manifest, "--stale", "--json"], stdout_io, stderr_io).should eq(0)
      removed = JSON.parse(stdout_io.to_s)["stale_files_removed"].as_a.map(&.as_s)
      removed.should eq([out_b, imp_b])
      File.file?(out_b).should be_false
      File.file?(imp_b).should be_false

      # For target: generic, sibling .import files are left untouched.
      generic_dir = File.join(dir, "generic_dist")
      generic_manifest = File.join(dir, "geode_generic.yml")
      File.write(generic_manifest, <<-YAML)
        version: 1
        target: generic
        source_root: ./raw
        res_root: ./generic_dist
        cache_dir: ./.geode-cache-generic
        pipelines:
          - name: sfx
            provider: exec
            source: sfx
            output: assets/audio
            match: ["**/*.wav"]
            options:
              output_ext: ".ogg"
              cook_cmd: "cp {input} {output}"
        YAML

      File.write(wav_b, "audio-b")
      Geode::CLI.run(["build", "-m", generic_manifest], stdout_io, stderr_io).should eq(0)
      gen_b = File.expand_path(File.join(generic_dir, "assets", "audio", "b.ogg"))
      gen_imp_b = "#{gen_b}.import"
      File.write(gen_imp_b, "keep-me")
      File.delete(wav_b)

      stdout_io.clear
      Geode::CLI.run(["clean", "-m", generic_manifest, "--stale", "--json"], stdout_io, stderr_io).should eq(0)
      gen_removed = JSON.parse(stdout_io.to_s)["stale_files_removed"].as_a.map(&.as_s)
      gen_removed.should eq([gen_b])
      File.file?(gen_b).should be_false
      File.file?(gen_imp_b).should be_true
    end
  end

  it "supports --include-deps on --only, --verbose progress output, and --quiet suppression" do
    with_temp_dir do |dir|
      raw_tex = File.join(dir, "raw", "tex")
      raw_models = File.join(dir, "raw", "models")
      raw_extra = File.join(dir, "raw", "extra")
      res_dir = File.join(dir, "game")
      [raw_tex, raw_models, raw_extra, res_dir].each { |path| FileUtils.mkdir_p(path) }
      File.write(File.join(res_dir, "project.godot"), "config_version=5\n")

      write_solid_png(File.join(raw_tex, "hull_albedo.png"), 4, 4, 0.5_f32, 0.5_f32, 0.5_f32)
      write_grid_gltf(File.join(raw_models, "ship.gltf"), cols: 2, rows: 2)
      File.write(File.join(raw_extra, "ignore.txt"), "extra")

      manifest_path = File.join(dir, "geode.yml")
      File.write(manifest_path, <<-YAML)
        version: 1
        target: godot4
        source_root: ./raw
        res_root: ./game
        pipelines:
          - name: textures
            provider: luster.pbr
            source: tex
            output: assets/tex
          - name: ships
            provider: facet.3d
            depends_on: [textures]
            source: models
            output: assets/models
          - name: extra
            provider: exec
            source: extra
            output: assets/extra
            options:
              cook_cmd: "cp {input} {output}"
        YAML

      stdout_io = IO::Memory.new
      stderr_io = IO::Memory.new

      # --only ships --include-deps pulls in textures across waves, excludes extra.
      Geode::CLI.run(
        ["build", "-m", manifest_path, "--only", "ships", "--include-deps", "--dry-run", "--json"],
        stdout_io,
        stderr_io
      ).should eq(0)
      dry = JSON.parse(stdout_io.to_s)
      wave_names = dry["waves"].as_a.flat_map { |wave| wave["pipelines"].as_a.map(&.["name"].as_s) }
      wave_names.should eq(["textures", "ships"])

      # --verbose prints wave and cooked unit lines, then cached on second run.
      stdout_io.clear
      Geode::CLI.run(["build", "-m", manifest_path, "--only", "ships", "--include-deps", "--verbose"], stdout_io, stderr_io).should eq(0)
      verbose_out = stdout_io.to_s
      verbose_out.should contain("[wave 1/2]")
      verbose_out.should contain("[cooked] textures:hull")
      verbose_out.should contain("[cooked] ships:ship.gltf")

      stdout_io.clear
      Geode::CLI.run(["build", "-m", manifest_path, "--only", "ships", "--include-deps", "--verbose"], stdout_io, stderr_io).should eq(0)
      stdout_io.to_s.should contain("[cached] ships:ship.gltf")

      # --quiet suppresses normal stdout on success.
      stdout_io.clear
      Geode::CLI.run(["build", "-m", manifest_path, "--only", "ships", "--include-deps", "--quiet"], stdout_io, stderr_io).should eq(0)
      stdout_io.to_s.should be_empty

      # Reject --verbose + --quiet together.
      Geode::CLI.run(["build", "-m", manifest_path, "--verbose", "--quiet"], stdout_io, stderr_io).should eq(1)
      stderr_io.to_s.should contain("Cannot specify both --verbose and --quiet")
    end
  end
end
