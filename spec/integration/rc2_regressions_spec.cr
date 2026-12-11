require "../spec_helper"

describe "RC2 bugfix regressions" do
  it "uses portable cache:// logical paths, keeps --output-root clean when res_root is '.', and re-hashes post_hooks outputs" do
    with_temp_dir do |dir|
      raw_dir = File.join(dir, "raw", "geo")
      out_root = File.join(dir, "staged_out")
      FileUtils.mkdir_p(raw_dir)
      FileUtils.mkdir_p(out_root)
      File.write(File.join(raw_dir, "prop.cryst.yml"), Crystalline.starter_recipe_yaml("streetscape"))

      manifest_path = File.join(dir, "geode.yml")
      File.write(manifest_path, <<-'YAML')
        version: 1
        target: generic
        source_root: ./raw
        res_root: .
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
            output: dist/models
            options:
              weld: true
            post_hooks:
              - "printf '\\n' >> {output}.marker"
              - "sh -c 'rm -f {output}.marker'"
        YAML

      stdout_io = IO::Memory.new
      stderr_io = IO::Memory.new
      Geode::CLI.run(["build", "-m", manifest_path, "--json"], stdout_io, stderr_io).should eq(0)

      cfg = Geode.load_manifest(manifest_path)
      ctx = Geode::Core::BuildContext.new(cfg, manifest_path)
      cache_file = File.expand_path(File.join(dir, ".geode-cache", "stage_geo", "prop.glb"))
      ctx.logical_path(cache_file).should eq("cache://stage_geo/prop.glb")

      # Rebuilding into --output-root must hit cache and NOT leak .geode-cache into out_root
      stdout_io.clear
      Geode::CLI.run(["build", "-m", manifest_path, "--output-root", out_root, "--json"], stdout_io, stderr_io).should eq(0)
      rep = JSON.parse(stdout_io.to_s)
      rep["cached_units"].as_i.should eq(2)
      Dir.exists?(File.join(out_root, ".geode-cache")).should be_false
      File.file?(File.join(out_root, "dist", "models", "prop.glb")).should be_true
    end
  end

  it "re-hashes outputs mutated by post_hooks so blob store matches disk and second build hits cache" do
    with_temp_dir do |dir|
      raw_dir = File.join(dir, "raw", "data")
      FileUtils.mkdir_p(raw_dir)
      File.write(File.join(raw_dir, "item.txt"), "hello")

      manifest_path = File.join(dir, "geode.yml")
      File.write(manifest_path, <<-YAML)
        version: 1
        target: generic
        source_root: ./raw
        res_root: ./dist
        pipelines:
          - name: copy_text
            provider: exec
            source: data
            output: out
            match: ["**/*.txt"]
            options:
              category: data
              output_ext: ".txt"
              cook_cmd: "cp {input} {output}"
            post_hooks:
              - "printf '_mutated' >> {output}"
        YAML

      stdout_io = IO::Memory.new
      stderr_io = IO::Memory.new
      Geode::CLI.run(["build", "-m", manifest_path, "--json"], stdout_io, stderr_io).should eq(0)
      rep1 = JSON.parse(stdout_io.to_s)
      rep1["cooked_units"].as_i.should eq(1)
      out_file = File.join(dir, "dist", "out", "item.txt")
      File.read(out_file).should eq("hello_mutated")
      expected_hash = Geode::Engine::CacheStore.hash_file(out_file)
      rep1["artifacts"][0]["sha256"].as_s.should eq(expected_hash)

      # Second build hits cache cleanly AND restores post-hook content if deleted
      File.delete(out_file)
      stdout_io.clear
      Geode::CLI.run(["build", "-m", manifest_path, "--json"], stdout_io, stderr_io).should eq(0)
      rep2 = JSON.parse(stdout_io.to_s)
      rep2["cached_units"].as_i.should eq(1)
      File.read(out_file).should eq("hello_mutated")
    end
  end

  it "handles cold multi-wave cache:// initial build, imported config changes, and post-rebuild --clean-stale in watch" do
    with_temp_dir do |dir|
      raw_geo = File.join(dir, "raw", "geo")
      res_dir = File.join(dir, "game")
      FileUtils.mkdir_p(raw_geo)
      FileUtils.mkdir_p(res_dir)
      File.write(File.join(res_dir, "project.godot"), "config_version=5\n")
      File.write(File.join(raw_geo, "bay_a.cryst.yml"), Crystalline.starter_recipe_yaml("truss"))
      bay_b_recipe = File.join(raw_geo, "bay_b.cryst.yml")
      File.write(bay_b_recipe, Crystalline.starter_recipe_yaml("truss"))

      facet_pipe = File.join(dir, "facet.pipelines.json")
      File.write(facet_pipe, %({"defaults": {"weld": true}}))

      manifest_path = File.join(dir, "geode.yml")
      File.write(manifest_path, <<-YAML)
        version: 1
        target: godot4
        source_root: ./raw
        res_root: ./game
        imports:
          facet_pipelines:
            - ./facet.pipelines.json
        pipelines:
          - name: raw_geo
            provider: crystalline.geo
            source: geo
            output: cache://raw_geo
          - name: cooked_geo
            provider: facet.3d
            depends_on: [raw_geo]
            source: cache://raw_geo
            output: models/geo
        YAML

      stop_signal = Geode::Engine::StopSignal.new
      out_io = IO::Memory.new
      err_io = IO::Memory.new
      opts = Geode::Engine::WatchOptions.new(debounce_ms: 40, settle_ms: 0, initial_build: true, clean_stale: true)

      report_chan = Channel(Geode::Engine::WatchReport).new(1)
      spawn do
        report_chan.send(Geode::Engine::Watcher.run(manifest_path: manifest_path, options: opts, stop_signal: stop_signal, stdout: out_io, stderr: err_io))
      end

      # Wait for initial build + monitoring ready
      deadline = Time.instant + 10.seconds
      until File.file?(File.join(res_dir, "models", "geo", "bay_b.glb")) || Time.instant > deadline
        sleep 20.milliseconds
      end
      File.file?(File.join(res_dir, "models", "geo", "bay_b.glb")).should be_true

      # Edit imported facet.pipelines.json and delete bay_b.cryst.yml -> watcher must reload and prune downstream bay_b.glb
      sleep 80.milliseconds
      File.write(facet_pipe, %({"defaults": {"weld": true, "dedup": true}}))
      File.delete(bay_b_recipe)

      deadline2 = Time.instant + 10.seconds
      while File.file?(File.join(res_dir, "models", "geo", "bay_b.glb")) && Time.instant < deadline2
        sleep 20.milliseconds
      end

      stop_signal.stop!
      watch_rep = report_chan.receive
      err_io.to_s.should be_empty
      watch_rep.rebuilds.should be >= 1
      File.file?(File.join(res_dir, "models", "geo", "bay_a.glb")).should be_true
      File.file?(File.join(res_dir, "models", "geo", "bay_b.glb")).should be_false
    end
  end

  it "prevents UnusedAuditor path traversal outside .godot/imported/ and recognizes .cs references" do
    with_temp_dir do |dir|
      res_dir = File.join(dir, "game")
      models_dir = File.join(res_dir, "models")
      imported_dir = File.join(res_dir, ".godot", "imported")
      FileUtils.mkdir_p(models_dir)
      FileUtils.mkdir_p(imported_dir)
      File.write(File.join(res_dir, "project.godot"), "config_version=5\n")

      write_solid_png(File.join(models_dir, "kept_tex.png"), 8, 8, 0.2_f32, 0.8_f32, 0.2_f32)
      write_solid_png(File.join(models_dir, "unused_tex.png"), 8, 8, 0.8_f32, 0.2_f32, 0.2_f32)
      outside_secret = File.join(dir, "outside_secret.txt")
      File.write(outside_secret, "do_not_delete")

      # Reference kept_tex.png from a C# script
      File.write(File.join(res_dir, "Loader.cs"), %(var tex = "res://models/kept_tex.png";\n))

      # Inject malicious .. traversal into unused_tex.png.import
      File.write(File.join(models_dir, "unused_tex.png.import"), <<-INI)
        [deps]
        dest_files=["res://.godot/imported/../../outside_secret.txt"]
        INI

      File.write(File.join(models_dir, "prop.glb"), "GLB_DUMMY")
      File.write(File.join(models_dir, "prop.glb.import"), <<-INI)
        [params]
        _subresources={ "materials": {} }
        INI
      # Record extracted texture sibling under prop via kept + unused filenames won't trigger without extractor,
      # so test UnusedAuditor directly via GLB with extracted PNG sibling:
      File.delete(File.join(models_dir, "prop.glb"))
      File.delete(File.join(models_dir, "prop.glb.import"))
      Crystalline.generate_file(
        File.join(dir, "box.cryst.yml").tap { |path| File.write(path, Crystalline.starter_recipe_yaml("building")) },
        File.join(models_dir, "box.glb")
      )
      File.write(File.join(models_dir, "box_kept_tex.png"), File.read(File.join(models_dir, "kept_tex.png")))
      File.write(File.join(models_dir, "box_unused_tex.png"), File.read(File.join(models_dir, "unused_tex.png")))
      File.write(File.join(res_dir, "Loader.cs"), %(var tex = "res://models/box_kept_tex.png";\n))
      File.write(File.join(models_dir, "box_unused_tex.png.import"), <<-INI)
        [deps]
        dest_files=["res://.godot/imported/../../outside_secret.txt"]
        INI
      File.write(File.join(models_dir, "box.glb.import"), <<-INI)
        [params]
        _subresources={"materials":{"M":{"use_external/enabled":true,"use_external/path":"res://models/box_kept_tex.png"}}}
        INI

      manifest_path = File.join(dir, "geode.yml")
      File.write(manifest_path, "version: 1\ntarget: godot4\nsource_root: ./raw\nres_root: ./game\npipelines: []\n")
      FileUtils.mkdir_p(File.join(dir, "raw"))

      cfg = Geode.load_manifest(manifest_path)
      ctx = Geode::Core::BuildContext.new(cfg, manifest_path)
      report = Geode::Reporting::UnusedAuditor.run(ctx, prune: true, dry_run: false)

      report.unused_assets.map(&.logical_path).should eq(["res://models/box_unused_tex.png"])
      File.file?(File.join(models_dir, "box_kept_tex.png")).should be_true
      File.file?(File.join(models_dir, "box_unused_tex.png")).should be_false
      File.file?(outside_secret).should be_true
    end
  end

  it "rejects CrystallineGeo variation_pattern traversal/collisions and non-string options.params keys" do
    with_temp_dir do |dir|
      raw_dir = File.join(dir, "raw", "geo")
      FileUtils.mkdir_p(raw_dir)
      File.write(File.join(raw_dir, "box.cryst.yml"), Crystalline.starter_recipe_yaml("building"))

      manifest_escape = File.join(dir, "escape.yml")
      File.write(manifest_escape, <<-YAML)
        version: 1
        target: generic
        source_root: ./raw
        res_root: ./dist
        pipelines:
          - name: bad_escape
            provider: crystalline.geo
            source: geo
            output: assets/geo
            options:
              variations: 2
              variation_pattern: "../escaped_{index}"
        YAML
      err_io = IO::Memory.new
      Geode::CLI.run(["build", "-m", manifest_escape], IO::Memory.new, err_io).should eq(1)
      err_io.to_s.should contain("escapes output directory")

      manifest_collide = File.join(dir, "collide.yml")
      File.write(manifest_collide, <<-YAML)
        version: 1
        target: generic
        source_root: ./raw
        res_root: ./dist
        pipelines:
          - name: bad_collide
            provider: crystalline.geo
            source: geo
            output: assets/geo
            options:
              variations: 2
              variation_pattern: "{stem}_same"
        YAML
      err_io.clear
      Geode::CLI.run(["build", "-m", manifest_collide], IO::Memory.new, err_io).should eq(1)
      err_io.to_s.should contain("colliding output")

      manifest_param_key = File.join(dir, "bad_key.yml")
      File.write(manifest_param_key, <<-YAML)
        version: 1
        target: generic
        source_root: ./raw
        res_root: ./dist
        pipelines:
          - name: bad_key
            provider: crystalline.geo
            source: geo
            output: assets/geo
            options:
              params:
                1: 2
        YAML
      err_io.clear
      Geode::CLI.run(["build", "-m", manifest_param_key], IO::Memory.new, err_io).should eq(1)
      err_io.to_s.should contain("options.params keys must be strings")
    end
  end

  it "avoids false duplicate_image/stale warnings on web content-hashed images and preserves downstream outputs on clean --stale" do
    with_temp_dir do |dir|
      raw_ui = File.join(dir, "raw", "ui")
      FileUtils.mkdir_p(raw_ui)
      write_noisy_png(File.join(raw_ui, "icon.png"), 16, 16)

      manifest_path = File.join(dir, "geode.yml")
      File.write(manifest_path, <<-YAML)
        version: 1
        target: web
        source_root: ./raw
        res_root: ./dist
        web:
          content_hash_filenames: true
          emit_manifest: manifest.json
          check_stale_files: true
        pipelines:
          - name: ui
            provider: strata.sprite
            source: ui
            output: assets/ui
            options:
              format: png
        budgets:
          forbid_duplicates: true
        YAML

      out_io = IO::Memory.new
      err_io = IO::Memory.new
      Geode::CLI.run(["build", "-m", manifest_path, "--json"], out_io, err_io).should eq(0)

      out_io.clear
      code = Geode::CLI.run(["check", "-m", manifest_path, "--json"], out_io, err_io)
      code.should eq(0)
      rules = JSON.parse(out_io.to_s)["diagnostics"].as_a.map(&.["rule"].as_s)
      rules.should_not contain("budget.duplicate_image")
      rules.should_not contain("web.stale_cooked_file")

      # clean --stale when cache:// staging dir was cleared must NOT delete cooked downstream outputs
      raw_geo = File.join(dir, "raw", "geo")
      FileUtils.mkdir_p(raw_geo)
      File.write(File.join(raw_geo, "tower.cryst.yml"), Crystalline.starter_recipe_yaml("truss"))
      staged_manifest = File.join(dir, "staged.yml")
      File.write(staged_manifest, <<-YAML)
        version: 1
        target: generic
        source_root: ./raw
        res_root: ./dist
        pipelines:
          - name: raw_geo
            provider: crystalline.geo
            source: geo
            output: cache://raw_geo
          - name: cooked_geo
            provider: facet.3d
            depends_on: [raw_geo]
            source: cache://raw_geo
            output: assets/models
        YAML
      out_io.clear
      Geode::CLI.run(["build", "-m", staged_manifest, "--json"], out_io, err_io).should eq(0)
      cooked_glb = File.join(dir, "dist", "assets", "models", "tower.glb")
      File.file?(cooked_glb).should be_true

      FileUtils.rm_rf(File.join(dir, ".geode-cache", "raw_geo"))
      out_io.clear
      Geode::CLI.run(["clean", "-m", staged_manifest, "--stale", "--json"], out_io, err_io).should eq(0)
      File.file?(cooked_glb).should be_true
    end
  end

  it "avoids /**/*.import clobbering on output '.' and avoids rewrite churn on per-pipeline chime loop_globs" do
    with_temp_dir do |dir|
      raw_sfx = File.join(dir, "raw", "sfx")
      raw_ui = File.join(dir, "raw", "ui")
      res_dir = File.join(dir, "game")
      FileUtils.mkdir_p(raw_sfx)
      FileUtils.mkdir_p(raw_ui)
      FileUtils.mkdir_p(res_dir)
      File.write(File.join(res_dir, "project.godot"), "config_version=5\n")

      tone = Chime::AudioBuffer.sine(frames: 4410, sample_rate: 44100, channels: 1, frequency: 440.0, amplitude: 0.3_f32)
      Chime.write(File.join(raw_sfx, "music_loop.wav"), tone, format: Chime::Format::WAV)
      write_solid_png(File.join(raw_ui, "btn.png"), 8, 8, 0.5_f32, 0.5_f32, 0.9_f32)

      manifest_path = File.join(dir, "geode.yml")
      File.write(manifest_path, <<-YAML)
        version: 1
        target: godot4
        source_root: ./raw
        res_root: ./game
        pipelines:
          - name: ui_root
            provider: strata.sprite
            source: ui
            output: .
            options:
              format: png
          - name: sfx
            provider: chime.audio
            source: sfx
            output: audio
            options:
              format: ogg
            budgets:
              loop_globs: ["*loop*"]
        YAML

      out_io = IO::Memory.new
      err_io = IO::Memory.new
      Geode::CLI.run(["build", "-m", manifest_path], out_io, err_io).should eq(0)

      ogg_imp = File.join(res_dir, "audio", "music_loop.ogg.import")
      File.write(ogg_imp, "[deps]\nsource_file=\"res://audio/music_loop.ogg\"\n[params]\nloop=false\n")

      # First enforce sets loop=true
      out_io.clear
      Geode::CLI.run(["imports", "-m", manifest_path, "--json"], out_io, err_io).should eq(0)
      File.read(ogg_imp).should contain("loop=true")

      # Immediate check must report 0 modified and pass with NO false godot4.import_noncompliant
      out_io.clear
      Geode::CLI.run(["imports", "-m", manifest_path, "--check", "--json"], out_io, err_io).should eq(0)
      imp_rep = JSON.parse(out_io.to_s)
      imp_rep["passed"].as_bool.should be_true
      imp_rep["modified_files"].as_i.should eq(0)
      imp_rep["diagnostics"].as_a.should be_empty

      # Second enforce must also be a clean no-op (zero rewrite churn)
      out_io.clear
      Geode::CLI.run(["imports", "-m", manifest_path, "--json"], out_io, err_io).should eq(0)
      JSON.parse(out_io.to_s)["modified_files"].as_i.should eq(0)
    end
  end
end
