require "../spec_helper"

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
end
