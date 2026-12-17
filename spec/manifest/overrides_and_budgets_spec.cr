require "../spec_helper"

describe "Per-asset pipeline overrides and streamed/per-asset budgets" do
  it "applies selective options and budgets overrides inside a pipeline without splitting pipelines" do
    with_temp_dir do |dir|
      raw_ui = File.join(dir, "raw", "ui")
      raw_models = File.join(dir, "raw", "models")
      res_dir = File.join(dir, "game")
      FileUtils.mkdir_p(raw_ui)
      FileUtils.mkdir_p(raw_models)
      FileUtils.mkdir_p(res_dir)
      File.write(File.join(res_dir, "project.godot"), "config_version=5\n")

      # Two sprites: regular icon (downscaled to 64) and atlas_main (overridden to 128).
      write_solid_png(File.join(raw_ui, "icon_sword.png"), 128, 128, 0.8_f32, 0.2_f32, 0.2_f32)
      write_solid_png(File.join(raw_ui, "atlas_main.png"), 128, 128, 0.2_f32, 0.8_f32, 0.2_f32)

      # Two GLBs: regular prop (18 tris, budget 20) and showcase landmark (128 tris, overridden budget 200).
      write_grid_gltf(File.join(raw_models, "crate.gltf"), cols: 3, rows: 3)
      write_grid_gltf(File.join(raw_models, "landmark_tower.gltf"), cols: 8, rows: 8)

      manifest_path = File.join(dir, "geode.yml")
      File.write(manifest_path, <<-YAML)
        version: 1
        target: godot4
        source_root: ./raw
        res_root: ./game
        pipelines:
          - name: ui
            provider: strata.sprite
            source: ui
            output: assets/ui
            options:
              format: png
              max_size: 64
            budgets:
              max_size: 64
            overrides:
              - match: "**/atlas_*"
                options:
                  max_size: 128
                budgets:
                  max_size: 128
          - name: props
            provider: facet.3d
            source: models
            output: assets/models
            budgets:
              max_triangles: 20
            overrides:
              - match: ["landmark_*"]
                budgets:
                  max_triangles: 200
        YAML

      stdout_io = IO::Memory.new
      stderr_io = IO::Memory.new
      Geode::CLI.run(["build", "-m", manifest_path, "--json"], stdout_io, stderr_io).should eq(0)

      icon_info = Luster.inspect_file(File.join(res_dir, "assets", "ui", "icon_sword.png"))
      atlas_info = Luster.inspect_file(File.join(res_dir, "assets", "ui", "atlas_main.png"))
      icon_info.width.should eq(64)
      atlas_info.width.should eq(128)

      # geode check passes because overrides raised max_size for atlas_main and max_triangles for landmark_tower.
      stdout_io.clear
      Geode::CLI.run(["check", "-m", manifest_path, "--json"], stdout_io, stderr_io).should eq(0)

      # Modifying the override only recooks the matching unit (1 cooked, 3 cached).
      File.write(manifest_path, File.read(manifest_path).gsub("max_size: 128", "max_size: 96"))
      stdout_io.clear
      Geode::CLI.run(["build", "-m", manifest_path, "--json"], stdout_io, stderr_io).should eq(0)
      recook_json = JSON.parse(stdout_io.to_s)
      recook_json["cooked_units"].as_i.should eq(1)
      recook_json["cached_units"].as_i.should eq(3)
      Luster.inspect_file(File.join(res_dir, "assets", "ui", "atlas_main.png")).width.should eq(96)
    end
  end

  it "audits unknown keys inside overrides and supports templates/profiles inheritance" do
    with_temp_dir do |dir|
      raw_ui = File.join(dir, "raw", "ui")
      FileUtils.mkdir_p(raw_ui)
      write_solid_png(File.join(raw_ui, "panel.png"), 32, 32, 0.5_f32, 0.5_f32, 0.5_f32)

      manifest_path = File.join(dir, "geode.yml")
      File.write(manifest_path, <<-YAML)
        version: 1
        target: generic
        source_root: ./raw
        res_root: ./dist
        templates:
          sprite_base:
            provider: strata.sprite
            options:
              format: png
            overrides:
              - match: "panel.*"
                options:
                  bogus_opt_typo: true
        pipelines:
          - name: ui
            extends: sprite_base
            source: ui
            output: ui
        YAML

      cfg = Geode.load_manifest(manifest_path)
      diags = Geode::Manifest::Loader.audit(cfg, Geode.default_registry, manifest_path)
      diags.any? { |diag| diag.rule == "manifest.unknown_option" && diag.message.includes?("override #1") }.should be_true
    end
  end

  it "enforces per-asset caps and streamed working-set budget groups" do
    with_temp_dir do |dir|
      raw_z1 = File.join(dir, "raw", "zones", "alpha")
      raw_z2 = File.join(dir, "raw", "zones", "beta")
      raw_sfx = File.join(dir, "raw", "sfx")
      FileUtils.mkdir_p(raw_z1)
      FileUtils.mkdir_p(raw_z2)
      FileUtils.mkdir_p(raw_sfx)

      # Create two 256x256 noisy PNGs across separate zones (each ~64KB BC7 VRAM, ~85KB with mips)
      write_noisy_png(File.join(raw_z1, "ground.png"), 256, 256)
      write_noisy_png(File.join(raw_z2, "ground.png"), 256, 256)
      buf = Chime::AudioBuffer.sine(frames: 44_100, sample_rate: 44_100, channels: 1, frequency: 220.0, amplitude: 0.1_f32)
      Chime.write(File.join(raw_sfx, "boom.wav"), buf, format: Chime::Format::WAV, bit_depth: 16)

      manifest_path = File.join(dir, "geode.yml")
      File.write(manifest_path, <<-YAML)
        version: 1
        target: generic
        source_root: ./raw
        res_root: ./dist
        pipelines:
          - name: zone_alpha
            provider: strata.sprite
            tags: [alpha]
            source: zones/alpha
            output: assets/zones/alpha
            options:
              format: png
          - name: zone_beta
            provider: strata.sprite
            tags: [beta]
            source: zones/beta
            output: assets/zones/beta
            options:
              format: png
          - name: sfx
            provider: chime.audio
            source: sfx
            output: assets/audio
            options:
              format: ogg
        budgets:
          vram_format: bc7
          max_asset_vram: "32KB"
          groups:
            alpha_working_set:
              match: ["assets/zones/alpha/**"]
              max_total_vram: "40KB"
        YAML

      stdout_io = IO::Memory.new
      stderr_io = IO::Memory.new
      Geode::CLI.run(["build", "-m", manifest_path, "--json"], stdout_io, stderr_io).should eq(0)

      # Both assets exceed 32KB per-asset VRAM and alpha working set exceeds 40KB.
      stdout_io.clear
      code = Geode::CLI.run(["check", "-m", manifest_path, "--json"], stdout_io, stderr_io)
      code.should eq(2)
      chk_json = JSON.parse(stdout_io.to_s)
      rules = chk_json["diagnostics"].as_a.map(&.["rule"].as_s)
      rules.should contain("budget.max_asset_vram")
      rules.should contain("budget.group.max_total_vram")

      # Raise per-asset cap via pipeline override for beta and group/global caps -> passes cleanly.
      File.write(manifest_path, <<-YAML)
        version: 1
        target: generic
        source_root: ./raw
        res_root: ./dist
        pipelines:
          - name: zone_alpha
            provider: strata.sprite
            tags: [alpha]
            source: zones/alpha
            output: assets/zones/alpha
            options:
              format: png
            overrides:
              - match: "ground.png"
                budgets:
                  max_asset_vram: "300KB"
          - name: zone_beta
            provider: strata.sprite
            tags: [beta]
            source: zones/beta
            output: assets/zones/beta
            options:
              format: png
            budgets:
              max_asset_vram: "300KB"
          - name: sfx
            provider: chime.audio
            source: sfx
            output: assets/audio
            options:
              format: ogg
        budgets:
          vram_format: bc7
          max_asset_vram: "32KB"
          max_asset_audio_ram: "256KB"
          groups:
            alpha_working_set:
              match: ["assets/zones/alpha/**"]
              max_total_vram: "300KB"
        YAML

      stdout_io.clear
      Geode::CLI.run(["check", "-m", manifest_path, "--json"], stdout_io, stderr_io).should eq(0)
    end
  end
end
