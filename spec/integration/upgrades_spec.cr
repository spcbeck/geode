require "../spec_helper"

private def write_embedded_png_glb(path : String, image_name : String, r : Float32, g : Float32, b : Float32, size : Int32 = 4) : Bytes
  FileUtils.mkdir_p(File.dirname(path))
  img = Luster::Image.new(size, size, Luster::ColorSpace::SRGB)
  size.times { |y| size.times { |x| img.set_pixel(x, y, r, g, b, 1.0_f32) } }
  emb_png = Luster::Codec.encode(img, Luster::Format::PNG)

  gltf_json = {
    "asset"       => {"version" => "2.0"},
    "buffers"     => [{"byteLength" => emb_png.size}],
    "bufferViews" => [{"buffer" => 0, "byteOffset" => 0, "byteLength" => emb_png.size}],
    "images"      => [{"name" => image_name, "mimeType" => "image/png", "bufferView" => 0}],
  }.to_json.to_slice

  glb_bytes = Facet::GLB::Writer.to_bytes(gltf_json, emb_png)
  File.open(path, "wb", &.write(glb_bytes))
  emb_png
end

private def write_embedded_webp_glb(path : String, image_name : String, img : Luster::Image) : Bytes
  FileUtils.mkdir_p(File.dirname(path))
  emb_webp = Luster::Codec.encode(img, Luster::Format::WebP, quality: 100, lossless: true)

  buf = IO::Memory.new
  buf.write(emb_webp)
  while buf.pos % 4 != 0
    buf.write_byte(0_u8)
  end
  idx_off = buf.pos
  [0_u16, 1_u16, 2_u16].each { |idx| buf.write_bytes(idx, IO::ByteFormat::LittleEndian) }
  while buf.pos % 4 != 0
    buf.write_byte(0_u8)
  end
  pos_off = buf.pos
  [
    0.0_f32, 0.0_f32, 0.0_f32,
    1.0_f32, 0.0_f32, 0.0_f32,
    0.0_f32, 1.0_f32, 0.0_f32,
  ].each { |val| buf.write_bytes(val, IO::ByteFormat::LittleEndian) }
  uv_off = buf.pos
  [
    0.0_f32, 0.0_f32,
    1.0_f32, 0.0_f32,
    0.0_f32, 1.0_f32,
  ].each { |val| buf.write_bytes(val, IO::ByteFormat::LittleEndian) }
  bin_slice = buf.to_slice

  gltf_json = {
    "asset"       => {"version" => "2.0"},
    "scene"       => 0,
    "scenes"      => [{"nodes" => [0]}],
    "nodes"       => [{"name" => "Quad", "mesh" => 0}],
    "meshes"      => [{"name" => "Tri", "primitives" => [{"attributes" => {"POSITION" => 1, "TEXCOORD_0" => 2}, "indices" => 0, "material" => 0}]}],
    "materials"   => [{"name" => "Mat", "pbrMetallicRoughness" => {"baseColorTexture" => {"index" => 0}}}],
    "textures"    => [{"source" => 0}],
    "images"      => [{"name" => image_name, "mimeType" => "image/webp", "bufferView" => 0}],
    "buffers"     => [{"byteLength" => bin_slice.size}],
    "bufferViews" => [
      {"buffer" => 0, "byteOffset" => 0, "byteLength" => emb_webp.size},
      {"buffer" => 0, "byteOffset" => idx_off, "byteLength" => 6, "target" => 34963},
      {"buffer" => 0, "byteOffset" => pos_off, "byteLength" => 36, "target" => 34962},
      {"buffer" => 0, "byteOffset" => uv_off, "byteLength" => 24, "target" => 34962},
    ],
    "accessors" => [
      {"bufferView" => 1, "componentType" => 5123, "count" => 3, "type" => "SCALAR", "min" => [0], "max" => [2]},
      {"bufferView" => 2, "componentType" => 5126, "count" => 3, "type" => "VEC3", "min" => [0.0, 0.0, 0.0], "max" => [1.0, 1.0, 0.0]},
      {"bufferView" => 3, "componentType" => 5126, "count" => 3, "type" => "VEC2"},
    ],
  }.to_json.to_slice

  glb_bytes = Facet::GLB::Writer.to_bytes(gltf_json, bin_slice)
  File.open(path, "wb", &.write(glb_bytes))
  emb_webp
end

describe "Geode large-project performance, scoping, release staging, and auditing upgrades" do
  it "scopes geode imports to a single GLB, caches GLB hashes across runs, and scopes geode check --only/--tag" do
    with_temp_dir do |dir|
      res_dir = File.join(dir, "game")
      pack_a_models = File.join(res_dir, "packs", "alpha", "models")
      pack_b_tex = File.join(res_dir, "packs", "beta", "textures")
      FileUtils.mkdir_p(pack_a_models)
      FileUtils.mkdir_p(pack_b_tex)
      File.write(File.join(res_dir, "project.godot"), "config_version=5\n")

      glb_a1 = File.join(pack_a_models, "ship_a.glb")
      emb_a1 = write_embedded_png_glb(glb_a1, "hull_basecolor", 0.9_f32, 0.2_f32, 0.1_f32)
      sib_a1 = File.join(pack_a_models, "ship_a_hull_basecolor.png")
      write_solid_png(sib_a1, 4, 4, 0.0_f32, 0.0_f32, 0.0_f32)
      File.write("#{sib_a1}.import", <<-IMP + "\n")
        [remap]
        importer="texture"

        [params]
        compress/mode=2
        compress/normal_map=0
        mipmaps/generate=true
        process/size_limit=0
        IMP

      glb_a2 = File.join(pack_a_models, "ship_b.glb")
      write_embedded_png_glb(glb_a2, "hull_basecolor", 0.2_f32, 0.8_f32, 0.3_f32)
      sib_a2 = File.join(pack_a_models, "ship_b_hull_basecolor.png")
      File.open(sib_a2, "wb", &.write(File.open(glb_a2, "rb", &.getb_to_end)[0, 16])) # stale

      # Unrelated pack_b has a broken .import file that should NOT fail scoped alpha checks!
      broken_png = File.join(pack_b_tex, "broken_normal.png")
      write_solid_png(broken_png, 512, 512, 0.5_f32, 0.5_f32, 1.0_f32, color_space: Luster::ColorSpace::Linear)
      File.write("#{broken_png}.import", <<-IMP + "\n")
        [remap]
        importer="texture"

        [params]
        compress/mode=0
        compress/normal_map=0
        mipmaps/generate=false
        IMP

      manifest_path = File.join(dir, "geode.yml")
      File.write(manifest_path, <<-YAML)
        version: 1
        target: godot4
        source_root: ./game
        res_root: ./game
        cache_dir: ./.geode-cache
        pipelines:
          - name: alpha_models
            provider: facet.3d
            source: res://packs/alpha/models
            output: packs/alpha/models
            tags: [alpha]
          - name: beta_tex
            provider: luster.pbr
            source: res://packs/beta/textures
            output: packs/beta/textures
            tags: [beta]
        godot:
          sync_glb_textures: true
          import_rules:
            defaults:
              kind: auto
              compress_mode: 2
              mipmaps: true
              max_size: 2048
        YAML

      stdout_io = IO::Memory.new
      stderr_io = IO::Memory.new

      # 1. Scoped single-GLB imports check catches only ship_a's stale sibling, ignoring ship_b and pack_b.
      code = Geode::CLI.run(["imports", "-m", manifest_path, "--check", "-j", "4", glb_a1, "--json"], stdout_io, stderr_io)
      code.should eq(2)
      res1 = JSON.parse(stdout_io.to_s)
      res1["glb_textures_stale"].as_i.should eq(1)
      res1["glb_cache_misses"].as_i.should eq(1)
      res1["glb_cache_hits"].as_i.should eq(0)
      File.file?(File.join(dir, ".geode-cache", "glb_sync_cache.json")).should be_true

      # 2. Enforce scoped single GLB syncs ship_a without touching ship_b or pack_b.
      stdout_io.clear
      code = Geode::CLI.run(["imports", "-m", manifest_path, "-j", "4", glb_a1, "--json"], stdout_io, stderr_io)
      code.should eq(0)
      res2 = JSON.parse(stdout_io.to_s)
      res2["glb_textures_synced"].as_i.should eq(1)
      res2["glb_cache_hits"].as_i.should eq(1)
      res2["glb_cache_misses"].as_i.should eq(0)
      File.open(sib_a1, "rb", &.getb_to_end).should eq(emb_a1)
      File.size(sib_a2).should eq(16)

      # 3. Repeated check on ship_a is a full cache hit and passes cleanly.
      stdout_io.clear
      code = Geode::CLI.run(["imports", "-m", manifest_path, "--check", "-j", "4", glb_a1, "--json"], stdout_io, stderr_io)
      code.should eq(0)
      res3 = JSON.parse(stdout_io.to_s)
      res3["glb_cache_hits"].as_i.should eq(1)
      res3["glb_cache_misses"].as_i.should eq(0)

      # 4. Mutating glb_a1 invalidates its cache entry and triggers a cache miss.
      new_emb = write_embedded_png_glb(glb_a1, "hull_basecolor", 0.1_f32, 0.1_f32, 0.9_f32)
      stdout_io.clear
      code = Geode::CLI.run(["imports", "-m", manifest_path, "--check", "-j", "4", glb_a1, "--json"], stdout_io, stderr_io)
      code.should eq(2)
      res4 = JSON.parse(stdout_io.to_s)
      res4["glb_cache_misses"].as_i.should eq(1)
      res4["glb_textures_stale"].as_i.should eq(1)

      # 5. Scoped geode check --tag alpha fails only on ship_b (stale), then after syncing alpha passes
      #    even though pack_b still has a broken .import file!
      stdout_io.clear
      Geode::CLI.run(["imports", "-m", manifest_path, "--tag", "alpha", "-j", "4", "--json"], stdout_io, stderr_io).should eq(0)
      File.open(sib_a1, "rb", &.getb_to_end).should eq(new_emb)
      File.open(sib_a2, "rb", &.getb_to_end).should_not eq(File.open(glb_a2, "rb", &.getb_to_end)[0, 16])

      # Ensure alpha extracted textures have compliant .import files for the scoped check.
      File.write("#{sib_a2}.import", File.read("#{sib_a1}.import"))
      stdout_io.clear
      code = Geode::CLI.run(["check", "-m", manifest_path, "--tag", "alpha", "--strict", "--json"], stdout_io, stderr_io)
      code.should eq(0), "Expected scoped check --tag alpha to pass despite broken pack_b, got: #{stdout_io}"

      # Unscoped check still catches pack_b's broken .import!
      stdout_io.clear
      Geode::CLI.run(["check", "-m", manifest_path, "--strict", "--json"], stdout_io, stderr_io).should eq(2)
    end
  end

  it "stages isolated CoW builds via --profile --tag --output-root --cow without polluting main repo" do
    with_temp_dir do |dir|
      raw_a = File.join(dir, "raw", "pack_a")
      raw_b = File.join(dir, "raw", "pack_b")
      res_dir = File.join(dir, "game")
      staged_dir = File.join(dir, "staged_ios")
      [raw_a, raw_b, res_dir].each { |path| FileUtils.mkdir_p(path) }
      File.write(File.join(res_dir, "project.godot"), "config_version=5\n")
      File.write(File.join(res_dir, "existing_marker.txt"), "keep-me\n")

      write_solid_png(File.join(raw_a, "banner.png"), 64, 64, 0.8_f32, 0.3_f32, 0.2_f32)
      write_solid_png(File.join(raw_b, "other.png"), 64, 64, 0.2_f32, 0.8_f32, 0.3_f32)

      manifest_path = File.join(dir, "geode.yml")
      File.write(manifest_path, <<-YAML)
        version: 1
        target: godot4
        source_root: ./raw
        res_root: ./game
        cache_dir: ./.geode-cache
        pipelines:
          - name: pack_a_ui
            provider: strata.sprite
            source: pack_a
            output: packs/a/ui
            tags: [pack-a]
            options:
              max_size: 64
          - name: pack_b_ui
            provider: strata.sprite
            source: pack_b
            output: packs/b/ui
            tags: [pack-b]
            options:
              max_size: 64
        profiles:
          release-ios:
            providers:
              strata.sprite:
                options:
                  max_size: 16
        YAML

      stdout_io = IO::Memory.new
      stderr_io = IO::Memory.new

      code = Geode::CLI.run([
        "build", "-m", manifest_path,
        "--profile", "release-ios",
        "--tag", "pack-a",
        "--output-root", staged_dir,
        "--cow", "--json",
      ], stdout_io, stderr_io)
      code.should eq(0), "Staged build failed: #{stderr_io}"

      build_json = JSON.parse(stdout_io.to_s)
      build_json["output_root"].as_s.should eq(File.expand_path(staged_dir))
      build_json["cow_staged"].as_bool.should be_true

      # Staged copy has project.godot, existing_marker.txt, and downscaled 16x16 banner.png.
      File.file?(File.join(staged_dir, "project.godot")).should be_true
      File.file?(File.join(staged_dir, "existing_marker.txt")).should be_true
      staged_banner = File.join(staged_dir, "packs/a/ui/banner.png")
      File.file?(staged_banner).should be_true
      Luster.inspect_file(staged_banner).width.should eq(16)

      # Main res_root was NOT modified, and pack_b was NOT cooked.
      File.exists?(File.join(res_dir, "packs/a/ui/banner.png")).should be_false
      File.exists?(File.join(staged_dir, "packs/b/ui/other.png")).should be_false

      # Main ledger.json was NOT polluted with staged_dir paths.
      ledger_path = File.join(dir, ".geode-cache", "ledger.json")
      if File.file?(ledger_path)
        File.read(ledger_path).should_not contain(staged_dir)
      end

      # Inspecting with --output-root reads from staged_dir.
      stdout_io.clear
      Geode::CLI.run(["inspect", "-m", manifest_path, "--tag", "pack-a", "--output-root", staged_dir, "--json"], stdout_io, stderr_io).should eq(0)
      insp = JSON.parse(stdout_io.to_s)
      insp["total_assets"].as_i.should eq(1)
      insp["assets"][0]["width"].as_i.should eq(16)
    end
  end

  it "discovers multi-livery *_basecolor, bare normal.png, *_data, and unmatched maps in luster.pbr and enforces normal/ORM lints" do
    with_temp_dir do |dir|
      raw_ships = File.join(dir, "raw", "ships")
      res_dir = File.join(dir, "game")
      FileUtils.mkdir_p(raw_ships)
      FileUtils.mkdir_p(res_dir)
      File.write(File.join(res_dir, "project.godot"), "config_version=5\n")

      # Multi-livery folder: two liveries sharing bare normal.png + *_data.png + unmatched decal.png
      write_solid_png(File.join(raw_ships, "livery1_basecolor.png"), 4, 4, 0.9_f32, 0.1_f32, 0.1_f32)
      write_solid_png(File.join(raw_ships, "livery2_basecolor.png"), 4, 4, 0.1_f32, 0.2_f32, 0.9_f32)
      write_solid_png(File.join(raw_ships, "normal.png"), 4, 4, 0.5_f32, 0.5_f32, 1.0_f32, color_space: Luster::ColorSpace::Linear)
      write_solid_png(File.join(raw_ships, "hull_data.png"), 4, 4, 0.3_f32, 0.6_f32, 0.9_f32, color_space: Luster::ColorSpace::Linear)
      write_solid_png(File.join(raw_ships, "decal_badge.png"), 4, 4, 1.0_f32, 1.0_f32, 0.0_f32)

      manifest_path = File.join(dir, "geode.yml")
      File.write(manifest_path, <<-YAML)
        version: 1
        target: godot4
        source_root: ./raw
        res_root: ./game
        pipelines:
          - name: ship_tex
            provider: luster.pbr
            source: ships
            output: assets/textures/ships
            options:
              format: png
              include_unmatched: true
              emit_material: false
            budgets:
              require_pot: true
              check_normal_maps: true
              check_orm: true
        YAML

      stdout_io = IO::Memory.new
      stderr_io = IO::Memory.new

      Geode::CLI.run(["build", "-m", manifest_path, "--json"], stdout_io, stderr_io).should eq(0)
      out_tex = File.join(res_dir, "assets", "textures", "ships")
      File.file?(File.join(out_tex, "livery1_albedo.png")).should be_true
      File.file?(File.join(out_tex, "livery2_albedo.png")).should be_true
      File.file?(File.join(out_tex, "normal.png")).should be_true
      File.file?(File.join(out_tex, "hull_data.png")).should be_true
      File.file?(File.join(out_tex, "decal_badge.png")).should be_true

      stdout_io.clear
      Geode::CLI.run(["inspect", "-m", manifest_path, "--json"], stdout_io, stderr_io).should eq(0)
      insp = JSON.parse(stdout_io.to_s)
      insp["total_assets"].as_i.should eq(5)

      # Corrupt normal.png with negative Z (blue=0.1) and add a black-AO ORM map to test check_normal_maps / check_orm.
      write_solid_png(File.join(raw_ships, "normal.png"), 4, 4, 0.5_f32, 0.5_f32, 0.1_f32, color_space: Luster::ColorSpace::Linear)
      write_solid_png(File.join(raw_ships, "livery1_orm.png"), 4, 4, 0.0_f32, 0.0_f32, 0.5_f32, color_space: Luster::ColorSpace::Linear)

      stdout_io.clear
      Geode::CLI.run(["build", "-m", manifest_path, "--json"], stdout_io, stderr_io).should eq(0)
      stdout_io.clear
      Geode::CLI.run(["check", "-m", manifest_path, "--json"], stdout_io, stderr_io).should eq(2)
      chk = JSON.parse(stdout_io.to_s)
      rules = chk["diagnostics"].as_a.map(&.["rule"].as_s)
      rules.should contain("pbr.normal_non_unit")
      rules.should contain("pbr.orm_zero_ao")
    end
  end

  it "accounts for GLB extracted textures in inspect/diff without double-counting VRAM and enforces PCK & tag budgets" do
    with_temp_dir do |dir|
      res_dir = File.join(dir, "game")
      models_dir = File.join(res_dir, "packs", "core", "models")
      imported_dir = File.join(res_dir, ".godot", "imported")
      FileUtils.mkdir_p(models_dir)
      FileUtils.mkdir_p(imported_dir)
      File.write(File.join(res_dir, "project.godot"), "config_version=5\n")

      glb_path = File.join(models_dir, "fighter.glb")
      emb_bytes = write_embedded_png_glb(glb_path, "Image_0", 0.5_f32, 0.6_f32, 0.7_f32, size: 64)
      sib_path = File.join(models_dir, "fighter_Image_0.png")
      File.open(sib_path, "wb", &.write(emb_bytes))
      File.write("#{sib_path}.import", <<-IMP + "\n")
        [remap]
        path="res://.godot/imported/fighter_Image_0.png-abc.ctex"

        [deps]
        dest_files=["res://.godot/imported/fighter_Image_0.png-abc.ctex"]

        [params]
        compress/mode=2
        mipmaps/generate=true
        IMP
      File.write(File.join(imported_dir, "fighter_Image_0.png-abc.ctex"), "X" * 4096)

      manifest_path = File.join(dir, "geode.yml")
      File.write(manifest_path, <<-YAML)
        version: 1
        target: godot4
        source_root: ./game
        res_root: ./game
        pipelines:
          - name: core_models
            provider: facet.3d
            source: res://packs/core/models
            output: packs/core/models
            tags: [core-sandbox]
        budgets:
          vram_format: astc_4x4
          max_pck_estimate: "2KB"
          by_tag:
            core-sandbox:
              max_bundle_bytes: "2KB"
        YAML

      stdout_io = IO::Memory.new
      stderr_io = IO::Memory.new

      Geode::CLI.run(["inspect", "-m", manifest_path, "--json"], stdout_io, stderr_io).should eq(0)
      insp = JSON.parse(stdout_io.to_s)
      insp["total_assets"].as_i.should eq(2)
      insp["extracted_texture_disk_bytes"].as_i64.should eq(File.size(sib_path).to_i64)
      insp["extracted_texture_vram_bytes"].as_i64.should be > 0_i64
      insp["estimated_pck_bytes"].as_i64.should be > 4096_i64

      # Extracted texture record has vram_bytes == 0 (no double-counting against GLB VRAM).
      ext_rec = insp["assets"].as_a.find! { |rec| rec["category"].as_s == "glb_extracted_texture" }
      ext_rec["vram_bytes"].as_i64.should eq(0_i64)
      glb_rec = insp["assets"].as_a.find! { |rec| rec["category"].as_s == "3d" }
      glb_rec["vram_bytes"].as_i64.should be > 0_i64
      insp["total_vram_bytes"].as_i64.should eq(glb_rec["vram_bytes"].as_i64)

      # Check fails on both global max_pck_estimate and tag max_bundle_bytes.
      stdout_io.clear
      Geode::CLI.run(["check", "-m", manifest_path, "--json"], stdout_io, stderr_io).should eq(2)
      rules = JSON.parse(stdout_io.to_s)["diagnostics"].as_a.map(&.["rule"].as_s)
      rules.should contain("budget.max_pck_estimate")
      rules.should contain("budget.tag.max_bundle_bytes")
    end
  end

  it "detects and prunes unused extracted GLB textures via geode audit-unused and forbid_unused_assets" do
    with_temp_dir do |dir|
      res_dir = File.join(dir, "game")
      models_dir = File.join(res_dir, "assets", "models")
      imported_dir = File.join(res_dir, ".godot", "imported")
      FileUtils.mkdir_p(models_dir)
      FileUtils.mkdir_p(imported_dir)
      File.write(File.join(res_dir, "project.godot"), "config_version=5\n")

      # Active GLB with WebP extracted texture referenced by .glb.import
      img = Luster::Image.new(4, 4, Luster::ColorSpace::SRGB)
      4.times { |y| 4.times { |x| img.set_pixel(x, y, 0.4_f32, 0.7_f32, 0.2_f32, 1.0_f32) } }
      glb_path = File.join(models_dir, "crate.glb")
      emb_webp = write_embedded_webp_glb(glb_path, "albedo", img)

      active_webp = File.join(models_dir, "crate_albedo.webp")
      File.open(active_webp, "wb", &.write(emb_webp))
      File.write("#{active_webp}.import", <<-IMP + "\n")
        [remap]
        path="res://.godot/imported/crate_albedo.webp-111.ctex"
        uid="uid://active_crate_uid"
        IMP
      File.write(File.join(imported_dir, "crate_albedo.webp-111.ctex"), "active-ctex")

      File.write("#{glb_path}.import", <<-IMP + "\n")
        [params]
        _subresources={"images":{"albedo":{"save_to_file/path":"res://assets/models/crate_albedo.webp"}}}
        IMP

      # Stale legacy .png extraction (unreferenced anywhere!) + its .import + .ctex
      stale_png = File.join(models_dir, "crate_albedo.png")
      write_solid_png(stale_png, 4, 4, 0.9_f32, 0.1_f32, 0.1_f32)
      File.write("#{stale_png}.import", <<-IMP + "\n")
        [remap]
        path="res://.godot/imported/crate_albedo.png-999.ctex"
        uid="uid://stale_crate_uid"
        IMP
      stale_ctex = File.join(imported_dir, "crate_albedo.png-999.ctex")
      File.write(stale_ctex, "stale-ctex-payload")

      # Sibling texture referenced via uid:// in a .tscn file must NOT be flagged as unused!
      tscn_ref_png = File.join(models_dir, "crate_icon.png")
      write_solid_png(tscn_ref_png, 4, 4, 0.2_f32, 0.2_f32, 0.9_f32)
      File.write("#{tscn_ref_png}.import", <<-IMP + "\n")
        [remap]
        uid="uid://icon_uid_123"
        IMP
      File.write(File.join(res_dir, "icon_card.tscn"), "[ext_resource type=\"Texture2D\" path=\"uid://icon_uid_123\" id=\"1\"]\n")

      manifest_path = File.join(dir, "geode.yml")
      File.write(manifest_path, <<-YAML)
        version: 1
        target: godot4
        source_root: ./game
        res_root: ./game
        pipelines:
          - name: models
            provider: facet.3d
            source: res://assets/models
            output: assets/models
        budgets:
          forbid_unused_assets: true
        YAML

      stdout_io = IO::Memory.new
      stderr_io = IO::Memory.new

      # 1. geode audit-unused detects only crate_albedo.png (exit 2).
      code = Geode::CLI.run(["audit-unused", "-m", manifest_path, "--json"], stdout_io, stderr_io)
      code.should eq(2)
      audit_json = JSON.parse(stdout_io.to_s)
      unused_paths = audit_json["unused_assets"].as_a.map(&.["logical_path"].as_s)
      unused_paths.should eq(["res://assets/models/crate_albedo.png"])

      # 2. geode check also catches forbid_unused_assets.
      stdout_io.clear
      Geode::CLI.run(["check", "-m", manifest_path, "--json"], stdout_io, stderr_io).should eq(2)
      chk_rules = JSON.parse(stdout_io.to_s)["diagnostics"].as_a.map(&.["rule"].as_s)
      chk_rules.should contain("godot4.unused_extracted_texture")

      # 3. geode audit-unused --prune deletes stale_png, stale_png.import, and stale_ctex while preserving active files.
      stdout_io.clear
      Geode::CLI.run(["audit-unused", "-m", manifest_path, "--prune", "--json"], stdout_io, stderr_io).should eq(0)
      File.exists?(stale_png).should be_false
      File.exists?("#{stale_png}.import").should be_false
      File.exists?(stale_ctex).should be_false
      File.file?(active_webp).should be_true
      File.file?(tscn_ref_png).should be_true

      # 4. Subsequent audit-unused passes cleanly.
      stdout_io.clear
      Geode::CLI.run(["audit-unused", "-m", manifest_path, "--json"], stdout_io, stderr_io).should eq(0)
    end
  end

  it "detects cross-format pixel duplicates (WebP in GLB vs PNG on disk) when duplicate_mode is pixels" do
    with_temp_dir do |dir|
      raw_models = File.join(dir, "raw", "models")
      raw_tex = File.join(dir, "raw", "tex")
      res_dir = File.join(dir, "game")
      [raw_models, raw_tex, res_dir].each { |path| FileUtils.mkdir_p(path) }
      File.write(File.join(res_dir, "project.godot"), "config_version=5\n")

      # Noisy 128x128 image (> 1024 bytes as both PNG and lossless WebP)
      img = Luster::Image.new(128, 128, Luster::ColorSpace::SRGB)
      128.times do |y|
        128.times do |x|
          val = ((x * 73 ^ y * 151) & 255).to_f32 / 255.0_f32
          img.set_pixel(x, y, val, val * 0.6_f32, 1.0_f32 - val, 1.0_f32)
        end
      end

      write_embedded_webp_glb(File.join(raw_models, "prop.glb"), "shared_tex", img)
      Luster.write(File.join(raw_tex, "shared_albedo.png"), img, format: Luster::Format::PNG)

      manifest_path = File.join(dir, "geode.yml")
      File.write(manifest_path, <<-YAML)
        version: 1
        target: godot4
        source_root: ./raw
        res_root: ./game
        pipelines:
          - name: models
            provider: facet.3d
            source: models
            output: assets/models
          - name: textures
            provider: luster.pbr
            source: tex
            output: assets/tex
            options:
              format: png
              emit_material: false
        budgets:
          forbid_duplicates: true
          duplicate_mode: pixels
        YAML

      stdout_io = IO::Memory.new
      stderr_io = IO::Memory.new
      Geode::CLI.run(["build", "-m", manifest_path, "--json"], stdout_io, stderr_io).should eq(0)

      stdout_io.clear
      code = Geode::CLI.run(["check", "-m", manifest_path, "--json"], stdout_io, stderr_io)
      code.should eq(2)
      chk = JSON.parse(stdout_io.to_s)
      chk["duplicate_image_groups"].as_i.should eq(1)
      rules = chk["diagnostics"].as_a.map(&.["rule"].as_s)
      rules.should contain("budget.duplicate_image")
    end
  end

  it "enforces chime loop_globs, chime.randomizer preserve_subdirs/stream budgets, and strata exact_size/aspect_ratio/forbid_unused_alpha/require_lossless" do
    with_temp_dir do |dir|
      raw_audio = File.join(dir, "raw", "audio", "footsteps")
      raw_sprites = File.join(dir, "raw", "sprites")
      res_dir = File.join(dir, "game")
      [raw_audio, raw_sprites, res_dir].each { |path| FileUtils.mkdir_p(path) }
      File.write(File.join(res_dir, "project.godot"), "config_version=5\n")

      # Audio: ambient_hum.wav (no _loop suffix, matched by loop_globs) + two variations for randomizer
      buf = Chime::AudioBuffer.sine(frames: 4410, sample_rate: 44100, channels: 1, frequency: 220.0, amplitude: 0.2_f32)
      Chime.write(File.join(dir, "raw", "audio", "ambient_hum.wav"), buf, format: Chime::Format::WAV, bit_depth: 16)
      Chime.write(File.join(raw_audio, "step_01.wav"), buf, format: Chime::Format::WAV, bit_depth: 16)
      Chime.write(File.join(raw_audio, "step_02.wav"), buf, format: Chime::Format::WAV, bit_depth: 16)

      # Sprite: 32x16 opaque PNG with alpha channel (violates exact_size 32x32, aspect_ratio 1:1, forbid_unused_alpha)
      write_solid_png(File.join(raw_sprites, "badge.png"), 32, 16, 0.8_f32, 0.2_f32, 0.2_f32, a: 1.0_f32)

      manifest_path = File.join(dir, "geode.yml")
      File.write(manifest_path, <<-YAML)
        version: 1
        target: godot4
        source_root: ./raw
        res_root: ./game
        pipelines:
          - name: sfx
            provider: chime.audio
            source: audio
            output: assets/audio
            options:
              format: ogg
            budgets:
              loop_globs: ["ambient_*.ogg"]
          - name: sfx_rand
            provider: chime.randomizer
            depends_on: [sfx]
            source: res://assets/audio
            output: assets/audio
            options:
              preserve_subdirs: true
              output_suffix: "_rand"
            budgets:
              min_streams: 3
          - name: ui
            provider: strata.sprite
            source: sprites
            output: assets/ui
            options:
              format: jpg
            budgets:
              exact_size: "32x32"
              aspect_ratio: "1:1"
              require_lossless: true
        godot:
          audio_import_rules:
            loop_globs: ["**/ambient_*.ogg"]
        YAML

      stdout_io = IO::Memory.new
      stderr_io = IO::Memory.new
      Geode::CLI.run(["build", "-m", manifest_path, "--json"], stdout_io, stderr_io).should eq(0)

      # Randomizer preserved subdir and applied output_suffix.
      rand_tres = File.join(res_dir, "assets", "audio", "footsteps", "step_rand.tres")
      File.file?(rand_tres).should be_true

      # Pre-populate ambient_hum.ogg.import with loop=false, then enforce via geode imports.
      ambient_imp = File.join(res_dir, "assets", "audio", "ambient_hum.ogg.import")
      File.write(ambient_imp, "[remap]\nimporter=\"oggvorbisstr\"\n\n[params]\nloop=false\n")

      stdout_io.clear
      Geode::CLI.run(["imports", "-m", manifest_path, "--check", "--strict", "--json"], stdout_io, stderr_io).should eq(2)
      stdout_io.clear
      Geode::CLI.run(["imports", "-m", manifest_path, "--json"], stdout_io, stderr_io).should eq(0)
      File.read(ambient_imp).should contain("loop=true")

      # Check catches min_streams (2 < 3), exact_size, aspect_ratio, and require_lossless.
      stdout_io.clear
      Geode::CLI.run(["check", "-m", manifest_path, "--json"], stdout_io, stderr_io).should eq(2)
      rules = JSON.parse(stdout_io.to_s)["diagnostics"].as_a.map(&.["rule"].as_s)
      rules.should contain("chime.randomizer.min_streams")
      rules.should contain("strata.exact_size")
      rules.should contain("strata.aspect_ratio")
      rules.should contain("strata.require_lossless")
    end
  end
end
