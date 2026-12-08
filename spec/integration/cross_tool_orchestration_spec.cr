require "../spec_helper"

describe "Cross-tool orchestration and provider parity" do
  it "executes clean & incremental multi-wave chained builds (strata.sprite -> strata.atlas, chime.audio -> chime.randomizer) and keeps --only cache keys stable" do
    with_temp_dir do |dir|
      raw_sprites = File.join(dir, "raw", "sprites")
      raw_sfx = File.join(dir, "raw", "sfx")
      res_dir = File.join(dir, "game")
      FileUtils.mkdir_p(raw_sprites)
      FileUtils.mkdir_p(raw_sfx)
      FileUtils.mkdir_p(res_dir)
      File.write(File.join(res_dir, "project.godot"), "config_version=5\n")

      write_solid_png(File.join(raw_sprites, "icon_a.png"), 16, 16, 0.9_f32, 0.2_f32, 0.1_f32)
      write_solid_png(File.join(raw_sprites, "icon_b.png"), 16, 16, 0.1_f32, 0.9_f32, 0.2_f32)

      tone = Chime::AudioBuffer.sine(frames: 8820, sample_rate: 44100, channels: 1, frequency: 440.0, amplitude: 0.3_f32)
      Chime.write(File.join(raw_sfx, "zap_01.wav"), tone, format: Chime::Format::WAV)
      Chime.write(File.join(raw_sfx, "zap_02.wav"), tone, format: Chime::Format::WAV)

      manifest_path = File.join(dir, "geode.yml")
      File.write(manifest_path, <<-YAML)
        version: 1
        target: godot4
        source_root: ./raw
        res_root: ./game
        pipelines:
          - name: cook_sprites
            provider: strata.sprite
            source: sprites
            output: assets/cooked_sprites
            options:
              format: png
          - name: pack_ui
            provider: strata.atlas
            depends_on: [cook_sprites]
            source: assets/cooked_sprites
            output: assets/atlases
            options:
              name: ui
              emit_godot_atlas: true
          - name: cook_sfx
            provider: chime.audio
            source: sfx
            output: assets/audio
            options:
              format: ogg
          - name: zap_rand
            provider: chime.randomizer
            depends_on: [cook_sfx]
            source: assets/audio
            output: assets/audio
        YAML

      stdout_io = IO::Memory.new
      stderr_io = IO::Memory.new

      # Clean chained build succeeds without Wave 2 output directories existing yet
      Geode::CLI.run(["build", "-m", manifest_path, "--json"], stdout_io, stderr_io).should eq(0)
      rep1 = JSON.parse(stdout_io.to_s)
      rep1["cooked_units"].as_i.should eq(6) # 2 sprites + 1 atlas + 2 oggs + 1 randomizer

      zap_tres = File.join(res_dir, "assets", "audio", "zap.tres")
      File.read(zap_tres).should contain("zap_01.ogg")
      File.read(zap_tres).should contain("zap_02.ogg")
      File.read(zap_tres).should_not contain("zap_03.ogg")

      # Build --only pack_ui matches persisted upstream pipeline_hashes -> cache hit!
      stdout_io.clear
      Geode::CLI.run(["build", "-m", manifest_path, "--only", "pack_ui", "--json"], stdout_io, stderr_io).should eq(0)
      rep_only = JSON.parse(stdout_io.to_s)
      rep_only["cached_units"].as_i.should eq(1)
      rep_only["cooked_units"].as_i.should eq(0)

      # Incremental build adding zap_03.wav must discover and include zap_03.ogg in zap.tres on the FIRST build
      Chime.write(File.join(raw_sfx, "zap_03.wav"), tone, format: Chime::Format::WAV)
      stdout_io.clear
      Geode::CLI.run(["build", "-m", manifest_path, "--json"], stdout_io, stderr_io).should eq(0)
      File.read(zap_tres).should contain("zap_03.ogg")

      # Breaking zap.tres reference is detected by chime.randomizer check even when output dir exists
      File.delete(File.join(res_dir, "assets", "audio", "zap_03.ogg"))
      stdout_io.clear
      code = Geode::CLI.run(["check", "-m", manifest_path, "--only", "zap_rand", "--json"], stdout_io, stderr_io)
      code.should eq(2)
      rules = JSON.parse(stdout_io.to_s)["diagnostics"].as_a.map(&.["rule"].as_s)
      rules.should contain("chime.randomizer.missing_stream")
    end
  end

  it "wires Luster v0.5.0 options, LusterSky equirect conversion, Facet3D replace_images/collider/.gltf sidecars, and Godot4 2D+audio exclusions" do
    with_temp_dir do |dir|
      raw_tex = File.join(dir, "raw", "textures")
      raw_sky = File.join(dir, "raw", "sky")
      raw_mesh = File.join(dir, "raw", "models")
      res_dir = File.join(dir, "game")
      [raw_tex, raw_sky, raw_mesh, res_dir].each { |sub_dir| FileUtils.mkdir_p(sub_dir) }
      File.write(File.join(res_dir, "project.godot"), "config_version=5\n")

      # Prepare PBR set for v0.5.0 KTX2 options + GLB texture replacement
      write_solid_png(File.join(raw_tex, "hull_albedo.png"), 16, 16, 0.8_f32, 0.2_f32, 0.2_f32)
      write_solid_png(File.join(raw_tex, "hull_roughness.png"), 16, 16, 0.4_f32, 0.4_f32, 0.4_f32, color_space: Luster::ColorSpace::Linear)
      write_solid_png(File.join(dir, "raw", "replacement.png"), 16, 16, 0.1_f32, 0.8_f32, 0.9_f32)

      # Prepare a 6-face cubemap KTX2 skybox input
      faces = Array(Luster::Image).new(6) do |idx|
        Luster::Image.solid(8, 8, (idx + 1).to_f32 * 0.2_f32, 0.5_f32, 0.8_f32, 1.0_f32, Luster::ColorSpace::HDR)
      end
      cube = Luster::Cubemap.new(faces)
      Luster.write_gpu_container(
        File.join(raw_sky, "nebula.ktx2"),
        [cube.faces],
        format: Luster::Format::KTX2,
        pixel_format: Luster::GPUPixelFormat::RGBA16F
      )

      # Prepare an embedded textured GLB + companion sprite for auto-2D merge test
      src_gltf = File.join(raw_mesh, "tmp_drone.gltf")
      write_grid_gltf(src_gltf, cols: 2, rows: 2)
      doc = Facet.load(src_gltf)
      png_bytes = File.open(File.join(raw_tex, "hull_albedo.png"), "rb", &.getb_to_end)
      buf0 = doc.buffers[0].not_nil!
      combined = Bytes.new(buf0.size + png_bytes.size)
      buf0.copy_to(combined)
      png_bytes.copy_to(combined + buf0.size)
      doc.buffers = [combined.as(Bytes?)]
      doc.root.buffers.not_nil![0].uri = nil
      doc.root.buffers.not_nil![0].byte_length = combined.size
      views = doc.root.buffer_views.not_nil!
      views << Facet::Schema::BufferView.new(buffer: 0, byte_offset: buf0.size, byte_length: png_bytes.size)
      doc.root.images = [Facet::Schema::Image.new(name: "HullAlbedo", mime_type: "image/png", buffer_view: views.size - 1)]
      doc.root.textures = [Facet::Schema::Texture.new(source: 0)]
      doc.root.materials = [Facet::Schema::Material.new(
        name: "Mat",
        pbr_metallic_roughness: Facet::Schema::PBRMetallicRoughness.new(
          base_color_texture: Facet::Schema::TextureInfo.new(index: 0)
        )
      )]
      doc.root.meshes.not_nil![0].primitives[0].material = 0
      Facet::Packer.save_document(doc, File.join(raw_mesh, "drone.glb"))
      File.delete?(src_gltf)

      raw_ui = File.join(dir, "raw", "ui")
      FileUtils.mkdir_p(raw_ui)
      write_solid_png(File.join(raw_ui, "badge.png"), 512, 512, 0.3_f32, 0.5_f32, 0.8_f32)
      FileUtils.mkdir_p(File.join(res_dir, "assets", "ui"))
      File.write(File.join(res_dir, "assets", "ui", "badge.png.import"), "[remap]\nimporter=\"texture\"\n[params]\ncompress/mode=2\nmipmaps/generate=true\n")

      # Third-party excluded audio that should NOT fail strict Godot import checks
      ignored_audio_dir = File.join(res_dir, "addons", "vendor")
      FileUtils.mkdir_p(ignored_audio_dir)
      tone = Chime::AudioBuffer.sine(frames: 4410, sample_rate: 44100, channels: 1, frequency: 220.0, amplitude: 0.2_f32)
      Chime.write(File.join(ignored_audio_dir, "vendor_loop.ogg"), tone, format: Chime::Format::OGG)
      File.write(File.join(ignored_audio_dir, "vendor_loop.ogg.import"), "[remap]\nimporter=\"oggvorbisstr\"\n[params]\nloop=false\n")

      import_cfg_path = File.join(dir, "godot_imports.json")
      File.write(import_cfg_path, <<-JSON)
        {
          "exclude": ["/addons/**"],
          "rules": [
            {"match": "/assets/models/**", "kind": "3d_auto", "max_size": 2048}
          ]
        }
        JSON

      manifest_path = File.join(dir, "geode.yml")
      File.write(manifest_path, <<-YAML)
        version: 1
        target: godot4
        source_root: ./raw
        res_root: ./game
        godot:
          enforce_imports_on_build: true
          import_config: ./godot_imports.json
        pipelines:
          - name: hull_pbr
            provider: luster.pbr
            source: textures
            output: assets/textures
            options:
              format: ktx2
              mips: true
              supercompression: zlib
              pixel_format: rgba8_srgb
              emit_material: false
          - name: sky_eq
            provider: luster.sky
            source: sky
            output: assets/sky
            options:
              to: equirect
              format: hdr
              width: 64
              height: 32
          - name: drone_gltf
            provider: facet.3d
            source: models
            output: assets/models
            options:
              output_ext: .gltf
              collider: convex
              replace_images:
                HullAlbedo: replacement.png
          - name: ui_sprites
            provider: strata.sprite
            source: ui
            output: assets/ui
            options:
              format: png
        YAML

      stdout_io = IO::Memory.new
      stderr_io = IO::Memory.new
      Geode::CLI.run(["build", "-m", manifest_path, "--json"], stdout_io, stderr_io).should eq(0)

      # Verify Luster v0.5.0 options applied cleanly (and normal/orm kept linear)
      albedo_ktx = File.join(res_dir, "assets", "textures", "hull_albedo.ktx2")
      orm_ktx = File.join(res_dir, "assets", "textures", "hull_orm.ktx2")
      Luster.inspect_file(albedo_ktx).mip_levels.should eq(5)
      Luster.inspect_file(albedo_ktx).supercompression.should eq("zlib")
      Luster.read_container(orm_ktx).pixel_format.should eq(Luster::GPUPixelFormat::RGBA8Unorm)

      # Verify LusterSky cubemap -> equirect resized to 64x32 HDR
      eq_hdr = File.join(res_dir, "assets", "sky", "nebula.hdr")
      Luster.inspect_file(eq_hdr).width.should eq(64)
      Luster.inspect_file(eq_hdr).height.should eq(32)

      # Verify Facet3D replace_images + collider + .gltf sidecar artifacts cached
      drone_gltf = File.join(res_dir, "assets", "models", "drone.gltf")
      drone_doc = Facet.load(drone_gltf, strict: true)
      (drone_doc.root.nodes || [] of Facet::Schema::Node).any? { |n| (n.name || "").includes?("col") }.should be_true
      File.file?(File.join(res_dir, "assets", "models", "drone.bin")).should be_true

      # Re-build after deleting .bin sidecar must restore .bin from CacheStore!
      File.delete(File.join(res_dir, "assets", "models", "drone.bin"))
      stdout_io.clear
      Geode::CLI.run(["build", "-m", manifest_path, "--only", "drone_gltf", "--json"], stdout_io, stderr_io).should eq(0)
      File.file?(File.join(res_dir, "assets", "models", "drone.bin")).should be_true

      # Auto-2D rule merged over external godot.import_config AND excluded /addons/** audio -> strict check passes cleanly!
      stdout_io.clear
      chk_code = Geode::CLI.run(["imports", "-m", manifest_path, "--check", "--strict", "--json"], stdout_io, stderr_io)
      chk_code.should eq(0), "Expected strict imports check to pass, got #{chk_code}: #{stdout_io}"
    end
  end

  it "does not report budget.duplicate_image across LOD siblings of the same model while still catching distinct duplicates" do
    with_temp_dir do |dir|
      raw_models = File.join(dir, "raw", "models")
      res_dir = File.join(dir, "game")
      FileUtils.mkdir_p(raw_models)
      FileUtils.mkdir_p(res_dir)
      File.write(File.join(res_dir, "project.godot"), "config_version=5\n")

      tex_path = File.join(dir, "raw", "noisy.png")
      write_noisy_png(tex_path, 64, 64)
      png_bytes = File.open(tex_path, "rb", &.getb_to_end)
      png_bytes.size.should be > 1024

      write_textured_grid_glb = ->(target_path : String) do
        tmp_gltf = File.join(dir, "_tmp_grid.gltf")
        write_grid_gltf(tmp_gltf, cols: 6, rows: 6)
        doc = Facet.load(tmp_gltf)
        buf0 = doc.buffers[0].not_nil!
        combined = Bytes.new(buf0.size + png_bytes.size)
        buf0.copy_to(combined)
        png_bytes.copy_to(combined + buf0.size)
        doc.buffers = [combined.as(Bytes?)]
        doc.root.buffers.not_nil![0].uri = nil
        doc.root.buffers.not_nil![0].byte_length = combined.size
        views = doc.root.buffer_views.not_nil!
        views << Facet::Schema::BufferView.new(buffer: 0, byte_offset: buf0.size, byte_length: png_bytes.size)
        doc.root.images = [Facet::Schema::Image.new(name: "Noisy", mime_type: "image/png", buffer_view: views.size - 1)]
        doc.root.textures = [Facet::Schema::Texture.new(source: 0)]
        doc.root.materials = [Facet::Schema::Material.new(
          name: "Mat",
          pbr_metallic_roughness: Facet::Schema::PBRMetallicRoughness.new(
            base_color_texture: Facet::Schema::TextureInfo.new(index: 0)
          )
        )]
        doc.root.meshes.not_nil![0].primitives[0].material = 0
        Facet::Packer.save_document(doc, target_path)
        File.delete?(tmp_gltf)
      end

      write_textured_grid_glb.call(File.join(raw_models, "beacon.glb"))

      manifest_path = File.join(dir, "geode.yml")
      File.write(manifest_path, <<-YAML)
        version: 1
        target: generic
        source_root: ./raw
        res_root: ./game
        budgets:
          forbid_duplicates: true
        pipelines:
          - name: meshes
            provider: facet.3d
            source: models
            output: assets/models
            options:
              lod_tiers: "0.5@128"
        YAML

      stdout_io = IO::Memory.new
      stderr_io = IO::Memory.new
      Geode::CLI.run(["build", "-m", manifest_path, "--json"], stdout_io, stderr_io).should eq(0)

      # beacon.glb + beacon_lod1.glb share the same 64x64 embedded PNG -> NOT flagged as a duplicate!
      stdout_io.clear
      chk_ok = Geode::CLI.run(["check", "-m", manifest_path, "--json"], stdout_io, stderr_io)
      chk_ok.should eq(0), "Expected LOD siblings not to trigger duplicate_image: #{stdout_io}"
      JSON.parse(stdout_io.to_s)["duplicate_image_groups"].as_i.should eq(0)

      # Distinct model clone.glb sharing the same embedded PNG -> MUST trigger budget.duplicate_image!
      write_textured_grid_glb.call(File.join(raw_models, "clone.glb"))
      Geode::CLI.run(["build", "-m", manifest_path, "--json"], stdout_io, stderr_io).should eq(0)
      stdout_io.clear
      chk_dup = Geode::CLI.run(["check", "-m", manifest_path, "--json"], stdout_io, stderr_io)
      chk_dup.should eq(2)
      dup_rep = JSON.parse(stdout_io.to_s)
      dup_rep["duplicate_image_groups"].as_i.should be >= 1
      dup_rep["diagnostics"].as_a.map(&.["rule"].as_s).should contain("budget.duplicate_image")
    end
  end

  it "warns on godot4 compress, caches in-place cooks immediately, prunes GLB leftovers, and warns on 0% LOD reduction" do
    with_temp_dir do |dir|
      models_dir = File.join(dir, "models")
      sprites_dir = File.join(dir, "sprites")
      FileUtils.mkdir_p(models_dir)
      FileUtils.mkdir_p(sprites_dir)
      File.write(File.join(dir, "project.godot"), "config_version=5\n")

      # In-place sprite + minimal 2-tri bordered quad mesh
      write_noisy_png(File.join(sprites_dir, "badge.png"), 32, 32)
      tmp_gltf = File.join(dir, "_quad.gltf")
      write_grid_gltf(tmp_gltf, cols: 1, rows: 1)
      doc = Facet.load(tmp_gltf)
      png_bytes = File.open(File.join(sprites_dir, "badge.png"), "rb", &.getb_to_end)
      buf0 = doc.buffers[0].not_nil!
      combined = Bytes.new(buf0.size + png_bytes.size)
      buf0.copy_to(combined)
      png_bytes.copy_to(combined + buf0.size)
      doc.buffers = [combined.as(Bytes?)]
      doc.root.buffers.not_nil![0].uri = nil
      doc.root.buffers.not_nil![0].byte_length = combined.size
      views = doc.root.buffer_views.not_nil!
      views << Facet::Schema::BufferView.new(buffer: 0, byte_offset: buf0.size, byte_length: png_bytes.size)
      doc.root.images = [Facet::Schema::Image.new(name: "BadgeTex", mime_type: "image/png", buffer_view: views.size - 1)]
      doc.root.textures = [Facet::Schema::Texture.new(source: 0)]
      doc.root.materials = [Facet::Schema::Material.new(
        name: "Mat",
        pbr_metallic_roughness: Facet::Schema::PBRMetallicRoughness.new(
          base_color_texture: Facet::Schema::TextureInfo.new(index: 0)
        )
      )]
      doc.root.meshes.not_nil![0].primitives[0].material = 0
      glb_path = File.join(models_dir, "quad.glb")
      Facet::Packer.save_document(doc, glb_path)
      File.delete?(tmp_gltf)

      manifest_path = File.join(dir, "geode.yml")
      File.write(manifest_path, <<-YAML)
        version: 1
        target: godot4
        source_root: .
        res_root: .
        pipelines:
          - name: inplace_sprites
            provider: strata.sprite
            source: sprites
            output: sprites
            options:
              format: png
          - name: quad_mesh
            provider: facet.3d
            source: models
            output: models
            match: ["quad.glb"]
            options:
              format: webp
              compress: true
              lod_tiers: "0.5"
              lod_lock_border: true
        YAML

      stdout_io = IO::Memory.new
      stderr_io = IO::Memory.new

      # 1. check warns on EXT_meshopt_compression under godot4 (but not under generic)
      Geode::CLI.run(["check", "-m", manifest_path, "--json"], stdout_io, stderr_io).should eq(0)
      check_rules = JSON.parse(stdout_io.to_s)["diagnostics"].as_a.map(&.["rule"].as_s)
      check_rules.should contain("manifest.godot4_unsupported_extension")

      generic_manifest = File.join(dir, "geode_generic.yml")
      File.write(generic_manifest, File.read(manifest_path).sub("target: godot4", "target: generic"))
      stdout_io.clear
      Geode::CLI.run(["check", "-m", generic_manifest, "--json"], stdout_io, stderr_io).should eq(0)
      JSON.parse(stdout_io.to_s)["diagnostics"].as_a.map(&.["rule"].as_s).should_not contain("manifest.godot4_unsupported_extension")

      # Seed an older extracted .png sidecar + .import leftover before cooking GLB to WebP
      leftover_png = File.join(models_dir, "quad_BadgeTex.png")
      File.write(leftover_png, png_bytes)
      File.write("#{leftover_png}.import", "[remap]\nimporter=\"texture\"\n")
      stale_time = Time.utc - 10.minutes
      File.utime(stale_time, stale_time, leftover_png)

      # 2. Run 1 cooks in-place and warns on 0% LOD reduction; Run 2 hits 100% cache immediately!
      stdout_io.clear
      Geode::CLI.run(["build", "-m", manifest_path, "--json"], stdout_io, stderr_io).should eq(0)
      b1 = JSON.parse(stdout_io.to_s)
      b1["cooked_units"].as_i.should eq(2)
      b1["warnings"].as_a.map(&.["rule"].as_s).should contain("facet.lod_no_reduction")

      stdout_io.clear
      Geode::CLI.run(["build", "-m", manifest_path, "--json"], stdout_io, stderr_io).should eq(0)
      b2 = JSON.parse(stdout_io.to_s)
      b2["cooked_units"].as_i.should eq(0)
      b2["cached_units"].as_i.should eq(2)

      # 3. Godot4 imports --prune-orphans removes older cross-ext .png leftover + its .import sidecar
      File.file?(leftover_png).should be_true
      stdout_io.clear
      Geode::CLI.run(["imports", "-m", manifest_path, "--prune-orphans", "--json"], stdout_io, stderr_io).should eq(0)
      File.exists?(leftover_png).should be_false
      File.exists?("#{leftover_png}.import").should be_false
    end
  end
end
