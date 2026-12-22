require "compress/zlib"
require "../spec_helper"

private def make_ase_chunk(chunk_type : UInt16, payload : Bytes) : Bytes
  total = 6 + payload.size
  io = IO::Memory.new(total)
  io.write_bytes(total.to_u32, IO::ByteFormat::LittleEndian)
  io.write_bytes(chunk_type, IO::ByteFormat::LittleEndian)
  io.write(payload)
  io.to_slice
end

private def write_ase_string(io : IO, str : String) : Nil
  raw = str.to_slice
  io.write_bytes(raw.size.to_u16, IO::ByteFormat::LittleEndian)
  io.write(raw)
end

private def ase_rgba_block(w : Int32, h : Int32, r : UInt8, g : UInt8, b : UInt8, a : UInt8) : Bytes
  buf = Bytes.new(w * h * 4)
  (w * h).times do |i|
    off = i * 4
    buf[off] = r
    buf[off + 1] = g
    buf[off + 2] = b
    buf[off + 3] = a
  end
  buf
end

private def ase_zlib(bytes : Bytes) : Bytes
  buf = IO::Memory.new
  Compress::Zlib::Writer.open(buf, &.write(bytes))
  buf.to_slice
end

private def ase_layer_chunk(name : String, visible : Bool = true, layer_type : UInt16 = 0_u16, tileset_index : UInt32? = nil) : Bytes
  io = IO::Memory.new
  io.write_bytes(visible ? 0x01_u16 : 0x00_u16, IO::ByteFormat::LittleEndian)
  io.write_bytes(layer_type, IO::ByteFormat::LittleEndian)
  io.write_bytes(0_u16, IO::ByteFormat::LittleEndian)
  io.write_bytes(0_u16, IO::ByteFormat::LittleEndian)
  io.write_bytes(0_u16, IO::ByteFormat::LittleEndian)
  io.write_bytes(0_u16, IO::ByteFormat::LittleEndian)
  io.write_byte(255_u8)
  io.write(Bytes.new(3, 0_u8))
  write_ase_string(io, name)
  if layer_type == 2_u16
    io.write_bytes(tileset_index || 0_u32, IO::ByteFormat::LittleEndian)
  end
  make_ase_chunk(0x2004_u16, io.to_slice)
end

private def ase_cel_chunk(layer_idx : Int32, x : Int32, y : Int32, w : Int32, h : Int32, pixels : Bytes) : Bytes
  io = IO::Memory.new
  io.write_bytes(layer_idx.to_u16, IO::ByteFormat::LittleEndian)
  io.write_bytes(x.to_i16, IO::ByteFormat::LittleEndian)
  io.write_bytes(y.to_i16, IO::ByteFormat::LittleEndian)
  io.write_byte(255_u8)
  io.write_bytes(2_u16, IO::ByteFormat::LittleEndian)
  io.write_bytes(0_i16, IO::ByteFormat::LittleEndian)
  io.write(Bytes.new(5, 0_u8))
  io.write_bytes(w.to_u16, IO::ByteFormat::LittleEndian)
  io.write_bytes(h.to_u16, IO::ByteFormat::LittleEndian)
  io.write(ase_zlib(pixels))
  make_ase_chunk(0x2005_u16, io.to_slice)
end

private def ase_tags_chunk(tags : Array({String, Int32, Int32, UInt8, Int32})) : Bytes
  io = IO::Memory.new
  io.write_bytes(tags.size.to_u16, IO::ByteFormat::LittleEndian)
  io.write(Bytes.new(8, 0_u8))
  tags.each do |(name, from_f, to_f, dir, repeat)|
    io.write_bytes(from_f.to_u16, IO::ByteFormat::LittleEndian)
    io.write_bytes(to_f.to_u16, IO::ByteFormat::LittleEndian)
    io.write_byte(dir)
    io.write_bytes(repeat.to_u16, IO::ByteFormat::LittleEndian)
    io.write(Bytes.new(10, 0_u8))
    write_ase_string(io, name)
  end
  make_ase_chunk(0x2018_u16, io.to_slice)
end

private def ase_slice_chunk(name : String, bounds : Strata::Rect, center : Strata::Rect) : Bytes
  io = IO::Memory.new
  io.write_bytes(1_u32, IO::ByteFormat::LittleEndian)
  io.write_bytes(0x01_u32, IO::ByteFormat::LittleEndian)
  io.write_bytes(0_u32, IO::ByteFormat::LittleEndian)
  write_ase_string(io, name)
  io.write_bytes(0_u32, IO::ByteFormat::LittleEndian)
  io.write_bytes(bounds.x.to_i32, IO::ByteFormat::LittleEndian)
  io.write_bytes(bounds.y.to_i32, IO::ByteFormat::LittleEndian)
  io.write_bytes(bounds.w.to_u32, IO::ByteFormat::LittleEndian)
  io.write_bytes(bounds.h.to_u32, IO::ByteFormat::LittleEndian)
  io.write_bytes(center.x.to_i32, IO::ByteFormat::LittleEndian)
  io.write_bytes(center.y.to_i32, IO::ByteFormat::LittleEndian)
  io.write_bytes(center.w.to_u32, IO::ByteFormat::LittleEndian)
  io.write_bytes(center.h.to_u32, IO::ByteFormat::LittleEndian)
  make_ase_chunk(0x2022_u16, io.to_slice)
end

private def ase_tileset_chunk(id : UInt32, name : String, count : Int32, tw : Int32, th : Int32, stacked : Bytes) : Bytes
  io = IO::Memory.new
  io.write_bytes(id, IO::ByteFormat::LittleEndian)
  io.write_bytes(0x06_u32, IO::ByteFormat::LittleEndian)
  io.write_bytes(count.to_u32, IO::ByteFormat::LittleEndian)
  io.write_bytes(tw.to_u16, IO::ByteFormat::LittleEndian)
  io.write_bytes(th.to_u16, IO::ByteFormat::LittleEndian)
  io.write_bytes(1_i16, IO::ByteFormat::LittleEndian)
  io.write(Bytes.new(14, 0_u8))
  write_ase_string(io, name)
  compressed = ase_zlib(stacked)
  io.write_bytes(compressed.size.to_u32, IO::ByteFormat::LittleEndian)
  io.write(compressed)
  make_ase_chunk(0x2023_u16, io.to_slice)
end

private def write_aseprite_file(path : String, w : Int32, h : Int32, frames : Array({Int32, Array(Bytes)})) : Nil
  frame_blobs = frames.map do |(dur_ms, chunks)|
    fsize = 16 + chunks.sum(&.size)
    fio = IO::Memory.new(fsize)
    fio.write_bytes(fsize.to_u32, IO::ByteFormat::LittleEndian)
    fio.write_bytes(0xF1FA_u16, IO::ByteFormat::LittleEndian)
    fio.write_bytes(chunks.size.to_u16, IO::ByteFormat::LittleEndian)
    fio.write_bytes(dur_ms.to_u16, IO::ByteFormat::LittleEndian)
    fio.write(Bytes.new(2, 0_u8))
    fio.write_bytes(chunks.size.to_u32, IO::ByteFormat::LittleEndian)
    chunks.each { |chunk| fio.write(chunk) }
    fio.to_slice
  end

  total = 128 + frame_blobs.sum(&.size)
  io = IO::Memory.new(total)
  io.write_bytes(total.to_u32, IO::ByteFormat::LittleEndian)
  io.write_bytes(0xA5E0_u16, IO::ByteFormat::LittleEndian)
  io.write_bytes(frames.size.to_u16, IO::ByteFormat::LittleEndian)
  io.write_bytes(w.to_u16, IO::ByteFormat::LittleEndian)
  io.write_bytes(h.to_u16, IO::ByteFormat::LittleEndian)
  io.write_bytes(32_u16, IO::ByteFormat::LittleEndian)
  io.write_bytes(0x03_u32, IO::ByteFormat::LittleEndian)
  io.write_bytes(100_u16, IO::ByteFormat::LittleEndian)
  io.write(Bytes.new(108, 0_u8))
  frame_blobs.each { |blob| io.write(blob) }
  File.write(path, io.to_slice)
end

describe "Geode Strata providers (strata.sprite & strata.atlas)" do
  it "discovers, cooks, checks, and inspects 2D sprites via strata.sprite" do
    with_temp_dir do |dir|
      raw_dir = File.join(dir, "raw", "ui")
      res_dir = File.join(dir, "game")
      FileUtils.mkdir_p(raw_dir)
      FileUtils.mkdir_p(res_dir)
      File.write(File.join(res_dir, "project.godot"), "config_version=5\n")

      # 32x32 sprite with 8px transparent border
      img = Luster::Image.new(32, 32, Luster::ColorSpace::SRGB)
      (8...24).each do |y|
        (8...24).each do |x|
          img.set_pixel(x, y, 0.8_f32, 0.3_f32, 0.2_f32, 1.0_f32)
        end
      end
      Luster.write(File.join(raw_dir, "badge.png"), img, format: Luster::Format::PNG)

      manifest_path = File.join(dir, "geode.yml")
      File.write(manifest_path, <<-YAML)
        version: 1
        target: godot4
        source_root: ./raw
        res_root: ./game
        pipelines:
          - name: ui_sprites
            provider: strata.sprite
            source: ui
            output: assets/ui
            options:
              format: png
              trim: true
              bleed: true
              pot: true
            budgets:
              max_size: 32
              require_pot: true
              require_lossless: true
        YAML

      cfg = Geode.load_manifest(manifest_path)
      ctx = Geode::Core::BuildContext.new(cfg, manifest_path)
      provider = Geode::Providers::StrataSprite.new

      units = provider.discover(cfg.pipelines[0], ctx)
      units.size.should eq(1)

      outcome = provider.cook(units[0], ctx)
      outcome.artifacts.size.should eq(1)
      out_png = outcome.artifacts[0].path
      File.file?(out_png).should be_true
      outcome.artifacts[0].logical_path.should eq("res://assets/ui/badge.png")

      provider.check(units[0], ctx).should be_empty

      # Adding a .import with mipmaps enabled triggers godot4.2d_mipmaps_enabled
      File.write("#{out_png}.import", <<-IMPORT)
        [remap]
        importer="texture"

        [params]
        compress/mode=2
        mipmaps/generate=true
        IMPORT
      diags = provider.check(units[0], ctx)
      rules = diags.map(&.rule)
      rules.should contain("godot4.2d_mipmaps_enabled")
      rules.should contain("godot4.2d_lossy_compression")

      records = provider.inspect(units[0], ctx)
      records.size.should eq(1)
      records[0].category.should eq("sprite")
      records[0].width.should eq(16)
      records[0].height.should eq(16)
    end
  end

  it "packs sprites into MaxRects atlas and emits Godot 4 .tres via strata.atlas" do
    with_temp_dir do |dir|
      raw_dir = File.join(dir, "raw", "sprites")
      res_dir = File.join(dir, "game")
      FileUtils.mkdir_p(raw_dir)
      FileUtils.mkdir_p(res_dir)
      File.write(File.join(res_dir, "project.godot"), "config_version=5\n")

      write_solid_png(File.join(raw_dir, "ship_01.png"), 12, 12, 0.9_f32, 0.2_f32, 0.2_f32)
      write_solid_png(File.join(raw_dir, "ship_02.png"), 12, 12, 0.2_f32, 0.9_f32, 0.2_f32)

      manifest_path = File.join(dir, "geode.yml")
      File.write(manifest_path, <<-YAML)
        version: 1
        target: godot4
        source_root: ./raw
        res_root: ./game
        pipelines:
          - name: ship_atlas
            provider: strata.atlas
            source: sprites
            output: assets/atlases
            options:
              name: ships
              max_width: 128
              max_height: 128
              pot: true
              emit_json: true
              emit_godot_atlas: true
              emit_godot_sprite_frames: true
            budgets:
              max_size: 128
              require_pot: true
        YAML

      cfg = Geode.load_manifest(manifest_path)
      ctx = Geode::Core::BuildContext.new(cfg, manifest_path)
      provider = Geode::Providers::StrataAtlas.new

      units = provider.discover(cfg.pipelines[0], ctx)
      units.size.should eq(1)
      units[0].inputs.size.should eq(2)

      outcome = provider.cook(units[0], ctx)
      kinds = outcome.artifacts.map(&.kind)
      kinds.should contain("atlas")
      kinds.should contain("manifest")
      kinds.should contain("resource")

      logicals = outcome.artifacts.map(&.logical_path)
      logicals.should contain("res://assets/atlases/ships_0.png")
      logicals.should contain("res://assets/atlases/ships.json")
      logicals.should contain("res://assets/atlases/ship_01.tres")
      logicals.should contain("res://assets/atlases/ships_frames.tres")

      provider.check(units[0], ctx).should be_empty

      records = provider.inspect(units[0], ctx)
      records.size.should eq(1)
      records[0].category.should eq("atlas")
      records[0].width.should eq(16)
      records[0].height.should eq(32)
    end
  end

  it "cleans stale multi-page atlas outputs when sprites are removed and ignores deleted pages" do
    with_temp_dir do |dir|
      raw_dir = File.join(dir, "raw", "sprites")
      res_dir = File.join(dir, "game")
      FileUtils.mkdir_p(raw_dir)
      FileUtils.mkdir_p(res_dir)
      File.write(File.join(res_dir, "project.godot"), "config_version=5\n")

      write_solid_png(File.join(raw_dir, "a.png"), 12, 12, 0.9_f32, 0.1_f32, 0.1_f32)
      write_solid_png(File.join(raw_dir, "b.png"), 12, 12, 0.1_f32, 0.9_f32, 0.1_f32)

      manifest_path = File.join(dir, "geode.yml")
      File.write(manifest_path, <<-YAML)
        version: 1
        target: godot4
        source_root: ./raw
        res_root: ./game
        pipelines:
          - name: bag_atlas
            provider: strata.atlas
            source: sprites
            output: assets/atlases
            options:
              name: bag
              max_width: 16
              max_height: 16
              padding: 0
              extrude: 0
              trim: false
              bleed: false
              emit_godot_atlas: true
        YAML

      cfg = Geode.load_manifest(manifest_path)
      ctx = Geode::Core::BuildContext.new(cfg, manifest_path)
      provider = Geode::Providers::StrataAtlas.new

      units1 = provider.discover(cfg.pipelines[0], ctx)
      outcome1 = provider.cook(units1[0], ctx)
      page1 = File.join(res_dir, "assets", "atlases", "bag_1.png")
      tres_b = File.join(res_dir, "assets", "atlases", "b.tres")
      outcome1.artifacts.map(&.logical_path).should contain("res://assets/atlases/bag_1.png")
      File.file?(page1).should be_true
      File.file?(tres_b).should be_true

      File.delete(File.join(raw_dir, "b.png"))
      units2 = provider.discover(cfg.pipelines[0], ctx)
      provider.cook(units2[0], ctx)

      File.file?(page1).should be_false
      File.file?(tres_b).should be_false
      provider.inspect(units2[0], ctx).size.should eq(1)
      provider.check(units2[0], ctx).should be_empty
    end
  end

  it "supports Phase 3 sprite options (scale, pot_mode, margin, premul) and atlas filter_clip/anim_config/size_limit audit" do
    with_temp_dir do |dir|
      raw_ui = File.join(dir, "raw", "ui")
      raw_anim = File.join(dir, "raw", "anim")
      res_dir = File.join(dir, "game")
      FileUtils.mkdir_p(raw_ui)
      FileUtils.mkdir_p(raw_anim)
      FileUtils.mkdir_p(res_dir)
      File.write(File.join(res_dir, "project.godot"), "config_version=5\n")

      write_solid_png(File.join(raw_ui, "banner.png"), 10, 6, 0.8_f32, 0.4_f32, 0.2_f32)
      write_solid_png(File.join(raw_anim, "run_01.png"), 16, 16, 0.9_f32, 0.1_f32, 0.1_f32)
      write_solid_png(File.join(raw_anim, "run_02.png"), 16, 16, 0.1_f32, 0.9_f32, 0.1_f32)
      File.write(File.join(dir, "anims.json"), %({"run": {"fps": 20.0, "loop": false}}))

      manifest_path = File.join(dir, "geode.yml")
      File.write(manifest_path, <<-YAML)
        version: 1
        target: godot4
        source_root: ./raw
        res_root: ./game
        pipelines:
          - name: ui_sprites
            provider: strata.sprite
            source: ui
            output: assets/ui
            options:
              scale: 1.0
              pot: true
              pot_mode: pad
              margin: 1
              premultiply_alpha: true
          - name: hero_atlas
            provider: strata.atlas
            source: anim
            output: assets/atlases
            options:
              name: hero
              trim: false
              bleed: false
              emit_godot_atlas: true
              emit_godot_sprite_frames: true
              godot_filter_clip: true
              anim_config: ./anims.json
        YAML

      cfg = Geode.load_manifest(manifest_path)
      ctx = Geode::Core::BuildContext.new(cfg, manifest_path)

      sprite_prov = Geode::Providers::StrataSprite.new
      sprite_unit = sprite_prov.discover(cfg.pipelines[0], ctx)[0]
      sprite_prov.cook(sprite_unit, ctx)
      sprite_rec = sprite_prov.inspect(sprite_unit, ctx)[0]
      # 10x6 + margin 1 -> 12x8 -> POT pad -> 16x8
      sprite_rec.width.should eq(16)
      sprite_rec.height.should eq(8)

      atlas_prov = Geode::Providers::StrataAtlas.new
      atlas_unit = atlas_prov.discover(cfg.pipelines[1], ctx)[0]
      atlas_prov.cook(atlas_unit, ctx)
      frames_tres = File.read(File.join(res_dir, "assets", "atlases", "hero_frames.tres"))
      frames_tres.should contain("filter_clip = true")
      frames_tres.should contain("\"loop\": false")
      frames_tres.should contain("\"speed\": 20.0")

      # Undersized process/size_limit on atlas page triggers Error godot4.2d_size_limit_downscale
      page0 = File.join(res_dir, "assets", "atlases", "hero_0.png")
      File.write("#{page0}.import", <<-IMP + "\n")
        [remap]
        importer="texture"

        [params]
        compress/mode=0
        compress/normal_map=0
        detect_3d/compress_to=0
        mipmaps/generate=false
        process/size_limit=8
        IMP
      diags = atlas_prov.check(atlas_unit, ctx)
      size_diag = diags.find { |diag| diag.rule == "godot4.2d_size_limit_downscale" }
      size_diag.should_not be_nil
      size_diag.not_nil!.error?.should be_true
    end
  end

  it "tracks atlas efficiency metadata, debug_overlay artifacts, and Phase 4 budgets" do
    with_temp_dir do |dir|
      raw_dir = File.join(dir, "raw", "sprites")
      res_dir = File.join(dir, "game")
      FileUtils.mkdir_p(raw_dir)
      FileUtils.mkdir_p(res_dir)
      File.write(File.join(res_dir, "project.godot"), "config_version=5\n")

      write_solid_png(File.join(raw_dir, "icon_a.png"), 10, 10, 0.9_f32, 0.2_f32, 0.2_f32)
      write_solid_png(File.join(raw_dir, "icon_b.png"), 10, 10, 0.2_f32, 0.9_f32, 0.2_f32)

      manifest_path = File.join(dir, "geode.yml")
      File.write(manifest_path, <<-YAML)
        version: 1
        target: godot4
        source_root: ./raw
        res_root: ./game
        pipelines:
          - name: ui_atlas
            provider: strata.atlas
            source: sprites
            output: assets/atlases
            options:
              name: ui
              max_width: 16
              max_height: 16
              padding: 0
              extrude: 0
              trim: false
              bleed: false
              pot: true
              debug_overlay: true
            budgets:
              max_pages: 1
              min_fill_ratio: 0.95
              strict: true
        YAML

      cfg = Geode.load_manifest(manifest_path)
      ctx = Geode::Core::BuildContext.new(cfg, manifest_path)
      provider = Geode::Providers::StrataAtlas.new

      unit = provider.discover(cfg.pipelines[0], ctx)[0]
      outcome = provider.cook(unit, ctx)
      outcome.artifacts.map(&.kind).should contain("debug")
      File.file?(File.join(res_dir, "assets", "atlases", "ui_0_debug.png")).should be_true

      records = provider.inspect(unit, ctx)
      records.size.should eq(2)
      records[0].meta["sprite_count"].should eq("1")
      records[0].meta["page_count"].should eq("2")
      records[0].meta["fill_ratio"].to_f.should be_close(100.0 / 256.0, 0.001)

      diags = provider.check(unit, ctx)
      rules = diags.map(&.rule)
      rules.should contain("strata.max_pages")
      rules.should contain("strata.min_fill_ratio")
    end
  end

  it "cooks .aseprite sprites with frame/layer selection and packs Aseprite tags/slices and group_by_dir atlases" do
    with_temp_dir do |dir|
      raw_sprite = File.join(dir, "raw", "single")
      raw_hero = File.join(dir, "raw", "hero")
      raw_ui = File.join(dir, "raw", "ui")
      raw_groups = File.join(dir, "raw", "groups")
      res_dir = File.join(dir, "game")
      [raw_sprite, raw_hero, raw_ui, File.join(raw_groups, "icons"), File.join(raw_groups, "badges"), res_dir].each do |path|
        FileUtils.mkdir_p(path)
      end
      File.write(File.join(res_dir, "project.godot"), "config_version=5\n")

      # Multi-frame .aseprite with selectable layer & frame
      write_aseprite_file(
        File.join(raw_sprite, "gem.aseprite"),
        4,
        4,
        [
          {
            100,
            [
              ase_layer_chunk("base"),
              ase_layer_chunk("fx"),
              ase_cel_chunk(0, 0, 0, 4, 4, ase_rgba_block(4, 4, 200_u8, 20_u8, 20_u8, 255_u8)),
            ],
          },
          {
            100,
            [
              ase_cel_chunk(0, 0, 0, 4, 4, ase_rgba_block(4, 4, 20_u8, 40_u8, 240_u8, 255_u8)),
              ase_cel_chunk(1, 0, 0, 4, 4, ase_rgba_block(4, 4, 20_u8, 240_u8, 20_u8, 255_u8)),
            ],
          },
        ]
      )

      # Animated .aseprite with tags for strata.atlas
      write_aseprite_file(
        File.join(raw_hero, "knight.aseprite"),
        8,
        8,
        [
          {
            100,
            [
              ase_layer_chunk("body"),
              ase_tags_chunk([{"idle", 0, 1, 0_u8, 0}]),
              ase_cel_chunk(0, 0, 0, 8, 8, ase_rgba_block(8, 8, 230_u8, 80_u8, 80_u8, 255_u8)),
            ],
          },
          {
            200,
            [
              ase_cel_chunk(0, 0, 0, 8, 8, ase_rgba_block(8, 8, 80_u8, 230_u8, 80_u8, 255_u8)),
            ],
          },
        ]
      )

      # UI panel .aseprite with 9-patch Slice chunk
      write_aseprite_file(
        File.join(raw_ui, "panels.aseprite"),
        16,
        16,
        [
          {
            100,
            [
              ase_layer_chunk("panel"),
              ase_cel_chunk(0, 0, 0, 16, 16, ase_rgba_block(16, 16, 180_u8, 120_u8, 40_u8, 255_u8)),
              ase_slice_chunk("button", Strata::Rect.new(1, 2, 12, 10), Strata::Rect.new(3, 3, 6, 4)),
            ],
          },
        ]
      )

      # Grouped folders for group_by_dir
      write_solid_png(File.join(raw_groups, "icons", "sword.png"), 8, 8, 0.9_f32, 0.2_f32, 0.2_f32)
      write_solid_png(File.join(raw_groups, "badges", "star.png"), 8, 8, 0.9_f32, 0.8_f32, 0.2_f32)

      manifest_path = File.join(dir, "geode.yml")
      File.write(manifest_path, <<-YAML)
        version: 1
        target: godot4
        source_root: ./raw
        res_root: ./game
        pipelines:
          - name: gem_sprite
            provider: strata.sprite
            source: single
            output: assets/sprites
            options:
              frame: 1
              layers: ["base"]
          - name: knight_atlas
            provider: strata.atlas
            source: hero
            output: assets/knight
            options:
              name: knight
              extrude: 1
              bleed: false
              emit_godot_sprite_frames: true
          - name: ui_atlas
            provider: strata.atlas
            source: ui
            output: assets/ui
            options:
              name: ui
              trim: false
              bleed: false
              extract_slices: true
              emit_godot_atlas: true
          - name: grouped_atlases
            provider: strata.atlas
            source: groups
            output: assets/groups
            options:
              group_by_dir: true
              trim: false
              bleed: false
        YAML

      cfg = Geode.load_manifest(manifest_path)
      ctx = Geode::Core::BuildContext.new(cfg, manifest_path)

      sprite_prov = Geode::Providers::StrataSprite.new
      s_unit = sprite_prov.discover(cfg.pipelines[0], ctx)[0]
      s_out = sprite_prov.cook(s_unit, ctx)
      cooked_gem = Luster.read(s_out.artifacts[0].path, color_space: Luster::ColorSpace::SRGB)
      cooked_gem.pixel(0, 0)[2].should be_close(Luster::ColorSpace.srgb_u8_to_linear(240_u8), 0.01_f32)

      atlas_prov = Geode::Providers::StrataAtlas.new
      k_unit = atlas_prov.discover(cfg.pipelines[1], ctx)[0]
      atlas_prov.cook(k_unit, ctx)
      frames_tres = File.read(File.join(res_dir, "assets", "knight", "knight_frames.tres"))
      frames_tres.should contain("\"name\": &\"idle\"")
      frames_tres.should contain("\"duration\": 2.0")

      ui_unit = atlas_prov.discover(cfg.pipelines[2], ctx)[0]
      atlas_prov.cook(ui_unit, ctx)
      sb_path = File.join(res_dir, "assets", "ui", "button_stylebox.tres")
      File.file?(sb_path).should be_true
      File.read(sb_path).should contain("texture_margin_left = 3.0")

      grp_units = atlas_prov.discover(cfg.pipelines[3], ctx)
      grp_units.size.should eq(2)
      grp_units.each { |unit| atlas_prov.cook(unit, ctx) }
      File.file?(File.join(res_dir, "assets", "groups", "badges", "badges_0.png")).should be_true
      File.file?(File.join(res_dir, "assets", "groups", "icons", "icons_0.png")).should be_true
    end
  end

  it "cooks embedded Aseprite and PNG tilesets via strata.tileset with Godot 4 merge and auto .import rules" do
    with_temp_dir do |dir|
      raw_tiles = File.join(dir, "raw", "tiles")
      raw_raster = File.join(dir, "raw", "raster_tiles")
      res_dir = File.join(dir, "game")
      [raw_tiles, raw_raster, res_dir].each { |path| FileUtils.mkdir_p(path) }
      File.write(File.join(res_dir, "project.godot"), "config_version=5\n")

      # Embedded 0x2023 Aseprite tileset (tile 0 empty, tiles 1 & 2 opaque)
      t0 = ase_rgba_block(4, 4, 0_u8, 0_u8, 0_u8, 0_u8)
      t1 = ase_rgba_block(4, 4, 220_u8, 40_u8, 40_u8, 255_u8)
      t2 = ase_rgba_block(4, 4, 40_u8, 200_u8, 40_u8, 255_u8)
      stacked = Bytes.new(t0.size + t1.size + t2.size)
      t0.copy_to(stacked)
      t1.copy_to(stacked + t0.size)
      t2.copy_to(stacked + t0.size + t1.size)

      write_aseprite_file(
        File.join(raw_tiles, "cavern.aseprite"),
        4,
        4,
        [
          {
            100,
            [
              ase_tileset_chunk(0_u32, "cavern", 3, 4, 4, stacked),
              ase_layer_chunk("ground", layer_type: 2_u16, tileset_index: 0_u32),
            ],
          },
        ]
      )

      # Raster 8x4 PNG sheet with two 4x4 tiles
      sheet = Luster::Image.new(8, 4, Luster::ColorSpace::SRGB)
      4.times do |y|
        4.times do |x|
          sheet.set_pixel(x, y, 0.9_f32, 0.2_f32, 0.2_f32, 1.0_f32)
          sheet.set_pixel(4 + x, y, 0.2_f32, 0.2_f32, 0.9_f32, 1.0_f32)
        end
      end
      Luster.write(File.join(raw_raster, "bricks.png"), sheet, format: Luster::Format::PNG)

      manifest_path = File.join(dir, "geode.yml")
      File.write(manifest_path, <<-YAML)
        version: 1
        target: godot4
        source_root: ./raw
        res_root: ./game
        godot:
          enforce_imports_on_build: true
        pipelines:
          - name: cavern_ts
            provider: strata.tileset
            source: tiles
            output: assets/tilesets
            options:
              extrude: 1
              bleed: false
              emit_godot_tileset: true
              emit_godot_atlas_source: true
          - name: brick_ts
            provider: strata.tileset
            source: raster_tiles
            output: assets/brick_ts
            options:
              tile_width: 4
              tile_height: 4
              extrude: 1
              bleed: false
              emit_godot_tileset: true
        YAML

      cfg = Geode.load_manifest(manifest_path)
      ctx = Geode::Core::BuildContext.new(cfg, manifest_path)
      ts_prov = Geode::Providers::StrataTileSet.new

      ase_unit = ts_prov.discover(cfg.pipelines[0], ctx)[0]
      ase_out = ts_prov.cook(ase_unit, ctx)
      ase_out.artifacts.map(&.kind).should contain("tileset")
      ase_out.artifacts.map(&.kind).should contain("resource")

      tres_path = File.join(res_dir, "assets", "tilesets", "cavern.tres")
      File.file?(tres_path).should be_true
      File.read(tres_path).should contain("margins = Vector2i(1, 1)")

      # Inject hand-edited physics polygon into TileSet .tres and re-cook to verify preservation
      File.write(tres_path, File.read(tres_path) + "0:0/0/physics_layer_0/polygon_0/points = PackedVector2Array(-2, -2, 2, -2, 2, 2, -2, 2)\n")
      ts_prov.cook(ase_unit, ctx)
      File.read(tres_path).should contain("0:0/0/physics_layer_0/polygon_0/points = PackedVector2Array")

      rec = ts_prov.inspect(ase_unit, ctx)[0]
      rec.category.should eq("tileset")
      rec.meta["tile_count"].should eq("2")

      raster_unit = ts_prov.discover(cfg.pipelines[1], ctx)[0]
      ts_prov.cook(raster_unit, ctx)

      # Verify Godot4 target generates 2d_ui import rules for strata.tileset
      target = Geode::Targets::Godot4.new
      img_path = File.join(res_dir, "assets", "tilesets", "cavern.png")
      File.write("#{img_path}.import", "[remap]\nimporter=\"texture\"\n[params]\ncompress/mode=2\nmipmaps/generate=true\n")
      target.enforce_imports(ctx)
      File.read("#{img_path}.import").should contain("compress/mode=0")

      # Undersized process/size_limit triggers is_atlas error
      File.write("#{img_path}.import", "[remap]\nimporter=\"texture\"\n[params]\ncompress/mode=0\ncompress/normal_map=0\ndetect_3d/compress_to=0\nmipmaps/generate=false\nprocess/size_limit=4\n")
      diags = ts_prov.check(ase_unit, ctx)
      size_diag = diags.find { |diag| diag.rule == "godot4.2d_size_limit_downscale" }
      size_diag.should_not be_nil
      size_diag.not_nil!.error?.should be_true
    end
  end

  it "resolves cache:// staging URIs, rasterizes SVGs with strata.svg, and runs a 2-wave SVG->Atlas HUD build" do
    with_temp_dir do |dir|
      raw_hud = File.join(dir, "raw", "hud_svg")
      raw_direct = File.join(dir, "raw", "direct_svg")
      res_dir = File.join(dir, "game")
      [raw_hud, raw_direct, res_dir].each { |path| FileUtils.mkdir_p(path) }
      File.write(File.join(res_dir, "project.godot"), "config_version=5\n")

      reticle_svg = <<-SVG
        <svg xmlns="http://www.w3.org/2000/svg" width="16" height="16" viewBox="0 0 16 16">
          <rect x="4" y="4" width="8" height="8" fill="#00e5ff"/>
        </svg>
        SVG
      shield_svg = <<-SVG
        <svg xmlns="http://www.w3.org/2000/svg" width="16" height="16" viewBox="0 0 16 16">
          <circle cx="8" cy="8" r="5" fill="#ff9900"/>
        </svg>
        SVG
      File.write(File.join(raw_hud, "reticle.svg"), reticle_svg)
      File.write(File.join(raw_hud, "shield.svg"), shield_svg)
      File.write(File.join(raw_direct, "emblem.svg"), reticle_svg)

      manifest_path = File.join(dir, "geode.yml")
      File.write(manifest_path, <<-YAML)
        version: 1
        target: godot4
        source_root: ./raw
        res_root: ./game
        cache_dir: ./.geode-cache
        pipelines:
          - name: emblem_scaled
            provider: strata.svg
            source: direct_svg
            output: assets/ui/direct
            options:
              scale: 2.0
              bleed: true
          - name: hud_svg
            provider: strata.svg
            source: hud_svg
            output: cache://hud_png
            options:
              width: 32
              height: 32
          - name: hud_atlas
            provider: strata.atlas
            depends_on: [hud_svg]
            source: cache://hud_png
            output: assets/ui/hud
            options:
              name: hud
              extrude: 2
              bleed: false
              emit_godot_atlas: true
        YAML

      cfg = Geode.load_manifest(manifest_path)
      ctx = Geode::Core::BuildContext.new(cfg, manifest_path)

      # Verify cache:// URI resolution
      ctx.resolve_output("cache://hud_png").should eq(File.expand_path(File.join(dir, ".geode-cache", "hud_png")))
      ctx.resolve_pipeline_source(cfg.pipelines[2]).should eq(File.expand_path(File.join(dir, ".geode-cache", "hud_png")))

      registry = Geode.default_registry
      target = Geode::Targets::Godot4.new
      cache = Geode::Engine::CacheStore.new(ctx.cache_dir)
      plan = Geode::Engine::Planner.plan(ctx, registry, defer_dependent_waves: true)
      report = Geode::Engine::Executor.run(plan, ctx, registry, target, cache)

      report.failed_units.should eq(0)
      report.total_units.should eq(4) # emblem + 2 hud SVGs + 1 atlas

      # Direct scaled SVG preserved transparent corner and scaled 16x16 @ 2.0 -> 32x32
      emblem_png = File.join(res_dir, "assets", "ui", "direct", "emblem.png")
      File.file?(emblem_png).should be_true
      emblem_img = Luster.read(emblem_png, color_space: Luster::ColorSpace::SRGB)
      emblem_img.width.should eq(32)
      emblem_img.height.should eq(32)
      emblem_img.pixel(0, 0)[3].should be_close(0.0_f32, 0.01_f32)
      emblem_img.pixel(16, 16)[3].should be_close(1.0_f32, 0.01_f32)

      # Intermediate HUD PNGs staged strictly in .geode-cache/hud_png/ (not res://)
      staged_reticle = File.join(dir, ".geode-cache", "hud_png", "reticle.png")
      File.file?(staged_reticle).should be_true
      File.exists?(File.join(res_dir, "hud_png")).should be_false

      # Atlas + Godot .tres emitted cleanly in Wave 2
      File.file?(File.join(res_dir, "assets", "ui", "hud", "hud_0.png")).should be_true
      File.file?(File.join(res_dir, "assets", "ui", "hud", "reticle.tres")).should be_true
      File.file?(File.join(res_dir, "assets", "ui", "hud", "shield.tres")).should be_true

      # strata.svg#inspect skips cache:// outputs so VRAM isn't double-counted
      svg_prov = registry.fetch("strata.svg")
      hud_unit = svg_prov.discover(cfg.pipelines[1], ctx)[0]
      svg_prov.inspect(hud_unit, ctx).should be_empty

      # Godot4 enforces 2d_ui import rules on direct strata.svg output under res_root
      File.write("#{emblem_png}.import", "[remap]\nimporter=\"texture\"\n[params]\ncompress/mode=2\nmipmaps/generate=true\n")
      target.enforce_imports(ctx)
      File.read("#{emblem_png}.import").should contain("compress/mode=0")

      # Second Executor run hits cache completely
      plan2 = Geode::Engine::Planner.plan(ctx, registry, defer_dependent_waves: true)
      report2 = Geode::Engine::Executor.run(plan2, ctx, registry, target, cache)
      report2.cooked_units.should eq(0)
      report2.cached_units.should eq(4)
    end
  end

  it "cooks UI cards and sprites with look-dev options via strata.sprite" do
    with_temp_dir do |dir|
      raw_dir = File.join(dir, "raw", "cards")
      res_dir = File.join(dir, "game")
      FileUtils.mkdir_p(raw_dir)
      FileUtils.mkdir_p(res_dir)
      File.write(File.join(res_dir, "project.godot"), "config_version=5\n")

      # 64x32 striped portrait
      src = Luster::Image.new(64, 32, Luster::ColorSpace::SRGB)
      (0...32).each do |y|
        (0...64).each do |x|
          val = (x % 8 < 4) ? 0.8_f32 : 0.4_f32
          src.set_pixel(x, y, val, val * 0.7_f32, 0.3_f32, 1.0_f32)
        end
      end
      Luster.write(File.join(raw_dir, "portrait.png"), src, format: Luster::Format::PNG)

      manifest_path = File.join(dir, "geode.yml")
      File.write(manifest_path, <<-YAML)
        version: 1
        target: godot4
        source_root: ./raw
        res_root: ./game
        pipelines:
          - name: card_portraits
            provider: strata.sprite
            source: cards
            output: assets/ui/cards
            options:
              format: png
              width: 32
              height: 32
              fit_mode: cover
              sharpen_amount: 0.4
              vignette: 0.25
              corner_radius: 6
              outline_width: 2
              outline_color: "#ffffff"
              shadow_offset_y: 2
              shadow_blur: 2
              shadow_color: "#00000080"
        YAML

      cfg = Geode.load_manifest(manifest_path)
      ctx = Geode::Core::BuildContext.new(cfg, manifest_path)
      provider = Geode::Providers::StrataSprite.new

      units = provider.discover(cfg.pipelines[0], ctx)
      units.size.should eq(1)

      outcome = provider.cook(units[0], ctx)
      out_png = outcome.artifacts[0].path
      File.file?(out_png).should be_true

      cooked = Luster.read(out_png, color_space: Luster::ColorSpace::SRGB)
      # 32x32 + 2px outline on each side -> 36x36 + shadow padding (blur_pad=6, offset_y=2 -> +12x, +4 top / +8 bottom)
      cooked.width.should eq(48)
      cooked.height.should eq(48)
      cooked.pixel(0, 0)[3].should be_close(0.0_f32, 0.001_f32)
      cooked.pixel(24, 22)[3].should be_close(1.0_f32, 0.001_f32)
    end
  end

  it "disambiguates group_by_dir root WorkUnit IDs when a subdirectory matches the pipeline name" do
    with_temp_dir do |dir|
      raw_dir = File.join(dir, "raw", "ui")
      same_sub = File.join(raw_dir, "hud")
      res_dir = File.join(dir, "game")
      [same_sub, res_dir].each { |path| FileUtils.mkdir_p(path) }

      write_solid_png(File.join(raw_dir, "root_icon.png"), 8, 8, 0.9_f32, 0.2_f32, 0.2_f32)
      write_solid_png(File.join(same_sub, "sub_icon.png"), 8, 8, 0.2_f32, 0.9_f32, 0.2_f32)

      manifest_path = File.join(dir, "geode.yml")
      File.write(manifest_path, <<-YAML)
        version: 1
        target: generic
        source_root: ./raw
        res_root: ./game
        pipelines:
          - name: hud
            provider: strata.atlas
            source: ui
            output: assets/ui
            options:
              group_by_dir: true
              trim: false
              bleed: false
        YAML

      cfg = Geode.load_manifest(manifest_path)
      ctx = Geode::Core::BuildContext.new(cfg, manifest_path)
      atlas_prov = Geode::Providers::StrataAtlas.new

      units = atlas_prov.discover(cfg.pipelines[0], ctx)
      units.size.should eq(2)
      units.map(&.id).uniq!.size.should eq(2)
      units.each { |unit| atlas_prov.cook(unit, ctx) }
      File.file?(File.join(res_dir, "assets", "ui", "hud_0.png")).should be_true
      File.file?(File.join(res_dir, "assets", "ui", "hud", "hud_0.png")).should be_true
    end
  end

  it "prunes stale cache:// staging outputs between waves and applies look-dev + quantize_colors to strata.svg" do
    with_temp_dir do |dir|
      raw_hud = File.join(dir, "raw", "hud_svg")
      res_dir = File.join(dir, "game")
      [raw_hud, res_dir].each { |path| FileUtils.mkdir_p(path) }
      File.write(File.join(res_dir, "project.godot"), "config_version=5\n")

      reticle_svg = <<-SVG
        <svg xmlns="http://www.w3.org/2000/svg" width="24" height="24" viewBox="0 0 24 24">
          <rect x="2" y="2" width="20" height="20" fill="#00e5ff"/>
        </svg>
        SVG
      shield_svg = <<-SVG
        <svg xmlns="http://www.w3.org/2000/svg" width="24" height="24" viewBox="0 0 24 24">
          <circle cx="12" cy="12" r="9" fill="#ff9900"/>
        </svg>
        SVG
      File.write(File.join(raw_hud, "reticle.svg"), reticle_svg)
      shield_src = File.join(raw_hud, "shield.svg")
      File.write(shield_src, shield_svg)

      manifest_path = File.join(dir, "geode.yml")
      File.write(manifest_path, <<-YAML)
        version: 1
        target: godot4
        source_root: ./raw
        res_root: ./game
        cache_dir: ./.geode-cache
        pipelines:
          - name: hud_svg
            provider: strata.svg
            source: hud_svg
            output: cache://hud_png
            options:
              width: 24
              height: 24
              corner_radius: 4
              outline_width: 1
              outline_color: "#ffffff"
              quantize_colors: 16
          - name: hud_atlas
            provider: strata.atlas
            depends_on: [hud_svg]
            source: cache://hud_png
            output: assets/ui/hud
            options:
              name: hud
              clean_stale: true
              emit_godot_atlas: true
        YAML

      cfg = Geode.load_manifest(manifest_path)
      ctx = Geode::Core::BuildContext.new(cfg, manifest_path)
      registry = Geode.default_registry
      target = Geode::Targets::Godot4.new
      cache = Geode::Engine::CacheStore.new(ctx.cache_dir)

      plan1 = Geode::Engine::Planner.plan(ctx, registry, defer_dependent_waves: true)
      report1 = Geode::Engine::Executor.run(plan1, ctx, registry, target, cache)
      report1.failed_units.should eq(0)

      staged_reticle = File.join(dir, ".geode-cache", "hud_png", "reticle.png")
      staged_shield = File.join(dir, ".geode-cache", "hud_png", "shield.png")
      File.file?(staged_reticle).should be_true
      File.file?(staged_shield).should be_true
      # Quantized indexed PNG (color type 3) + expanded 24 + 2*1 outline = 26x26
      File.read(staged_reticle).to_slice[25].should eq(3_u8)
      staged_img = Luster.read(staged_reticle, color_space: Luster::ColorSpace::SRGB)
      staged_img.width.should eq(26)
      staged_img.height.should eq(26)

      File.file?(File.join(res_dir, "assets", "ui", "hud", "shield.tres")).should be_true

      # Delete shield.svg and rebuild: Wave 1 cache:// pruning must delete shield.png before Wave 2 discovers
      File.delete(shield_src)
      plan2 = Geode::Engine::Planner.plan(ctx, registry, defer_dependent_waves: true)
      report2 = Geode::Engine::Executor.run(plan2, ctx, registry, target, cache)
      report2.failed_units.should eq(0)

      File.file?(staged_reticle).should be_true
      File.file?(staged_shield).should be_false
      File.file?(File.join(res_dir, "assets", "ui", "hud", "shield.tres")).should be_false

      manifest_json = JSON.parse(File.read(File.join(res_dir, "assets", "ui", "hud", "hud.json")))
      names = manifest_json["sprites"].as_a.map(&.["name"].as_s)
      names.should eq(["reticle"])
    end
  end

  it "supports companion atlases, CanvasTexture, Polygon2D, quantization, and multi-file .aseprite tag namespacing in strata.atlas" do
    with_temp_dir do |dir|
      raw_lit = File.join(dir, "raw", "lit")
      raw_ships = File.join(dir, "raw", "ships")
      res_dir = File.join(dir, "game")
      [raw_lit, raw_ships, res_dir].each { |path| FileUtils.mkdir_p(path) }
      File.write(File.join(res_dir, "project.godot"), "config_version=5\n")

      # 16x16 diamond diffuse + _n + _s companions
      diff = Luster::Image.new(16, 16, Luster::ColorSpace::SRGB)
      norm = Luster::Image.new(16, 16, Luster::ColorSpace::SRGB)
      spec = Luster::Image.new(16, 16, Luster::ColorSpace::SRGB)
      (0...16).each do |y|
        (0...16).each do |x|
          if (x - 7.5).abs + (y - 7.5).abs <= 6.5
            diff.set_pixel(x, y, 0.9_f32, 0.2_f32, 0.2_f32, 1.0_f32)
            norm.set_pixel(x, y, 0.5_f32, 0.8_f32, 1.0_f32, 1.0_f32)
            spec.set_pixel(x, y, 0.9_f32, 0.9_f32, 0.9_f32, 1.0_f32)
          else
            norm.set_pixel(x, y, 0.5_f32, 0.5_f32, 1.0_f32, 1.0_f32)
          end
        end
      end
      Luster.write(File.join(raw_lit, "gem.png"), diff)
      Luster.write(File.join(raw_lit, "gem_n.png"), norm)
      Luster.write(File.join(raw_lit, "gem_s.png"), spec)

      # Two multi-frame .aseprite files sharing "idle" / "thrust" tag names
      [{"fighter", 240_u8, 40_u8}, {"cruiser", 40_u8, 220_u8}].each do |(ship, red, blue)|
        write_aseprite_file(
          File.join(raw_ships, "#{ship}.aseprite"),
          8,
          8,
          [
            {
              100,
              [
                ase_layer_chunk("hull"),
                ase_tags_chunk([{"idle", 0, 0, 0_u8, 0}, {"thrust", 1, 1, 0_u8, 0}]),
                ase_cel_chunk(0, 0, 0, 8, 8, ase_rgba_block(8, 8, red, 80_u8, blue, 255_u8)),
              ],
            },
            {
              100,
              [
                ase_cel_chunk(0, 0, 0, 8, 8, ase_rgba_block(8, 8, red, 180_u8, blue, 255_u8)),
              ],
            },
          ]
        )
      end

      manifest_path = File.join(dir, "geode.yml")
      File.write(manifest_path, <<-YAML)
        version: 1
        target: godot4
        source_root: ./raw
        res_root: ./game
        pipelines:
          - name: lit_props
            provider: strata.atlas
            source: lit
            output: assets/lit
            options:
              name: props
              extrude: 0
              trim: false
              bleed: false
              quantize_colors: 8
              companion_suffixes: ["_n", "_s"]
              emit_godot_atlas: true
              emit_godot_canvas_texture: true
              emit_godot_polygon_mesh: true
              polygon_max_vertices: 6
          - name: ship_fleet
            provider: strata.atlas
            source: ships
            output: assets/ships
            options:
              name: fleet
              trim: false
              bleed: false
              emit_godot_sprite_frames: true
        YAML

      cfg = Geode.load_manifest(manifest_path)
      ctx = Geode::Core::BuildContext.new(cfg, manifest_path)
      atlas_prov = Geode::Providers::StrataAtlas.new

      lit_unit = atlas_prov.discover(cfg.pipelines[0], ctx)[0]
      lit_out = atlas_prov.cook(lit_unit, ctx)
      lit_out.artifacts.map(&.path).should contain(File.join(res_dir, "assets", "lit", "props_0_n.png"))
      lit_out.artifacts.map(&.path).should contain(File.join(res_dir, "assets", "lit", "props_0_s.png"))

      File.read(File.join(res_dir, "assets", "lit", "props_0.png")).to_slice[25].should eq(3_u8)
      File.read(File.join(res_dir, "assets", "lit", "props_0_n.png")).to_slice[25].should_not eq(3_u8)

      canvas_tres = File.read(File.join(res_dir, "assets", "lit", "props_0_canvas.tres"))
      canvas_tres.should contain("type=\"CanvasTexture\"")
      canvas_tres.should contain("normal_texture = ExtResource(\"2_normal\")")
      canvas_tres.should contain("specular_texture = ExtResource(\"3_specular\")")
      File.read(File.join(res_dir, "assets", "lit", "gem.tres")).should contain("res://assets/lit/props_0_canvas.tres")

      poly_tscn = File.read(File.join(res_dir, "assets", "lit", "gem_polygon.tscn"))
      poly_tscn.should contain("type=\"Polygon2D\"")
      poly_tscn.should contain("res://assets/lit/props_0_canvas.tres")

      fleet_unit = atlas_prov.discover(cfg.pipelines[1], ctx)[0]
      atlas_prov.cook(fleet_unit, ctx)
      fleet_frames = File.read(File.join(res_dir, "assets", "ships", "fleet_frames.tres"))
      fleet_frames.should contain("\"name\": &\"fighter/idle\"")
      fleet_frames.should contain("\"name\": &\"fighter/thrust\"")
      fleet_frames.should contain("\"name\": &\"cruiser/idle\"")
      fleet_frames.should contain("\"name\": &\"cruiser/thrust\"")
    end
  end

  it "wires bevel normals, .cube LUT grading, fixed palettes, Bayer dithering, png_level, and palette/max_colors budgets" do
    with_temp_dir do |dir|
      raw_dir = File.join(dir, "raw")
      sprite_dir = File.join(raw_dir, "sprites")
      atlas_dir = File.join(raw_dir, "atlas")
      tile_dir = File.join(raw_dir, "tiles")
      res_dir = File.join(dir, "dist")
      FileUtils.mkdir_p(sprite_dir)
      FileUtils.mkdir_p(atlas_dir)
      FileUtils.mkdir_p(tile_dir)
      FileUtils.mkdir_p(res_dir)

      # Write a 4-color sprite with transparent border so bevel normal generation is non-trivial.
      gem_img = Luster::Image.new(12, 12, Luster::ColorSpace::SRGB)
      12.times do |y|
        12.times do |x|
          if x >= 2 && x <= 9 && y >= 2 && y <= 9
            gem_img.set_pixel(x, y, (x * 20 / 255.0).to_f32, 0.4_f32, (y * 20 / 255.0).to_f32, 1.0_f32)
          else
            gem_img.set_pixel(x, y, 0.0_f32, 0.0_f32, 0.0_f32, 0.0_f32)
          end
        end
      end
      Luster.write(File.join(sprite_dir, "gem.png"), gem_img, format: Luster::Format::PNG)
      Luster.write(File.join(atlas_dir, "gem.png"), gem_img, format: Luster::Format::PNG)
      write_solid_png(File.join(tile_dir, "sheet.png"), 16, 8, 0.2_f32, 0.6_f32, 0.9_f32)

      # Minimal identity 2x2x2 .cube LUT
      lut_path = File.join(raw_dir, "identity.cube")
      File.write(lut_path, <<-CUBE)
        LUT_3D_SIZE 2
        0.0 0.0 0.0
        1.0 0.0 0.0
        0.0 1.0 0.0
        1.0 1.0 0.0
        0.0 0.0 1.0
        1.0 0.0 1.0
        0.0 1.0 1.0
        1.0 1.0 1.0
        CUBE

      # Minimal 2-color hex palette
      pal_path = File.join(raw_dir, "tiny.hex")
      File.write(pal_path, "#000000\n#ffffff\n")

      manifest_path = File.join(dir, "geode.yml")
      File.write(manifest_path, <<-YAML)
        version: 1
        target: generic
        source_root: ./raw
        res_root: ./dist
        pipelines:
          - name: gem_sprite
            provider: strata.sprite
            source: sprites
            output: out/sprites
            options:
              emit_normal: true
              normal_strength: 3.0
              normal_bevel_width: 2.0
              normal_filter: scharr
              lut_path: raw/identity.cube
              lut_strength: 0.5
              lut_space: srgb
              palette_path: raw/tiny.hex
              dither_mode: bayer4
              dither_strength: 0.8
              png_level: fast
            budgets:
              palette: raw/tiny.hex
              max_colors: 2
              palette_tolerance: 0.05
          - name: gem_atlas
            provider: strata.atlas
            source: atlas
            output: out/atlas
            options:
              name: props
              auto_normal: true
              normal_strength: 2.5
              lut_path: raw/identity.cube
              palette_path: raw/tiny.hex
              dither_mode: bayer2
              png_level: fast
            budgets:
              max_colors: 4
          - name: world_tiles
            provider: strata.tileset
            source: tiles
            output: out/tiles
            options:
              tile_width: 8
              tile_height: 8
              lut_path: raw/identity.cube
              palette_path: raw/tiny.hex
              dither_mode: none
              png_level: fast
            budgets:
              max_colors: 4
        YAML

      cfg = Geode.load_manifest(manifest_path)
      ctx = Geode::Core::BuildContext.new(cfg, manifest_path)
      sprite_prov = Geode::Providers::StrataSprite.new
      atlas_prov = Geode::Providers::StrataAtlas.new
      tile_prov = Geode::Providers::StrataTileSet.new

      sprite_unit = sprite_prov.discover(cfg.pipelines[0], ctx)[0]
      sprite_unit.inputs.should contain(lut_path)
      sprite_unit.inputs.should contain(pal_path)
      sprite_unit.expected_outputs.any?(&.ends_with?("gem_n.png")).should be_true

      s_out = sprite_prov.cook(sprite_unit, ctx)
      norm_file = File.join(res_dir, "out", "sprites", "gem_n.png")
      File.file?(norm_file).should be_true
      s_out.artifacts.map(&.path).should contain(norm_file)
      sprite_prov.check(sprite_unit, ctx).select(&.error?).should be_empty
      s_recs = sprite_prov.inspect(sprite_unit, ctx)
      s_recs.size.should eq(2)
      s_recs.any? { |rec| rec.meta["role"]? == "normal" }.should be_true

      atlas_unit = atlas_prov.discover(cfg.pipelines[1], ctx)[0]
      a_out = atlas_prov.cook(atlas_unit, ctx)
      a_out.artifacts.any?(&.path.ends_with?("props_0_n.png")).should be_true
      atlas_prov.check(atlas_unit, ctx).select(&.error?).should be_empty

      tile_unit = tile_prov.discover(cfg.pipelines[2], ctx)[0]
      tile_prov.cook(tile_unit, ctx)
      tile_prov.check(tile_unit, ctx).select(&.error?).should be_empty
    end
  end
end
