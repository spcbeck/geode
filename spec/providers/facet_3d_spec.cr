require "../spec_helper"

describe Geode::Providers::Facet3D do
  it "discovers, optimizes, generates LODs, checks budgets, and inspects 3D assets" do
    with_temp_dir do |dir|
      models_dir = File.join(dir, "raw", "models")
      FileUtils.mkdir_p(models_dir)
      write_grid_gltf(File.join(models_dir, "ship.gltf"), cols: 4, rows: 4)

      manifest_path = File.join(dir, "geode.yml")
      File.write(manifest_path, <<-YAML)
        version: 1
        target: godot4
        source_root: ./raw
        res_root: ./game
        pipelines:
          - name: ships
            provider: facet.3d
            source: models
            output: assets/models
            options:
              weld: true
              tangents: true
              lod_tiers: "0.5"
            budgets:
              deep: true
              max_triangles: 100
              max_draw_calls: 2
        YAML

      cfg = Geode.load_manifest(manifest_path)
      ctx = Geode::Core::BuildContext.new(cfg, manifest_path)
      provider = Geode::Providers::Facet3D.new

      units = provider.discover(cfg.pipelines[0], ctx)
      units.size.should eq(1)

      outcome = provider.cook(units[0], ctx)
      outcome.artifacts.size.should eq(2)
      logicals = outcome.artifacts.map(&.logical_path)
      logicals.should contain("res://assets/models/ship.glb")
      logicals.should contain("res://assets/models/ship_lod1.glb")

      diags = provider.check(units[0], ctx)
      diags.select(&.error?).should be_empty

      records = provider.inspect(units[0], ctx)
      records.size.should eq(2)
      records[0].category.should eq("3d")
      records[0].triangles.not_nil!.should be > 0
      records[0].draw_calls.should eq(1)
    end
  end

  it "simplifies LODs when quantize and compress are enabled, tracks external .bin inputs, and wires extended checks and VRAM formats" do
    with_temp_dir do |dir|
      models_dir = File.join(dir, "raw", "models")
      FileUtils.mkdir_p(models_dir)

      # Create a 10x10 wavy grid .gltf with an external .bin and embedded-capable setup
      grid_gltf = File.join(models_dir, "fighter.gltf")
      write_grid_gltf(grid_gltf, cols: 10, rows: 10)
      # Convert data URI buffer into external .bin to test external_dependencies tracking
      parsed = JSON.parse(File.read(grid_gltf)).as_h
      data_uri = parsed["buffers"].as_a[0]["uri"].as_s
      bin_bytes = Facet::Document.decode_data_uri(data_uri).last
      bin_path = File.join(models_dir, "fighter.bin")
      File.write(bin_path, bin_bytes)
      parsed["buffers"] = JSON::Any.new([
        JSON::Any.new({"uri" => JSON::Any.new("fighter.bin"), "byteLength" => JSON::Any.new(bin_bytes.size.to_i64)}),
      ])
      File.write(grid_gltf, parsed.to_json)

      manifest_path = File.join(dir, "geode.yml")
      File.write(manifest_path, <<-YAML)
        version: 1
        target: godot4
        source_root: ./raw
        res_root: ./game
        pipelines:
          - name: ships
            provider: facet.3d
            source: models
            output: assets/models
            options:
              weld: true
              quantize: true
              compress: true
              lod_tiers: "0.5"
              lod_error: 0.05
            budgets:
              deep: true
              forbid_node_prefixes: ["Grid"]
              length_axis: x
              target_length: 10.0
              length_tol: 0.5
        YAML

      cfg = Geode.load_manifest(manifest_path)
      ctx = Geode::Core::BuildContext.new(cfg, manifest_path)
      provider = Geode::Providers::Facet3D.new

      units = provider.discover(cfg.pipelines[0], ctx)
      units.size.should eq(1)
      units[0].inputs.should contain(File.expand_path(grid_gltf))
      units[0].inputs.should contain(File.expand_path(bin_path))

      outcome = provider.cook(units[0], ctx)
      outcome.artifacts.size.should eq(2)

      records = provider.inspect(units[0], ctx)
      records.size.should eq(2)
      lod0_tris = records[0].triangles.not_nil!
      lod1_tris = records[1].triangles.not_nil!
      lod1_tris.should be < lod0_tris

      diags = provider.check(units[0], ctx)
      forbid_diag = diags.find { |diag| diag.rule == "facet.ASSERT_FORBID_NODE_PREFIX" }
      forbid_diag.should_not be_nil
      forbid_diag.not_nil!.message.should contain("nodes:")
    end
  end

  it "computes 3D VRAM consistently with budgets.vram_format and applies imported facet pipeline/budget rules" do
    with_temp_dir do |dir|
      models_dir = File.join(dir, "raw", "models")
      legacy_dir = File.join(dir, "legacy")
      FileUtils.mkdir_p(models_dir)
      FileUtils.mkdir_p(legacy_dir)

      # Build a textured GLB with a 64x64 embedded PNG
      tex_png = File.join(dir, "tex64.png")
      write_solid_png(tex_png, 64, 64, 0.5_f32, 0.5_f32, 0.5_f32)
      png_bytes = File.open(tex_png, "rb", &.getb_to_end)
      src_gltf = File.join(dir, "tmp_grid.gltf")
      write_grid_gltf(src_gltf, cols: 2, rows: 2)
      doc = Facet.load(src_gltf)
      buf0 = doc.buffers[0].not_nil!
      png_off = buf0.size
      combined = Bytes.new(png_off + png_bytes.size)
      buf0.copy_to(combined)
      png_bytes.copy_to(combined + png_off)
      doc.buffers = [combined.as(Bytes?)]
      doc.root.buffers.not_nil![0].uri = nil
      doc.root.buffers.not_nil![0].byte_length = combined.size
      views = doc.root.buffer_views.not_nil!
      views << Facet::Schema::BufferView.new(buffer: 0, byte_offset: png_off, byte_length: png_bytes.size)
      doc.root.images = [Facet::Schema::Image.new(name: "albedo", mime_type: "image/png", buffer_view: views.size - 1)]
      doc.root.textures = [Facet::Schema::Texture.new(source: 0)]
      doc.root.materials = [Facet::Schema::Material.new(
        name: "Mat",
        pbr_metallic_roughness: Facet::Schema::PBRMetallicRoughness.new(
          base_color_texture: Facet::Schema::TextureInfo.new(index: 0)
        )
      )]
      doc.root.meshes.not_nil![0].primitives[0].material = 0
      Facet::Packer.save_document(doc, File.join(models_dir, "hero_ship.glb"))

      File.write(File.join(legacy_dir, "facet_pipeline.json"), <<-JSON)
        {
          "rules": [
            { "match": "**/hero_*", "max_texture_size": 32 }
          ]
        }
        JSON

      File.write(File.join(legacy_dir, "facet_budgets.json"), <<-JSON)
        {
          "rules": [
            { "match": "**/hero_*", "max_triangles": 4 }
          ]
        }
        JSON

      manifest_path = File.join(dir, "geode.yml")
      File.write(manifest_path, <<-YAML)
        version: 1
        target: godot4
        source_root: ./raw
        res_root: ./game
        imports:
          facet_pipelines:
            - ./legacy/facet_pipeline.json
          facet_budgets:
            - ./legacy/facet_budgets.json
        budgets:
          vram_format: bc7
        pipelines:
          - name: ships
            provider: facet.3d
            source: models
            output: assets/models
        YAML

      cfg_bc7 = Geode.load_manifest(manifest_path)
      ctx_bc7 = Geode::Core::BuildContext.new(cfg_bc7, manifest_path)
      provider = Geode::Providers::Facet3D.new

      units = provider.discover(cfg_bc7.pipelines[0], ctx_bc7)
      provider.cook(units[0], ctx_bc7)

      # Imported pipeline rule downscaled texture to 32x32
      out_insp = Facet.inspect(units[0].meta["output_path"])
      out_insp.image_summaries[0].width.should eq(32)

      # Imported budget rule (max_triangles: 4) fails on the 8-triangle mesh
      diags = provider.check(units[0], ctx_bc7)
      diags.any? { |diag| diag.rule == "facet.BUDGET_MAX_TRIANGLES" }.should be_true

      rec_bc7 = provider.inspect(units[0], ctx_bc7)[0]
      expected_bc7 = Luster::VramEstimate.from_dimensions(32, 32, true).bytes_for(Luster::VramFormat::BC7)
      rec_bc7.vram_bytes.should eq(expected_bc7)

      # Switching vram_format to rgba8 updates reported VRAM
      File.write(manifest_path, File.read(manifest_path).gsub("vram_format: bc7", "vram_format: rgba8"))
      cfg_rgba = Geode.load_manifest(manifest_path)
      ctx_rgba = Geode::Core::BuildContext.new(cfg_rgba, manifest_path)
      rec_rgba = provider.inspect(units[0], ctx_rgba)[0]
      expected_rgba = Luster::VramEstimate.from_dimensions(32, 32, true).bytes_for(Luster::VramFormat::RGBA8)
      rec_rgba.vram_bytes.should eq(expected_rgba)
      (rec_rgba.vram_bytes > rec_bc7.vram_bytes).should be_true
    end
  end

  it "wires single-mesh surface baking options, ORM packing, LOD inheritance, sidecar caching, and fingerprint invalidation" do
    with_temp_dir do |dir|
      models_dir = File.join(dir, "raw", "models")
      res_dir = File.join(dir, "game")
      FileUtils.mkdir_p(models_dir)
      FileUtils.mkdir_p(res_dir)
      File.write(File.join(res_dir, "project.godot"), "config_version=5\n")
      write_grid_gltf(File.join(models_dir, "panel.gltf"), cols: 6, rows: 6)

      manifest_path = File.join(dir, "geode.yml")
      File.write(manifest_path, <<-YAML)
        version: 1
        target: godot4
        source_root: ./raw
        res_root: ./game
        profiles:
          unbaked:
            pipelines:
              meshes:
                options:
                  bake_maps: null
        pipelines:
          - name: meshes
            provider: facet.3d
            source: models
            output: assets/models
            options:
              weld: true
              tangents: true
              lod_tiers: "0.5"
              bake_maps: ["ao", "curvature", "thickness", "bent_normal"]
              bake_size: 32
              bake_samples: 8
              bake_bleed: 2
              bake_pack_orm: true
              bake_format: webp
            budgets:
              deep: true
        YAML

      stdout_io = IO::Memory.new
      stderr_io = IO::Memory.new
      Geode::CLI.run(["build", "-m", manifest_path, "--json"], stdout_io, stderr_io).should eq(0)
      rep1 = JSON.parse(stdout_io.to_s)
      rep1["cooked_units"].as_i.should eq(1)

      out_glb = File.join(res_dir, "assets", "models", "panel.glb")
      lod_glb = File.join(res_dir, "assets", "models", "panel_lod1.glb")
      curv_webp = File.join(res_dir, "assets", "models", "panel_curvature.webp")
      thick_webp = File.join(res_dir, "assets", "models", "panel_thickness.webp")
      bent_webp = File.join(res_dir, "assets", "models", "panel_bent_normal.webp")

      [out_glb, lod_glb, curv_webp, thick_webp, bent_webp].each do |path|
        File.file?(path).should be_true
      end

      doc0 = Facet.load(out_glb)
      mat0 = doc0.root.materials.not_nil![0]
      mat0.occlusion_texture.should_not be_nil
      mat0.pbr_metallic_roughness.not_nil!.metallic_roughness_texture.should_not be_nil
      doc0.root.extensions_used.not_nil!.should contain("EXT_texture_webp")

      # LOD1 inherits baked ORM texture cleanly
      doc1 = Facet.load(lod_glb)
      doc1.root.materials.not_nil![0].occlusion_texture.should_not be_nil

      # Second build hits cache and restores missing sidecar if deleted
      File.delete(curv_webp)
      stdout_io.clear
      Geode::CLI.run(["build", "-m", manifest_path, "--json"], stdout_io, stderr_io).should eq(0)
      rep2 = JSON.parse(stdout_io.to_s)
      rep2["cached_units"].as_i.should eq(1)
      File.file?(curv_webp).should be_true

      # Inspect classifies baked sidecars as real textures with VRAM > 0 (not 0-VRAM glb_extracted_texture)
      cfg = Geode.load_manifest(manifest_path)
      ctx = Geode::Core::BuildContext.new(cfg, manifest_path)
      provider = Geode::Providers::Facet3D.new
      unit = provider.discover(cfg.pipelines[0], ctx)[0]
      records = provider.inspect(unit, ctx)
      tex_records = records.select { |r| r.category == "texture" }
      tex_records.size.should eq(3)
      tex_records.all? { |r| r.vram_bytes > 0 }.should be_true

      # Cache key fingerprinting invalidates whenever any bake_* option changes
      cache = Geode::Engine::CacheStore.new(ctx.cache_dir)
      base_fp = provider.fingerprint(unit, ctx)
      base_key = cache.compute_key(unit, provider, ctx, {} of String => String)

      [
        {"bake_size: 32", "bake_size: 64"},
        {"bake_samples: 8", "bake_samples: 16"},
        {"bake_bleed: 2", "bake_bleed: 4"},
        {"bake_pack_orm: true", "bake_pack_orm: false"},
        {"bake_maps: [\"ao\", \"curvature\", \"thickness\", \"bent_normal\"]", "bake_maps: [\"ao\"]"},
      ].each do |(before_s, after_s)|
        mut_manifest = File.join(dir, "mut_geode.yml")
        File.write(mut_manifest, File.read(manifest_path).gsub(before_s, after_s))
        mut_cfg = Geode.load_manifest(mut_manifest)
        mut_ctx = Geode::Core::BuildContext.new(mut_cfg, mut_manifest)
        mut_unit = provider.discover(mut_cfg.pipelines[0], mut_ctx)[0]
        provider.fingerprint(mut_unit, mut_ctx).should_not eq(base_fp)
        cache.compute_key(mut_unit, provider, mut_ctx, {} of String => String).should_not eq(base_key)
      end

      # Profile override bake_maps: null disables baking cleanly
      unbaked_cfg = Geode.load_manifest(manifest_path, profile: "unbaked")
      unbaked_ctx = Geode::Core::BuildContext.new(unbaked_cfg, manifest_path)
      unbaked_unit = provider.discover(unbaked_cfg.pipelines[0], unbaked_ctx)[0]
      FileUtils.rm_rf(File.join(res_dir, "assets"))
      provider.cook(unbaked_unit, unbaked_ctx)
      File.file?(out_glb).should be_true
      Facet.load(out_glb).root.materials.should be_nil
    end
  end

  it "wires bind_slots, bind_orms, materials edits, atlas, grounding/material budgets, and uv_channels" do
    with_temp_dir do |dir|
      raw_dir = File.join(dir, "raw")
      tex_dir = File.join(raw_dir, "tex")
      models_dir = File.join(raw_dir, "models")
      res_dir = File.join(dir, "game")
      FileUtils.mkdir_p(tex_dir)
      FileUtils.mkdir_p(models_dir)
      FileUtils.mkdir_p(res_dir)

      src_gltf = File.join(models_dir, "prop.gltf")
      write_grid_gltf(src_gltf, cols: 2, rows: 2)
      parsed = JSON.parse(File.read(src_gltf)).as_h
      mats = [JSON.parse(%({"name":"Hull","pbrMetallicRoughness":{"baseColorFactor":[1,1,1,1],"metallicFactor":0.5,"roughnessFactor":0.5}}))]
      parsed["materials"] = JSON::Any.new(mats)
      meshes = parsed["meshes"].as_a
      meshes[0].as_h["primitives"].as_a[0].as_h["material"] = JSON::Any.new(0_i64)
      File.write(src_gltf, parsed.to_json)

      albedo_png = File.join(tex_dir, "hull_albedo.png")
      ao_png = File.join(tex_dir, "hull_ao.png")
      rough_png = File.join(tex_dir, "hull_rough.png")
      metal_png = File.join(tex_dir, "hull_metal.png")
      write_solid_png(albedo_png, 8, 8, 0.8_f32, 0.2_f32, 0.1_f32)
      write_solid_png(ao_png, 8, 8, 1.0_f32, 1.0_f32, 1.0_f32, color_space: Luster::ColorSpace::Linear)
      write_solid_png(rough_png, 8, 8, 0.6_f32, 0.6_f32, 0.6_f32, color_space: Luster::ColorSpace::Linear)
      write_solid_png(metal_png, 8, 8, 0.2_f32, 0.2_f32, 0.2_f32, color_space: Luster::ColorSpace::Linear)

      manifest_path = File.join(dir, "geode.yml")
      File.write(manifest_path, <<-YAML)
        version: 1
        target: generic
        source_root: ./raw
        res_root: ./game
        pipelines:
          - name: props
            provider: facet.3d
            source: models
            output: assets/models
            options:
              bind_slots:
                - "Hull:baseColor=tex/hull_albedo.png"
              bind_orms:
                - material: "Hull"
                  ao: tex/hull_ao.png
                  roughness: tex/hull_rough.png
                  metallic: tex/hull_metal.png
              materials:
                - match: "Hull"
                  double_sided: true
                  roughness_min: 0.7
              atlas:
                max_size: 256
                padding: 2
            budgets:
              min_y: 0.0
              y_tol: 0.05
              require_materials: ["Hull"]
              forbid_untextured_materials: true
        YAML

      cfg = Geode.load_manifest(manifest_path)
      ctx = Geode::Core::BuildContext.new(cfg, manifest_path)
      provider = Geode::Providers::Facet3D.new

      units = provider.discover(cfg.pipelines[0], ctx)
      units.size.should eq(1)
      unit = units[0]
      unit.inputs.should contain(albedo_png)
      unit.inputs.should contain(ao_png)
      unit.inputs.should contain(rough_png)
      unit.inputs.should contain(metal_png)

      provider.cook(unit, ctx)
      out_glb = File.join(res_dir, "assets", "models", "prop.glb")
      File.file?(out_glb).should be_true

      doc = Facet.load(out_glb)
      hull = doc.root.materials.not_nil!.first
      hull.double_sided.should be_true
      hull.pbr_metallic_roughness.not_nil!.base_color_texture.should_not be_nil
      hull.pbr_metallic_roughness.not_nil!.metallic_roughness_texture.should_not be_nil
      (hull.pbr_metallic_roughness.not_nil!.roughness_factor.not_nil! >= 0.69).should be_true

      provider.check(unit, ctx).select(&.error?).should be_empty

      records = provider.inspect(unit, ctx)
      records.size.should eq(1)
      records[0].meta["uv_channels"]?.should eq("1")

      # Verify failing grounding/material budgets propagate
      fail_manifest = File.join(dir, "fail.yml")
      File.write(fail_manifest, <<-YAML)
        version: 1
        target: generic
        source_root: ./raw
        res_root: ./game
        pipelines:
          - name: props
            provider: facet.3d
            source: models
            output: assets/models
            budgets:
              min_y: 5.0
              require_materials: ["MissingMat"]
        YAML
      fail_cfg = Geode.load_manifest(fail_manifest)
      fail_ctx = Geode::Core::BuildContext.new(fail_cfg, fail_manifest)
      fail_unit = provider.discover(fail_cfg.pipelines[0], fail_ctx)[0]
      diags = provider.check(fail_unit, fail_ctx)
      diags.any?(&.error?).should be_true
    end
  end
end
