require "../spec_helper"

describe Geode::Providers::CrystallineGeo do
  it "synthesizes truss, tree, and concave polygon building recipes into GLBs, caches incrementally, and passes deep strict check" do
    with_temp_dir do |dir|
      recipes_dir = File.join(dir, "raw", "geo")
      res_dir = File.join(dir, "game")
      FileUtils.mkdir_p(recipes_dir)
      FileUtils.mkdir_p(res_dir)
      File.write(File.join(res_dir, "project.godot"), "config_version=5\n")

      truss_path = File.join(recipes_dir, "tower.cryst.yml")
      File.write(truss_path, Crystalline.starter_recipe_yaml("truss"))
      File.write(File.join(recipes_dir, "oak.geo.yml"), Crystalline.starter_recipe_yaml("tree"))
      File.write(File.join(recipes_dir, "hall.cryst.yaml"), <<-YAML)
        kind: building
        name: CornerHall
        seed: 77
        params:
          width: 9.0
          depth: 11.0
          stories: 2
          footprint_shape: l_shape
          cornice_height: 0.2
        YAML
      File.write(File.join(recipes_dir, "spruce.cryst.yml"), <<-YAML)
        kind: tree
        name: AlpineSpruce
        seed: 81
        params:
          style: conifer
          height: 9.0
          whorl_tiers: 6
        YAML
      File.write(File.join(recipes_dir, "plaza.geo.yml"), <<-YAML)
        kind: streetscape
        name: PlazaKit
        seed: 7
        params:
          part: kit
        YAML

      manifest_path = File.join(dir, "geode.yml")
      File.write(manifest_path, <<-YAML)
        version: 1
        target: godot4
        source_root: ./raw
        res_root: ./game
        pipelines:
          - name: procedural_geo
            provider: crystalline.geo
            source: geo
            output: assets/geo
            budgets:
              deep: true
              strict: true
              require_normals: true
              require_uvs: all
              min_triangles: 10
        YAML

      stdout_io = IO::Memory.new
      stderr_io = IO::Memory.new

      # 1. Clean build synthesizes all 5 recipes
      Geode::CLI.run(["build", "-m", manifest_path, "--json"], stdout_io, stderr_io).should eq(0)
      rep1 = JSON.parse(stdout_io.to_s)
      rep1["cooked_units"].as_i.should eq(5)
      rep1["cached_units"].as_i.should eq(0)

      tower_glb = File.join(res_dir, "assets", "geo", "tower.glb")
      oak_glb = File.join(res_dir, "assets", "geo", "oak.glb")
      hall_glb = File.join(res_dir, "assets", "geo", "hall.glb")
      spruce_glb = File.join(res_dir, "assets", "geo", "spruce.glb")
      plaza_glb = File.join(res_dir, "assets", "geo", "plaza.glb")
      [tower_glb, oak_glb, hall_glb, spruce_glb, plaza_glb].each { |path| File.file?(path).should be_true }

      # 2. Check passes deeply and strictly
      stdout_io.clear
      Geode::CLI.run(["check", "-m", manifest_path, "--json"], stdout_io, stderr_io).should eq(0)

      # 3. Inspect reports category "3d" with triangle & draw call telemetry
      stdout_io.clear
      Geode::CLI.run(["inspect", "-m", manifest_path, "--json"], stdout_io, stderr_io).should eq(0)
      insp = JSON.parse(stdout_io.to_s)
      assets = insp["assets"].as_a
      assets.size.should eq(5)
      assets.each do |asset|
        asset["provider"].as_s.should eq("crystalline.geo")
        asset["category"].as_s.should eq("3d")
        asset["triangles"].as_i.should be > 0
        asset["draw_calls"].as_i.should be > 0
      end

      # 4. Second build hits cache for all 5 units
      stdout_io.clear
      Geode::CLI.run(["build", "-m", manifest_path, "--json"], stdout_io, stderr_io).should eq(0)
      rep2 = JSON.parse(stdout_io.to_s)
      rep2["cached_units"].as_i.should eq(5)
      rep2["cooked_units"].as_i.should eq(0)

      # 5. Recipe edit invalidates only the modified unit
      File.write(truss_path, File.read(truss_path).sub("seed: 1983", "seed: 2026"))
      stdout_io.clear
      Geode::CLI.run(["build", "-m", manifest_path, "--json"], stdout_io, stderr_io).should eq(0)
      rep3 = JSON.parse(stdout_io.to_s)
      rep3["cooked_units"].as_i.should eq(1)
      rep3["cached_units"].as_i.should eq(4)
    end
  end

  it "supports variation batching, seed offsets, param overrides, and enforces budgets" do
    with_temp_dir do |dir|
      recipes_dir = File.join(dir, "raw", "trusses")
      res_dir = File.join(dir, "game")
      FileUtils.mkdir_p(recipes_dir)
      FileUtils.mkdir_p(res_dir)
      File.write(File.join(res_dir, "project.godot"), "config_version=5\n")
      File.write(File.join(recipes_dir, "bay.cryst.yml"), Crystalline.starter_recipe_yaml("truss"))

      manifest_path = File.join(dir, "geode.yml")
      File.write(manifest_path, <<-YAML)
        version: 1
        target: godot4
        source_root: ./raw
        res_root: ./game
        pipelines:
          - name: trusses
            provider: crystalline.geo
            source: trusses
            output: assets/trusses
            options:
              seed: 100
              seed_offset: 5
              seed_step: 10
              variations: 3
              variation_pattern: "{stem}_s{seed}"
              params:
                damage_ratio: 0.4
            budgets:
              max_triangles: 10
              strict: true
        YAML

      stdout_io = IO::Memory.new
      stderr_io = IO::Memory.new
      Geode::CLI.run(["build", "-m", manifest_path, "--json"], stdout_io, stderr_io).should eq(0)

      expected_files = [105, 115, 125].map { |seed| File.join(res_dir, "assets", "trusses", "bay_s#{seed}.glb") }
      expected_files.each { |path| File.file?(path).should be_true }
      File.read(expected_files[0]).should_not eq(File.read(expected_files[1]))

      # Budget check fails because trusses exceed max_triangles: 10
      stdout_io.clear
      code = Geode::CLI.run(["check", "-m", manifest_path, "--json"], stdout_io, stderr_io)
      code.should eq(2)
      diags = JSON.parse(stdout_io.to_s)["diagnostics"].as_a
      diags.any?(&.["rule"].as_s.starts_with?("crystalline.")).should be_true
    end
  end

  it "feeds cache:// staged crystalline.geo batches into downstream facet.3d baking and LODs" do
    with_temp_dir do |dir|
      recipes_dir = File.join(dir, "raw", "props")
      res_dir = File.join(dir, "game")
      FileUtils.mkdir_p(recipes_dir)
      FileUtils.mkdir_p(res_dir)
      File.write(File.join(res_dir, "project.godot"), "config_version=5\n")

      File.write(File.join(recipes_dir, "crate_tower.cryst.yml"), <<-YAML)
        kind: truss
        name: CrateTower
        seed: 55
        params:
          bays_x: 1
          bays_y: 2
          bays_z: 1
          bay_size: 2.0
          damage_ratio: 0.2
        YAML

      manifest_path = File.join(dir, "geode.yml")
      File.write(manifest_path, <<-YAML)
        version: 1
        target: godot4
        source_root: ./raw
        res_root: ./game
        pipelines:
          - name: raw_geo
            provider: crystalline.geo
            source: props
            output: cache://raw_geo
            options:
              variations: 2
              seed_step: 7
          - name: cooked_geo
            provider: facet.3d
            depends_on: [raw_geo]
            source: cache://raw_geo
            output: models/baked
            options:
              weld: true
              bake_maps: [ao, curvature]
              bake_uv_set: 1
              bake_size: 32
              bake_samples: 4
              bake_bleed: 2
              lod_tiers: "0.5"
            budgets:
              max_triangles: 5000
        YAML

      stdout_io = IO::Memory.new
      stderr_io = IO::Memory.new
      Geode::CLI.run(["build", "-m", manifest_path, "--json"], stdout_io, stderr_io).should eq(0)
      rep = JSON.parse(stdout_io.to_s)
      rep["cooked_units"].as_i.should eq(3) # 1 crystalline unit (2 variations) + 2 downstream facet.3d units

      out_v1 = File.join(res_dir, "models", "baked", "crate_tower_v01.glb")
      out_v1_lod = File.join(res_dir, "models", "baked", "crate_tower_v01_lod1.glb")
      out_v2 = File.join(res_dir, "models", "baked", "crate_tower_v02.glb")
      out_v2_lod = File.join(res_dir, "models", "baked", "crate_tower_v02_lod1.glb")
      [out_v1, out_v1_lod, out_v2, out_v2_lod].each { |path| File.file?(path).should be_true }

      # Verify facet.3d baked embedded AO images into the cooked procedural GLB
      inspected_doc = Facet.inspect(out_v1)
      inspected_doc.images.should be > 0

      # Verify check passes
      stdout_io.clear
      Geode::CLI.run(["check", "-m", manifest_path, "--json"], stdout_io, stderr_io).should eq(0)

      # Verify inspect excludes cache:// raw_geo staging pipeline and reports only cooked facet.3d outputs
      stdout_io.clear
      Geode::CLI.run(["inspect", "-m", manifest_path, "--json"], stdout_io, stderr_io).should eq(0)
      assets = JSON.parse(stdout_io.to_s)["assets"].as_a
      assets.any? { |asset| asset["pipeline"].as_s == "raw_geo" }.should be_false
      assets.all? { |asset| asset["pipeline"].as_s == "cooked_geo" }.should be_true
      assets.count { |asset| asset["category"].as_s == "3d" }.should eq(4)
    end
  end
end
