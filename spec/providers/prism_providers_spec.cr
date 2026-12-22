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

  it "runs a 3-wave prism.bake -> prism.vol -> prism.shader DAG with Godot 4 .import preservation and upstream invalidation" do
    with_temp_dir do |dir|
      File.write(File.join(dir, "project.godot"), "config_version=5\n")

      bake_src = File.join(dir, "src", "bakes")
      vol_src = File.join(dir, "src", "volumes")
      shader_src = File.join(dir, "src", "shaders")
      FileUtils.mkdir_p(bake_src)
      FileUtils.mkdir_p(vol_src)
      FileUtils.mkdir_p(shader_src)

      File.write(File.join(bake_src, "pack.prism.yml"), <<-YAML)
        textures:
          - name: nebula_volume
            preset: nebula_volume
            dimensions: [8, 8, 8]
            slice_layout: [4, 2]
        YAML

      File.write(File.join(vol_src, "nebula_lighting.vol.yml"), <<-YAML)
        name: nebula_lighting
        source_volume: assets/baked/nebula_volume.png
        source_dimensions: [8, 8, 8]
        source_slice_layout: [4, 2]
        output_dimensions: [4, 4, 4]
        mode: six_axis
        march_steps: 6
        ao_rays: 8
        ao_steps: 4
        emit_scatter_lut: true
        emit_gdshaderinc: true
        YAML

      File.write(File.join(shader_src, "vol_nebula.gdshader"), <<-GD)
        shader_type spatial;
        #include "nebula_lighting_vol.gdshaderinc"
        uniform sampler3D nebula_occ_pos_tex;
        uniform sampler3D nebula_occ_neg_tex;
        uniform sampler2D nebula_scatter_lut;
        void fragment() {
        \tvec4 l = prism_vol_sample_six_axis(nebula_occ_pos_tex, nebula_occ_neg_tex, vec3(UV, 0.5), normalize(vec3(0.4, 0.6, 0.2)));
        \tvec3 s = prism_vol_sample_scatter_lut(nebula_scatter_lut, 0.5, 1.0);
        \tALBEDO = l.rgb * s;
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

          - name: vol_lighting
            provider: prism.vol
            depends_on: [baked_textures]
            source: volumes
            output: assets/volumes
            options:
              include_output_dir: assets/shaders/include

          - name: cooked_shaders
            provider: prism.shader
            depends_on: [baked_textures, vol_lighting]
            source: shaders
            output: assets/shaders
            options:
              include_paths: [assets/shaders/include]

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
      plan.waves.size.should eq(3)
      report = Geode::Engine::Executor.run(plan, ctx, registry, target, cache)
      report.failed_units.should eq(0)
      report.cooked_units.should eq(3)

      occ_pos_imp = File.read(File.join(dir, "assets", "volumes", "nebula_lighting_occ_pos.png.import"))
      occ_pos_imp.should contain("importer=\"3d_texture\"")
      lut_imp = File.read(File.join(dir, "assets", "volumes", "nebula_lighting_scatter_lut.png.import"))
      lut_imp.should contain("compress/mode=0")
      lut_imp.should contain("mipmaps/generate=false")

      cooked = File.read(File.join(dir, "assets", "shaders", "vol_nebula.gdshader"))
      cooked.should contain("prism_vol_sample_six_axis")
      cooked.should contain("prism_vol_sample_scatter_lut")

      check_report = Geode::Reporting::Checker.run(plan, ctx, registry, target)
      check_report.passed?.should be_true
      check_report.error_count.should eq(0)

      snapshot = Geode::Reporting::Inspector.run(plan, ctx, registry)
      vol_recs = snapshot.assets.select { |rec| rec.pipeline == "vol_lighting" }
      vol_recs.size.should eq(4) # occ_pos, occ_neg, scatter_lut, .gdshaderinc
    end
  end

  it "runs prism.lut and prism.ibl -> prism.shader DAG with headless Godot shader validation and lossless .import rules" do
    godot_bin = Prism::Shader::GodotValidator.resolve_godot_bin
    with_temp_dir do |dir|
      File.write(File.join(dir, "project.godot"), "config_version=5\nconfig/name=\"PrismDagTest\"\n")

      lut_src = File.join(dir, "src", "luts")
      ibl_src = File.join(dir, "src", "ibl")
      shader_src = File.join(dir, "src", "shaders")
      FileUtils.mkdir_p(lut_src)
      FileUtils.mkdir_p(ibl_src)
      FileUtils.mkdir_p(shader_src)

      File.write(File.join(lut_src, "grades.lut.yml"), <<-YAML)
        size: 8
        layout: 3d_strip
        luts:
          - name: deep_space_grade
            preset: deep_space_cinema
        YAML

      File.write(File.join(ibl_src, "sector_sky.ibl.yml"), <<-YAML)
        name: sector_sky
        preset: deep_space
        source_size: [32, 16]
        irradiance_size: [16, 8]
        radiance_size: [32, 16]
        radiance_samples: 8
        brdf_size: 16
        brdf_samples: 8
        format: hdr
        emit_brdf_lut: true
        emit_gdshaderinc: true
        YAML

      File.write(File.join(shader_src, "sky_test.gdshader"), <<-GD)
        shader_type sky;
        #include "sector_sky_ibl.gdshaderinc"
        uniform sampler2D offline_ibl_irradiance;
        uniform sampler2D offline_ibl_radiance;
        void sky() {
        \tvec3 irr = prism_ibl_sample_irradiance(offline_ibl_irradiance, EYEDIR);
        \tvec3 rad = prism_ibl_sample_radiance(offline_ibl_radiance, EYEDIR, 0.3, 4.0);
        \tCOLOR = mix(irr, rad, 0.5);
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
          - name: sector_luts
            provider: prism.lut
            source: luts
            output: assets/luts

          - name: sector_ibl
            provider: prism.ibl
            source: ibl
            output: assets/ibl
            options:
              include_output_dir: assets/shaders/include

          - name: sky_shaders
            provider: prism.shader
            depends_on: [sector_ibl]
            source: shaders
            output: assets/shaders
            options:
              include_paths: [assets/shaders/include]
            budgets:
              validate_godot: #{godot_bin ? "true" : "false"}

        godot:
          enforce_imports_on_build: true
          strict_imports: true
        YAML

      config = Geode.load_manifest(manifest_path)
      ctx = Geode::Core::BuildContext.new(config, manifest_path, jobs: 2)
      registry = Geode.default_registry
      target = Geode::Targets.resolve(config.target)
      cache = Geode::Engine::CacheStore.new(ctx.cache_dir)

      plan = Geode::Engine::Planner.plan(ctx, registry, defer_dependent_waves: true)
      report = Geode::Engine::Executor.run(plan, ctx, registry, target, cache)
      report.failed_units.should eq(0)
      report.cooked_units.should eq(3)

      lut_imp = File.read(File.join(dir, "assets", "luts", "deep_space_grade.png.import"))
      lut_imp.should contain("importer=\"3d_texture\"")
      lut_imp.should contain("compress/mode=0")
      lut_imp.should contain("mipmaps/generate=false")

      irr_imp = File.read(File.join(dir, "assets", "ibl", "sector_sky_irradiance.hdr.import"))
      irr_imp.should contain("compress/mode=0")
      irr_imp.should contain("mipmaps/generate=false")

      rad_imp = File.read(File.join(dir, "assets", "ibl", "sector_sky_radiance.hdr.import"))
      rad_imp.should contain("compress/mode=0")
      rad_imp.should contain("mipmaps/generate=true")

      cooked = File.read(File.join(dir, "assets", "shaders", "sky_test.gdshader"))
      cooked.should contain("PRISM_IBL_SH[9]")
      cooked.should contain("prism_ibl_sample_radiance")

      check_report = Geode::Reporting::Checker.run(plan, ctx, registry, target)
      check_report.passed?.should be_true
      check_report.error_count.should eq(0)

      snapshot = Geode::Reporting::Inspector.run(plan, ctx, registry)
      snapshot.assets.any? { |rec| rec.pipeline == "sector_luts" && rec.category == "texture" }.should be_true
      ibl_recs = snapshot.assets.select { |rec| rec.pipeline == "sector_ibl" }
      ibl_recs.size.should eq(4) # irradiance, radiance, brdf_lut, .gdshaderinc
    end
  end

  it "resolves nested relative source_sky in PrismIbl, invalidates Prism fingerprints on staging toggle, and caches .import sidecars" do
    with_temp_dir do |dir|
      ibl_src = File.join(dir, "src", "ibl")
      skies_sub = File.join(ibl_src, "skies")
      FileUtils.mkdir_p(skies_sub)

      # Write a small HDR equirectangular sky in a subdirectory relative to recipe
      sky_img = Luster::Image.new(16, 8, Luster::ColorSpace::HDR)
      8.times do |y|
        16.times do |x|
          sky_img.set_pixel(x, y, 2.0_f32, 1.0_f32, 0.5_f32, 1.0_f32)
        end
      end
      sky_hdr_path = File.join(skies_sub, "nebula.hdr")
      File.open(sky_hdr_path, "wb", &.write(Luster::Codec.encode(sky_img, Luster::Format::HDR)))

      File.write(File.join(ibl_src, "sector_sky.ibl.yml"), <<-YAML)
        name: sector_sky
        source_sky: skies/nebula.hdr
        irradiance_size: [16, 8]
        radiance_size: [32, 16]
        radiance_samples: 4
        brdf_size: 16
        brdf_samples: 4
        format: hdr
        emit_brdf_lut: false
        emit_gdshaderinc: false
        YAML

      manifest_path = File.join(dir, "geode.yml")
      File.write(manifest_path, <<-YAML)
        version: 1
        target: godot4
        source_root: ./src
        res_root: ./game
        cache_dir: .geode-cache
        pipelines:
          - name: sector_ibl
            provider: prism.ibl
            source: ibl
            output: assets/ibl
        YAML

      config = Geode.load_manifest(manifest_path)
      ctx = Geode::Core::BuildContext.new(config, manifest_path, jobs: 1)
      registry = Geode.default_registry
      target = Geode::Targets.resolve(config.target)
      cache = Geode::Engine::CacheStore.new(ctx.cache_dir)
      provider = Geode::Providers::PrismIbl.new

      plan = Geode::Engine::Planner.plan(ctx, registry)
      fp_res = provider.fingerprint(plan.waves[0].units[0], ctx)

      report = Geode::Engine::Executor.run(plan, ctx, registry, target, cache)
      report.failed_units.should eq(0)
      report.cooked_units.should eq(1)

      irr_imp = File.join(dir, "game", "assets", "ibl", "sector_sky_irradiance.hdr.import")
      File.file?(irr_imp).should be_true

      # Delete generated .import and verify cache restore brings back BOTH texture and .import sidecar
      File.delete(irr_imp)
      report2 = Geode::Engine::Executor.run(plan, ctx, registry, target, cache)
      report2.cached_units.should eq(1)
      File.file?(irr_imp).should be_true

      # Switching output to cache:// (staging) changes the fingerprint
      File.write(manifest_path, <<-YAML)
        version: 1
        target: godot4
        source_root: ./src
        res_root: ./game
        cache_dir: .geode-cache
        pipelines:
          - name: sector_ibl
            provider: prism.ibl
            source: ibl
            output: cache://ibl
        YAML
      cfg_staging = Geode.load_manifest(manifest_path)
      ctx_staging = Geode::Core::BuildContext.new(cfg_staging, manifest_path, jobs: 1)
      plan_staging = Geode::Engine::Planner.plan(ctx_staging, registry)
      provider.fingerprint(plan_staging.waves[0].units[0], ctx_staging).should_not eq(fp_res)
    end
  end

  it "enforces require_uniforms and require_global_uniforms with per-file overrides in prism.shader" do
    with_temp_dir do |dir|
      File.write(File.join(dir, "project.godot"), "config_version=5\n")
      shader_dir = File.join(dir, "shaders")
      FileUtils.mkdir_p(shader_dir)

      File.write(File.join(shader_dir, "surface.gdshader"), <<-GD)
        shader_type spatial;
        global uniform vec3 world_origin_offset;
        uniform float wetness = 0.0;
        void fragment() {
        \tALBEDO = world_origin_offset * wetness;
        }
        GD

      File.write(File.join(shader_dir, "ui.gdshader"), <<-GD)
        shader_type canvas_item;
        void fragment() {
        \tCOLOR = vec4(1.0);
        }
        GD

      manifest_path = File.join(dir, "geode.yml")
      File.write(manifest_path, <<-YAML)
        version: 1
        target: godot4
        source_root: .
        res_root: .
        cache_dir: .geode-cache

        pipelines:
          - name: shader_contracts
            provider: prism.shader
            source: shaders
            output: shaders
            overrides:
              - match: "surface.gdshader"
                budgets:
                  require_uniforms: [wetness]
                  require_global_uniforms: [world_origin_offset]
        YAML

      config = Geode.load_manifest(manifest_path)
      ctx = Geode::Core::BuildContext.new(config, manifest_path, jobs: 2)
      registry = Geode.default_registry
      target = Geode::Targets.resolve(config.target)

      plan = Geode::Engine::Planner.plan(ctx, registry)
      ok_report = Geode::Reporting::Checker.run(plan, ctx, registry, target)
      ok_report.passed?.should be_true

      snapshot = Geode::Reporting::Inspector.run(plan, ctx, registry)
      surf = snapshot.assets.find!(&.logical_path.ends_with?("surface.gdshader"))
      surf.meta["global_uniform_names"]?.should eq("world_origin_offset")
      surf.meta["global_uniforms"]?.should eq("1")

      # Requiring a non-global uniform as global fails only that shader
      File.write(manifest_path, <<-YAML)
        version: 1
        target: godot4
        source_root: .
        res_root: .
        cache_dir: .geode-cache

        pipelines:
          - name: shader_contracts
            provider: prism.shader
            source: shaders
            output: shaders
            overrides:
              - match: "surface.gdshader"
                budgets:
                  require_global_uniforms: [wetness]
        YAML

      cfg_fail = Geode.load_manifest(manifest_path)
      ctx_fail = Geode::Core::BuildContext.new(cfg_fail, manifest_path, jobs: 2)
      plan_fail = Geode::Engine::Planner.plan(ctx_fail, registry)
      fail_report = Geode::Reporting::Checker.run(plan_fail, ctx_fail, registry, target)
      fail_report.passed?.should be_false
      fail_report.diagnostics.map(&.rule).should contain("shader.missing_global_uniform")
    end
  end

  it "bridges prism.ibl sky cubemap output through cache:// into luster.sky with face_size downscaling" do
    with_temp_dir do |dir|
      File.write(File.join(dir, "project.godot"), "config_version=5\n")
      ibl_src = File.join(dir, "src", "ibl")
      FileUtils.mkdir_p(ibl_src)

      File.write(File.join(ibl_src, "campaign.ibl.yml"), <<-YAML)
        name: campaign
        preset: deep_space
        source_size: [32, 16]
        irradiance_size: [16, 8]
        radiance_size: [32, 16]
        radiance_samples: 4
        emit_brdf_lut: false
        emit_gdshaderinc: false
        emit_sky_cubemap: true
        sky_face_size: 32
        sky_mips: true
        YAML

      manifest_path = File.join(dir, "geode.yml")
      File.write(manifest_path, <<-YAML)
        version: 1
        target: godot4
        source_root: ./src
        res_root: ./game
        cache_dir: .geode-cache

        pipelines:
          - name: campaign_ibl_stage
            provider: prism.ibl
            source: ibl
            output: cache://sky_stage
            options:
              emit_sky_cubemap: true
              sky_face_size: 32
              sky_mips: true

          - name: campaign_sky_mobile
            provider: luster.sky
            depends_on: [campaign_ibl_stage]
            source: cache://sky_stage
            match: ["*_sky.ktx2"]
            output: assets/skies
            options:
              to: cubemap
              format: ktx2
              face_size: 16
              mips: true
        YAML

      config = Geode.load_manifest(manifest_path)
      ctx = Geode::Core::BuildContext.new(config, manifest_path, jobs: 2)
      registry = Geode.default_registry
      target = Geode::Targets.resolve(config.target)
      cache = Geode::Engine::CacheStore.new(ctx.cache_dir)

      plan = Geode::Engine::Planner.plan(ctx, registry, defer_dependent_waves: true)
      report = Geode::Engine::Executor.run(plan, ctx, registry, target, cache)
      report.failed_units.should eq(0)

      mobile_sky = File.join(dir, "game", "assets", "skies", "campaign_sky.ktx2")
      File.file?(mobile_sky).should be_true
      info = Luster.inspect_file(mobile_sky)
      info.width.should eq(16)
      info.height.should eq(16)
      info.face_count.should eq(6)
      info.mip_levels.should eq(5)
    end
  end

  it "voxelizes a crystalline.geo mesh staged in cache:// via prism.vol" do
    with_temp_dir do |dir|
      File.write(File.join(dir, "project.godot"), "config_version=5\n")
      geo_src = File.join(dir, "src", "geo")
      vol_src = File.join(dir, "src", "volumes")
      FileUtils.mkdir_p(geo_src)
      FileUtils.mkdir_p(vol_src)

      File.write(File.join(geo_src, "tower.cryst.yml"), Crystalline.starter_recipe_yaml("truss"))
      File.write(File.join(vol_src, "tower_occ.vol.yml"), <<-YAML)
        name: tower_occ
        source_mesh: cache://geo_stage/tower.glb
        output_dimensions: [8, 8, 8]
        mode: six_axis
        march_steps: 6
        ao_rays: 8
        ao_steps: 4
        emit_gdshaderinc: true
        YAML

      manifest_path = File.join(dir, "geode.yml")
      File.write(manifest_path, <<-YAML)
        version: 1
        target: godot4
        source_root: ./src
        res_root: ./game
        cache_dir: .geode-cache

        pipelines:
          - name: geo_stage
            provider: crystalline.geo
            source: geo
            output: cache://geo_stage

          - name: tower_vol
            provider: prism.vol
            depends_on: [geo_stage]
            source: volumes
            output: assets/volumes
            options:
              voxel_padding: 0.08
        YAML

      config = Geode.load_manifest(manifest_path)
      ctx = Geode::Core::BuildContext.new(config, manifest_path, jobs: 2)
      registry = Geode.default_registry
      target = Geode::Targets.resolve(config.target)
      cache = Geode::Engine::CacheStore.new(ctx.cache_dir)

      plan = Geode::Engine::Planner.plan(ctx, registry, defer_dependent_waves: true)
      report = Geode::Engine::Executor.run(plan, ctx, registry, target, cache)
      report.failed_units.should eq(0)

      inc_path = File.join(dir, "game", "assets", "volumes", "tower_occ_vol.gdshaderinc")
      File.file?(inc_path).should be_true
      inc = File.read(inc_path)
      inc.should contain("PRISM_VOL_BOUNDS_MIN")
      inc.should contain("prism_vol_world_to_uvw")
    end
  end

  it "preserves prism.bake recipe normal_map and supports normal_map and prism.ibl sky_format overrides" do
    with_temp_dir do |dir|
      raw_dir = File.join(dir, "raw")
      bake_dir = File.join(raw_dir, "bake")
      ibl_dir = File.join(raw_dir, "ibl")
      res_dir = File.join(dir, "dist")
      FileUtils.mkdir_p(bake_dir)
      FileUtils.mkdir_p(ibl_dir)
      FileUtils.mkdir_p(res_dir)

      File.write(File.join(bake_dir, "rock.prism.yml"), <<-YAML)
        name: rock_n
        dimensions: [16, 16]
        format: png
        normal_map: true
        emit_godot_import: true
        channels:
          r:
            generator: perlin2
            period: 4.0
        YAML

      File.write(File.join(ibl_dir, "space.ibl.yml"), <<-YAML)
        name: space
        preset: deep_space
        source_width: 32
        source_height: 16
        irradiance_width: 16
        irradiance_height: 8
        radiance_width: 32
        radiance_height: 16
        radiance_samples: 4
        emit_sky_cubemap: true
        sky_face_size: 16
        sky_mips: false
        sky_format: ktx2
        YAML

      manifest_path = File.join(dir, "geode.yml")
      File.write(manifest_path, <<-YAML)
        version: 1
        target: generic
        source_root: ./raw
        res_root: ./dist
        pipelines:
          - name: bakes
            provider: prism.bake
            source: bake
            output: textures/bake
          - name: bakes_flat
            provider: prism.bake
            source: bake
            output: textures/bake_flat
            options:
              normal_map: false
          - name: ibl_dds
            provider: prism.ibl
            source: ibl
            output: env
            options:
              sky_format: dds
        YAML

      cfg = Geode.load_manifest(manifest_path)
      ctx = Geode::Core::BuildContext.new(cfg, manifest_path)
      bake_prov = Geode::Providers::PrismBake.new
      ibl_prov = Geode::Providers::PrismIbl.new

      bake_unit = bake_prov.discover(cfg.pipelines[0], ctx)[0]
      bake_prov.cook(bake_unit, ctx)
      norm_imp = File.read(File.join(res_dir, "textures", "bake", "rock_n.png.import"))
      norm_imp.should contain("compress/normal_map=1")

      flat_unit = bake_prov.discover(cfg.pipelines[1], ctx)[0]
      bake_prov.cook(flat_unit, ctx)
      flat_imp = File.read(File.join(res_dir, "textures", "bake_flat", "rock_n.png.import"))
      flat_imp.should contain("compress/normal_map=0")

      ibl_unit = ibl_prov.discover(cfg.pipelines[2], ctx)[0]
      ibl_unit.expected_outputs.any?(&.ends_with?(".dds")).should be_true
      ibl_prov.cook(ibl_unit, ctx)
      File.file?(File.join(res_dir, "env", "space_sky.dds")).should be_true
    end
  end
end
