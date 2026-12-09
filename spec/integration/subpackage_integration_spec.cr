require "compress/zlib"
require "digest/crc32"
require "../spec_helper"

private def write_png_chunk(io : IO, chunk_type : String, data : Bytes) : Nil
  IO::ByteFormat::BigEndian.encode(data.size.to_u32, io)
  type_bytes = chunk_type.to_slice
  io.write(type_bytes)
  io.write(data) unless data.empty?
  crc = Digest::CRC32.checksum(type_bytes)
  crc = Digest::CRC32.update(data, crc) unless data.empty?
  IO::ByteFormat::BigEndian.encode(crc, io)
end

private def write_opaque_rgba_png(path : String, width : Int32, height : Int32) : Nil
  ihdr = IO::Memory.new
  IO::ByteFormat::BigEndian.encode(width.to_u32, ihdr)
  IO::ByteFormat::BigEndian.encode(height.to_u32, ihdr)
  ihdr.write_byte(8_u8)
  ihdr.write_byte(6_u8)
  ihdr.write_byte(0_u8)
  ihdr.write_byte(0_u8)
  ihdr.write_byte(0_u8)

  scanlines = IO::Memory.new
  height.times do
    scanlines.write_byte(0_u8)
    width.times do
      scanlines.write_byte(180_u8)
      scanlines.write_byte(120_u8)
      scanlines.write_byte(80_u8)
      scanlines.write_byte(255_u8)
    end
  end

  idat = IO::Memory.new
  Compress::Zlib::Writer.open(idat, &.write(scanlines.to_slice))

  png = IO::Memory.new
  png.write(Luster::Codec::PNG_MAGIC)
  write_png_chunk(png, "IHDR", ihdr.to_slice)
  write_png_chunk(png, "IDAT", idat.to_slice)
  write_png_chunk(png, "IEND", Bytes.empty)
  File.write(path, png.to_slice)
end

describe "Sub-package upstream integration" do
  it "wires facet.3d externalize_images, simplify/LOD protection, emit_lods, lod_output_dir, and check aliases" do
    with_temp_dir do |dir|
      raw_dir = File.join(dir, "raw", "models")
      res_dir = File.join(dir, "game")
      lod_out = File.join(res_dir, "assets", "lods")
      ext_tex_dir = File.join(res_dir, "assets", "extracted")
      [raw_dir, res_dir].each { |path| FileUtils.mkdir_p(path) }
      File.write(File.join(res_dir, "project.godot"), "config_version=5\n")

      # Build a textured GLB so externalize_images extracts the embedded texture.
      src_glb = File.join(raw_dir, "prop.glb")
      tex_png = File.join(dir, "tmp_tex.png")
      write_solid_png(tex_png, 8, 8, 0.4_f32, 0.6_f32, 0.8_f32)
      png_bytes = File.open(tex_png, "rb", &.getb_to_end)

      bin_io = IO::Memory.new
      bin_io.write(png_bytes)
      while bin_io.pos % 4 != 0
        bin_io.write_byte(0_u8)
      end
      pos_off = bin_io.pos
      [0.0_f32, 0.0_f32, 0.0_f32, 1.0_f32, 0.0_f32, 0.0_f32, 0.0_f32, 1.0_f32, 0.0_f32].each do |v|
        bin_io.write_bytes(v, IO::ByteFormat::LittleEndian)
      end
      uv_off = bin_io.pos
      [0.0_f32, 0.0_f32, 1.0_f32, 0.0_f32, 0.0_f32, 1.0_f32].each do |v|
        bin_io.write_bytes(v, IO::ByteFormat::LittleEndian)
      end
      idx_off = bin_io.pos
      [0_u16, 1_u16, 2_u16].each { |v| bin_io.write_bytes(v, IO::ByteFormat::LittleEndian) }
      while bin_io.pos % 4 != 0
        bin_io.write_byte(0_u8)
      end
      bin_slice = bin_io.to_slice

      gltf_json = {
        "asset"  => {"version" => "2.0"},
        "scene"  => 0,
        "scenes" => [{"nodes" => [0]}],
        "nodes"  => [{"mesh" => 0, "name" => "Hero_Root"}],
        "meshes" => [{
          "primitives" => [{
            "attributes" => {"POSITION" => 0, "TEXCOORD_0" => 1},
            "indices"    => 2,
            "material"   => 0,
          }],
        }],
        "materials" => [{
          "name"                 => "TrimMat",
          "pbrMetallicRoughness" => {"baseColorTexture" => {"index" => 0}},
        }],
        "textures"    => [{"source" => 0}],
        "images"      => [{"name" => "albedo", "mimeType" => "image/png", "bufferView" => 0}],
        "buffers"     => [{"byteLength" => bin_slice.size}],
        "bufferViews" => [
          {"buffer" => 0, "byteOffset" => 0, "byteLength" => png_bytes.size},
          {"buffer" => 0, "byteOffset" => pos_off, "byteLength" => 36, "target" => 34962},
          {"buffer" => 0, "byteOffset" => uv_off, "byteLength" => 24, "target" => 34962},
          {"buffer" => 0, "byteOffset" => idx_off, "byteLength" => 6, "target" => 34963},
        ],
        "accessors" => [
          {"bufferView" => 1, "componentType" => 5126, "count" => 3, "type" => "VEC3", "min" => [0.0, 0.0, 0.0], "max" => [1.0, 1.0, 0.0]},
          {"bufferView" => 2, "componentType" => 5126, "count" => 3, "type" => "VEC2"},
          {"bufferView" => 3, "componentType" => 5123, "count" => 3, "type" => "SCALAR"},
        ],
      }.to_json.to_slice

      File.open(src_glb, "wb", &.write(Facet::GLB::Writer.to_bytes(gltf_json, bin_slice)))

      manifest_path = File.join(dir, "geode.yml")
      File.write(manifest_path, <<-YAML)
        version: 1
        target: godot4
        source_root: ./raw
        res_root: ./game
        pipelines:
          - name: meshes
            provider: facet.3d
            source: models
            output: assets/models
            options:
              dedup: true
              weld: false
              simplify_skip_materials: ["TrimMat"]
              simplify_protect_prefixes: ["Hero_"]
              emit_lods: true
              lod_tiers: "0.5"
              lod_skip_materials: ["TrimMat"]
              lod_protect_prefixes: ["Hero_"]
              lod_output_dir: ./game/assets/lods
              externalize_images:
                external_dir: ./game/assets/extracted
                format: png
            budgets:
              check_animation_overlaps: true
              include_metrics: true
              require_node_prefixes: ["MISSING_PREFIX_=1"]
        YAML

      stdout_io = IO::Memory.new
      stderr_io = IO::Memory.new
      Geode::CLI.run(["build", "-m", manifest_path, "--json"], stdout_io, stderr_io).should eq(0)

      out_glb = File.join(res_dir, "assets", "models", "prop.glb")
      File.file?(out_glb).should be_true
      File.file?(File.join(lod_out, "prop_lod1.glb")).should be_true
      Dir.glob(File.join(ext_tex_dir, "*.png")).should_not be_empty

      inspected = Facet.inspect(out_glb)
      inspected.images.should eq(1)
      # Externalized image URI is set instead of bufferView
      reloaded = Facet.load(out_glb, strict: false)
      img0 = reloaded.root.images.not_nil![0]
      img0.uri.should_not be_nil

      stdout_io.clear
      Geode::CLI.run(["check", "-m", manifest_path, "--json"], stdout_io, stderr_io).should eq(2)
      rules = JSON.parse(stdout_io.to_s)["diagnostics"].as_a.map(&.["rule"].as_s)
      rules.should contain("facet.ASSERT_REQUIRE_NODE_PREFIX")
    end
  end

  it "wires luster per-slot max sizes, native semantic linter, and skybox lossless output" do
    with_temp_dir do |dir|
      raw_pbr = File.join(dir, "raw", "pbr")
      raw_sky = File.join(dir, "raw", "sky")
      res_dir = File.join(dir, "game")
      [raw_pbr, raw_sky, res_dir].each { |path| FileUtils.mkdir_p(path) }
      File.write(File.join(res_dir, "project.godot"), "config_version=5\n")

      # Albedo with wasted opaque alpha (16x16) and Normal (16x16)
      write_solid_png(File.join(raw_pbr, "crate_albedo.png"), 16, 16, 0.7_f32, 0.5_f32, 0.3_f32, a: 1.0_f32)
      write_solid_png(File.join(raw_pbr, "crate_normal.png"), 16, 16, 0.5_f32, 0.5_f32, 1.0_f32, color_space: Luster::ColorSpace::Linear)
      write_solid_hdr(File.join(raw_sky, "noon.hdr"), 8, 4)

      manifest_path = File.join(dir, "geode.yml")
      File.write(manifest_path, <<-YAML)
        version: 1
        target: godot4
        source_root: ./raw
        res_root: ./game
        pipelines:
          - name: pbr
            provider: luster.pbr
            source: pbr
            output: assets/pbr
            options:
              format: png
              color_max_size: 8
              normal_max_size: 4
              emit_material: false
            budgets:
              color_max_size: 8
              normal_max_size: 4
              forbid_unused_alpha: true
          - name: sky
            provider: luster.sky
            source: sky
            output: assets/sky
            options:
              to: equirect
              format: webp
              tonemap: aces
              lossless: true
              width: 8
              height: 4
        YAML

      stdout_io = IO::Memory.new
      stderr_io = IO::Memory.new
      Geode::CLI.run(["build", "-m", manifest_path, "--json"], stdout_io, stderr_io).should eq(0)

      albedo_out = File.join(res_dir, "assets", "pbr", "crate_albedo.png")
      normal_out = File.join(res_dir, "assets", "pbr", "crate_normal.png")
      sky_out = File.join(res_dir, "assets", "sky", "noon.webp")
      Luster.inspect_file(albedo_out).width.should eq(8)
      Luster.inspect_file(normal_out).width.should eq(4)
      Luster.inspect_file(sky_out).lossless?.should be_true

      # Replace cooked albedo with an RGBA PNG carrying wasted fully-opaque alpha so SemanticLinter flags it.
      write_opaque_rgba_png(albedo_out, 8, 8)
      Luster.inspect_file(albedo_out).has_alpha?.should be_true

      stdout_io.clear
      Geode::CLI.run(["check", "-m", manifest_path, "--json"], stdout_io, stderr_io).should eq(2)
      rules = JSON.parse(stdout_io.to_s)["diagnostics"].as_a.map(&.["rule"].as_s)
      rules.should contain("pbr.unused_alpha")
    end
  end

  it "wires chime DSP presets/EQ/compressor/pitch and randomizer regex/weights" do
    with_temp_dir do |dir|
      raw_audio = File.join(dir, "raw", "sfx")
      res_dir = File.join(dir, "game")
      [raw_audio, res_dir].each { |path| FileUtils.mkdir_p(path) }
      File.write(File.join(res_dir, "project.godot"), "config_version=5\n")

      buf = Chime::AudioBuffer.sine(frames: 4410, sample_rate: 44100, channels: 1, frequency: 440.0, amplitude: 0.25_f32)
      Chime.write(File.join(raw_audio, "hit_takeA.wav"), buf, format: Chime::Format::WAV, bit_depth: 16)
      Chime.write(File.join(raw_audio, "hit_takeB.wav"), buf, format: Chime::Format::WAV, bit_depth: 16)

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
              format: ogg
              preset: radio_clean
              lowpass_hz: 6000
              eq: ["1200:1.0:2.0"]
              compress: "-18:4:5:60:1"
              compress_mode: peak
              loop_preroll_ms: 10
              pitch_semitones: 1.5
          - name: sfx_rand
            provider: chime.randomizer
            depends_on: [sfx]
            source: res://assets/audio
            output: assets/audio
            options:
              group_suffix_regex: "_take([A-Z])$"
              weights: [0.7, 0.3]
        YAML

      stdout_io = IO::Memory.new
      stderr_io = IO::Memory.new
      Geode::CLI.run(["build", "-m", manifest_path, "--json"], stdout_io, stderr_io).should eq(0)

      tres_path = File.join(res_dir, "assets", "audio", "hit.tres")
      File.file?(tres_path).should be_true
      tres_text = File.read(tres_path)
      tres_text.should contain("stream_0/weight = 0.7")
      tres_text.should contain("stream_1/weight = 0.3")
    end
  end

  it "wires strata sprite overlay/lossless/strip_opaque_alpha and atlas anchor_metrics/caster_mask/pivots/user_data" do
    with_temp_dir do |dir|
      raw_sprites = File.join(dir, "raw", "sprites")
      raw_atlas = File.join(dir, "raw", "atlas")
      raw_tiles = File.join(dir, "raw", "tiles")
      res_dir = File.join(dir, "game")
      [raw_sprites, raw_atlas, raw_tiles, res_dir].each { |path| FileUtils.mkdir_p(path) }
      File.write(File.join(res_dir, "project.godot"), "config_version=5\n")

      write_solid_png(File.join(raw_sprites, "icon.png"), 16, 16, 0.3_f32, 0.5_f32, 0.7_f32, a: 1.0_f32)
      write_solid_png(File.join(raw_sprites, "badge_overlay.png"), 16, 16, 0.9_f32, 0.1_f32, 0.1_f32, a: 0.5_f32)
      write_solid_png(File.join(raw_atlas, "hero.png"), 8, 8, 0.2_f32, 0.8_f32, 0.2_f32, a: 1.0_f32)
      write_solid_png(File.join(raw_tiles, "tile_a.png"), 8, 8, 0.6_f32, 0.6_f32, 0.2_f32)

      manifest_path = File.join(dir, "geode.yml")
      File.write(manifest_path, <<-YAML)
        version: 1
        target: godot4
        source_root: ./raw
        res_root: ./game
        pipelines:
          - name: icons
            provider: strata.sprite
            source: sprites
            exclude: ["badge_overlay.png"]
            output: assets/ui
            options:
              format: webp
              lossless: true
              overlay_path: raw/sprites/badge_overlay.png
              overlay_fit: cover
              strip_opaque_alpha: true
            budgets:
              aspect_ratio: "2:1"
              aspect_tol: 0.05
          - name: spritesheet
            provider: strata.atlas
            source: atlas
            output: assets/atlas
            options:
              name: props
              format: webp
              lossless: true
              emit_anchor_metrics: true
              anchor_alpha_threshold: 180
              anchor_min_row_pixels: 2
              emit_caster_mask: true
              caster_alpha_threshold: 180
              pivots:
                hero: [4, 7]
              user_data:
                hero: "category=character"
          - name: ground_tiles
            provider: strata.tileset
            source: tiles
            output: assets/tiles
            options:
              name: ground
              mode: directory
              tile_width: 8
              tile_height: 8
              format: webp
              lossless: true
        YAML

      stdout_io = IO::Memory.new
      stderr_io = IO::Memory.new
      Geode::CLI.run(["build", "-m", manifest_path, "--json"], stdout_io, stderr_io).should eq(0)

      icon_out = File.join(res_dir, "assets", "ui", "icon.webp")
      Luster.inspect_file(icon_out).lossless?.should be_true
      Luster.inspect_file(icon_out).has_alpha?.should be_false

      tileset_out = File.join(res_dir, "assets", "tiles", "ground.webp")
      Luster.inspect_file(tileset_out).lossless?.should be_true

      atlas_manifest_path = File.join(res_dir, "assets", "atlas", "props.json")
      File.file?(atlas_manifest_path).should be_true
      atlas_json = JSON.parse(File.read(atlas_manifest_path))
      mask_name = atlas_json["pages"][0]["mask_image"].as_s
      File.file?(File.join(res_dir, "assets", "atlas", mask_name)).should be_true
      atlas_json["sprites"][0]["pivot_x"].as_i.should eq(4)
      atlas_json["sprites"][0]["pivot_y"].as_i.should eq(7)
      atlas_json["sprites"][0]["user_data"].as_s.should eq("category=character")
      atlas_json["sprites"][0]["opaque_bounds"]?.should_not be_nil
      atlas_json["sprites"][0]["foot_y"]?.should_not be_nil
      atlas_json["sprites"][0]["foot_frac"]?.should_not be_nil

      stdout_io.clear
      Geode::CLI.run(["check", "-m", manifest_path, "--json"], stdout_io, stderr_io).should eq(2)
      rules = JSON.parse(stdout_io.to_s)["diagnostics"].as_a.map(&.["rule"].as_s)
      rules.should contain("strata.aspect_ratio")
    end
  end

  it "imports new luster.yml and chime.yml options and check settings via LegacyImports" do
    with_temp_dir do |dir|
      FileUtils.mkdir_p(File.join(dir, "raw"))
      FileUtils.mkdir_p(File.join(dir, "game"))

      luster_yml = File.join(dir, "luster.yml")
      File.write(luster_yml, <<-YAML)
        version: 1
        target: godot4
        include_unmatched: true
        check:
          color_max_size: 1024
          check_pbr_channels: true
          forbid_unused_alpha: true
        sets:
          - name: props_pbr
            source: ./raw/pbr
            output: ./game/pbr
            color_max_size: 2048
            normal_max_size: 1024
            ktx2_mode: uastc
            lossless: true
        YAML

      chime_yml = File.join(dir, "chime.yml")
      File.write(chime_yml, <<-YAML)
        version: 1
        target: godot4
        loop_globs: ["**/loop_*.ogg"]
        sets:
          - name: voice_sfx
            source: ./raw/audio
            output: ./game/audio
            format: mp3
            bitrate: 192
            preset: sfx_punch
            lowpass_hz: 7000
            eq: ["1500:1.2:2.5"]
            compress: "-16:3:5:60:2"
            compress_mode: rms
            pitch_semitones: -1.0
            emit_randomizer: true
            group_suffix_regex: "_v(\\\\d+)$"
            output_suffix: "_set"
        YAML

      geode_yml = File.join(dir, "geode.yml")
      File.write(geode_yml, <<-YAML)
        version: 1
        imports:
          luster_manifests:
            - ./luster.yml
          chime_manifests:
            - ./chime.yml
        YAML

      cfg = Geode::Manifest::Loader.load(geode_yml)
      pbr = cfg.pipelines.find! { |pipe| pipe.name == "props_pbr" }
      pbr.option_int("color_max_size").should eq(2048)
      pbr.option_int("normal_max_size").should eq(1024)
      pbr.option_string("ktx2_mode").should eq("uastc")
      pbr.option_bool("lossless").should be_true
      pbr.option_bool("include_unmatched").should be_true
      pbr.budget_int("color_max_size").should eq(1024)
      pbr.budget_bool("check_pbr_channels").should be_true
      pbr.budget_bool("forbid_unused_alpha").should be_true

      voice = cfg.pipelines.find! { |pipe| pipe.name == "voice_sfx" }
      voice.option_int("bitrate").should eq(192)
      voice.option_string("preset").should eq("sfx_punch")
      voice.option_float("lowpass_hz").should eq(7000.0)
      voice.option_string("compress_mode").should eq("rms")
      voice.option_float("pitch_semitones").should eq(-1.0)
      voice.budget_string_array("loop_globs").should eq(["**/loop_*.ogg"])

      rand = cfg.pipelines.find! { |pipe| pipe.name == "voice_sfx_randomizer" }
      rand.option_string("group_suffix_regex").should eq("_v(\\d+)$")
      rand.option_string("output_suffix").should eq("_set")
    end
  end
end
