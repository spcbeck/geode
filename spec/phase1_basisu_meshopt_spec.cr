require "./spec_helper"

private def write_box_gltf(path : String) : Nil
  FileUtils.mkdir_p(File.dirname(path))
  verts = [
    -1.0_f32, -1.0_f32, 1.0_f32, 1.0_f32, -1.0_f32, 1.0_f32, 1.0_f32, 1.0_f32, 1.0_f32, -1.0_f32, 1.0_f32, 1.0_f32,
    -1.0_f32, -1.0_f32, -1.0_f32, 1.0_f32, -1.0_f32, -1.0_f32, 1.0_f32, 1.0_f32, -1.0_f32, -1.0_f32, 1.0_f32, -1.0_f32,
  ]
  indices = [
    0_u16, 1_u16, 2_u16, 0_u16, 2_u16, 3_u16,
    5_u16, 4_u16, 7_u16, 5_u16, 7_u16, 6_u16,
    4_u16, 0_u16, 3_u16, 4_u16, 3_u16, 7_u16,
    1_u16, 5_u16, 6_u16, 1_u16, 6_u16, 2_u16,
    3_u16, 2_u16, 6_u16, 3_u16, 6_u16, 7_u16,
    4_u16, 5_u16, 1_u16, 4_u16, 1_u16, 0_u16,
  ]

  buf = IO::Memory.new
  indices.each { |i| buf.write_bytes(i, IO::ByteFormat::LittleEndian) }
  pos_off = buf.pos
  verts.each { |v| buf.write_bytes(v, IO::ByteFormat::LittleEndian) }
  raw = buf.to_slice
  uri = "data:application/octet-stream;base64,#{Base64.strict_encode(raw)}"

  gltf = {
    "asset"       => {"version" => "2.0"},
    "scene"       => 0,
    "scenes"      => [{"nodes" => [0]}],
    "nodes"       => [{"name" => "Crate", "mesh" => 0}],
    "meshes"      => [{"name" => "CrateMesh", "primitives" => [{"attributes" => {"POSITION" => 1}, "indices" => 0}]}],
    "buffers"     => [{"uri" => uri, "byteLength" => raw.size}],
    "bufferViews" => [
      {"buffer" => 0, "byteOffset" => 0, "byteLength" => indices.size * 2, "target" => 34963},
      {"buffer" => 0, "byteOffset" => pos_off, "byteLength" => verts.size * 4, "target" => 34962},
    ],
    "accessors" => [
      {"bufferView" => 0, "componentType" => 5123, "count" => indices.size, "type" => "SCALAR", "min" => [0], "max" => [7]},
      {"bufferView" => 1, "componentType" => 5126, "count" => 8, "type" => "VEC3", "min" => [-1.0, -1.0, -1.0], "max" => [1.0, 1.0, 1.0]},
    ],
  }
  File.write(path, gltf.to_json)
end

describe "Phase 1 geode integration (BasisU 2.0+ in-process hooks & meshoptimizer 1.3)" do
  it "cooks luster.pbr (xuastc_6x6), luster.sky (uastc_hdr_4x4), prism.ibl (uastc_hdr_6x6i), and facet.3d (voxel collider + remeshed LOD)" do
    with_temp_dir do |dir|
      src_dir = File.join(dir, "src")
      res_dir = File.join(dir, "res")
      FileUtils.mkdir_p(File.join(src_dir, "pbr", "hull"))
      FileUtils.mkdir_p(File.join(src_dir, "sky"))
      FileUtils.mkdir_p(File.join(src_dir, "ibl"))
      FileUtils.mkdir_p(File.join(src_dir, "models"))
      FileUtils.mkdir_p(res_dir)

      write_noisy_png(File.join(src_dir, "pbr", "hull", "hull_basecolor.png"), 32, 32)
      write_solid_hdr(File.join(src_dir, "sky", "nebula.hdr"), 32, 16)
      File.write(File.join(src_dir, "ibl", "space.ibl.yml"), <<-YAML)
        name: space_hdr
        preset: deep_space
        source_size: [32, 16]
        irradiance_size: [16, 8]
        radiance_size: [32, 16]
        radiance_samples: 8
        emit_brdf_lut: false
        emit_gdshaderinc: false
        YAML
      write_box_gltf(File.join(src_dir, "models", "crate.gltf"))

      manifest_path = File.join(dir, "geode.yml")
      File.write(manifest_path, <<-YAML)
        version: 1
        target: generic
        source_root: ./src
        res_root: ./res
        cache_dir: .geode-cache

        pipelines:
          - name: pbr_xuastc
            provider: luster.pbr
            source: pbr
            output: textures/pbr
            options:
              recursive: true
              format: ktx2
              ktx2_mode: xuastc_6x6
              quality: 75
              emit_material: false
          - name: sky_hdr
            provider: luster.sky
            source: sky
            output: textures/sky
            options:
              to: cubemap
              face_size: 8
              mips: true
              format: ktx2
              ktx2_mode: uastc_hdr_4x4
          - name: ibl_hdr
            provider: prism.ibl
            source: ibl
            output: textures/ibl
            options:
              format: ktx2
              ktx2_mode: uastc_hdr_6x6i
              ktx2_quality: 80
          - name: crate_3d
            provider: facet.3d
            source: models
            output: models
            options:
              collider:
                mode: voxel
                resolution: 12
                solve: true
                ratio: 1.0
              lod_tiers: "0.5"
              lod_remesh_resolution: 12
        YAML

      cfg = Geode.load_manifest(manifest_path)
      ctx = Geode::Core::BuildContext.new(cfg, manifest_path, jobs: 2)
      registry = Geode.default_registry
      target = Geode::Targets.resolve(cfg.target)
      cache = Geode::Engine::CacheStore.new(ctx.cache_dir)

      plan = Geode::Engine::Planner.plan(ctx, registry)
      report = Geode::Engine::Executor.run(plan, ctx, registry, target, cache)
      report.failed_units.should eq(0)

      pbr_ktx = File.join(res_dir, "textures", "pbr", "hull", "hull_albedo.ktx2")
      File.file?(pbr_ktx).should be_true
      pbr_info = Luster::Codec::KTX2.inspect(Luster.read_file_bytes(pbr_ktx))
      pbr_info.vk_format_name.should eq("BASIS_XUASTC_LDR_6X6")

      sky_ktx = File.join(res_dir, "textures", "sky", "nebula.ktx2")
      File.file?(sky_ktx).should be_true
      sky_info = Luster::Codec::KTX2.inspect(Luster.read_file_bytes(sky_ktx))
      sky_info.face_count.should eq(6)
      sky_info.vk_format_name.should eq("BASIS_UASTC_HDR_4X4")

      ibl_rad_ktx = File.join(res_dir, "textures", "ibl", "space_hdr_radiance.ktx2")
      File.file?(ibl_rad_ktx).should be_true
      ibl_info = Luster::Codec::KTX2.inspect(Luster.read_file_bytes(ibl_rad_ktx))
      ibl_info.vk_format_name.should eq("BASIS_UASTC_HDR_6X6I")
      ibl_info.supercompression_name.should eq("uastc_hdr_6x6i")

      crate_glb = File.join(res_dir, "models", "crate.glb")
      crate_lod1 = File.join(res_dir, "models", "crate_lod1.glb")
      File.file?(crate_glb).should be_true
      File.file?(crate_lod1).should be_true

      crate_doc = Facet.load(crate_glb)
      col_node = crate_doc.root.nodes.try(&.find { |node| node.name == "Collider-colonly" })
      col_node.should_not be_nil
      Facet.inspect(crate_lod1).triangles.should be > 0
    end
  end
end
