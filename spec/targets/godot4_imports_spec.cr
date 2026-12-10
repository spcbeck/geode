require "../spec_helper"

describe "Godot 4 imports enforcement and auditing" do
  it "audits non-compliant .import files and orphans, then fixes and prunes them" do
    with_temp_dir do |dir|
      res_dir = File.join(dir, "game")
      tex_dir = File.join(res_dir, "assets", "textures")
      imported_dir = File.join(res_dir, ".godot", "imported")
      FileUtils.mkdir_p(tex_dir)
      FileUtils.mkdir_p(imported_dir)
      File.write(File.join(res_dir, "project.godot"), "config_version=5\n")

      normal_png = File.join(tex_dir, "hull_normal.png")
      write_solid_png(normal_png, 512, 512, 0.5_f32, 0.5_f32, 1.0_f32, color_space: Luster::ColorSpace::Linear)

      import_file = "#{normal_png}.import"
      File.write(import_file, <<-IMPORT + "\n")
        [remap]
        path="res://.godot/imported/hull_normal.png-111.ctex"

        [params]
        compress/mode=0
        compress/normal_map=0
        process/normal_map_invert_y=true
        mipmaps/generate=false
        IMPORT

      File.write(File.join(imported_dir, "hull_normal.png-111.ctex"), "active-ctex")
      orphan_ctex = File.join(imported_dir, "orphan.png-999.ctex")
      File.write(orphan_ctex, "orphan-ctex-bytes")

      manifest_path = File.join(dir, "geode.yml")
      File.write(manifest_path, <<-YAML)
        version: 1
        target: godot4
        source_root: ./raw
        res_root: ./game
        pipelines: []
        budgets:
          forbid_orphan_imports: true
        godot:
          enforce_imports_on_build: true
          import_rules:
            defaults:
              kind: auto
              compress_mode: 2
              mipmaps: true
              max_size: 2048
            rules:
              - match: "**/*_normal.png.import"
                kind: normal
                normal_map: 1
                extra_params:
                  process/normal_map_invert_y: "false"
        YAML

      stdout_io = IO::Memory.new
      stderr_io = IO::Memory.new

      # Check mode fails with exit code 2 and reports non-compliance, invert_y, and orphan.
      code = Geode::CLI.run(["imports", "-m", manifest_path, "--check", "--json"], stdout_io, stderr_io)
      code.should eq(2)
      check_json = JSON.parse(stdout_io.to_s)
      rules = check_json["diagnostics"].as_a.map(&.["rule"].as_s)
      rules.should contain("godot4.import_noncompliant")
      rules.should contain("godot4.normal_invert_y")
      rules.should contain("godot4.orphan_imported_files")
      File.file?(orphan_ctex).should be_true

      # Enforce + prune fixes the .import file and removes the orphan.
      stdout_io.clear
      code = Geode::CLI.run(["imports", "-m", manifest_path, "--prune-orphans", "--json"], stdout_io, stderr_io)
      code.should eq(0)
      enforce_json = JSON.parse(stdout_io.to_s)
      enforce_json["modified_files"].as_i.should eq(1)
      enforce_json["orphans_removed"].as_i.should eq(1)
      File.file?(orphan_ctex).should be_false

      # Subsequent check passes cleanly.
      stdout_io.clear
      code = Geode::CLI.run(["imports", "-m", manifest_path, "--check", "--json"], stdout_io, stderr_io)
      code.should eq(0), "Expected exit 0, got #{code} with output: #{stdout_io}"

      # Also verify enforce_imports_on_build hooks into geode build.
      File.write(orphan_ctex, "new-orphan")
      File.write(import_file, File.read(import_file).gsub("compress/mode=2", "compress/mode=0"))
      stdout_io.clear
      Geode::CLI.run(["build", "-m", manifest_path, "--json"], stdout_io, stderr_io).should eq(0)
      build_json = JSON.parse(stdout_io.to_s)
      build_json["target_report"]["imports_modified"].as_i.should eq(1)
    end
  end

  it "audits and refreshes stale GLB extracted textures and skips LOD GLBs" do
    with_temp_dir do |dir|
      res_dir = File.join(dir, "game")
      models_dir = File.join(res_dir, "assets", "models")
      FileUtils.mkdir_p(models_dir)
      File.write(File.join(res_dir, "project.godot"), "config_version=5\n")

      # Build embedded PNG bytes and GLB2 binary
      emb_img = Luster::Image.new(4, 4, Luster::ColorSpace::SRGB)
      4.times { |y| 4.times { |x| emb_img.set_pixel(x, y, 0.8_f32, 0.2_f32, 0.1_f32, 1.0_f32) } }
      emb_png = Luster::Codec.encode(emb_img, Luster::Format::PNG)

      gltf_json = {
        "asset"       => {"version" => "2.0"},
        "buffers"     => [{"byteLength" => emb_png.size}],
        "bufferViews" => [{"buffer" => 0, "byteOffset" => 0, "byteLength" => emb_png.size}],
        "images"      => [{"name" => "hull_basecolor", "mimeType" => "image/png", "bufferView" => 0}],
      }.to_json.to_slice

      glb_bytes = Facet::GLB::Writer.to_bytes(gltf_json, emb_png)
      glb_path = File.join(models_dir, "fighter.glb")
      File.open(glb_path, "wb", &.write(glb_bytes))

      # Create stale sibling with different PNG bytes
      stale_sibling = File.join(models_dir, "fighter_hull_basecolor.png")
      write_solid_png(stale_sibling, 4, 4, 0.1_f32, 0.9_f32, 0.1_f32)

      # Create older cross-extension leftover (.webp)
      leftover_webp = File.join(models_dir, "fighter_hull_basecolor.webp")
      File.write(leftover_webp, "stale-webp")
      past = Time.utc - 10.seconds
      File.utime(past, past, leftover_webp)

      # Create an LOD GLB whose mismatched sibling should be ignored
      lod_glb = File.join(models_dir, "fighter_lod1.glb")
      File.open(lod_glb, "wb", &.write(glb_bytes))
      lod_sibling = File.join(models_dir, "fighter_lod1_hull_basecolor.png")
      write_solid_png(lod_sibling, 4, 4, 0.0_f32, 0.0_f32, 1.0_f32)
      lod_initial_bytes = File.open(lod_sibling, "rb", &.getb_to_end)

      manifest_path = File.join(dir, "geode.yml")
      File.write(manifest_path, <<-YAML)
        version: 1
        target: godot4
        source_root: ./raw
        res_root: ./game
        pipelines: []
        godot:
          enforce_imports_on_build: true
          sync_glb_textures: true
        YAML

      stdout_io = IO::Memory.new
      stderr_io = IO::Memory.new

      # Check mode with --strict flags both stale extracted texture and cross-ext leftover without modifying files.
      code = Geode::CLI.run(["imports", "-m", manifest_path, "--check", "--strict", "--json"], stdout_io, stderr_io)
      code.should eq(2)
      check_json = JSON.parse(stdout_io.to_s)
      rules = check_json["diagnostics"].as_a.map(&.["rule"].as_s)
      rules.should contain("godot4.stale_glb_extracted_texture")
      rules.should contain("godot4.glb_extracted_leftover")
      File.open(stale_sibling, "rb", &.getb_to_end).should_not eq(emb_png)

      # Enforce syncs the stale sibling in place without touching the LOD sibling.
      stdout_io.clear
      code = Geode::CLI.run(["imports", "-m", manifest_path, "--json"], stdout_io, stderr_io)
      code.should eq(0)
      sync_json = JSON.parse(stdout_io.to_s)
      sync_json["glb_textures_stale"].as_i.should eq(1)
      sync_json["glb_textures_synced"].as_i.should eq(1)
      sync_json["glb_texture_leftovers"].as_i.should eq(1)
      File.open(stale_sibling, "rb", &.getb_to_end).should eq(emb_png)
      File.open(lod_sibling, "rb", &.getb_to_end).should eq(lod_initial_bytes)

      # Removing the leftover makes --check pass cleanly.
      File.delete(leftover_webp)
      stdout_io.clear
      code = Geode::CLI.run(["imports", "-m", manifest_path, "--check", "--json"], stdout_io, stderr_io)
      code.should eq(0), "Expected exit 0, got #{code} with output: #{stdout_io}"

      # Also verify geode build runs GLB sync when sync_glb_textures: true and enforce_imports_on_build: false.
      write_solid_png(stale_sibling, 4, 4, 0.2_f32, 0.2_f32, 0.2_f32)
      File.write(manifest_path, <<-YAML)
        version: 1
        target: godot4
        source_root: ./raw
        res_root: ./game
        pipelines: []
        godot:
          enforce_imports_on_build: false
          sync_glb_textures: true
        YAML
      stdout_io.clear
      Geode::CLI.run(["build", "-m", manifest_path, "--json"], stdout_io, stderr_io).should eq(0)
      build_json = JSON.parse(stdout_io.to_s)
      build_json["target_report"]["glb_textures_synced"].as_i.should eq(1)
      File.open(stale_sibling, "rb", &.getb_to_end).should eq(emb_png)
    end
  end

  it "uses in-memory config, reports per-file non-compliance, handles dangling .import files and kind: orm, and syncs data-URI GLB images" do
    with_temp_dir do |dir|
      res_dir = File.join(dir, "game")
      tex_dir = File.join(res_dir, "assets", "textures")
      models_dir = File.join(res_dir, "assets", "models")
      FileUtils.mkdir_p(tex_dir)
      FileUtils.mkdir_p(models_dir)
      File.write(File.join(res_dir, "project.godot"), "config_version=5\n")

      # Asset NOT named _orm, targeted by explicit kind: orm
      orm_png = File.join(tex_dir, "packed_surface.png")
      write_solid_png(orm_png, 512, 512, 1.0_f32, 0.5_f32, 0.0_f32)
      orm_imp = "#{orm_png}.import"
      File.write(orm_imp, <<-IMP + "\n")
        [remap]
        path="res://.godot/imported/packed_surface.png-111.ctex"

        [params]
        compress/mode=0
        compress/normal_map=0
        mipmaps/generate=false
        process/size_limit=0
        detect_3d/compress_to=0
        IMP

      # Dangling .import without backing .png
      dangling_imp = File.join(tex_dir, "ghost.png.import")
      File.write(dangling_imp, "[params]\ncompress/mode=2\n")

      # GLB with a data: URI image + stale sibling + .ktx2 leftover
      emb_img = Luster::Image.new(4, 4, Luster::ColorSpace::SRGB)
      4.times { |y| 4.times { |x| emb_img.set_pixel(x, y, 0.2_f32, 0.6_f32, 0.9_f32, 1.0_f32) } }
      emb_png = Luster::Codec.encode(emb_img, Luster::Format::PNG)
      data_uri = "data:image/png;base64,#{Base64.strict_encode(emb_png)}"
      glb_json = {
        "asset"  => {"version" => "2.0"},
        "images" => [{"name" => "decal", "mimeType" => "image/png", "uri" => data_uri}],
      }.to_json.to_slice
      glb_path = File.join(models_dir, "probe.glb")
      File.open(glb_path, "wb", &.write(Facet::GLB::Writer.to_bytes(glb_json, nil)))

      stale_decal = File.join(models_dir, "probe_decal.png")
      write_solid_png(stale_decal, 4, 4, 0.0_f32, 0.0_f32, 0.0_f32)
      leftover_ktx2 = File.join(models_dir, "probe_decal.ktx2")
      File.write(leftover_ktx2, "old-ktx2")
      past = Time.utc - 10.seconds
      File.utime(past, past, leftover_ktx2)

      manifest_path = File.join(dir, "geode.yml")
      File.write(manifest_path, <<-YAML)
        version: 1
        target: godot4
        source_root: ./raw
        res_root: ./game
        cache_dir: ./.geode-cache
        pipelines: []
        godot:
          enforce_imports_on_build: true
          sync_glb_textures: true
          import_rules:
            rules:
              - match: "**/packed_surface.png.import"
                kind: orm
                max_size: 2048
                orm_max_size: 256
        YAML

      stdout_io = IO::Memory.new
      stderr_io = IO::Memory.new
      code = Geode::CLI.run(["imports", "-m", manifest_path, "--check", "--json"], stdout_io, stderr_io)
      code.should eq(2)

      # In-memory config must NOT create godot_imports.generated.json in cache_dir
      File.exists?(File.join(dir, ".geode-cache", "godot_imports.generated.json")).should be_false

      check_json = JSON.parse(stdout_io.to_s)
      diags = check_json["diagnostics"].as_a
      noncomp = diags.find { |diag| diag["rule"].as_s == "godot4.import_noncompliant" }
      noncomp.should_not be_nil
      noncomp.not_nil!["path"].as_s.should eq(File.expand_path(orm_imp))

      missing_diag = diags.find { |diag| diag["rule"].as_s == "godot4.import_missing_asset" }
      missing_diag.should_not be_nil
      missing_diag.not_nil!["path"].as_s.should eq(File.expand_path(dangling_imp))

      rules = diags.map(&.["rule"].as_s)
      rules.should contain("godot4.stale_glb_extracted_texture")
      rules.should contain("godot4.glb_extracted_leftover")

      # Enforce updates orm .import with orm_max_size=256 and syncs the data-URI GLB texture
      stdout_io.clear
      code = Geode::CLI.run(["imports", "-m", manifest_path, "--json"], stdout_io, stderr_io)
      code.should eq(0)
      File.read(orm_imp).should contain("process/size_limit=256")
      File.open(stale_decal, "rb", &.getb_to_end).should eq(emb_png)
    end
  end

  it "enforces 2d_ui rules on strata outputs without Luster conflicts and audits audio .import files without duplicates" do
    with_temp_dir do |dir|
      raw_ui = File.join(dir, "raw", "ui")
      raw_sfx = File.join(dir, "raw", "sfx")
      res_dir = File.join(dir, "game")
      FileUtils.mkdir_p(raw_ui)
      FileUtils.mkdir_p(raw_sfx)
      FileUtils.mkdir_p(res_dir)
      File.write(File.join(res_dir, "project.godot"), "config_version=5\n")

      # 512x512 2D sprite (would normally trigger Luster uncompressed_vram & missing_mipmaps)
      write_solid_png(File.join(raw_ui, "panel_bg.png"), 512, 512, 0.2_f32, 0.4_f32, 0.8_f32)

      # Looping audio asset
      src_wav = File.join(raw_sfx, "engine_loop.wav")
      buf = Chime::AudioBuffer.sine(frames: 24000, sample_rate: 44100, channels: 1, frequency: 220.0, amplitude: 0.2_f32)
      Chime.write(src_wav, buf, format: Chime::Format::WAV, bit_depth: 16)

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
            budgets:
              require_lossless: true
          - name: sfx
            provider: chime.audio
            source: sfx
            output: assets/audio
            options:
              format: ogg
        YAML

      stdout_io = IO::Memory.new
      stderr_io = IO::Memory.new
      Geode::CLI.run(["build", "-m", manifest_path, "--json"], stdout_io, stderr_io).should eq(0)

      # Pre-populate non-2D .import for the 512x512 sprite and loop=false for the looping ogg.
      ui_imp = File.join(res_dir, "assets", "ui", "panel_bg.png.import")
      File.write(ui_imp, <<-IMP + "\n")
        [remap]
        importer="texture"

        [params]
        compress/mode=2
        mipmaps/generate=true
        IMP

      audio_imp = File.join(res_dir, "assets", "audio", "engine_loop.ogg.import")
      File.write(audio_imp, <<-IMP + "\n")
        [remap]
        importer="oggvorbisstr"

        [params]
        loop=false
        IMP

      # geode imports --check --strict catches audio loop_disabled and 2d_ui non-compliance.
      stdout_io.clear
      code = Geode::CLI.run(["imports", "-m", manifest_path, "--check", "--strict", "--json"], stdout_io, stderr_io)
      code.should eq(2)
      imp_check = JSON.parse(stdout_io.to_s)
      imp_rules = imp_check["diagnostics"].as_a.map(&.["rule"].as_s)
      imp_rules.should contain("godot4.loop_disabled")
      imp_rules.should contain("godot4.import_noncompliant")

      # geode check reports godot4.loop_disabled only once (deduplicated across chime.audio and target.godot4).
      stdout_io.clear
      code = Geode::CLI.run(["check", "-m", manifest_path, "--strict", "--json"], stdout_io, stderr_io)
      code.should eq(2)
      chk_json = JSON.parse(stdout_io.to_s)
      loop_diags = chk_json["diagnostics"].as_a.select { |diag| diag["rule"].as_s == "godot4.loop_disabled" }
      loop_diags.size.should eq(1)

      # geode imports enforces 2d_ui (compress/mode=0, mipmaps/generate=false) on the 512x512 sprite
      # and fixes audio .import (loop=true for *_loop.ogg).
      stdout_io.clear
      Geode::CLI.run(["imports", "-m", manifest_path, "--json"], stdout_io, stderr_io).should eq(0)
      ui_imp_content = File.read(ui_imp)
      ui_imp_content.should contain("compress/mode=0")
      ui_imp_content.should contain("mipmaps/generate=false")
      File.read(audio_imp).should contain("loop=true")

      stdout_io.clear
      code = Geode::CLI.run(["check", "-m", manifest_path, "--strict", "--json"], stdout_io, stderr_io)
      code.should eq(0), "Expected check --strict to pass, got #{code}: #{stdout_io}"
    end
  end

  it "applies --profile overrides to geode imports" do
    with_temp_dir do |dir|
      res_dir = File.join(dir, "game")
      tex_dir = File.join(res_dir, "assets", "textures")
      FileUtils.mkdir_p(tex_dir)
      File.write(File.join(res_dir, "project.godot"), "config_version=5\n")

      # 512x512 texture with mipmaps=false triggers a warning (godot4.missing_mipmaps)
      tex_png = File.join(tex_dir, "hull_albedo.png")
      write_solid_png(tex_png, 512, 512, 0.4_f32, 0.5_f32, 0.6_f32)
      File.write("#{tex_png}.import", <<-IMP + "\n")
        [remap]
        importer="texture"

        [params]
        compress/mode=2
        compress/normal_map=0
        mipmaps/generate=false
        process/size_limit=0
        IMP

      manifest_path = File.join(dir, "geode.yml")
      File.write(manifest_path, <<-YAML)
        version: 1
        target: godot4
        source_root: ./raw
        res_root: ./game
        pipelines: []
        profiles:
          dev:
            godot:
              strict_imports: false
          release:
            godot:
              strict_imports: true
        godot:
          import_rules:
            defaults:
              kind: auto
              compress_mode: 2
              mipmaps: false
              max_size: 2048
        YAML

      stdout_io = IO::Memory.new
      stderr_io = IO::Memory.new

      # dev profile keeps strict_imports=false -> warnings do not fail
      code = Geode::CLI.run(["imports", "-m", manifest_path, "--profile", "dev", "--check", "--json"], stdout_io, stderr_io)
      code.should eq(0)

      # release profile sets strict_imports=true -> warning fails with exit code 2
      stdout_io.clear
      code = Geode::CLI.run(["imports", "-m", manifest_path, "--profile", "release", "--check", "--json"], stdout_io, stderr_io)
      code.should eq(2)
      rules = JSON.parse(stdout_io.to_s)["diagnostics"].as_a.map(&.["rule"].as_s)
      rules.should contain("godot4.missing_mipmaps")

      # Unknown profile exits with code 1
      stderr_io.clear
      Geode::CLI.run(["imports", "-m", manifest_path, "--profile", "bogus", "--check"], stdout_io, stderr_io).should eq(1)
      stderr_io.to_s.should contain("Unknown profile 'bogus'")
    end
  end

  it "respects 2d_ui, ignore, and exclude rules from external godot.import_config JSON" do
    with_temp_dir do |dir|
      res_dir = File.join(dir, "game")
      portraits_dir = File.join(res_dir, "assets", "textures", "portraits")
      raw_lut_dir = File.join(res_dir, "core", "assets", "textures")
      excluded_dir = File.join(res_dir, "assets", "textures", "excluded")
      ships_dir = File.join(res_dir, "assets", "textures", "ships")
      [portraits_dir, raw_lut_dir, excluded_dir, ships_dir].each { |sub_dir| FileUtils.mkdir_p(sub_dir) }
      File.write(File.join(res_dir, "project.godot"), "config_version=5\n")

      portrait_png = File.join(portraits_dir, "pilot.png")
      write_solid_png(portrait_png, 512, 512, 0.2_f32, 0.4_f32, 0.8_f32)
      portrait_imp = "#{portrait_png}.import"
      File.write(portrait_imp, <<-IMP + "\n")
        [remap]
        importer="texture"

        [params]
        compress/mode=0
        compress/normal_map=0
        mipmaps/generate=false
        process/size_limit=0
        detect_3d/compress_to=0
        process/fix_alpha_border=true
        IMP

      lut_png = File.join(raw_lut_dir, "raw_lut.png")
      write_solid_png(lut_png, 512, 512, 0.1_f32, 0.2_f32, 0.3_f32)
      File.write("#{lut_png}.import", <<-IMP + "\n")
        [remap]
        importer="texture"

        [params]
        compress/mode=0
        compress/normal_map=0
        mipmaps/generate=false
        IMP

      excluded_png = File.join(excluded_dir, "skip_me.png")
      write_solid_png(excluded_png, 512, 512, 0.9_f32, 0.1_f32, 0.1_f32)
      File.write("#{excluded_png}.import", <<-IMP + "\n")
        [remap]
        importer="texture"

        [params]
        compress/mode=0
        compress/normal_map=0
        mipmaps/generate=false
        IMP

      ship_png = File.join(ships_dir, "hull_albedo.png")
      write_solid_png(ship_png, 512, 512, 0.5_f32, 0.5_f32, 0.5_f32)
      File.write("#{ship_png}.import", <<-IMP + "\n")
        [remap]
        importer="texture"

        [params]
        compress/mode=2
        compress/normal_map=0
        mipmaps/generate=true
        process/size_limit=0
        IMP

      import_cfg_path = File.join(dir, "godot_imports.json")
      File.write(import_cfg_path, <<-JSON)
        {
          "exclude": ["/assets/textures/excluded/**"],
          "rules": [
            {"match": "/core/assets/textures/**", "kind": "ignore"},
            {"match": "**/assets/textures/portraits/**", "kind": "2d_ui"},
            {"match": "**/assets/textures/ships/**", "kind": "3d_auto", "max_size": 2048}
          ]
        }
        JSON

      manifest_path = File.join(dir, "geode.yml")
      File.write(manifest_path, <<-YAML)
        version: 1
        target: godot4
        source_root: ./raw
        res_root: ./game
        pipelines: []
        godot:
          import_config: ./godot_imports.json
        YAML

      stdout_io = IO::Memory.new
      stderr_io = IO::Memory.new
      code = Geode::CLI.run(["imports", "-m", manifest_path, "--check", "--strict", "--json"], stdout_io, stderr_io)
      code.should eq(0), "Expected exit 0, got #{code} with output: #{stdout_io}"
      check_json = JSON.parse(stdout_io.to_s)
      check_json["diagnostics"].as_a.should be_empty

      # Breaking the 2d_ui .import flags import_noncompliant and routes through Strata::Godot::ImportAuditor
      File.write(portrait_imp, <<-IMP + "\n")
        [remap]
        importer="texture"

        [params]
        compress/mode=2
        compress/normal_map=0
        mipmaps/generate=true
        process/size_limit=0
        IMP

      stdout_io.clear
      code = Geode::CLI.run(["imports", "-m", manifest_path, "--check", "--strict", "--json"], stdout_io, stderr_io)
      code.should eq(2)
      broken_rules = JSON.parse(stdout_io.to_s)["diagnostics"].as_a.map(&.["rule"].as_s)
      broken_rules.should contain("godot4.import_noncompliant")
      broken_rules.should_not contain("godot4.missing_mipmaps")
      broken_rules.should_not contain("godot4.uncompressed_vram")
    end
  end

  it "audits lossy VP8 .webp files and .webp.import sidecars without pixel decoding errors" do
    with_temp_dir do |dir|
      res_dir = File.join(dir, "game")
      ships_dir = File.join(res_dir, "assets", "models", "ships")
      ui_dir = File.join(res_dir, "assets", "ui")
      FileUtils.mkdir_p(ships_dir)
      FileUtils.mkdir_p(ui_dir)
      File.write(File.join(res_dir, "project.godot"), "config_version=5\n")

      # Minimal valid RIFF/WEBP/VP8 lossy header (1024x1024 opaque)
      vp8 = Bytes.new(30, 0_u8)
      "RIFF".to_slice.copy_to(vp8[0, 4])
      IO::ByteFormat::LittleEndian.encode(22_u32, vp8[4, 4])
      "WEBP".to_slice.copy_to(vp8[8, 4])
      "VP8 ".to_slice.copy_to(vp8[12, 4])
      IO::ByteFormat::LittleEndian.encode(10_u32, vp8[16, 4])
      vp8[23] = 0x9D_u8
      vp8[24] = 0x01_u8
      vp8[25] = 0x2A_u8
      IO::ByteFormat::LittleEndian.encode(1024_u16, vp8[26, 2])
      IO::ByteFormat::LittleEndian.encode(1024_u16, vp8[28, 2])

      ship_webp = File.join(ships_dir, "fighter_hull_albedo.webp")
      File.write(ship_webp, vp8)
      File.write("#{ship_webp}.import", <<-IMP + "\n")
        [remap]
        importer="texture"
        path="res://.godot/imported/fighter_hull_albedo.webp-111.ctex"

        [params]
        compress/mode=2
        compress/normal_map=0
        mipmaps/generate=true
        process/size_limit=0
        IMP

      # Also test an opaque VP8 WebP routed through 2d_ui (skips pixel decoding)
      ui_webp = File.join(ui_dir, "banner.webp")
      File.write(ui_webp, vp8)
      File.write("#{ui_webp}.import", <<-IMP + "\n")
        [remap]
        importer="texture"
        path="res://.godot/imported/banner.webp-222.ctex"

        [params]
        compress/mode=0
        compress/normal_map=0
        mipmaps/generate=false
        process/size_limit=0
        detect_3d/compress_to=0
        process/fix_alpha_border=true
        IMP

      import_cfg_path = File.join(dir, "godot_imports.json")
      File.write(import_cfg_path, <<-JSON)
        {
          "rules": [
            {"match": "**/assets/ui/**", "kind": "2d_ui"}
          ]
        }
        JSON

      manifest_path = File.join(dir, "geode.yml")
      File.write(manifest_path, <<-YAML)
        version: 1
        target: godot4
        source_root: ./raw
        res_root: ./game
        pipelines: []
        godot:
          import_config: ./godot_imports.json
        YAML

      stdout_io = IO::Memory.new
      stderr_io = IO::Memory.new
      code = Geode::CLI.run(["imports", "-m", manifest_path, "--check", "--strict", "--json"], stdout_io, stderr_io)
      code.should eq(0), "Expected exit 0, got #{code} with output: #{stdout_io}"
      JSON.parse(stdout_io.to_s)["diagnostics"].as_a.should be_empty
    end
  end

  it "does not crash enforce_imports when GLB texture sync prunes a leftover .import sibling" do
    with_temp_dir do |dir|
      res_dir = File.join(dir, "game")
      models_dir = File.join(res_dir, "assets", "models")
      FileUtils.mkdir_p(models_dir)
      File.write(File.join(res_dir, "project.godot"), "config_version=5\n")

      emb_img = Luster::Image.new(4, 4, Luster::ColorSpace::SRGB)
      4.times { |y| 4.times { |x| emb_img.set_pixel(x, y, 0.2_f32, 0.6_f32, 0.9_f32, 1.0_f32) } }
      emb_png = Luster::Codec.encode(emb_img, Luster::Format::PNG)
      data_uri = "data:image/png;base64,#{Base64.strict_encode(emb_png)}"
      glb_json = {
        "asset"  => {"version" => "2.0"},
        "images" => [{"name" => "decal", "mimeType" => "image/png", "uri" => data_uri}],
      }.to_json.to_slice
      glb_path = File.join(models_dir, "probe.glb")
      File.open(glb_path, "wb", &.write(Facet::GLB::Writer.to_bytes(glb_json, nil)))

      File.write("#{glb_path}.import", "[remap]\nimporter=\"scene\"\n\n[params]\nmeshes/ensure_tangents=true\n")

      stale_decal = File.join(models_dir, "probe_decal.png")
      write_solid_png(stale_decal, 4, 4, 0.0_f32, 0.0_f32, 0.0_f32)
      leftover_ktx2 = File.join(models_dir, "probe_decal.ktx2")
      File.write(leftover_ktx2, "old-ktx2")
      File.write("#{leftover_ktx2}.import", "[remap]\nimporter=\"texture\"\n")
      past = Time.utc - 10.seconds
      File.utime(past, past, leftover_ktx2)
      File.utime(past, past, "#{leftover_ktx2}.import")

      manifest_path = File.join(dir, "geode.yml")
      File.write(manifest_path, <<-YAML)
        version: 1
        target: godot4
        source_root: ./raw
        res_root: ./game
        cache_dir: ./.geode-cache
        pipelines: []
        godot:
          enforce_imports_on_build: true
          sync_glb_textures: true
        YAML

      cfg = Geode.load_manifest(manifest_path)
      ctx = Geode::Core::BuildContext.new(cfg, manifest_path)
      target = Geode::Targets::Godot4.new
      outcome = target.enforce_imports(ctx, check_only: false, prune_orphans: true, sync_glb_textures: true, scoped_paths: [models_dir])
      outcome.passed?.should be_true
      File.exists?(leftover_ktx2).should be_false
      File.exists?("#{leftover_ktx2}.import").should be_false
    end
  end

  it "unifies WAV loop_globs/non_loop_globs/threshold, prevents double premult_alpha, and lets explicit user rules win" do
    with_temp_dir do |dir|
      raw_sfx = File.join(dir, "raw", "sfx")
      raw_ui = File.join(dir, "raw", "ui")
      res_dir = File.join(dir, "game")
      [raw_sfx, raw_ui, res_dir].each { |path| FileUtils.mkdir_p(path) }
      File.write(File.join(res_dir, "project.godot"), "config_version=5\n")

      # Looping WAV matched by loop_globs, non-looping smpl WAV excluded by non_loop_globs, and small WAV > 4 KiB threshold
      buf = Chime::AudioBuffer.sine(frames: 4410, sample_rate: 44100, channels: 1, frequency: 440.0, amplitude: 0.2_f32)
      bgm_wav = File.join(raw_sfx, "sector_theme.wav")
      Chime.write(bgm_wav, buf, format: Chime::Format::WAV)
      sfx_smpl = File.join(raw_sfx, "shot_loop.wav")
      Chime.write(sfx_smpl, buf, format: Chime::Format::WAV, loop_region: Chime::LoopRegion.new(10, 1000))

      write_solid_png(File.join(raw_ui, "premul_icon.png"), 32, 32, 0.5_f32, 0.5_f32, 0.5_f32)
      write_solid_png(File.join(raw_ui, "override_icon.png"), 32, 32, 0.2_f32, 0.8_f32, 0.4_f32)

      manifest_path = File.join(dir, "geode.yml")
      File.write(manifest_path, <<-YAML)
        version: 1
        target: godot4
        source_root: ./raw
        res_root: ./game
        pipelines:
          - name: sfx
            provider: chime.audio
            source: sfx
            output: assets/audio
            options:
              format: wav
            budgets:
              loop_globs: ["sector_theme.*"]
              non_loop_globs: ["shot_loop.*"]
          - name: ui
            provider: strata.sprite
            source: ui
            output: assets/ui
            options:
              format: png
              premultiply_alpha: true
        godot:
          audio_import_rules:
            large_wav_ram_threshold: 4KiB
          import_rules:
            rules:
              - match: "**/assets/ui/override_icon.png.import"
                kind: 3d_color
                compress_mode: 2
                mipmaps: true
        YAML

      stdout_io = IO::Memory.new
      stderr_io = IO::Memory.new
      Geode::CLI.run(["build", "-m", manifest_path, "--json"], stdout_io, stderr_io).should eq(0)

      bgm_out = File.join(res_dir, "assets", "audio", "sector_theme.wav")
      sfx_out = File.join(res_dir, "assets", "audio", "shot_loop.wav")
      premul_out = File.join(res_dir, "assets", "ui", "premul_icon.png")
      override_out = File.join(res_dir, "assets", "ui", "override_icon.png")

      File.write("#{bgm_out}.import", "[remap]\nimporter=\"wav\"\n\n[params]\nedit/loop_mode=0\ncompress/mode=0\n")
      File.write("#{sfx_out}.import", "[remap]\nimporter=\"wav\"\n\n[params]\nedit/loop_mode=0\ncompress/mode=0\n")
      File.write("#{premul_out}.import", "[remap]\nimporter=\"texture\"\n\n[params]\ncompress/mode=2\nprocess/premult_alpha=true\n")
      File.write("#{override_out}.import", "[remap]\nimporter=\"texture\"\n\n[params]\ncompress/mode=0\nmipmaps/generate=false\n")

      # Enforcing sets edit/loop_mode=2 (Forward), 1 (Disabled for smpl exclusion), process/premult_alpha=false, and user rule wins
      stdout_io.clear
      Geode::CLI.run(["imports", "-m", manifest_path, "--json"], stdout_io, stderr_io).should eq(0)

      File.read("#{bgm_out}.import").should contain("edit/loop_mode=2")
      File.read("#{bgm_out}.import").should contain("compress/mode=2")
      File.read("#{sfx_out}.import").should contain("edit/loop_mode=1")
      File.read("#{premul_out}.import").should contain("process/premult_alpha=false")
      override_imp = File.read("#{override_out}.import")
      override_imp.should contain("compress/mode=2")
      override_imp.should contain("mipmaps/generate=true")

      # Ignoring override_icon under 2d_ui check or checking audio: bgm/sfx pass strict import check cleanly!
      # Also verify double premult_alpha=true fails strict audit when disk pixels were already premultiplied
      File.write("#{premul_out}.import", "[remap]\nimporter=\"texture\"\n\n[params]\ncompress/mode=0\ncompress/normal_map=0\ndetect_3d/compress_to=0\nmipmaps/generate=false\nprocess/premult_alpha=true\n")
      stdout_io.clear
      code = Geode::CLI.run(["imports", "-m", manifest_path, "--check", "--strict", "--json"], stdout_io, stderr_io)
      code.should eq(2)
      rules = JSON.parse(stdout_io.to_s)["diagnostics"].as_a.map(&.["rule"].as_s)
      rules.should contain("godot4.2d_premult_alpha_mismatch")
      rules.should_not contain("godot4.loop_disabled")
      rules.should_not contain("godot4.non_loop_enabled")
      rules.should_not contain("godot4.uncompressed_large_wav")
    end
  end
end
