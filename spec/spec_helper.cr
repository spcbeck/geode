require "base64"
require "file_utils"
require "json"
require "random/secure"
require "spec"
require "../src/geode"

def with_temp_dir(& : String ->) : Nil
  dir = File.join(Dir.tempdir, "geode_spec_#{Random::Secure.hex(6)}")
  FileUtils.mkdir_p(dir)
  begin
    yield dir
  ensure
    FileUtils.rm_rf(dir)
  end
end

def write_solid_png(path : String, width : Int32, height : Int32, r : Float32, g : Float32, b : Float32, a : Float32 = 1.0_f32, color_space : Luster::ColorSpace = Luster::ColorSpace::SRGB) : Nil
  img = Luster::Image.new(width, height, color_space)
  height.times do |y|
    width.times do |x|
      img.set_pixel(x, y, r, g, b, a)
    end
  end
  Luster.write(path, img, format: Luster::Format::PNG)
end

def write_noisy_png(path : String, width : Int32, height : Int32) : Nil
  img = Luster::Image.new(width, height, Luster::ColorSpace::SRGB)
  height.times do |y|
    width.times do |x|
      val = ((x * 73 ^ y * 151) & 255).to_f32 / 255.0_f32
      img.set_pixel(x, y, val, (val * 0.7_f32), (1.0_f32 - val), 1.0_f32)
    end
  end
  Luster.write(path, img, format: Luster::Format::PNG)
end

def write_solid_hdr(path : String, width : Int32, height : Int32) : Nil
  img = Luster::Image.new(width, height, Luster::ColorSpace::HDR)
  height.times do |y|
    width.times do |x|
      img.set_pixel(x, y, 1.5_f32, 0.8_f32, 0.4_f32, 1.0_f32)
    end
  end
  Luster.write(path, img, format: Luster::Format::HDR)
end

def write_grid_gltf(path : String, cols : Int32 = 3, rows : Int32 = 3) : Nil
  FileUtils.mkdir_p(File.dirname(path))
  buf = IO::Memory.new

  indices = [] of UInt16
  rows.times do |r_idx|
    cols.times do |c_idx|
      v0 = (r_idx * (cols + 1) + c_idx).to_u16
      v1 = (v0 + 1).to_u16
      v2 = ((r_idx + 1) * (cols + 1) + c_idx).to_u16
      v3 = (v2 + 1).to_u16
      indices << v0 << v2 << v1
      indices << v1 << v2 << v3
    end
  end

  indices.each { |idx| buf.write_bytes(idx, IO::ByteFormat::LittleEndian) }
  while buf.pos % 4 != 0
    buf.write_byte(0_u8)
  end
  pos_offset = buf.pos

  (rows + 1).times do |r_idx|
    (cols + 1).times do |c_idx|
      buf.write_bytes(c_idx.to_f32, IO::ByteFormat::LittleEndian)
      buf.write_bytes(r_idx.to_f32, IO::ByteFormat::LittleEndian)
      buf.write_bytes(0.0_f32, IO::ByteFormat::LittleEndian)
    end
  end

  norm_offset = buf.pos
  vert_count = (rows + 1) * (cols + 1)
  vert_count.times do
    buf.write_bytes(0.0_f32, IO::ByteFormat::LittleEndian)
    buf.write_bytes(0.0_f32, IO::ByteFormat::LittleEndian)
    buf.write_bytes(1.0_f32, IO::ByteFormat::LittleEndian)
  end

  uv_offset = buf.pos
  (rows + 1).times do |r_idx|
    (cols + 1).times do |c_idx|
      buf.write_bytes(c_idx.to_f32 / cols.to_f32, IO::ByteFormat::LittleEndian)
      buf.write_bytes(r_idx.to_f32 / rows.to_f32, IO::ByteFormat::LittleEndian)
    end
  end

  raw_bytes = buf.to_slice
  uri = "data:application/octet-stream;base64,#{Base64.strict_encode(raw_bytes)}"

  gltf = {
    "asset"  => {"version" => "2.0"},
    "scene"  => 0,
    "scenes" => [{"nodes" => [0]}],
    "nodes"  => [{"name" => "GridMesh", "mesh" => 0}],
    "meshes" => [{
      "name"       => "Grid",
      "primitives" => [{
        "attributes" => {"POSITION" => 1, "NORMAL" => 2, "TEXCOORD_0" => 3},
        "indices"    => 0,
      }],
    }],
    "buffers"     => [{"uri" => uri, "byteLength" => raw_bytes.size}],
    "bufferViews" => [
      {"buffer" => 0, "byteOffset" => 0, "byteLength" => indices.size * 2, "target" => 34963},
      {"buffer" => 0, "byteOffset" => pos_offset, "byteLength" => vert_count * 12, "target" => 34962},
      {"buffer" => 0, "byteOffset" => norm_offset, "byteLength" => vert_count * 12, "target" => 34962},
      {"buffer" => 0, "byteOffset" => uv_offset, "byteLength" => vert_count * 8, "target" => 34962},
    ],
    "accessors" => [
      {"bufferView" => 0, "componentType" => 5123, "count" => indices.size, "type" => "SCALAR", "min" => [0], "max" => [vert_count - 1]},
      {"bufferView" => 1, "componentType" => 5126, "count" => vert_count, "type" => "VEC3", "min" => [0.0, 0.0, 0.0], "max" => [cols.to_f64, rows.to_f64, 0.0]},
      {"bufferView" => 2, "componentType" => 5126, "count" => vert_count, "type" => "VEC3"},
      {"bufferView" => 3, "componentType" => 5126, "count" => vert_count, "type" => "VEC2"},
    ],
  }

  File.write(path, gltf.to_json)
end
