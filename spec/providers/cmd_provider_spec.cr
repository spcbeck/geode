require "../spec_helper"

describe Geode::Providers::Cmd do
  it "executes declarative cmd steps in the DAG, caches outputs by input hash, and inspects/checks outputs" do
    with_temp_dir do |dir|
      raw_dir = File.join(dir, "raw", "parts")
      res_dir = File.join(dir, "game")
      scripts_dir = File.join(dir, "scripts")
      FileUtils.mkdir_p(raw_dir)
      FileUtils.mkdir_p(res_dir)
      FileUtils.mkdir_p(scripts_dir)
      File.write(File.join(res_dir, "project.godot"), "config_version=5\n")

      # Two inputs (including a space in one filename to verify multi-arg {inputs} quoting)
      in_a = File.join(raw_dir, "alpha.txt")
      in_b = File.join(raw_dir, "beta part.txt")
      File.write(in_a, "alpha-1\n")
      File.write(in_b, "beta-1\n")

      script_path = File.join(scripts_dir, "bundle.sh")
      File.write(script_path, <<-SH)
        #!/bin/sh
        set -e
        out="$1"
        shift
        mkdir -p "$(dirname "$out")"
        echo "TAG=${BUILD_TAG:-none}" > "$out"
        for f in "$@"; do
          cat "$f" >> "$out"
        done
        SH
      File.chmod(script_path, 0o755)

      manifest_path = File.join(dir, "geode.yml")
      File.write(manifest_path, <<-YAML)
        version: 1
        target: godot4
        source_root: ./raw
        res_root: ./game
        pipelines:
          - name: prep_tex
            provider: strata.sprite
            source: parts
            output: assets/sprites
            match: ["**/*.png"]
            options:
              format: png
          - name: custom_bundle
            provider: cmd
            depends_on: [prep_tex]
            options:
              command: "sh scripts/bundle.sh {output} {inputs}"
              inputs: ["raw/parts/*.txt"]
              outputs: ["res://assets/generated/bundle.txt"]
              env:
                BUILD_TAG: "v1"
              check_cmd: "grep -q 'alpha-1' {output}"
        YAML

      # Add a PNG so prep_tex runs cleanly too
      write_solid_png(File.join(raw_dir, "dot.png"), 16, 16, 1.0_f32, 1.0_f32, 1.0_f32)

      stdout_io = IO::Memory.new
      stderr_io = IO::Memory.new

      # Cold build runs cmd and creates declared output.
      Geode::CLI.run(["build", "-m", manifest_path, "--json"], stdout_io, stderr_io).should eq(0)
      build1 = JSON.parse(stdout_io.to_s)
      build1["cooked_units"].as_i.should eq(2)
      out_bundle = File.join(res_dir, "assets", "generated", "bundle.txt")
      File.file?(out_bundle).should be_true
      content = File.read(out_bundle)
      content.should contain("TAG=v1")
      content.should contain("alpha-1")
      content.should contain("beta-1")

      # Delete output and rebuild -> restored from .geode-cache/ with 0 cooked units.
      File.delete(out_bundle)
      stdout_io.clear
      Geode::CLI.run(["build", "-m", manifest_path, "--json"], stdout_io, stderr_io).should eq(0)
      build2 = JSON.parse(stdout_io.to_s)
      build2["cached_units"].as_i.should eq(2)
      build2["cooked_units"].as_i.should eq(0)
      File.file?(out_bundle).should be_true

      # Modifying an input invalidates cache and re-runs cmd.
      File.write(in_b, "beta-2\n")
      stdout_io.clear
      Geode::CLI.run(["build", "-m", manifest_path, "--json"], stdout_io, stderr_io).should eq(0)
      build3 = JSON.parse(stdout_io.to_s)
      build3["cooked_units"].as_i.should eq(1)
      build3["cached_units"].as_i.should eq(1)
      File.read(out_bundle).should contain("beta-2")

      # Inspect and check pass.
      stdout_io.clear
      Geode::CLI.run(["inspect", "-m", manifest_path, "--json"], stdout_io, stderr_io).should eq(0)
      insp = JSON.parse(stdout_io.to_s)
      insp["assets"].as_a.any? { |rec| rec["logical_path"].as_s == "res://assets/generated/bundle.txt" }.should be_true

      stdout_io.clear
      Geode::CLI.run(["check", "-m", manifest_path, "--json"], stdout_io, stderr_io).should eq(0)

      # check_cmd exit code 2 fails geode check.
      File.write(manifest_path, File.read(manifest_path).gsub("grep -q 'alpha-1' {output}", "false || exit 2"))
      stdout_io.clear
      Geode::CLI.run(["check", "-m", manifest_path, "--json"], stdout_io, stderr_io).should eq(2)
    end
  end

  it "raises an error if declared output is missing and supports per_file mode and exec command alias" do
    with_temp_dir do |dir|
      raw_dir = File.join(dir, "raw", "items")
      FileUtils.mkdir_p(raw_dir)
      File.write(File.join(raw_dir, "one.txt"), "hello")

      manifest_path = File.join(dir, "geode.yml")
      File.write(manifest_path, <<-YAML)
        version: 1
        target: generic
        source_root: ./raw
        res_root: ./dist
        pipelines:
          - name: missing_out
            provider: cmd
            options:
              command: "true"
              inputs: ["raw/items/one.txt"]
              outputs: ["never_created.bin"]
        YAML

      stdout_io = IO::Memory.new
      stderr_io = IO::Memory.new
      Geode::CLI.run(["build", "-m", manifest_path, "--json"], stdout_io, stderr_io).should eq(1)
      stdout_io.to_s.should contain("declared output is missing")

      File.write(manifest_path, <<-YAML)
        version: 1
        target: generic
        source_root: ./raw
        res_root: ./dist
        pipelines:
          - name: per_file_cmd
            provider: cmd
            source: items
            output: out_cmd
            options:
              per_file: true
              output_ext: ".out"
              command: "cp {input} {output}"
          - name: exec_alias
            provider: exec
            source: items
            output: out_exec
            options:
              output_ext: ".out"
              command: "cp {input} {output}"
        YAML

      stdout_io.clear
      Geode::CLI.run(["build", "-m", manifest_path, "--json"], stdout_io, stderr_io).should eq(0)
      File.read(File.join(dir, "dist", "out_cmd", "one.out")).should eq("hello")
      File.read(File.join(dir, "dist", "out_exec", "one.out")).should eq("hello")
    end
  end
end
