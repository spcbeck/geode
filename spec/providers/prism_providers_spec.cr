require "../spec_helper"

describe "Prism providers (prism.bake, prism.atmo, prism.shader)" do
  it "bakes 2D/3D procedural textures, precomputes atmosphere LUTs, preserves Godot 4 .import rules, and cooks dependent shaders" do
    with_temp_dir do |dir|
      File.write(File.join(dir, "project.godot"), "config_version=5\n")

      bake_src = File.join(dir, "src", "bakes")
      atmo_src = File.join(dir, "src", "atmo")
      shader_src = File.join(dir, "src", "shaders")
      FileUtils.mkdir_p(bake_src)
      FileUtils.mkdir_p(atmo_src)
      FileUtils.mkdir_p(File.join(shader_src, "include"))

      File.write(File.join(bake_src, "pack.prism.yml"), <<-YAML)
        textures:
          - name: vfx_noise
            preset: vfx_noise
            dimensions: [16, 16]
          - name: nebula_volume
            preset: nebula_volume
            dimensions: [8, 8, 8]
            slice_layout: [4, 2]
        YAML

      File.write(File.join(atmo_src, "earth.atmo.yml"), <<-YAML)
        name: earth
        preset: earthlike
        format: hdr
        transmittance_size: [16, 8]
        multiscatter_size: [4, 4]
        emit_gdshaderinc: true
        YAML

      File.write(File.join(shader_src, "include", "shared.gdshaderinc"), <<-GD)
        float shared_scale() {
          return 1.0;
        }
        GD

      File.write(File.join(shader_src, "nebula.gdshader"), <<-GD)
        shader_type spatial;
        #include "earth_atmo.gdshaderinc"
        #include "shared.gdshaderinc"

        uniform bool use_baked_vol_tex = false;
        uniform sampler3D nebula_vol_tex;

        float dead_fallback(vec3 p) {
        \treturn fract(sin(dot(p, vec3(12.9, 78.2, 37.7))) * 43758.5);
        }

        void fragment() {
        \tconst int STEPS = 18;
        \tfloat d = use_baked_vol_tex
        \t\t? texture(nebula_vol_tex, vec3(UV, 0.5)).r
        \t\t: dead_fallback(vec3(UV, 1.0));
        \tfloat rp = PRISM_ATMO_PLANET_RADIUS_KM * shared_scale();
        \tALBEDO = vec3(d * rp / float(STEPS));
        }
        GD

      manifest_path = File.join(dir, "geode.yml")
      File.write(manifest_path, <<-YAML)
        version: 1
        target: godot4
        source_root: ./src
        res_root: .
        cache_dir: .geode-cache

        pipelines:
          - name: baked_textures
            provider: prism.bake
            source: bakes
            output: assets/baked
            budgets:
              require_pot: true
              max_size: 1024

          - name: planet_atmo
            provider: prism.atmo
            source: atmo
            output: assets/atmo
            options:
              include_output_dir: assets/shaders/include

          - name: cooked_shaders
            provider: prism.shader
            depends_on: [baked_textures, planet_atmo]
            source: shaders
            output: assets/shaders
            options:
              include_paths: [assets/shaders/include, src/shaders/include]
              defines:
                STEPS: 10
              specialize_uniforms:
                use_baked_vol_tex: true
            budgets:
              max_instance_uniforms: 12
              forbid_runtime_baked_branch: true

        godot:
          enforce_imports_on_build: true
          strict_imports: true
        YAML

      config = Geode.load_manifest(manifest_path)
      ctx = Geode::Core::BuildContext.new(config, manifest_path, jobs: 2)
      registry = Geode.default_registry
      target = Geode::Targets.resolve(config.target)
      cache = Geode::Engine::CacheStore.new(ctx.cache_dir)

      plan = Geode::Engine::Planner.plan(ctx, registry)
      plan.waves.size.should eq(2)
      report = Geode::Engine::Executor.run(plan, ctx, registry, target, cache)
      report.failed_units.should eq(0)
      report.cooked_units.should eq(3)

      # 3D slice-sheet .import and HDR LUT .import must remain intact after Godot4 post_build
      nebula_imp = File.read(File.join(dir, "assets", "baked", "nebula_volume.png.import"))
      nebula_imp.should contain("importer=\"3d_texture\"")
      nebula_imp.should contain("slices/horizontal=4")

      tr_imp = File.read(File.join(dir, "assets", "atmo", "earth_transmittance.hdr.import"))
      tr_imp.should contain("compress/mode=0")

      cooked_shader = File.read(File.join(dir, "assets", "shaders", "nebula.gdshader"))
      cooked_shader.should contain("PRISM_ATMO_PLANET_RADIUS_KM")
      cooked_shader.should contain("const int STEPS = 10;")
      cooked_shader.should_not contain("use_baked_vol_tex")
      cooked_shader.should_not contain("dead_fallback")

      # Check & inspect pass cleanly
      check_report = Geode::Reporting::Checker.run(plan, ctx, registry, target)
      check_report.passed?.should be_true
      check_report.error_count.should eq(0)

      snapshot = Geode::Reporting::Inspector.run(plan, ctx, registry)
      snapshot.assets.any? { |rec| rec.category == "shader" && rec.pipeline == "cooked_shaders" }.should be_true
      snapshot.assets.any? { |rec| rec.category == "texture" && rec.pipeline == "planet_atmo" && rec.format == "rgba16f" }.should be_true

      # Modifying included helper invalidates shader cache on next build while Wave 1 stays cached
      File.write(File.join(shader_src, "include", "shared.gdshaderinc"), <<-GD)
        float shared_scale() {
          return 2.5;
        }
        GD
      plan2 = Geode::Engine::Planner.plan(ctx, registry)
      report2 = Geode::Engine::Executor.run(plan2, ctx, registry, target, cache)
      report2.cooked_units.should eq(1)
      report2.cached_units.should eq(2)
      File.read(File.join(dir, "assets", "shaders", "nebula.gdshader")).should contain("return 2.5;")
    end
  end

  it "audits cross-file duplicate shader helpers and preserves source shaders in passthrough check mode" do
    with_temp_dir do |dir|
      File.write(File.join(dir, "project.godot"), "config_version=5\n")
      shader_dir = File.join(dir, "shaders")
      FileUtils.mkdir_p(shader_dir)

      dup_fn = <<-GD
        float shared_noise(vec2 p) {
        \treturn fract(sin(dot(p, vec2(12.9898, 78.233))) * 43758.5453);
        }
        GD

      src_a = <<-GD
        shader_type spatial;
        // comment stays intact in passthrough mode
        uniform bool use_baked_vfx_tex = false;
        #{dup_fn}
        void fragment() {
        \tALBEDO = vec3(shared_noise(UV));
        }
        GD
      src_b = <<-GD
        shader_type spatial;
        #{dup_fn.gsub("shared_noise", "copied_noise")}
        void fragment() {
        \tALBEDO = vec3(copied_noise(UV));
        }
        GD

      File.write(File.join(shader_dir, "a.gdshader"), src_a)
      File.write(File.join(shader_dir, "b.gdshader"), src_b)

      manifest_path = File.join(dir, "geode.yml")
      File.write(manifest_path, <<-YAML)
        version: 1
        target: godot4
        source_root: .
        res_root: .
        cache_dir: .geode-cache

        pipelines:
          - name: shaders_audit
            provider: prism.shader
            source: shaders
            output: shaders
            budgets:
              forbid_runtime_baked_branch: true
              forbid_duplicate_helpers: true
        YAML

      config = Geode.load_manifest(manifest_path)
      ctx = Geode::Core::BuildContext.new(config, manifest_path, jobs: 2)
      registry = Geode.default_registry
      target = Geode::Targets.resolve(config.target)
      cache = Geode::Engine::CacheStore.new(ctx.cache_dir)

      plan = Geode::Engine::Planner.plan(ctx, registry)
      Geode::Engine::Executor.run(plan, ctx, registry, target, cache)

      # In-place passthrough leaves original shader file untouched
      File.read(File.join(shader_dir, "a.gdshader")).should eq(src_a)

      report = Geode::Reporting::Checker.run(plan, ctx, registry, target)
      report.passed?.should be_false
      rules = report.diagnostics.map(&.rule)
      rules.should contain("shader.runtime_baked_branch")
      rules.should contain("shader.duplicate_helper")
    end
  end
end
