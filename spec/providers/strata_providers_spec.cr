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
end
