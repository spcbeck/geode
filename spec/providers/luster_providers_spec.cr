require "../spec_helper"

describe Geode::Providers::LusterPBR do
  it "discovers, cooks, checks, and inspects PBR texture sets into Godot 4 outputs" do
    with_temp_dir do |dir|
      tex_dir = File.join(dir, "raw", "hull")
      res_dir = File.join(dir, "game")
      FileUtils.mkdir_p(tex_dir)
      FileUtils.mkdir_p(res_dir)
      File.write(File.join(res_dir, "project.godot"), "config_version=5\n")

      write_solid_png(File.join(tex_dir, "hull_albedo.png"), 4, 4, 0.8_f32, 0.2_f32, 0.1_f32)
      write_solid_png(File.join(tex_dir, "hull_normal.png"), 4, 4, 0.5_f32, 0.5_f32, 1.0_f32, color_space: Luster::ColorSpace::Linear)
      write_solid_png(File.join(tex_dir, "hull_roughness.png"), 4, 4, 0.6_f32, 0.6_f32, 0.6_f32, color_space: Luster::ColorSpace::Linear)
      write_solid_png(File.join(tex_dir, "hull_metallic.png"), 4, 4, 0.9_f32, 0.9_f32, 0.9_f32, color_space: Luster::ColorSpace::Linear)

      manifest_path = File.join(dir, "geode.yml")
      File.write(manifest_path, <<-YAML)
        version: 1
        target: godot4
        source_root: ./raw
        res_root: ./game
        pipelines:
          - name: hull_textures
            provider: luster.pbr
            source: hull
            output: assets/textures/hull
            options:
              max_size: 4
              format: png
              emit_material: true
            budgets:
              max_size: 4
              require_pot: true
        YAML

      cfg = Geode.load_manifest(manifest_path)
      ctx = Geode::Core::BuildContext.new(cfg, manifest_path)
      provider = Geode::Providers::LusterPBR.new

      units = provider.discover(cfg.pipelines[0], ctx)
      units.size.should eq(1)

      outcome = provider.cook(units[0], ctx)
      logicals = outcome.artifacts.map(&.logical_path)
      logicals.should contain("res://assets/textures/hull/hull_albedo.png")
      logicals.should contain("res://assets/textures/hull/hull_orm.png")
      logicals.should contain("res://assets/textures/hull/hull_normal.png")
      logicals.should contain("res://assets/textures/hull/hull.tres")

      provider.check(units[0], ctx).should be_empty

      records = provider.inspect(units[0], ctx)
      records.count { |rec| rec.category == "texture" }.should eq(3)
      records.count { |rec| rec.category == "material" }.should eq(1)
    end
  end

  it "discovers, cooks, checks, and inspects nested Substance Painter sets when recursive is true" do
    with_temp_dir do |dir|
      fighter_dir = File.join(dir, "raw", "textures", "ships", "fighter")
      frigate_dir = File.join(dir, "raw", "textures", "ships", "frigate")
      res_dir = File.join(dir, "game")
      FileUtils.mkdir_p(fighter_dir)
      FileUtils.mkdir_p(frigate_dir)
      FileUtils.mkdir_p(res_dir)
      File.write(File.join(res_dir, "project.godot"), "config_version=5\n")

      # Fighter set using Substance Painter export suffixes (including Normal_DirectX + Mixed_AO)
      write_solid_png(File.join(fighter_dir, "hull_BaseColor.png"), 4, 4, 0.7_f32, 0.3_f32, 0.2_f32)
      write_solid_png(File.join(fighter_dir, "hull_Normal_DirectX.png"), 4, 4, 0.5_f32, 0.9_f32, 0.9_f32, color_space: Luster::ColorSpace::Linear)
      write_solid_png(File.join(fighter_dir, "hull_Mixed_AO.png"), 4, 4, 0.85_f32, 0.85_f32, 0.85_f32, color_space: Luster::ColorSpace::Linear)
      write_solid_png(File.join(fighter_dir, "hull_Roughness.png"), 4, 4, 0.45_f32, 0.45_f32, 0.45_f32, color_space: Luster::ColorSpace::Linear)
      write_solid_png(File.join(fighter_dir, "hull_Metallic.png"), 4, 4, 0.75_f32, 0.75_f32, 0.75_f32, color_space: Luster::ColorSpace::Linear)

      # Frigate set in sibling folder
      write_solid_png(File.join(frigate_dir, "hull_BaseColor.png"), 4, 4, 0.2_f32, 0.4_f32, 0.6_f32)
      write_solid_png(File.join(frigate_dir, "hull_OcclusionRoughnessMetallic.png"), 4, 4, 0.8_f32, 0.5_f32, 0.2_f32, color_space: Luster::ColorSpace::Linear)

      manifest_path = File.join(dir, "geode.yml")
      File.write(manifest_path, <<-YAML)
        version: 1
        target: godot4
        source_root: ./raw
        res_root: ./game
        pipelines:
          - name: ship_textures
            provider: luster.pbr
            source: textures
            output: assets/textures
            options:
              recursive: true
              format: png
              emit_material: true
            budgets:
              max_size: 4
              require_pot: true
        YAML

      cfg = Geode.load_manifest(manifest_path)
      ctx = Geode::Core::BuildContext.new(cfg, manifest_path)
      provider = Geode::Providers::LusterPBR.new

      units = provider.discover(cfg.pipelines[0], ctx)
      units.map(&.id).should eq(["ship_textures:ships/fighter/hull", "ship_textures:ships/frigate/hull"])

      fighter_unit = units[0]
      frigate_unit = units[1]

      fighter_outcome = provider.cook(fighter_unit, ctx)
      fighter_logicals = fighter_outcome.artifacts.map(&.logical_path)
      fighter_logicals.should contain("res://assets/textures/ships/fighter/hull_albedo.png")
      fighter_logicals.should contain("res://assets/textures/ships/fighter/hull_orm.png")
      fighter_logicals.should contain("res://assets/textures/ships/fighter/hull_normal.png")
      fighter_logicals.should contain("res://assets/textures/ships/fighter/hull.tres")

      # Verify DirectX normal was flipped to OpenGL Y+ (0.9 -> ~0.1 < 0.5)
      cooked_nrm = Luster.read(File.join(res_dir, "assets/textures/ships/fighter/hull_normal.png"), color_space: Luster::ColorSpace::Linear)
      cooked_nrm.pixel(2, 2)[1].should be < 0.5_f32

      frigate_outcome = provider.cook(frigate_unit, ctx)
      frigate_logicals = frigate_outcome.artifacts.map(&.logical_path)
      frigate_logicals.should contain("res://assets/textures/ships/frigate/hull_albedo.png")
      frigate_logicals.should contain("res://assets/textures/ships/frigate/hull_orm.png")
      frigate_logicals.should contain("res://assets/textures/ships/frigate/hull.tres")

      provider.check(fighter_unit, ctx).should be_empty
      provider.check(frigate_unit, ctx).should be_empty

      fighter_records = provider.inspect(fighter_unit, ctx)
      fighter_records.count { |rec| rec.category == "texture" }.should eq(3)
      fighter_records.count { |rec| rec.category == "material" }.should eq(1)

      frigate_records = provider.inspect(frigate_unit, ctx)
      frigate_records.count { |rec| rec.category == "texture" }.should eq(2)
      frigate_records.count { |rec| rec.category == "material" }.should eq(1)
    end
  end
end

describe Geode::Providers::LusterSky do
  it "cooks equirectangular HDR into a mipmapped KTX2 cubemap" do
    with_temp_dir do |dir|
      sky_dir = File.join(dir, "raw", "sky")
      FileUtils.mkdir_p(sky_dir)
      write_solid_hdr(File.join(sky_dir, "nebula.hdr"), 16, 8)

      manifest_path = File.join(dir, "geode.yml")
      File.write(manifest_path, <<-YAML)
        version: 1
        target: godot4
        source_root: ./raw
        res_root: ./game
        pipelines:
          - name: skyboxes
            provider: luster.sky
            source: sky
            output: assets/sky
            options:
              to: cubemap
              face_size: 4
              mips: true
              pixel_format: rgba16f
              format: ktx2
        YAML

      cfg = Geode.load_manifest(manifest_path)
      ctx = Geode::Core::BuildContext.new(cfg, manifest_path)
      provider = Geode::Providers::LusterSky.new

      units = provider.discover(cfg.pipelines[0], ctx)
      units.size.should eq(1)

      outcome = provider.cook(units[0], ctx)
      outcome.artifacts.size.should eq(1)
      out_path = outcome.artifacts[0].path
      File.file?(out_path).should be_true

      info = Luster.inspect_file(out_path)
      info.face_count.should eq(6)
      info.mip_levels.should eq(3)
      info.width.should eq(4)

      records = provider.inspect(units[0], ctx)
      records.size.should eq(1)
      records[0].category.should eq("skybox")
    end
  end

  it "cooks shared parent normal maps concurrently without races or corrupted outputs" do
    with_temp_dir do |dir|
      tex_dir = File.join(dir, "raw", "ships")
      res_dir = File.join(dir, "game")
      [tex_dir, res_dir].each { |path| FileUtils.mkdir_p(path) }
      File.write(File.join(res_dir, "project.godot"), "config_version=5\n")

      # Shared bare normal + two distinct albedos in the same directory
      write_solid_png(File.join(tex_dir, "normal.png"), 4, 4, 0.5_f32, 0.5_f32, 1.0_f32, color_space: Luster::ColorSpace::Linear)
      write_solid_png(File.join(tex_dir, "hull_a_albedo.png"), 4, 4, 0.9_f32, 0.1_f32, 0.1_f32)
      write_solid_png(File.join(tex_dir, "hull_b_albedo.png"), 4, 4, 0.1_f32, 0.1_f32, 0.9_f32)

      manifest_path = File.join(dir, "geode.yml")
      File.write(manifest_path, <<-YAML)
        version: 1
        target: godot4
        source_root: ./raw
        res_root: ./game
        pipelines:
          - name: ship_textures
            provider: luster.pbr
            source: ships
            output: assets/textures/ships
            options:
              format: png
              emit_material: false
        YAML

      cfg = Geode.load_manifest(manifest_path)
      ctx = Geode::Core::BuildContext.new(cfg, manifest_path, jobs: 4)
      registry = Geode.default_registry
      target = Geode::Targets.resolve(cfg.target)
      cache = Geode::Engine::CacheStore.new(ctx.cache_dir)

      plan = Geode::Engine::Planner.plan(ctx, registry, defer_dependent_waves: true)
      plan.total_units.should eq(2)
      report = Geode::Engine::Executor.run(plan, ctx, registry, target, cache)
      report.failed_units.should eq(0)
      report.cooked_units.should eq(2)
      File.file?(File.join(res_dir, "assets", "textures", "ships", "normal.png")).should be_true
      File.file?(File.join(res_dir, "assets", "textures", "ships", "hull_a_albedo.png")).should be_true
      File.file?(File.join(res_dir, "assets", "textures", "ships", "hull_b_albedo.png")).should be_true
    end
  end

  it "wires luster.pbr toksvig/height/png_compression, luster.sky seam_aware/png_compression, and sky_max_size budget" do
    with_temp_dir do |dir|
      raw_dir = File.join(dir, "raw")
      mat_dir = File.join(raw_dir, "mat")
      sky_dir = File.join(raw_dir, "sky")
      res_dir = File.join(dir, "dist")
      FileUtils.mkdir_p(mat_dir)
      FileUtils.mkdir_p(sky_dir)
      FileUtils.mkdir_p(res_dir)

      write_solid_png(File.join(mat_dir, "stone_albedo.png"), 16, 16, 0.5_f32, 0.5_f32, 0.5_f32)
      write_solid_png(File.join(mat_dir, "stone_roughness.png"), 16, 16, 0.3_f32, 0.3_f32, 0.3_f32, color_space: Luster::ColorSpace::Linear)
      write_noisy_png(File.join(mat_dir, "stone_height.png"), 16, 16)
      write_solid_hdr(File.join(sky_dir, "env.hdr"), 64, 32)

      manifest_path = File.join(dir, "geode.yml")
      File.write(manifest_path, <<-YAML)
        version: 1
        target: generic
        source_root: ./raw
        res_root: ./dist
        pipelines:
          - name: stone
            provider: luster.pbr
            source: mat
            output: textures/stone
            options:
              format: png
              png_compression: fast
              ktx2_rdo: false
              mips: false
              emit_material: false
              height_to_normal: true
              height_filter: scharr
              height_strength: 2.0
              height_wrap: true
              toksvig: true
              toksvig_strength: 1.0
          - name: skies
            provider: luster.sky
            source: sky
            output: skies
            options:
              to: cubemap
              face_size: 16
              mips: true
              seam_aware: true
              format: ktx2
              png_compression: fast
            budgets:
              sky_max_size: 16
        YAML

      cfg = Geode.load_manifest(manifest_path)
      ctx = Geode::Core::BuildContext.new(cfg, manifest_path)
      pbr_prov = Geode::Providers::LusterPBR.new
      sky_prov = Geode::Providers::LusterSky.new

      pbr_unit = pbr_prov.discover(cfg.pipelines[0], ctx)[0]
      pbr_prov.cook(pbr_unit, ctx)
      File.file?(File.join(res_dir, "textures", "stone", "stone_normal.png")).should be_true
      File.file?(File.join(res_dir, "textures", "stone", "stone_orm.png")).should be_true

      sky_unit = sky_prov.discover(cfg.pipelines[1], ctx)[0]
      sky_prov.cook(sky_unit, ctx)
      sky_ktx2 = File.join(res_dir, "skies", "env.ktx2")
      File.file?(sky_ktx2).should be_true
      sky_prov.check(sky_unit, ctx).select(&.error?).should be_empty
    end
  end

  it "runs luster.transform geometry/unpack and luster.volume 3D KTX2 roundtrip" do
    with_temp_dir do |dir|
      raw_dir = File.join(dir, "raw")
      tex_dir = File.join(raw_dir, "tex")
      orm_dir = File.join(raw_dir, "orm")
      vol_dir = File.join(raw_dir, "vol")
      res_dir = File.join(dir, "dist")
      FileUtils.mkdir_p(tex_dir)
      FileUtils.mkdir_p(orm_dir)
      FileUtils.mkdir_p(vol_dir)
      FileUtils.mkdir_p(res_dir)

      # Write asymmetric 8x8 normal-like image for transform crop/flip/rotate/pad
      norm_img = Luster::Image.new(8, 8, Luster::ColorSpace::Linear)
      8.times do |y|
        8.times do |x|
          norm_img.set_pixel(x, y, 0.8_f32, 0.5_f32, 1.0_f32, 1.0_f32)
        end
      end
      Luster.write(File.join(tex_dir, "panel.png"), norm_img, format: Luster::Format::PNG)

      write_solid_png(File.join(orm_dir, "metal_orm.png"), 4, 4, 0.9_f32, 0.4_f32, 0.1_f32, color_space: Luster::ColorSpace::Linear)

      # 2x2 slice sheet of 4x4 slices => 4x4x4 volume
      write_noisy_png(File.join(vol_dir, "noise_sheet.png"), 8, 8)

      manifest_path = File.join(dir, "geode.yml")
      File.write(manifest_path, <<-YAML)
        version: 1
        target: generic
        source_root: ./raw
        res_root: ./dist
        pipelines:
          - name: xform_norm
            provider: luster.transform
            source: tex
            output: out/norm
            options:
              crop: "1,1,4,4"
              flip_h: true
              rotate: 90
              pad_width: 8
              pad_height: 8
              pad_mode: "#000000ff"
              pad_anchor: center
              normal_map: true
              format: png
          - name: unpack_orm
            provider: luster.transform
            source: orm
            output: out/orm
            options:
              unpack_orm: true
              format: png
          - name: vol_ktx2
            provider: luster.volume
            source: vol
            output: out/vol
            options:
              to: ktx2
              slice_cols: 2
              slice_rows: 2
              mips: true
              format: ktx2
          - name: vol_sheet
            provider: luster.volume
            depends_on: [vol_ktx2]
            source: out/vol
            output: out/vol_sheet
            options:
              to: sheet
              format: png
        YAML

      cfg = Geode.load_manifest(manifest_path)
      ctx = Geode::Core::BuildContext.new(cfg, manifest_path)
      registry = Geode.default_registry
      target = Geode::Targets.resolve(cfg.target)
      cache = Geode::Engine::CacheStore.new(ctx.cache_dir)

      plan = Geode::Engine::Planner.plan(ctx, registry, defer_dependent_waves: true)
      report = Geode::Engine::Executor.run(plan, ctx, registry, target, cache)
      report.failed_units.should eq(0)

      out_norm = Luster.inspect_file(File.join(res_dir, "out", "norm", "panel.png"))
      out_norm.width.should eq(8)
      out_norm.height.should eq(8)

      File.file?(File.join(res_dir, "out", "orm", "metal_orm_ao.png")).should be_true
      File.file?(File.join(res_dir, "out", "orm", "metal_orm_roughness.png")).should be_true
      File.file?(File.join(res_dir, "out", "orm", "metal_orm_metallic.png")).should be_true

      ktx2_path = File.join(res_dir, "out", "vol", "noise_sheet.ktx2")
      File.file?(ktx2_path).should be_true
      ktx2_info = Luster.inspect_file(ktx2_path)
      ktx2_info.width.should eq(4)
      ktx2_info.height.should eq(4)
      ktx2_info.depth.should eq(4)
      (ktx2_info.mip_levels > 1).should be_true

      sheet_path = File.join(res_dir, "out", "vol_sheet", "noise_sheet.png")
      File.file?(sheet_path).should be_true
      sheet_info = Luster.inspect_file(sheet_path)
      sheet_info.width.should eq(8)
      sheet_info.height.should eq(8)
    end
  end

  it "enforces global decode_limits during Executor.run" do
    with_temp_dir do |dir|
      raw_dir = File.join(dir, "raw")
      FileUtils.mkdir_p(raw_dir)
      write_solid_png(File.join(raw_dir, "big.png"), 16, 16, 0.2_f32, 0.4_f32, 0.6_f32)

      manifest_path = File.join(dir, "geode.yml")
      File.write(manifest_path, <<-YAML)
        version: 1
        target: generic
        source_root: ./raw
        res_root: ./dist
        decode_limits:
          max_pixels: 100
        pipelines:
          - name: xform
            provider: luster.transform
            source: .
            output: out
            options:
              flip_h: true
        YAML

      cfg = Geode.load_manifest(manifest_path)
      ctx = Geode::Core::BuildContext.new(cfg, manifest_path)
      registry = Geode.default_registry
      target = Geode::Targets.resolve(cfg.target)
      cache = Geode::Engine::CacheStore.new(ctx.cache_dir)
      plan = Geode::Engine::Planner.plan(ctx, registry, defer_dependent_waves: true)

      expect_raises(Geode::ProviderError, /limit/i) do
        Geode::Engine::Executor.run(plan, ctx, registry, target, cache)
      end
      # Ensure global decode limits were restored cleanly.
      Luster.decode_limits.max_pixels.should eq(Luster::DecodeLimits::DEFAULT_MAX_PIXELS)
    end
  end

  it "uses in-process BasisU custom-mip and BC7 block encoder hooks without shelling out to basisu and matches schema enums" do
    Luster::Codec::BasisU.in_process_ldr_mips_encoder.should_not be_nil
    Luster::Codec::BlockEncoder.in_process_block_encoder.should_not be_nil

    schema_path = File.expand_path(File.join(__DIR__, "..", "..", "schemas", "geode.schema.json"))
    schema_defs = JSON.parse(File.read(schema_path))["$defs"].as_h
    expected_pf = ["rgba8", "rgba8_srgb", "rgba16f", "rgba32f", "bc7", "bc7_srgb", "etc2_rgb8", "etc2_rgb8_srgb", "etc2_rgba8", "etc2_rgba8_srgb"]
    expected_sc = ["none", "zlib", "zstd"]
    {"lusterPbrOptions", "lusterSkyOptions", "lusterTransformOptions", "lusterVolumeOptions"}.each do |def_name|
      props = schema_defs[def_name]["properties"].as_h
      props["pixel_format"]["enum"].as_a.map(&.as_s).should eq(expected_pf)
      props["supercompression"]["enum"].as_a.map(&.as_s).should eq(expected_sc)
    end

    with_temp_dir do |dir|
      raw_dir = File.join(dir, "raw")
      mat_dir = File.join(raw_dir, "mat")
      bin_dir = File.join(dir, "bin")
      FileUtils.mkdir_p(mat_dir)
      FileUtils.mkdir_p(bin_dir)

      # Restrict PATH so basisu/toktx/ktx/facet cannot be shelled out to, keeping only zstd for supercompression.
      if zstd_path = Process.find_executable("zstd")
        File.symlink(zstd_path, File.join(bin_dir, "zstd"))
      end

      write_solid_png(File.join(mat_dir, "hull_albedo.png"), 16, 16, 0.7_f32, 0.3_f32, 0.2_f32)
      write_solid_png(File.join(mat_dir, "hull_roughness.png"), 16, 16, 0.4_f32, 0.4_f32, 0.4_f32, color_space: Luster::ColorSpace::Linear)
      write_noisy_png(File.join(mat_dir, "hull_height.png"), 16, 16)

      manifest_path = File.join(dir, "geode.yml")
      File.write(manifest_path, <<-YAML)
        version: 1
        target: generic
        source_root: ./raw
        res_root: ./dist
        pipelines:
          - name: pbr_bc7
            provider: luster.pbr
            source: mat
            output: textures/bc7
            options:
              format: ktx2
              pixel_format: bc7
              supercompression: zstd
              mips: true
              toksvig: true
              emit_material: false
          - name: pbr_uastc
            provider: luster.pbr
            source: mat
            output: textures/uastc
            options:
              format: ktx2
              ktx2_mode: uastc
              mips: true
              toksvig: true
              emit_material: false
        YAML

      orig_path = ENV["PATH"]?
      orig_block_hook = Luster::Codec::BlockEncoder.in_process_block_encoder
      orig_mips_hook = Luster::Codec::BasisU.in_process_ldr_mips_encoder
      block_calls = 0
      mips_calls = 0

      begin
        ENV["PATH"] = bin_dir
        Process.find_executable("basisu").should be_nil

        Luster::Codec::BlockEncoder.in_process_block_encoder = ->(mip_levels : Array(Array(Luster::Image)), pixel_format : Luster::GPUPixelFormat, quality : Int32) do
          block_calls += 1
          orig_block_hook.not_nil!.call(mip_levels, pixel_format, quality)
        end

        Luster::Codec::BasisU.in_process_ldr_mips_encoder = ->(mips : Array(Luster::Image), mode : Luster::Ktx2Mode, is_data : Bool, is_normal : Bool, quality : Int32, rdo : Bool) do
          mips_calls += 1
          orig_mips_hook.not_nil!.call(mips, mode, is_data, is_normal, quality, rdo)
        end

        cfg = Geode.load_manifest(manifest_path)
        ctx = Geode::Core::BuildContext.new(cfg, manifest_path)
        pbr_prov = Geode::Providers::LusterPBR.new

        bc7_unit = pbr_prov.discover(cfg.pipelines[0], ctx)[0]
        pbr_prov.cook(bc7_unit, ctx)
        bc7_orm = File.join(dir, "dist", "textures", "bc7", "hull_orm.ktx2")
        bc7_info = Luster::Codec::KTX2.inspect(Luster.read_file_bytes(bc7_orm))
        bc7_info.vk_format.should eq(Luster::GPUPixelFormat::BC7Unorm.vk_format)
        bc7_info.supercompression_name.should eq("zstd")
        bc7_info.level_count.should be > 1
        bc7_albedo = File.join(dir, "dist", "textures", "bc7", "hull_albedo.ktx2")
        bc7_albedo_info = Luster::Codec::KTX2.inspect(Luster.read_file_bytes(bc7_albedo))
        bc7_albedo_info.vk_format.should eq(Luster::GPUPixelFormat::BC7SRGB.vk_format)
        bc7_albedo_info.supercompression_name.should eq("zstd")
        block_calls.should be >= 3

        uastc_unit = pbr_prov.discover(cfg.pipelines[1], ctx)[0]
        uastc_outcome = pbr_prov.cook(uastc_unit, ctx)
        uastc_outcome.warnings.any?(&.message.includes?("requires 'basisu'")).should be_false
        uastc_orm = File.join(dir, "dist", "textures", "uastc", "hull_orm.ktx2")
        uastc_info = Luster::Codec::KTX2.inspect(Luster.read_file_bytes(uastc_orm))
        uastc_info.level_count.should be > 1
        mips_calls.should eq(1)
      ensure
        Luster::Codec::BlockEncoder.in_process_block_encoder = orig_block_hook
        Luster::Codec::BasisU.in_process_ldr_mips_encoder = orig_mips_hook
        if orig_path
          ENV["PATH"] = orig_path
        else
          ENV.delete("PATH")
        end
      end
    end
  end

  it "cooks godot4 BC7+zstd KTX2 concurrently with empty PATH using in-process zstd hooks and emits BC7_UNORM header" do
    Luster::Codec::KTX2.in_process_zstd_compressor.should_not be_nil
    Luster::Codec::KTX2.in_process_zstd_decompressor.should_not be_nil

    with_temp_dir do |dir|
      raw_dir = File.join(dir, "raw")
      res_dir = File.join(dir, "game")
      FileUtils.mkdir_p(res_dir)
      File.write(File.join(res_dir, "project.godot"), "config_version=5\n")

      4.times do |i|
        mat_dir = File.join(raw_dir, "mats", "hull_#{i}")
        FileUtils.mkdir_p(mat_dir)
        write_solid_png(File.join(mat_dir, "hull_#{i}_albedo.png"), 16, 16, 0.214_f32, 0.214_f32, 0.214_f32)
        write_solid_png(File.join(mat_dir, "hull_#{i}_roughness.png"), 16, 16, 0.4_f32, 0.4_f32, 0.4_f32, color_space: Luster::ColorSpace::Linear)
        write_noisy_png(File.join(mat_dir, "hull_#{i}_height.png"), 16, 16)
      end

      manifest_path = File.join(dir, "geode.yml")
      File.write(manifest_path, <<-YAML)
        version: 1
        target: godot4
        source_root: ./raw
        res_root: ./game
        pipelines:
          - name: godot_bc7_zstd
            provider: luster.pbr
            source: mats
            output: assets/textures
            options:
              recursive: true
              format: ktx2
              pixel_format: bc7
              supercompression: zstd
              mips: true
              toksvig: true
              emit_material: false
        YAML

      orig_path = ENV["PATH"]?
      orig_block_hook = Luster::Codec::BlockEncoder.in_process_block_encoder
      seen_mutex = Sync::Mutex.new
      seen_formats = [] of Luster::GPUPixelFormat

      begin
        ENV["PATH"] = ""
        Process.find_executable("basisu").should be_nil
        Process.find_executable("zstd").should be_nil

        Luster::Codec::BlockEncoder.in_process_block_encoder = ->(mip_levels : Array(Array(Luster::Image)), pixel_format : Luster::GPUPixelFormat, quality : Int32) do
          seen_mutex.synchronize { seen_formats << pixel_format }
          orig_block_hook.not_nil!.call(mip_levels, pixel_format, quality)
        end

        cfg = Geode.load_manifest(manifest_path)
        ctx = Geode::Core::BuildContext.new(cfg, manifest_path, jobs: 4)
        registry = Geode.default_registry
        target = Geode::Targets.resolve(cfg.target)
        cache = Geode::Engine::CacheStore.new(ctx.cache_dir)

        plan = Geode::Engine::Planner.plan(ctx, registry)
        plan.total_units.should eq(4)
        report = Geode::Engine::Executor.run(plan, ctx, registry, target, cache)
        report.failed_units.should eq(0)
        report.cooked_units.should eq(4)

        seen_formats.count(Luster::GPUPixelFormat::BC7SRGB).should eq(4)
        seen_formats.count(Luster::GPUPixelFormat::BC7Unorm).should eq(8)

        4.times do |i|
          albedo_path = File.join(res_dir, "assets", "textures", "hull_#{i}", "hull_#{i}_albedo.ktx2")
          albedo_bytes = Luster.read_file_bytes(albedo_path)
          info = Luster::Codec::KTX2.inspect(albedo_bytes)
          info.vk_format.should eq(145_u32)
          info.vk_format_name.should eq("BC7_UNORM_BLOCK")
          info.supercompression_name.should eq("zstd")
          info.level_count.should be > 1
          dfd_off = IO::ByteFormat::LittleEndian.decode(UInt32, albedo_bytes[48, 4]).to_i32
          albedo_bytes[dfd_off + 14].should eq(1_u8)
        end

        # Verify in-process zstd compress + decompress round-trip and bomb guard with empty PATH.
        img = Luster::Image.solid(8, 8, 0.25_f32, 0.5_f32, 0.75_f32, 1.0_f32, Luster::ColorSpace::Linear)
        mips = Luster::Transforms::Mips.generate(img)
        rgba_ktx = Luster.encode_gpu_container(
          mips,
          format: Luster::Format::KTX2,
          pixel_format: Luster::GPUPixelFormat::RGBA8Unorm,
          supercompression: Luster::Codec::KTX2::Supercompression::Zstd
        )
        decoded = Luster.decode_container(rgba_ktx)
        decoded.level_count.should eq(4)
        decoded.supercompression.should eq(Luster::Codec::KTX2::Supercompression::Zstd)
        decoded.base_image.pixel(0, 0)[1].should be_close(0.5_f32, 0.01_f32)

        bomb_payload = Luster::Codec::KTX2.in_process_zstd_compressor.not_nil!.call(Bytes.new(64, 0xAA_u8), 3)
        expect_raises(Luster::FormatError) do
          Luster::Codec::KTX2.in_process_zstd_decompressor.not_nil!.call(bomb_payload, 16)
        end
      ensure
        Luster::Codec::BlockEncoder.in_process_block_encoder = orig_block_hook
        if orig_path
          ENV["PATH"] = orig_path
        else
          ENV.delete("PATH")
        end
      end
    end
  end
end
