require "../spec_helper"

describe "RC3 1.0 CLI, JSON, init, clean, doctor, and completions contract" do
  it "derives default_jobs from System.cpu_count" do
    Geode.default_jobs.should eq(Math.max(1, System.cpu_count.to_i32))
    Geode.default_jobs.should be >= 1
  end

  it "emits passed on BuildReport and supports --strict exit code 2 on build" do
    with_temp_dir do |dir|
      raw_sfx = File.join(dir, "raw", "sfx")
      res_dir = File.join(dir, "game")
      FileUtils.mkdir_p(raw_sfx)
      FileUtils.mkdir_p(res_dir)
      # Deliberately omit project.godot so target.validate_project emits a warning
      File.write(File.join(raw_sfx, "ping.wav"), "wav")

      manifest_path = File.join(dir, "geode.yml")
      File.write(manifest_path, <<-YAML)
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

      # Normal build succeeds with warning and passed: true.
      code = Geode::CLI.run(["build", "-m", manifest_path, "--json"], stdout_io, stderr_io)
      code.should eq(0)
      stderr_io.to_s.should be_empty
      normal_json = JSON.parse(stdout_io.to_s)
      normal_json["passed"].as_bool.should be_true
      normal_json["warnings"].as_a.size.should be >= 1

      # --strict build turns warnings into exit code 2 and passed: false.
      stdout_io.clear
      stderr_io.clear
      strict_code = Geode::CLI.run(["build", "-m", manifest_path, "--strict", "--json"], stdout_io, stderr_io)
      strict_code.should eq(2)
      stderr_io.to_s.should be_empty
      strict_json = JSON.parse(stdout_io.to_s)
      strict_json["passed"].as_bool.should be_false

      # Human output reflects strict failure cleanly.
      stdout_io.clear
      human_code = Geode::CLI.run(["build", "-m", manifest_path, "--strict"], stdout_io, stderr_io)
      human_code.should eq(2)
      stdout_io.to_s.should contain("failed strict checks")

      # Failing unit with --keep-going exits 1 and sets passed: false.
      File.write(manifest_path, <<-YAML)
        version: 1
        target: generic
        source_root: ./raw
        res_root: ./dist
        pipelines:
          - name: fail_pipe
            provider: exec
            source: sfx
            output: assets/audio
            match: ["**/*.wav"]
            options:
              cook_cmd: "false"
        YAML
      stdout_io.clear
      stderr_io.clear
      fail_code = Geode::CLI.run(["build", "-m", manifest_path, "--keep-going", "--json"], stdout_io, stderr_io)
      fail_code.should eq(1)
      fail_json = JSON.parse(stdout_io.to_s)
      fail_json["passed"].as_bool.should be_false
      fail_json["failed_units"].as_i.should eq(1)
    end
  end

  it "emits passed on WatchReport for clean and failed watch runs" do
    with_temp_dir do |dir|
      raw_sfx = File.join(dir, "raw", "sfx")
      FileUtils.mkdir_p(raw_sfx)
      File.write(File.join(raw_sfx, "a.wav"), "wav")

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
              cook_cmd: "cp {input} {output}"
        YAML

      stdout_io = IO::Memory.new
      stderr_io = IO::Memory.new
      code = Geode::CLI.run(
        ["watch", "-m", manifest_path, "--max-cycles", "1", "--debounce-ms", "15", "--json"],
        stdout_io,
        stderr_io
      )
      code.should eq(0)
      watch_json = JSON.parse(stdout_io.to_s)
      watch_json["passed"].as_bool.should be_true
      watch_json["failures"].as_i.should eq(0)
    end
  end

  it "emits machine-readable JSON error envelopes when --json fails" do
    stdout_io = IO::Memory.new
    stderr_io = IO::Memory.new

    code = Geode::CLI.run(["bogus", "--json"], stdout_io, stderr_io)
    code.should eq(1)
    stderr_io.to_s.should be_empty
    err = JSON.parse(stdout_io.to_s)
    err["passed"].as_bool.should be_false
    err["kind"].as_s.should eq("unknown_command")
    err["exit_code"].as_i.should eq(1)
    err["command"].as_s.should eq("bogus")
    err["error"].as_s.should contain("Unknown command 'bogus'")

    stdout_io.clear
    stderr_io.clear
    code = Geode::CLI.run(["build", "-m", "/nonexistent/geode.yml", "--json"], stdout_io, stderr_io)
    code.should eq(1)
    stderr_io.to_s.should be_empty
    err2 = JSON.parse(stdout_io.to_s)
    err2["passed"].as_bool.should be_false
    err2["kind"].as_s.should eq("config_error")
    err2["exit_code"].as_i.should eq(1)
    err2["command"].as_s.should eq("build")
    err2["error"].as_s.should contain("Manifest file not found")

    stdout_io.clear
    stderr_io.clear
    code = Geode::CLI.run(["build", "--bogus-flag", "--json"], stdout_io, stderr_io)
    code.should eq(1)
    stderr_io.to_s.should be_empty
    err3 = JSON.parse(stdout_io.to_s)
    err3["kind"].as_s.should eq("cli_usage")
    err3["exit_code"].as_i.should eq(1)
  end

  it "runs geode doctor across missing, explicit missing, and valid manifests" do
    with_temp_dir do |dir|
      stdout_io = IO::Memory.new
      stderr_io = IO::Memory.new

      # Explicit missing manifest returns exit 2 and reports manifest.file error.
      missing_manifest = File.join(dir, "missing.yml")
      code = Geode::CLI.run(["doctor", "-m", missing_manifest, "--json"], stdout_io, stderr_io)
      code.should eq(2)
      stderr_io.to_s.should be_empty
      doc_missing = JSON.parse(stdout_io.to_s)
      doc_missing["passed"].as_bool.should be_false
      doc_missing["geode_version"].as_s.should eq(Geode::VERSION)
      doc_missing["shards"]["facet"].as_s.should eq(Facet::VERSION)
      doc_missing["shards"]["crystalline"].as_s.should eq(Crystalline::VERSION)
      doc_missing["checks"].as_a.any? { |chk| chk["name"].as_s == "manifest.file" && chk["status"].as_s == "error" }.should be_true

      # Default geode.yml missing warns (exit 0 normally, exit 2 with --strict).
      Dir.cd(dir) do
        stdout_io.clear
        Geode::CLI.run(["doctor", "--json"], stdout_io, stderr_io).should eq(0)
        doc_warn = JSON.parse(stdout_io.to_s)
        doc_warn["passed"].as_bool.should be_true
        doc_warn["checks"].as_a.any? { |chk| chk["name"].as_s == "manifest.file" && chk["status"].as_s == "warn" }.should be_true

        stdout_io.clear
        Geode::CLI.run(["doctor", "--strict", "--json"], stdout_io, stderr_io).should eq(2)
      end

      # Valid project manifest passes cleanly.
      raw_dir = File.join(dir, "raw")
      res_dir = File.join(dir, "game")
      FileUtils.mkdir_p(raw_dir)
      FileUtils.mkdir_p(res_dir)
      File.write(File.join(res_dir, "project.godot"), "config_version=5\n")
      manifest_path = File.join(dir, "geode.yml")
      File.write(manifest_path, <<-YAML)
        version: 1
        target: godot4
        source_root: ./raw
        res_root: ./game
        pipelines: []
        YAML

      stdout_io.clear
      Geode::CLI.run(["doctor", "-m", manifest_path, "--json"], stdout_io, stderr_io).should eq(0)
      doc_ok = JSON.parse(stdout_io.to_s)
      doc_ok["passed"].as_bool.should be_true
      doc_ok["manifest_path"].as_s.should eq(File.expand_path(manifest_path))

      stdout_io.clear
      Geode::CLI.run(["doctor", "-m", manifest_path], stdout_io, stderr_io).should eq(0)
      stdout_io.to_s.should contain("Geode doctor PASSED")
      stdout_io.to_s.should contain("shards:")
    end
  end

  it "generates bash, zsh, and fish completions and validates arguments" do
    stdout_io = IO::Memory.new
    stderr_io = IO::Memory.new

    Geode::CLI.run(["completions", "bash"], stdout_io, stderr_io).should eq(0)
    stdout_io.to_s.should contain("_geode_completions")
    stdout_io.to_s.should contain("doctor")
    stdout_io.to_s.should contain("--strict")

    stdout_io.clear
    Geode::CLI.run(["completions", "zsh"], stdout_io, stderr_io).should eq(0)
    stdout_io.to_s.should contain("#compdef geode")
    stdout_io.to_s.should contain("--output-root")

    stdout_io.clear
    Geode::CLI.run(["completions", "fish"], stdout_io, stderr_io).should eq(0)
    stdout_io.to_s.should contain("complete -c geode")
    stdout_io.to_s.should contain("audit-unused")

    stdout_io.clear
    stderr_io.clear
    Geode::CLI.run(["completions", "pwsh", "--json"], stdout_io, stderr_io).should eq(1)
    stderr_io.to_s.should be_empty
    JSON.parse(stdout_io.to_s)["kind"].as_s.should eq("config_error")
  end

  it "supports --target web/generic and multi-provider auto-detection on geode init" do
    with_temp_dir do |dir|
      %w[geo skyboxes ui atlases tilesets svg audio shaders luts procedural atmo ibl vol].each do |sub|
        FileUtils.mkdir_p(File.join(dir, "raw", sub))
      end

      web_manifest = File.join(dir, "geode.web.yml")
      stdout_io = IO::Memory.new
      stderr_io = IO::Memory.new
      Geode::CLI.run(["init", "-m", web_manifest, "--target", "web", "--source-root", "./raw", "--json"], stdout_io, stderr_io).should eq(0)

      init_json = JSON.parse(stdout_io.to_s)
      init_json["target"].as_s.should eq("web")
      init_json["res_root"].as_s.should eq("./dist")
      init_json["detected_godot"].as_bool.should be_false
      detected = init_json["detected_pipelines"].as_a.map(&.as_s)
      %w[crystalline.geo luster.sky strata.sprite strata.atlas strata.tileset strata.svg chime.audio prism.shader prism.lut prism.bake prism.atmo prism.ibl prism.vol].each do |prov|
        detected.should contain(prov)
      end

      loaded_web = Geode.load_manifest(web_manifest, profile: "release")
      loaded_web.target.should eq("web")
      loaded_web.godot.should be_nil
      loaded_web.web.try(&.emit_manifest).should eq("asset-manifest.json")
      audit_web = Geode::Manifest::Loader.audit(loaded_web, Geode.default_registry, web_manifest)
      audit_web.should be_empty

      gen_manifest = File.join(dir, "geode.generic.yml")
      stdout_io.clear
      Geode::CLI.run(["init", "-m", gen_manifest, "--target", "generic", "--source-root", "./raw"], stdout_io, stderr_io).should eq(0)
      loaded_gen = Geode.load_manifest(gen_manifest, profile: "dev")
      loaded_gen.target.should eq("generic")
      Geode::Manifest::Loader.audit(loaded_gen, Geode.default_registry, gen_manifest).should be_empty
    end
  end

  it "supports geode clean --staging and --output-root safety/stale pruning" do
    with_temp_dir do |dir|
      raw_dir = File.join(dir, "raw", "geo")
      staged_dir = File.join(dir, "staged_out")
      FileUtils.mkdir_p(raw_dir)
      FileUtils.mkdir_p(staged_dir)
      File.write(File.join(raw_dir, "prop.cryst.yml"), Crystalline.starter_recipe_yaml("truss"))

      manifest_path = File.join(dir, "geode.yml")
      File.write(manifest_path, <<-YAML)
        version: 1
        target: generic
        source_root: ./raw
        res_root: ./dist
        cache_dir: ./.geode-cache
        pipelines:
          - name: stage_geo
            provider: crystalline.geo
            source: geo
            output: cache://stage_geo
          - name: final_geo
            provider: facet.3d
            depends_on: [stage_geo]
            source: cache://stage_geo
            output: models
            options:
              weld: true
        YAML

      stdout_io = IO::Memory.new
      stderr_io = IO::Memory.new

      Geode::CLI.run(["build", "-m", manifest_path], stdout_io, stderr_io).should eq(0)
      staged_glb = File.join(dir, ".geode-cache", "stage_geo", "prop.glb")
      File.file?(staged_glb).should be_true

      # --staging removes cache:// staging files without touching cache entries/blobs.
      stdout_io.clear
      Geode::CLI.run(["clean", "-m", manifest_path, "--staging", "--json"], stdout_io, stderr_io).should eq(0)
      clean_staging = JSON.parse(stdout_io.to_s)
      clean_staging["cache_entries_removed"].as_i.should eq(0)
      clean_staging["blobs_removed"].as_i.should eq(0)
      clean_staging["staging_files_removed"].as_a.map(&.as_s).should contain(File.expand_path(staged_glb))
      File.file?(staged_glb).should be_false

      # Staged build into --output-root and clean --output-root removes staged dir safely.
      stdout_io.clear
      Geode::CLI.run(["build", "-m", manifest_path, "--output-root", staged_dir], stdout_io, stderr_io).should eq(0)
      staged_model = File.expand_path(File.join(staged_dir, "models", "prop.glb"))
      File.file?(staged_model).should be_true

      stdout_io.clear
      Geode::CLI.run(["clean", "-m", manifest_path, "--output-root", staged_dir, "--json"], stdout_io, stderr_io).should eq(0)
      clean_out = JSON.parse(stdout_io.to_s)
      clean_out["staging_files_removed"].as_a.map(&.as_s).should contain(staged_model)
      File.file?(staged_model).should be_false
      # Original ./dist stays intact!
      File.file?(File.join(dir, "dist", "models", "prop.glb")).should be_true

      # Safety guard refuses to wipe protected origin res_root or manifest directory via --output-root.
      stdout_io.clear
      stderr_io.clear
      Geode::CLI.run(["clean", "-m", manifest_path, "--output-root", File.join(dir, "dist")], stdout_io, stderr_io).should eq(1)
      stderr_io.to_s.should contain("Refusing to clean protected res_root")
    end
  end
end
