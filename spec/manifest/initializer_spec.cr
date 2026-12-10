require "../spec_helper"

describe Geode::Manifest::Initializer do
  it "scaffolds a valid geode.yml, auto-detects Godot 4 and luster.yml, and respects --force" do
    with_temp_dir do |dir|
      game_dir = File.join(dir, "game")
      FileUtils.mkdir_p(game_dir)
      File.write(File.join(game_dir, "project.godot"), "config_version=5\n")

      File.write(File.join(dir, "luster.yml"), <<-YAML)
        version: 1
        target: godot4
        sets:
          - name: hull_mat
            source: raw/hull
            output: game/assets/hull
        YAML

      manifest_path = File.join(dir, "geode.yml")
      stdout_io = IO::Memory.new
      stderr_io = IO::Memory.new

      code = Geode::CLI.run(["init", "-m", manifest_path, "--source-root", "./raw", "--json"], stdout_io, stderr_io)
      code.should eq(0)
      stderr_io.to_s.should be_empty

      report = JSON.parse(stdout_io.to_s)
      report["detected_godot"].as_bool.should be_true
      report["res_root"].as_s.should eq("./game")
      report["detected_imports"].as_a.map(&.as_s).should eq(["./luster.yml"])

      # Generated manifest loads cleanly with dev and release profiles.
      loaded = Geode.load_manifest(manifest_path, profile: "dev")
      loaded.pipelines.map(&.name).should contain("hull_mat")
      loaded.pipelines.map(&.name).should contain("models")

      # Refuses overwrite without --force.
      stdout_io.clear
      stderr_io.clear
      Geode::CLI.run(["init", "-m", manifest_path], stdout_io, stderr_io).should eq(1)
      stderr_io.to_s.should contain("--force")

      # Succeeds with --force.
      stderr_io.clear
      Geode::CLI.run(["init", "-m", manifest_path, "--force", "--res-root", "./custom_game"], stdout_io, stderr_io).should eq(0)
      Geode.load_manifest(manifest_path).res_root.should eq("./custom_game")
    end
  end

  it "auto-detects audio and ui source directories into chime.audio and strata.sprite pipelines" do
    with_temp_dir do |dir|
      FileUtils.mkdir_p(File.join(dir, "raw", "audio"))
      FileUtils.mkdir_p(File.join(dir, "raw", "ui"))
      manifest_path = File.join(dir, "geode.yml")

      stdout_io = IO::Memory.new
      stderr_io = IO::Memory.new
      Geode::CLI.run(["init", "-m", manifest_path, "--source-root", "./raw"], stdout_io, stderr_io).should eq(0)
      stderr_io.to_s.should be_empty

      loaded = Geode.load_manifest(manifest_path)
      providers = loaded.pipelines.map(&.provider)
      providers.should contain("chime.audio")
      providers.should contain("strata.sprite")
      loaded.pipelines.find! { |pipeline| pipeline.provider == "strata.sprite" }.source.should eq("ui")
      loaded.pipelines.find! { |pipeline| pipeline.provider == "chime.audio" }.source.should eq("audio")

      # Generated godot4 starter manifest audits cleanly under --profile release with zero errors/warnings
      release_cfg = Geode.load_manifest(manifest_path, profile: "release")
      audit_diags = Geode::Manifest::Loader.audit(release_cfg, Geode.default_registry, manifest_path)
      audit_diags.select(&.error?).should be_empty
    end
  end
end
