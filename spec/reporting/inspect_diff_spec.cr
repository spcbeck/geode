require "../spec_helper"

describe "Geode inspect snapshots and diff" do
  it "writes snapshots, diffs added/removed/changed assets, and loads baselines from git refs" do
    with_temp_dir do |dir|
      models_dir = File.join(dir, "raw", "models")
      sfx_dir = File.join(dir, "raw", "sfx")
      res_dir = File.join(dir, "game")
      FileUtils.mkdir_p(models_dir)
      FileUtils.mkdir_p(sfx_dir)
      FileUtils.mkdir_p(res_dir)
      File.write(File.join(res_dir, "project.godot"), "config_version=5\n")

      write_grid_gltf(File.join(models_dir, "ship.gltf"), cols: 2, rows: 2)
      File.write(File.join(sfx_dir, "old.wav"), "12345")
      File.write(File.join(sfx_dir, "mod.wav"), "12345")

      manifest_path = File.join(dir, "geode.yml")
      File.write(manifest_path, <<-YAML)
        version: 1
        target: godot4
        source_root: ./raw
        res_root: ./game
        snapshot_path: ./baseline.json
        pipelines:
          - name: ships
            provider: facet.3d
            source: models
            output: assets/models
          - name: sfx
            provider: exec
            source: sfx
            output: assets/sfx
            match: ["**/*.wav"]
            options:
              output_ext: ".ogg"
              cook_cmd: "cp {input} {output}"
        YAML

      stdout_io = IO::Memory.new
      stderr_io = IO::Memory.new
      snapshot_file = File.join(dir, "baseline.json")

      Geode::CLI.run(["build", "-m", manifest_path], stdout_io, stderr_io).should eq(0)
      stdout_io.clear
      Geode::CLI.run(["inspect", "-m", manifest_path, "--snapshot", snapshot_file, "--json"], stdout_io, stderr_io).should eq(0)
      File.file?(snapshot_file).should be_true

      # Commit baseline.json to a temp git repo so we can test --git-ref.
      Process.run("git", ["-C", dir, "init"]).success?.should be_true
      Process.run("git", ["-C", dir, "config", "user.email", "test@example.com"]).success?.should be_true
      Process.run("git", ["-C", dir, "config", "user.name", "Test"]).success?.should be_true
      Process.run("git", ["-C", dir, "add", "baseline.json", "geode.yml"]).success?.should be_true
      Process.run("git", ["-C", dir, "commit", "-m", "baseline"]).success?.should be_true

      # Mutate assets: remove old.wav (+ clean stale), modify mod.wav, add new.wav, add denser ship2.gltf.
      File.delete(File.join(sfx_dir, "old.wav"))
      File.write(File.join(sfx_dir, "mod.wav"), "1234567890")
      File.write(File.join(sfx_dir, "new.wav"), "added-audio")
      write_grid_gltf(File.join(models_dir, "ship2.gltf"), cols: 3, rows: 3)

      stdout_io.clear
      Geode::CLI.run(["build", "-m", manifest_path], stdout_io, stderr_io).should eq(0)
      stdout_io.clear
      Geode::CLI.run(["clean", "-m", manifest_path, "--stale"], stdout_io, stderr_io).should eq(0)

      stdout_io.clear
      Geode::CLI.run(["diff", "-m", manifest_path, snapshot_file, "--json"], stdout_io, stderr_io).should eq(0)
      diff_json = JSON.parse(stdout_io.to_s)
      diff_json["added_count"].as_i.should eq(2)
      diff_json["removed_count"].as_i.should eq(1)
      diff_json["changed_count"].as_i.should eq(1)
      diff_json["unchanged_count"].as_i.should eq(1)
      diff_json["triangles_delta"].as_i64.should eq(18_i64)

      # Verify --git-ref reads baseline.json from git HEAD and produces the same counts.
      stdout_io.clear
      Geode::CLI.run(["diff", "-m", manifest_path, "--git-ref", "HEAD", "--json"], stdout_io, stderr_io).should eq(0)
      git_diff_json = JSON.parse(stdout_io.to_s)
      git_diff_json["added_count"].as_i.should eq(2)
      git_diff_json["removed_count"].as_i.should eq(1)
      git_diff_json["changed_count"].as_i.should eq(1)
    end
  end
end
