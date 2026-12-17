require "../spec_helper"

describe "Single-file and glob targeting on build, check, inspect, and diff" do
  it "scopes build, check, inspect, and diff to individual files or globs without corrupting sibling ledger entries" do
    with_temp_dir do |dir|
      raw_heroes = File.join(dir, "raw", "heroes")
      raw_ui = File.join(dir, "raw", "ui")
      res_dir = File.join(dir, "game")
      FileUtils.mkdir_p(raw_heroes)
      FileUtils.mkdir_p(raw_ui)
      FileUtils.mkdir_p(res_dir)
      File.write(File.join(res_dir, "project.godot"), "config_version=5\n")

      knight_src = File.join(raw_heroes, "knight.gltf")
      mage_src = File.join(raw_heroes, "mage.gltf")
      write_grid_gltf(knight_src, cols: 2, rows: 2)
      write_grid_gltf(mage_src, cols: 3, rows: 3)
      write_solid_png(File.join(raw_ui, "btn.png"), 32, 32, 0.3_f32, 0.4_f32, 0.8_f32)

      manifest_path = File.join(dir, "geode.yml")
      File.write(manifest_path, <<-YAML)
        version: 1
        target: godot4
        source_root: ./raw
        res_root: ./game
        pipelines:
          - name: heroes
            provider: facet.3d
            source: heroes
            output: assets/heroes
            budgets:
              max_triangles: 50
          - name: ui
            provider: strata.sprite
            source: ui
            output: assets/ui
            options:
              format: png
        YAML

      stdout_io = IO::Memory.new
      stderr_io = IO::Memory.new

      # Full initial build + save baseline snapshot
      Geode::CLI.run(["build", "-m", manifest_path, "--json"], stdout_io, stderr_io).should eq(0)
      baseline_path = File.join(dir, "baseline.json")
      stdout_io.clear
      Geode::CLI.run(["inspect", "-m", manifest_path, "--snapshot", baseline_path, "--json"], stdout_io, stderr_io).should eq(0)
      JSON.parse(stdout_io.to_s)["total_assets"].as_i.should eq(3)

      # Modify knight.gltf (to exceed triangle budget) and also modify btn.png, then build ONLY knight.gltf.
      write_grid_gltf(knight_src, cols: 6, rows: 6)
      write_solid_png(File.join(raw_ui, "btn.png"), 64, 64, 0.9_f32, 0.1_f32, 0.1_f32)

      stdout_io.clear
      Geode::CLI.run(["build", "-m", manifest_path, knight_src, "--json"], stdout_io, stderr_io).should eq(0)
      part_build = JSON.parse(stdout_io.to_s)
      part_build["total_units"].as_i.should eq(1)
      part_build["cooked_units"].as_i.should eq(1)
      part_build["artifacts"].as_a.size.should eq(1)
      part_build["artifacts"][0]["logical_path"].as_s.should eq("res://assets/heroes/knight.glb")

      # btn.png was NOT rebuilt yet (still 32x32) and mage.glb is still tracked in ledger.
      Luster.inspect_file(File.join(res_dir, "assets", "ui", "btn.png")).width.should eq(32)
      ledger = Geode::Engine::CacheStore.new(File.join(dir, ".geode-cache")).load_ledger
      ledger.units.has_key?("heroes:mage.gltf").should be_true
      ledger.units.has_key?("ui:btn.png").should be_true

      # Scoped inspect using -f glob matches only knight.
      stdout_io.clear
      Geode::CLI.run(["inspect", "-m", manifest_path, "-f", "**/knight.*", "--json"], stdout_io, stderr_io).should eq(0)
      insp_json = JSON.parse(stdout_io.to_s)
      insp_json["total_assets"].as_i.should eq(1)
      insp_json["assets"][0]["logical_path"].as_s.should eq("res://assets/heroes/knight.glb")

      # Scoped check on mage.gltf passes even though knight.gltf exceeds 50 triangles.
      stdout_io.clear
      Geode::CLI.run(["check", "-m", manifest_path, "res://assets/heroes/mage.glb", "--json"], stdout_io, stderr_io).should eq(0)

      # Scoped check on knight.gltf fails with exit 2.
      stdout_io.clear
      Geode::CLI.run(["check", "-m", manifest_path, knight_src, "--json"], stdout_io, stderr_io).should eq(2)

      # Scoped diff against baseline compares ONLY knight.glb (does NOT mark mage.glb or btn.png as removed).
      stdout_io.clear
      Geode::CLI.run(["diff", "-m", manifest_path, baseline_path, knight_src, "--json"], stdout_io, stderr_io).should eq(0)
      diff_json = JSON.parse(stdout_io.to_s)
      diff_json["total_assets_before"].as_i.should eq(1)
      diff_json["total_assets_after"].as_i.should eq(1)
      diff_json["removed_count"].as_i.should eq(0)
      diff_json["changed_count"].as_i.should eq(1)
      diff_json["triangles_delta"].as_i64.should be > 0_i64

      # Missing literal path fails cleanly with exit code 1.
      stdout_io.clear
      stderr_io.clear
      Geode::CLI.run(["build", "-m", manifest_path, File.join(raw_heroes, "nonexistent.gltf")], stdout_io, stderr_io).should eq(1)
      stderr_io.to_s.should contain("Scoped path not found")
    end
  end
end
