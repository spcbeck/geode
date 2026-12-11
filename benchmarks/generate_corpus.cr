require "compress/zlib"
require "digest/crc32"
require "file_utils"
require "json"
require "math"
require "option_parser"

module BenchCorpus
  record ScaleSpec,
    name : String,
    orch_count : Int32,
    pbr_sets : Int32,
    pbr_size : Int32,
    ui_count : Int32,
    ui_size : Int32,
    atlas_count : Int32,
    atlas_size : Int32,
    audio_count : Int32,
    audio_sec : Float64,
    model_count : Int32,
    model_grid : Int32

  SCALES = {
    "small" => ScaleSpec.new(
      name: "small",
      orch_count: 150,
      pbr_sets: 4,
      pbr_size: 512,
      ui_count: 40,
      ui_size: 128,
      atlas_count: 60,
      atlas_size: 64,
      audio_count: 16,
      audio_sec: 1.5,
      model_count: 8,
      model_grid: 32
    ),
    "medium" => ScaleSpec.new(
      name: "medium",
      orch_count: 500,
      pbr_sets: 12,
      pbr_size: 1024,
      ui_count: 100,
      ui_size: 256,
      atlas_count: 200,
      atlas_size: 96,
      audio_count: 50,
      audio_sec: 2.0,
      model_count: 24,
      model_grid: 48
    ),
    "large" => ScaleSpec.new(
      name: "large",
      orch_count: 2000,
      pbr_sets: 30,
      pbr_size: 2048,
      ui_count: 250,
      ui_size: 256,
      atlas_count: 500,
      atlas_size: 128,
      audio_count: 150,
      audio_sec: 2.5,
      model_count: 60,
      model_grid: 64
    ),
  }

  def self.write_png_rgba(path : String, width : Int32, height : Int32, pixels : Bytes) : Nil
    FileUtils.mkdir_p(File.dirname(path))

    # Prepend filter byte 0 to each scanline
    stride = width * 4
    raw = Bytes.new(height * (1 + stride))
    height.times do |y|
      dst_off = y * (1 + stride)
      raw[dst_off] = 0_u8
      src_off = y * stride
      raw[dst_off + 1, stride].copy_from(pixels[src_off, stride])
    end

    compressed_io = IO::Memory.new
    Compress::Zlib::Writer.open(compressed_io) do |z|
      z.write(raw)
    end
    idat = compressed_io.to_slice

    File.open(path, "wb") do |io|
      io.write(Bytes[137, 80, 78, 71, 13, 10, 26, 10])

      ihdr = IO::Memory.new(13)
      ihdr.write_bytes(width.to_u32, IO::ByteFormat::BigEndian)
      ihdr.write_bytes(height.to_u32, IO::ByteFormat::BigEndian)
      ihdr.write_byte(8_u8) # bit depth
      ihdr.write_byte(6_u8) # RGBA
      ihdr.write_byte(0_u8) # compression
      ihdr.write_byte(0_u8) # filter
      ihdr.write_byte(0_u8) # interlace
      write_png_chunk(io, "IHDR", ihdr.to_slice)
      write_png_chunk(io, "IDAT", idat)
      write_png_chunk(io, "IEND", Bytes.empty)
    end
  end

  private def self.write_png_chunk(io : IO, chunk_type : String, data : Bytes) : Nil
    io.write_bytes(data.size.to_u32, IO::ByteFormat::BigEndian)
    type_bytes = chunk_type.to_slice
    io.write(type_bytes)
    io.write(data) unless data.empty?

    crc_buf = Bytes.new(4 + data.size)
    crc_buf[0, 4].copy_from(type_bytes)
    crc_buf[4, data.size].copy_from(data) unless data.empty?
    crc = Digest::CRC32.checksum(crc_buf)
    io.write_bytes(crc, IO::ByteFormat::BigEndian)
  end

  @[AlwaysInline]
  private def self.fast_hash(x : Int32, y : Int32, seed : UInt32) : UInt32
    h = seed ^ (x.to_u32 &* 374761393_u32) ^ (y.to_u32 &* 668265263_u32)
    h = (h ^ (h >> 13)) &* 1274126177_u32
    h ^ (h >> 16)
  end

  def self.generate_pbr_set(dir : String, index : Int32, size : Int32, base_seed : Int32) : Nil
    prefix = File.join(dir, "set_#{index.to_s.rjust(2, '0')}")
    FileUtils.mkdir_p(prefix)
    stem = "mat_#{index.to_s.rjust(2, '0')}"
    s = (base_seed.to_u32 &+ index.to_u32 &* 1009_u32)

    albedo = Bytes.new(size * size * 4)
    normal = Bytes.new(size * size * 4)
    rough = Bytes.new(size * size * 4)
    metal = Bytes.new(size * size * 4)
    ao = Bytes.new(size * size * 4)

    freq1 = 0.03 + (index % 5) * 0.008
    freq2 = 0.07 + (index % 3) * 0.015
    tint_r = 90 + (index * 37) % 130
    tint_g = 80 + (index * 53) % 130
    tint_b = 70 + (index * 71) % 140

    size.times do |y|
      row_off = y * size * 4
      sy = Math.sin(y * freq1 + index)
      size.times do |x|
        off = row_off + x * 4
        h = fast_hash(x, y, s)
        n1 = ((h & 255).to_i - 128) // 4
        n2 = (((h >> 8) & 255).to_i - 128) // 4
        wave = ((Math.sin(x * freq1) + sy + Math.cos((x + y) * freq2)) * 28.0).to_i

        r = (tint_r + wave + n1).clamp(0, 255).to_u8
        g = (tint_g + wave + n2).clamp(0, 255).to_u8
        b = (tint_b - wave + n1).clamp(0, 255).to_u8
        albedo[off] = r
        albedo[off + 1] = g
        albedo[off + 2] = b
        albedo[off + 3] = 255_u8

        nx = (128 + (wave // 2) + (n1 // 2)).clamp(64, 192).to_u8
        ny = (128 + (wave // 3) + (n2 // 2)).clamp(64, 192).to_u8
        nz = (240 - ((wave.abs + n1.abs) // 6)).clamp(200, 255).to_u8
        normal[off] = nx
        normal[off + 1] = ny
        normal[off + 2] = nz
        normal[off + 3] = 255_u8

        rv = (110 + index * 7 + wave + n1).clamp(20, 240).to_u8
        rough[off] = rv
        rough[off + 1] = rv
        rough[off + 2] = rv
        rough[off + 3] = 255_u8

        mv = (((x // 16 + y // 16 + index) % 2 == 0) ? 210 : 30) + (n2 // 2)
        mvu = mv.clamp(0, 255).to_u8
        metal[off] = mvu
        metal[off + 1] = mvu
        metal[off + 2] = mvu
        metal[off + 3] = 255_u8

        av = (205 - (wave.abs // 2) + (n1 // 3)).clamp(80, 255).to_u8
        ao[off] = av
        ao[off + 1] = av
        ao[off + 2] = av
        ao[off + 3] = 255_u8
      end
    end

    write_png_rgba(File.join(prefix, "#{stem}_albedo.png"), size, size, albedo)
    write_png_rgba(File.join(prefix, "#{stem}_normal.png"), size, size, normal)
    write_png_rgba(File.join(prefix, "#{stem}_roughness.png"), size, size, rough)
    write_png_rgba(File.join(prefix, "#{stem}_metallic.png"), size, size, metal)
    write_png_rgba(File.join(prefix, "#{stem}_ao.png"), size, size, ao)
  end

  def self.generate_sprite(path : String, index : Int32, size : Int32, base_seed : Int32) : Nil
    pixels = Bytes.new(size * size * 4, 0_u8)
    s = (base_seed.to_u32 &+ index.to_u32 &* 7919_u32)
    margin = {size // 8, 8}.max
    cx = size / 2.0
    cy = size / 2.0
    radius = (size / 2.0 - margin)
    shape_mode = index % 3

    base_r = 70 + (index * 43) % 165
    base_g = 70 + (index * 67) % 165
    base_b = 70 + (index * 97) % 165

    size.times do |y|
      row_off = y * size * 4
      dy = y.to_f64 - cy
      size.times do |x|
        dx = x.to_f64 - cx
        inside = case shape_mode
                 when 0
                   (dx * dx + dy * dy) <= (radius * radius)
                 when 1
                   x >= margin && x < (size - margin) && y >= margin && y < (size - margin)
                 else
                   (dx.abs + dy.abs) <= radius * 1.15
                 end
        next unless inside

        off = row_off + x * 4
        h = fast_hash(x, y, s)
        n = ((h & 255).to_i - 128) // 5
        grad = ((dx + dy) * 0.4).to_i

        pixels[off] = (base_r + grad + n).clamp(0, 255).to_u8
        pixels[off + 1] = (base_g - grad + n).clamp(0, 255).to_u8
        pixels[off + 2] = (base_b + (grad // 2) + n).clamp(0, 255).to_u8
        pixels[off + 3] = 255_u8
      end
    end

    write_png_rgba(path, size, size, pixels)
  end

  def self.generate_wav(path : String, index : Int32, duration_sec : Float64, base_seed : Int32) : Nil
    FileUtils.mkdir_p(File.dirname(path))
    sample_rate = 44100
    channels = 2
    bits_per_sample = 16
    varied_sec = duration_sec * (0.65 + (index % 9) * 0.08)
    total_frames = (sample_rate * varied_sec).to_i
    data_bytes = total_frames * channels * (bits_per_sample // 8)

    rng = Random.new(base_seed + index * 313)
    base_freq = 140.0 + ((index * 53) % 700).to_f64
    harm_freq = base_freq * (1.33 + (index % 7) * 0.27)
    decay = 1.6 + (index % 7) * 0.85
    pulse_hz = 1.5 + (index % 11) * 1.9
    sweep_hz = ((index % 5) - 2) * 90.0
    silence_frames = (sample_rate * (0.02 + (index % 4) * 0.015)).to_i

    File.open(path, "wb") do |io|
      io.write("RIFF".to_slice)
      io.write_bytes((36 + data_bytes).to_u32, IO::ByteFormat::LittleEndian)
      io.write("WAVE".to_slice)
      io.write("fmt ".to_slice)
      io.write_bytes(16_u32, IO::ByteFormat::LittleEndian)
      io.write_bytes(1_u16, IO::ByteFormat::LittleEndian) # PCM
      io.write_bytes(channels.to_u16, IO::ByteFormat::LittleEndian)
      io.write_bytes(sample_rate.to_u32, IO::ByteFormat::LittleEndian)
      byte_rate = sample_rate * channels * (bits_per_sample // 8)
      block_align = channels * (bits_per_sample // 8)
      io.write_bytes(byte_rate.to_u32, IO::ByteFormat::LittleEndian)
      io.write_bytes(block_align.to_u16, IO::ByteFormat::LittleEndian)
      io.write_bytes(bits_per_sample.to_u16, IO::ByteFormat::LittleEndian)
      io.write("data".to_slice)
      io.write_bytes(data_bytes.to_u32, IO::ByteFormat::LittleEndian)

      active_frames = total_frames - silence_frames * 2
      total_frames.times do |f|
        if f < silence_frames || f >= (total_frames - silence_frames)
          io.write_bytes(0_i16, IO::ByteFormat::LittleEndian)
          io.write_bytes(0_i16, IO::ByteFormat::LittleEndian)
          next
        end

        norm_t = (f - silence_frames).to_f64 / active_frames.to_f64
        t = (f - silence_frames).to_f64 / sample_rate.to_f64
        env = Math.exp(-decay * norm_t) * (0.65 + 0.35 * Math.sin(2.0 * Math::PI * pulse_hz * t))
        inst_freq = base_freq + sweep_hz * norm_t
        noise = (rng.rand - 0.5) * 0.08
        sig_l = env * (0.55 * Math.sin(2.0 * Math::PI * inst_freq * t) + 0.3 * Math.sin(2.0 * Math::PI * harm_freq * t) + noise)
        sig_r = env * (0.52 * Math.sin(2.0 * Math::PI * inst_freq * t + 0.35) + 0.32 * Math.sin(2.0 * Math::PI * harm_freq * t + 0.15) + noise)

        s_l = (sig_l.clamp(-0.98, 0.98) * 32767.0).to_i16
        s_r = (sig_r.clamp(-0.98, 0.98) * 32767.0).to_i16
        io.write_bytes(s_l, IO::ByteFormat::LittleEndian)
        io.write_bytes(s_r, IO::ByteFormat::LittleEndian)
      end
    end
  end

  def self.generate_glb(path : String, index : Int32, grid : Int32) : Nil
    FileUtils.mkdir_p(File.dirname(path))
    buf = IO::Memory.new

    vert_count = (grid + 1) * (grid + 1)
    use_u32 = vert_count > 65535
    index_count = grid * grid * 6

    grid.times do |r|
      grid.times do |c|
        v0 = r * (grid + 1) + c
        v1 = v0 + 1
        v2 = (r + 1) * (grid + 1) + c
        v3 = v2 + 1
        if use_u32
          [v0, v2, v1, v1, v2, v3].each { |v| buf.write_bytes(v.to_u32, IO::ByteFormat::LittleEndian) }
        else
          [v0, v2, v1, v1, v2, v3].each { |v| buf.write_bytes(v.to_u16, IO::ByteFormat::LittleEndian) }
        end
      end
    end

    while buf.pos % 4 != 0
      buf.write_byte(0_u8)
    end
    pos_offset = buf.pos

    min_x = Float64::INFINITY
    min_y = Float64::INFINITY
    min_z = Float64::INFINITY
    max_x = -Float64::INFINITY
    max_y = -Float64::INFINITY
    max_z = -Float64::INFINITY

    phase = index * 0.45
    amp = 0.25 + (index % 5) * 0.08
    (grid + 1).times do |r|
      (grid + 1).times do |c|
        x = (c.to_f64 / grid.to_f64 - 0.5) * 4.0
        z = (r.to_f64 / grid.to_f64 - 0.5) * 4.0
        y = amp * Math.sin(x * 2.1 + phase) * Math.cos(z * 1.9 - phase)

        min_x = x if x < min_x
        min_y = y if y < min_y
        min_z = z if z < min_z
        max_x = x if x > max_x
        max_y = y if y > max_y
        max_z = z if z > max_z

        buf.write_bytes(x.to_f32, IO::ByteFormat::LittleEndian)
        buf.write_bytes(y.to_f32, IO::ByteFormat::LittleEndian)
        buf.write_bytes(z.to_f32, IO::ByteFormat::LittleEndian)
      end
    end

    norm_offset = buf.pos
    vert_count.times do
      buf.write_bytes(0.0_f32, IO::ByteFormat::LittleEndian)
      buf.write_bytes(1.0_f32, IO::ByteFormat::LittleEndian)
      buf.write_bytes(0.0_f32, IO::ByteFormat::LittleEndian)
    end

    uv_offset = buf.pos
    (grid + 1).times do |r|
      (grid + 1).times do |c|
        buf.write_bytes((c.to_f64 / grid.to_f64).to_f32, IO::ByteFormat::LittleEndian)
        buf.write_bytes((r.to_f64 / grid.to_f64).to_f32, IO::ByteFormat::LittleEndian)
      end
    end

    while buf.pos % 4 != 0
      buf.write_byte(0_u8)
    end
    bin_bytes = buf.to_slice

    idx_byte_len = index_count * (use_u32 ? 4 : 2)
    idx_comp_type = use_u32 ? 5125 : 5123

    gltf = {
      "asset"  => {"version" => "2.0", "generator" => "geode-bench-corpus"},
      "scene"  => 0,
      "scenes" => [{"nodes" => [0]}],
      "nodes"  => [{"name" => "Prop_#{index}", "mesh" => 0}],
      "meshes" => [{
        "name"       => "PropMesh_#{index}",
        "primitives" => [{
          "attributes" => {"POSITION" => 1, "NORMAL" => 2, "TEXCOORD_0" => 3},
          "indices"    => 0,
        }],
      }],
      "buffers"     => [{"byteLength" => bin_bytes.size}],
      "bufferViews" => [
        {"buffer" => 0, "byteOffset" => 0, "byteLength" => idx_byte_len, "target" => 34963},
        {"buffer" => 0, "byteOffset" => pos_offset, "byteLength" => vert_count * 12, "target" => 34962},
        {"buffer" => 0, "byteOffset" => norm_offset, "byteLength" => vert_count * 12, "target" => 34962},
        {"buffer" => 0, "byteOffset" => uv_offset, "byteLength" => vert_count * 8, "target" => 34962},
      ],
      "accessors" => [
        {"bufferView" => 0, "componentType" => idx_comp_type, "count" => index_count, "type" => "SCALAR", "min" => [0], "max" => [vert_count - 1]},
        {"bufferView" => 1, "componentType" => 5126, "count" => vert_count, "type" => "VEC3", "min" => [min_x.to_f32, min_y.to_f32, min_z.to_f32], "max" => [max_x.to_f32, max_y.to_f32, max_z.to_f32]},
        {"bufferView" => 2, "componentType" => 5126, "count" => vert_count, "type" => "VEC3"},
        {"bufferView" => 3, "componentType" => 5126, "count" => vert_count, "type" => "VEC2"},
      ],
    }

    json_raw = gltf.to_json.to_slice
    json_pad = (4 - (json_raw.size % 4)) % 4
    json_len = json_raw.size + json_pad
    total_len = 12 + 8 + json_len + 8 + bin_bytes.size

    File.open(path, "wb") do |io|
      io.write_bytes(0x46546C67_u32, IO::ByteFormat::LittleEndian) # "glTF"
      io.write_bytes(2_u32, IO::ByteFormat::LittleEndian)
      io.write_bytes(total_len.to_u32, IO::ByteFormat::LittleEndian)

      io.write_bytes(json_len.to_u32, IO::ByteFormat::LittleEndian)
      io.write_bytes(0x4E4F534A_u32, IO::ByteFormat::LittleEndian) # "JSON"
      io.write(json_raw)
      json_pad.times { io.write_byte(0x20_u8) }

      io.write_bytes(bin_bytes.size.to_u32, IO::ByteFormat::LittleEndian)
      io.write_bytes(0x004E4942_u32, IO::ByteFormat::LittleEndian) # "BIN\0"
      io.write(bin_bytes)
    end
  end

  def self.write_manifests(dir : String, spec : ScaleSpec, seed : Int32) : Nil
    pbr_max_size = spec.pbr_size // 2

    # 1. Tier 1 orchestration manifest (2-wave DAG via cache://)
    File.write(File.join(dir, "geode_tier1.yml"), <<-YAML)
      version: 1
      target: generic
      source_root: ./src
      res_root: ./out_tier1_geode
      cache_dir: ./.geode-cache-tier1

      pipelines:
        - name: stage1
          provider: exec
          source: orch_raw
          output: cache://stage1
          match: ["**/*.txt"]
          options:
            output_ext: ".s1"
            cook_cmd: "cp {input} {output}"

        - name: stage2
          provider: exec
          depends_on: [stage1]
          source: cache://stage1
          output: stage2
          match: ["**/*.s1"]
          options:
            output_ext: ".s2"
            cook_cmd: "cp {input} {output}"
      YAML

    # 2. Tier 1 Makefile
    File.write(File.join(dir, "Makefile.tier1"), <<-MAKEFILE)
      RAW_FILES := $(sort $(wildcard src/orch_raw/*.txt))
      S1_FILES  := $(patsubst src/orch_raw/%.txt,out_tier1_make/stage1/%.s1,$(RAW_FILES))
      S2_FILES  := $(patsubst out_tier1_make/stage1/%.s1,out_tier1_make/stage2/%.s2,$(S1_FILES))

      .PHONY: all
      .SECONDARY:
      all: $(S2_FILES)

      out_tier1_make/stage1/%.s1: src/orch_raw/%.txt
      \t@mkdir -p $(dir $@)
      \t@cp $< $@

      out_tier1_make/stage2/%.s2: out_tier1_make/stage1/%.s1
      \t@mkdir -p $(dir $@)
      \t@cp $< $@
      MAKEFILE

    # 3. Tier 1 Ninja
    ninja = IO::Memory.new
    ninja.puts "rule copy"
    ninja.puts "  command = cp $in $out"
    ninja.puts ""
    spec.orch_count.times do |i|
      stem = "file_#{i.to_s.rjust(4, '0')}"
      ninja.puts "build out_tier1_ninja/stage1/#{stem}.s1: copy src/orch_raw/#{stem}.txt"
      ninja.puts "build out_tier1_ninja/stage2/#{stem}.s2: copy out_tier1_ninja/stage1/#{stem}.s1"
    end
    File.write(File.join(dir, "build.ninja.tier1"), ninja.to_s)

    # 4. Main multi-domain geode.yml
    File.write(File.join(dir, "geode.yml"), <<-YAML)
      version: 1
      target: generic
      source_root: ./src
      res_root: ./out_geode
      cache_dir: ./.geode-cache

      pipelines:
        - name: pbr_textures
          provider: luster.pbr
          tags: [textures]
          source: textures
          output: assets/textures
          options:
            recursive: true
            max_size: #{pbr_max_size}
            format: png
            normal_convention: gl
            bleed: true
          budgets:
            require_pot: true

        - name: ui_sprites
          provider: strata.sprite
          tags: [2d]
          source: sprites/ui
          output: assets/ui
          options:
            format: webp
            quality: 85
            trim: true
            bleed: true

        - name: sprite_atlas
          provider: strata.atlas
          tags: [2d]
          source: sprites/atlas
          output: assets/atlases
          options:
            name: props_atlas
            max_width: 2048
            max_height: 2048
            pot: true
            padding: 2
            trim: true
            emit_json: true

        - name: sfx_audio
          provider: chime.audio
          tags: [audio]
          source: audio/sfx
          output: assets/audio/sfx
          options:
            format: ogg
            quality: 0.6
            mono: true
            target_lufs: -16.0
            ceiling_db: -1.0
          budgets:
            forbid_clipping: true
            require_mono: true

        - name: prop_models
          provider: facet.3d
          tags: [models]
          source: models/props
          output: assets/models/props
          options:
            dedup: true
            weld: true
            tangents: true
            quantize: true
            lod_tiers: "0.5@1024,0.2@512"
          budgets:
            max_triangles: "20k"

      budgets:
        vram_format: bc7
        max_total_vram: "512MB"
        max_total_disk: "512MB"
        forbid_duplicates: true
      YAML

    # 5. Competitor Makefile.audio (ffmpeg, falling back to ffmpeg | oggenc if libvorbis is absent)
    has_libvorbis = false
    enc_out = IO::Memory.new
    if Process.run("ffmpeg", ["-hide_banner", "-encoders"], output: enc_out, error: Process::Redirect::Close).success?
      has_libvorbis = enc_out.to_s.includes?("libvorbis")
    end
    audio_cmd = if has_libvorbis
                  "\t@ffmpeg -y -v error -i $< -ac 1 -af loudnorm=I=-16:TP=-1:LRA=11 -c:a libvorbis -q:a 6 $@"
                else
                  "\t@ffmpeg -y -v error -i $< -ac 1 -af loudnorm=I=-16:TP=-1:LRA=11 -f wav - | oggenc -Q -q 6 -o $@ - 2>/dev/null"
                end

    File.write(File.join(dir, "Makefile.audio"), <<-MAKEFILE)
      WAV_FILES := $(sort $(wildcard src/audio/sfx/*.wav))
      OGG_FILES := $(patsubst src/audio/sfx/%.wav,out_ffmpeg/assets/audio/sfx/%.ogg,$(WAV_FILES))

      .PHONY: all
      all: $(OGG_FILES)

      out_ffmpeg/assets/audio/sfx/%.ogg: src/audio/sfx/%.wav
      \t@mkdir -p $(dir $@)
      #{audio_cmd}
      MAKEFILE

    # 6. Competitor Makefile.pbr (ImageMagick)
    File.write(File.join(dir, "Makefile.pbr"), <<-MAKEFILE)
      PNG_FILES := $(sort $(shell find src/textures -type f -name '*.png'))
      OUT_FILES := $(patsubst src/textures/%,out_magick/assets/textures/%,$(PNG_FILES))

      .PHONY: all
      all: $(OUT_FILES)

      out_magick/assets/textures/%.png: src/textures/%.png
      \t@mkdir -p $(dir $@)
      \t@magick $< -resize #{pbr_max_size}x#{pbr_max_size}\\> $@
      MAKEFILE

    # 7. Competitor Makefile.models_gltfpack (optional)
    File.write(File.join(dir, "Makefile.models_gltfpack"), <<-MAKEFILE)
      GLB_FILES := $(sort $(wildcard src/models/props/*.glb))
      OUT_FILES := $(patsubst src/models/props/%.glb,out_gltfpack/assets/models/props/%.glb,$(GLB_FILES))

      .PHONY: all
      all: $(OUT_FILES)

      out_gltfpack/assets/models/props/%.glb: src/models/props/%.glb
      \t@mkdir -p $(dir $@)
      \t@gltfpack -i $< -o $@
      \t@gltfpack -i $< -o $(basename $@)_lod1.glb -si 0.5
      \t@gltfpack -i $< -o $(basename $@)_lod2.glb -si 0.2
      MAKEFILE

    # 8. Competitor Makefile.models_gltf_transform (optional)
    File.write(File.join(dir, "Makefile.models_gltf_transform"), <<-MAKEFILE)
      GLB_FILES := $(sort $(wildcard src/models/props/*.glb))
      OUT_FILES := $(patsubst src/models/props/%.glb,out_gltf_transform/assets/models/props/%.glb,$(GLB_FILES))

      .PHONY: all
      all: $(OUT_FILES)

      out_gltf_transform/assets/models/props/%.glb: src/models/props/%.glb
      \t@mkdir -p $(dir $@)
      \t@gltf-transform optimize $< $@
      MAKEFILE

    # 9. Competitor assetpack.config.mjs (optional) + {tps} symlink tree + global @assetpack/core symlink
    ap_entry = File.join(dir, "src", "sprites_assetpack")
    FileUtils.mkdir_p(ap_entry)
    ui_link = File.join(ap_entry, "ui")
    tps_link = File.join(ap_entry, "props{tps}")
    File.delete(ui_link) if File.exists?(ui_link) || File.symlink?(ui_link)
    File.delete(tps_link) if File.exists?(tps_link) || File.symlink?(tps_link)
    File.symlink("../sprites/ui", ui_link)
    File.symlink("../sprites/atlas", tps_link)

    npm_root_out = IO::Memory.new
    if Process.run("npm", ["root", "-g"], output: npm_root_out, error: Process::Redirect::Close).success?
      global_ap = File.join(npm_root_out.to_s.strip, "@assetpack", "core")
      if Dir.exists?(global_ap)
        nm_ap = File.join(dir, "node_modules", "@assetpack")
        FileUtils.mkdir_p(nm_ap)
        core_link = File.join(nm_ap, "core")
        File.delete(core_link) if File.exists?(core_link) || File.symlink?(core_link)
        File.symlink(global_ap, core_link)
      end
    end

    File.write(File.join(dir, "assetpack.config.mjs"), <<-JS)
      import { pixiPipes } from '@assetpack/core/pixi';

      export default {
        entry: './src/sprites_assetpack',
        output: './out_assetpack/assets',
        cache: false,
        pipes: [
          ...pixiPipes({
            cacheBust: false,
            resolutions: { default: 1 },
            compression: { webp: { quality: 85 }, png: false, jpg: false },
            texturePacker: {
              resolutionOptions: {
                resolutions: { default: 1 },
                maximumTextureSize: 2048,
              },
              texturePacker: {
                nameStyle: 'short',
                width: 2048,
                height: 2048,
                padding: 2,
                allowTrim: true,
              },
            },
          }),
        ],
      };
      JS

    # 10. Metadata JSON (exclude symlinks so raw source byte total is exact)
    total_src_bytes = 0_i64
    Dir.glob(File.join(dir, "src", "**", "*")).each do |p|
      info = File.info?(p, follow_symlinks: false)
      total_src_bytes += info.size if info && info.file?
    end

    meta = {
      "scale"           => spec.name,
      "seed"            => seed,
      "pbr_max_size"    => pbr_max_size,
      "total_src_bytes" => total_src_bytes,
      "counts"          => {
        "orch_files"    => spec.orch_count,
        "pbr_sets"      => spec.pbr_sets,
        "pbr_textures"  => spec.pbr_sets * 5,
        "ui_sprites"    => spec.ui_count,
        "atlas_sprites" => spec.atlas_count,
        "audio_wavs"    => spec.audio_count,
        "glb_models"    => spec.model_count,
      },
    }
    File.write(File.join(dir, "corpus_meta.json"), meta.to_pretty_json)
  end

  def self.generate(scale_name : String, dir : String, seed : Int32) : Nil
    spec = SCALES[scale_name]?
    raise "Unknown scale '#{scale_name}'. Valid: #{SCALES.keys.join(", ")}" unless spec

    t0 = Time.instant
    FileUtils.rm_rf(dir)
    src_dir = File.join(dir, "src")
    orch_dir = File.join(src_dir, "orch_raw")
    tex_dir = File.join(src_dir, "textures")
    ui_dir = File.join(src_dir, "sprites", "ui")
    atlas_dir = File.join(src_dir, "sprites", "atlas")
    audio_dir = File.join(src_dir, "audio", "sfx")
    model_dir = File.join(src_dir, "models", "props")

    [orch_dir, tex_dir, ui_dir, atlas_dir, audio_dir, model_dir].each { |d| FileUtils.mkdir_p(d) }

    puts "Generating '#{spec.name}' benchmark corpus in #{dir} (seed=#{seed})..."

    # Orchestration files (4 KB each)
    payload_base = ("geode-bench-payload-line-" * 4)[0, 96]
    spec.orch_count.times do |i|
      content = String.build(4096) do |sb|
        sb << "id=#{i}\n"
        40.times { |line| sb << line << ':' << payload_base << '\n' }
      end
      File.write(File.join(orch_dir, "file_#{i.to_s.rjust(4, '0')}.txt"), content)
    end

    # PBR texture sets
    spec.pbr_sets.times do |i|
      generate_pbr_set(tex_dir, i, spec.pbr_size, seed)
    end

    # UI sprites
    spec.ui_count.times do |i|
      generate_sprite(File.join(ui_dir, "ui_#{i.to_s.rjust(3, '0')}.png"), i, spec.ui_size, seed + 10000)
    end

    # Atlas sprites
    spec.atlas_count.times do |i|
      generate_sprite(File.join(atlas_dir, "sprite_#{i.to_s.rjust(3, '0')}.png"), i, spec.atlas_size, seed + 20000)
    end

    # Audio WAVs
    spec.audio_count.times do |i|
      generate_wav(File.join(audio_dir, "sfx_#{i.to_s.rjust(3, '0')}.wav"), i, spec.audio_sec, seed + 30000)
    end

    # GLB models
    spec.model_count.times do |i|
      generate_glb(File.join(model_dir, "prop_#{i.to_s.rjust(3, '0')}.glb"), i, spec.model_grid)
    end

    write_manifests(dir, spec, seed)
    elapsed = (Time.instant - t0).total_seconds.round(2)
    puts "Done in #{elapsed}s."
  end
end

scale = "small"
dir = "benchmarks/corpus"
seed = 42

OptionParser.parse do |parser|
  parser.banner = "Usage: crystal run --release benchmarks/generate_corpus.cr -- [options]"
  parser.on("--scale NAME", "Corpus scale: small, medium, large (default: small)") { |v| scale = v }
  parser.on("--dir PATH", "Output corpus directory (default: benchmarks/corpus)") { |v| dir = v }
  parser.on("--seed INT", "Deterministic RNG seed (default: 42)") { |v| seed = v.to_i }
  parser.on("-h", "--help", "Show help") do
    puts parser
    exit 0
  end
end

BenchCorpus.generate(scale, dir, seed)
