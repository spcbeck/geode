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
end
