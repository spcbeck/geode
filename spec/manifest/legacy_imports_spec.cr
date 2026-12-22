require "../spec_helper"

describe Geode::Manifest::LegacyImports do
  it "imports luster.yml sets and facet pipeline/budget JSON configs" do
    with_temp_dir do |dir|
      legacy_dir = File.join(dir, "legacy")
      FileUtils.mkdir_p(legacy_dir)

      luster_path = File.join(legacy_dir, "luster.yml")
      File.write(luster_path, <<-YAML)
        version: 1
        target: godot4
        defaults:
          max_size: 2048
          format: png
          emit_material: true
        sets:
          - name: hull_mat
            source: raw/hull
            output: cooked/hull
            normal_convention: dx
        YAML

      facet_pipeline_path = File.join(legacy_dir, "facet_pipeline.json")
      File.write(facet_pipeline_path, <<-JSON)
        {
          "defaults": {
            "weld": true,
            "tangents": true,
            "max_texture_size": 1024
          }
        }
        JSON

      facet_budget_path = File.join(legacy_dir, "facet_budgets.json")
      File.write(facet_budget_path, <<-JSON)
        {
          "defaults": {
            "max_triangles": "50k",
            "max_draw_calls": 16
          }
        }
        JSON

      geode_path = File.join(dir, "geode.yml")
      File.write(geode_path, <<-YAML)
        version: 1
        target: godot4
        imports:
          luster_manifests:
            - ./legacy/luster.yml
          facet_pipelines:
            - ./legacy/facet_pipeline.json
          facet_budgets:
            - ./legacy/facet_budgets.json
        pipelines:
          - name: ships
            provider: facet.3d
            source: models
            output: assets/models
            options:
              max_texture_size: 2048
        YAML

      cfg = Geode::Manifest::Loader.load(geode_path)
      cfg.pipelines.map(&.name).should eq(["ships", "hull_mat"])

      hull = cfg.pipelines.find! { |pipeline| pipeline.name == "hull_mat" }
      hull.provider.should eq("luster.pbr")
      hull.source.should eq(File.expand_path("raw/hull", legacy_dir))
      hull.output.should eq(File.expand_path("cooked/hull", legacy_dir))
      hull.option_int("max_size").should eq(2048)
      hull.option_string("normal_convention").should eq("dx")
      hull.option_bool("emit_material").should be_true

      ships = cfg.pipelines.find! { |pipeline| pipeline.name == "ships" }
      # Defaults stay inside imported_facet_pipelines so per-file path rules are not shadowed.
      ships.option_bool("weld").should be_nil
      ships.option_bool("tangents").should be_nil
      ships.option_int("max_texture_size").should eq(2048)

      cfg.imported_facet_pipelines.size.should eq(1)
      cfg.imported_facet_budgets.size.should eq(1)
    end
  end

  it "enforces imported facet_budgets path rules in Facet3D#check with explicit pipeline budget override" do
    with_temp_dir do |dir|
      models_src = File.join(dir, "raw", "models")
      res_dir = File.join(dir, "game")
      FileUtils.mkdir_p(models_src)
      FileUtils.mkdir_p(res_dir)
      File.write(File.join(res_dir, "project.godot"), "config_version=5\n")

      # Write two minimal glTF scenes (3x3 grid -> 18 triangles).
      write_grid_gltf(File.join(models_src, "hero.gltf"))
      write_grid_gltf(File.join(models_src, "cargo.gltf"))

      budget_path = File.join(dir, "facet_budgets.json")
      File.write(budget_path, <<-JSON)
        {
          "defaults": {
            "max_triangles": 1000,
            "max_draw_calls": 10
          },
          "rules": [
            {
              "match": "**/hero.glb",
              "max_triangles": 1,
              "max_draw_calls": 10
            }
          ]
        }
        JSON

      geode_path = File.join(dir, "geode.yml")
      File.write(geode_path, <<-YAML)
        version: 1
        target: godot4
        source_root: ./raw
        res_root: ./game
        imports:
          facet_budgets:
            - ./facet_budgets.json
        pipelines:
          - name: models
            provider: facet.3d
            source: models
            output: assets/models
            budgets:
              max_draw_calls: 20
        YAML

      cfg = Geode.load_manifest(geode_path)
      ctx = Geode::Core::BuildContext.new(cfg, geode_path)
      registry = Geode.default_registry
      target = Geode::Targets.resolve(cfg.target)
      cache = Geode::Engine::CacheStore.new(ctx.cache_dir)
      plan = Geode::Engine::Planner.plan(ctx, registry)
      Geode::Engine::Executor.run(plan, ctx, registry, target, cache)

      provider = registry.fetch("facet.3d")
      units = plan.all_units
      units.size.should eq(2)

      hero_unit = units.find!(&.id.ends_with?("hero.gltf"))
      cargo_unit = units.find!(&.id.ends_with?("cargo.gltf"))

      hero_diags = provider.check(hero_unit, ctx)
      hero_diags.any? { |diag| diag.rule == "facet.BUDGET_MAX_TRIANGLES" }.should be_true
      provider.check(cargo_unit, ctx).should be_empty

      # Explicit pipeline budget max_triangles overrides the imported rule.
      override_path = File.join(dir, "geode_override.yml")
      File.write(override_path, <<-YAML)
        version: 1
        target: godot4
        source_root: ./raw
        res_root: ./game
        imports:
          facet_budgets:
            - ./facet_budgets.json
        pipelines:
          - name: models
            provider: facet.3d
            source: models
            output: assets/models
            budgets:
              max_triangles: 100
        YAML

      cfg_override = Geode.load_manifest(override_path)
      ctx_override = Geode::Core::BuildContext.new(cfg_override, override_path)
      plan_override = Geode::Engine::Planner.plan(ctx_override, registry)
      hero_override = plan_override.all_units.find!(&.id.ends_with?("hero.gltf"))
      provider.check(hero_override, ctx_override).should be_empty
    end
  end

  it "allows imported facet_pipeline.json path rules to override defaults in the same config" do
    with_temp_dir do |dir|
      models_src = File.join(dir, "raw", "models")
      res_dir = File.join(dir, "game")
      FileUtils.mkdir_p(models_src)
      FileUtils.mkdir_p(res_dir)
      File.write(File.join(res_dir, "project.godot"), "config_version=5\n")

      write_grid_gltf(File.join(models_src, "small.gltf"))
      write_grid_gltf(File.join(models_src, "hero_lod.gltf"))

      pipe_cfg = File.join(dir, "facet_pipeline.json")
      File.write(pipe_cfg, <<-JSON)
        {
          "defaults": {
            "weld": true,
            "simplify_ratio": 0.5
          },
          "rules": [
            {
              "match": "**/hero_*",
              "simplify_ratio": 0.25
            }
          ]
        }
        JSON

      geode_path = File.join(dir, "geode.yml")
      File.write(geode_path, <<-YAML)
        version: 1
        target: godot4
        source_root: ./raw
        res_root: ./game
        imports:
          facet_pipelines:
            - ./facet_pipeline.json
        pipelines:
          - name: models
            provider: facet.3d
            source: models
            output: assets/models
        YAML

      cfg = Geode.load_manifest(geode_path)
      ctx = Geode::Core::BuildContext.new(cfg, geode_path)
      registry = Geode.default_registry
      target = Geode::Targets.resolve(cfg.target)
      cache = Geode::Engine::CacheStore.new(ctx.cache_dir)
      plan = Geode::Engine::Planner.plan(ctx, registry)
      Geode::Engine::Executor.run(plan, ctx, registry, target, cache)

      small_insp = Facet.inspect(File.join(res_dir, "assets", "models", "small.glb"))
      hero_insp = Facet.inspect(File.join(res_dir, "assets", "models", "hero_lod.glb"))
      (hero_insp.triangles < small_insp.triangles).should be_true
    end
  end

  it "imports new luster.yml and chime.yml options and budgets" do
    with_temp_dir do |dir|
      FileUtils.mkdir_p(File.join(dir, "raw", "tex"))
      FileUtils.mkdir_p(File.join(dir, "raw", "sfx"))

      File.write(File.join(dir, "luster.yml"), <<-YAML)
        version: 1
        check:
          sky_max_size: 1024
        defaults:
          height_to_normal: true
          height_filter: scharr
          height_strength: 2.5
          height_wrap: true
          toksvig: true
          toksvig_strength: 1.4
          ktx2_rdo: false
          png_compression: fast
          sky_max_size: 512
          sky_exposure: 1.25
          sky_tonemap: aces
          sky_format: png
          sky_layout: equirect
          sky_face_size: 128
        sets:
          - name: rock_pbr
            source: ./raw/tex
            output: ./dist/tex
        YAML

      File.write(File.join(dir, "chime.yml"), <<-YAML)
        version: 1
        defaults:
          mp3_quality: 2
          opus_profile: voip
          start_sec: 0.25
          duration_sec: 1.5
          snap_zero_crossing: true
          snap_window_ms: 15.0
          skip_crossfade_if_looped: true
          respect_chime_tags: true
          write_chime_tags: false
          loop_globs: ["*_loop.*"]
          non_loop_globs: ["*_oneshot.*"]
          budgets:
            max_loop_seam_rms_db: -28.0
            non_loop_globs: ["*_oneshot.*"]
        sets:
          - name: voice_fx
            source: ./raw/sfx
            output: ./dist/sfx
          - name: voice_end
            source: ./raw/sfx
            output: ./dist/sfx_end
            duration_sec: null
            end_sec: 1.75
        YAML

      geode_path = File.join(dir, "geode.yml")
      File.write(geode_path, <<-YAML)
        version: 1
        target: generic
        source_root: ./raw
        res_root: ./dist
        imports:
          luster_manifests:
            - ./luster.yml
          chime_manifests:
            - ./chime.yml
        pipelines: []
        YAML

      cfg = Geode.load_manifest(geode_path)
      Geode::Manifest::Loader.audit(cfg, Geode.default_registry, geode_path).should be_empty

      luster_pipe = cfg.pipelines.find! { |entry| entry.name == "rock_pbr" }
      luster_pipe.option_bool("height_to_normal").should be_true
      luster_pipe.option_string("height_filter").should eq("scharr")
      luster_pipe.option_float("height_strength").should eq(2.5)
      luster_pipe.option_bool("height_wrap").should be_true
      luster_pipe.option_bool("toksvig").should be_true
      luster_pipe.option_float("toksvig_strength").not_nil!.should be_close(1.4, 1e-6)
      luster_pipe.option_bool("ktx2_rdo").should be_false
      luster_pipe.option_string("png_compression").should eq("fast")
      luster_pipe.option_int("sky_max_size").should eq(512)
      luster_pipe.option_float("sky_exposure").should eq(1.25)
      luster_pipe.option_string("sky_tonemap").should eq("aces")
      luster_pipe.option_string("sky_format").should eq("png")
      luster_pipe.option_string("sky_layout").should eq("equirect")
      luster_pipe.option_int("sky_face_size").should eq(128)
      luster_pipe.budget_int("sky_max_size").should eq(1024)

      chime_pipe = cfg.pipelines.find! { |entry| entry.name == "voice_fx" }
      chime_pipe.option_int("mp3_quality").should eq(2)
      chime_pipe.option_string("opus_profile").should eq("voip")
      chime_pipe.option_float("start_sec").should eq(0.25)
      chime_pipe.option_float("duration_sec").should eq(1.5)
      chime_pipe.option_bool("snap_zero_crossing").should be_true
      chime_pipe.option_float("snap_window_ms").should eq(15.0)
      chime_pipe.option_bool("skip_crossfade_if_looped").should be_true
      chime_pipe.option_bool("respect_chime_tags").should be_true
      chime_pipe.option_bool("write_chime_tags").should be_false
      chime_pipe.option_string_array("loop_globs").should eq(["*_loop.*"])
      chime_pipe.option_string_array("non_loop_globs").should eq(["*_oneshot.*"])
      chime_pipe.budget_float("max_loop_seam_rms_db").should eq(-28.0)
      chime_pipe.budget_string_array("non_loop_globs").should eq(["*_oneshot.*"])

      chime_end = cfg.pipelines.find! { |entry| entry.name == "voice_end" }
      chime_end.option_float("end_sec").should eq(1.75)
    end
  end
end
