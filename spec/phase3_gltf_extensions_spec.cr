require "./spec_helper"
require "compress/gzip"

private def write_spz_splat_glb(path : String, num_points : UInt32, compressed : Bool = true) : Nil
  FileUtils.mkdir_p(File.dirname(path))
  raw = Bytes.new(16, 0_u8)
  IO::ByteFormat::LittleEndian.encode(0x5053474E_u32, raw[0, 4]) # NGSP magic
  IO::ByteFormat::LittleEndian.encode(2_u32, raw[4, 4])
  IO::ByteFormat::LittleEndian.encode(num_points, raw[8, 4])
  raw[12] = 0_u8
  raw[13] = 12_u8
  gz_io = IO::Memory.new
  Compress::Gzip::Writer.open(gz_io, &.write(raw))
  spz_bytes = gz_io.to_slice

  pos_io = IO::Memory.new
  point_count = compressed ? 1 : num_points.to_i32
  point_count.times do |idx|
    pos_io.write_bytes(idx.to_f32 * 0.05_f32, IO::ByteFormat::LittleEndian)
    pos_io.write_bytes(0.0_f32, IO::ByteFormat::LittleEndian)
    pos_io.write_bytes(0.0_f32, IO::ByteFormat::LittleEndian)
  end
  pos_bytes = pos_io.to_slice

  bin = IO::Memory.new
  bin.write(pos_bytes)
  spz_offset = bin.size
  bin.write(spz_bytes) if compressed
  total_bin = bin.to_slice

  bvs = [Facet::Schema::BufferView.new(buffer: 0, byte_offset: 0, byte_length: pos_bytes.size, target: 34962)]
  if compressed
    bvs << Facet::Schema::BufferView.new(buffer: 0, byte_offset: spz_offset, byte_length: spz_bytes.size)
  end

  used = [Facet::Schema::Extensions::KHR_GAUSSIAN_SPLATTING]
  prim_exts = {} of String => JSON::Any
  if compressed
    used << Facet::Schema::Extensions::KHR_GAUSSIAN_SPLATTING_SPZ
    prim_exts[Facet::Schema::Extensions::KHR_GAUSSIAN_SPLATTING] = JSON::Any.new({
      "extensions" => JSON::Any.new({
        Facet::Schema::Extensions::KHR_GAUSSIAN_SPLATTING_SPZ => JSON::Any.new({
          "bufferView" => JSON::Any.new(1_i64),
        }),
      }),
    })
  else
    prim_exts[Facet::Schema::Extensions::KHR_GAUSSIAN_SPLATTING] = JSON::Any.new({"kernel" => JSON::Any.new("ellipse")})
  end

  root = Facet::Schema::Root.new(
    asset: Facet::Schema::Asset.new(version: "2.0"),
    scene: 0,
    scenes: [Facet::Schema::Scene.new(nodes: [0])],
    nodes: [Facet::Schema::Node.new(name: "SplatObject", mesh: 0)],
    meshes: [
      Facet::Schema::Mesh.new(
        name: "SplatMesh",
        primitives: [Facet::Schema::Primitive.new(attributes: {"POSITION" => 0}, mode: 0, extensions: prim_exts)]
      ),
    ],
    accessors: [
      Facet::Schema::Accessor.new(
        buffer_view: 0,
        component_type: 5126,
        count: point_count,
        type: "VEC3",
        min: [0.0, 0.0, 0.0],
        max: [point_count.to_f64, 0.0, 0.0]
      ),
    ],
    buffer_views: bvs,
    buffers: [Facet::Schema::Buffer.new(byte_length: total_bin.size)],
    extensions_used: used
  )
  doc = Facet::Document.new(root, [total_bin.as(Bytes?)])
  File.write(path, doc.to_glb_bytes)
end

describe "Phase 3 integration: KHR_gaussian_splatting and KHR_physics_rigid_bodies" do
  it "generates physics colliders in crystalline.geo and preserves them through facet.3d optimize + check" do
    with_temp_dir do |dir|
      raw_recipes = File.join(dir, "raw", "recipes")
      res_dir = File.join(dir, "game")
      FileUtils.mkdir_p(raw_recipes)
      FileUtils.mkdir_p(res_dir)
      File.write(File.join(res_dir, "project.godot"), "config_version=5\n")

      File.write(File.join(raw_recipes, "crate.cryst.yml"), <<-YAML)
          kind: building
          name: PhysicsCrate
          seed: 7
        YAML

      manifest_path = File.join(dir, "geode.yml")
      File.write(manifest_path, <<-YAML)
          version: 1
          target: godot4
          source_root: ./raw
          res_root: ./game
          pipelines:
            - name: synth_props
              provider: crystalline.geo
              source: recipes
              output: cache://synth_props
              options:
                emit_physics: true
                physics_shape: box
                physics_mass: 10.0
              budgets:
                require_physics_collider: true
            - name: opt_props
              provider: facet.3d
              depends_on: [synth_props]
              source: cache://synth_props
              output: models/props
              options:
                simplify: 0.8
                prune: true
              budgets:
                require_physics_collider: true
        YAML

      stdout_io = IO::Memory.new
      stderr_io = IO::Memory.new
      Geode::CLI.run(["build", "-m", manifest_path, "--json"], stdout_io, stderr_io).should eq(0)

      opt_glb = File.join(res_dir, "models", "props", "crate.glb")
      File.file?(opt_glb).should be_true

      stdout_io.clear
      Geode::CLI.run(["check", "-m", manifest_path, "--json"], stdout_io, stderr_io).should eq(0)

      stdout_io.clear
      Geode::CLI.run(["inspect", "-m", manifest_path, "--json"], stdout_io, stderr_io).should eq(0)
      insp = JSON.parse(stdout_io.to_s)
      opt_asset = insp["assets"].as_a.find! { |entry| entry["pipeline"].as_s == "opt_props" }
      opt_asset["meta"]["physics_colliders"].as_s.should eq("1")
      opt_asset["meta"]["implicit_shapes"].as_s.should eq("1")
    end
  end

  it "generates KHR_physics_rigid_bodies implicit colliders in facet.3d and reports them in geode inspect" do
    with_temp_dir do |dir|
      raw_meshes = File.join(dir, "raw", "meshes")
      res_dir = File.join(dir, "game")
      FileUtils.mkdir_p(raw_meshes)
      FileUtils.mkdir_p(res_dir)
      File.write(File.join(res_dir, "project.godot"), "config_version=5\n")

      write_grid_gltf(File.join(raw_meshes, "panel.gltf"))

      manifest_path = File.join(dir, "geode.yml")
      File.write(manifest_path, <<-YAML)
          version: 1
          target: godot4
          source_root: ./raw
          res_root: ./game
          pipelines:
            - name: mesh_with_physics
              provider: facet.3d
              source: meshes
              output: models/panel
              options:
                collider:
                  mode: box
                  khr_physics: true
                  mass: 5.0
              budgets:
                require_physics_collider: true
        YAML

      stdout_io = IO::Memory.new
      stderr_io = IO::Memory.new
      Geode::CLI.run(["build", "-m", manifest_path, "--json"], stdout_io, stderr_io).should eq(0)
      Geode::CLI.run(["check", "-m", manifest_path, "--json"], stdout_io, stderr_io).should eq(0)

      stdout_io.clear
      Geode::CLI.run(["inspect", "-m", manifest_path, "--json"], stdout_io, stderr_io).should eq(0)
      insp = JSON.parse(stdout_io.to_s)
      asset = insp["assets"].as_a.first
      asset["meta"]["physics_colliders"].as_s.should eq("1")
      asset["meta"]["implicit_shapes"].as_s.should eq("1")
    end
  end

  it "preserves SPZ KHR_gaussian_splatting through facet.3d and enforces splat budgets" do
    with_temp_dir do |dir|
      raw_splats = File.join(dir, "raw", "splats")
      res_dir = File.join(dir, "game")
      FileUtils.mkdir_p(raw_splats)
      FileUtils.mkdir_p(res_dir)
      File.write(File.join(res_dir, "project.godot"), "config_version=5\n")

      write_spz_splat_glb(File.join(raw_splats, "hero.glb"), 600_u32, compressed: true)

      manifest_path = File.join(dir, "geode.yml")
      File.write(manifest_path, <<-YAML)
          version: 1
          target: godot4
          source_root: ./raw
          res_root: ./game
          pipelines:
            - name: splats_opt
              provider: facet.3d
              source: splats
              output: models/splats
              options:
                simplify: 0.5
                prune: true
              budgets:
                max_splats: 1000
                forbid_uncompressed_splats: true
        YAML

      stdout_io = IO::Memory.new
      stderr_io = IO::Memory.new
      Geode::CLI.run(["build", "-m", manifest_path, "--json"], stdout_io, stderr_io).should eq(0)
      out_glb = File.join(res_dir, "models", "splats", "hero.glb")
      Facet::Schema::Extensions.spz_buffer_view(Facet::Document.load(out_glb).root.meshes.not_nil![0].primitives[0]).should_not be_nil

      stdout_io.clear
      Geode::CLI.run(["check", "-m", manifest_path, "--json"], stdout_io, stderr_io).should eq(0)

      stdout_io.clear
      Geode::CLI.run(["inspect", "-m", manifest_path, "--json"], stdout_io, stderr_io).should eq(0)
      insp = JSON.parse(stdout_io.to_s)
      insp["assets"].as_a.first["meta"]["splats"].as_s.should eq("600")

      strict_manifest = File.join(dir, "geode_strict.yml")
      File.write(strict_manifest, <<-YAML)
          version: 1
          target: godot4
          source_root: ./raw
          res_root: ./game
          pipelines:
            - name: splats_opt
              provider: facet.3d
              source: splats
              output: models/splats
              budgets:
                max_splats: 400
                forbid_uncompressed_splats: true
        YAML

      stdout_io.clear
      Geode::CLI.run(["check", "-m", strict_manifest, "--json"], stdout_io, stderr_io).should eq(2)
      check_json = JSON.parse(stdout_io.to_s)
      check_json["diagnostics"].as_a.any? { |diag| diag["rule"].as_s == "facet.BUDGET_MAX_SPLATS" }.should be_true
    end
  end
end
