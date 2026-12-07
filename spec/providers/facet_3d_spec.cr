require "../spec_helper"

describe Geode::Providers::Facet3D do
  it "discovers, optimizes, generates LODs, checks budgets, and inspects 3D assets" do
    with_temp_dir do |dir|
      models_dir = File.join(dir, "raw", "models")
      FileUtils.mkdir_p(models_dir)
      write_grid_gltf(File.join(models_dir, "ship.gltf"), cols: 4, rows: 4)

      manifest_path = File.join(dir, "geode.yml")
      File.write(manifest_path, <<-YAML)
        version: 1
        target: godot4
        source_root: ./raw
        res_root: ./game
        pipelines:
          - name: ships
            provider: facet.3d
            source: models
            output: assets/models
            options:
              weld: true
              tangents: true
              lod_tiers: "0.5"
            budgets:
              deep: true
              max_triangles: 100
              max_draw_calls: 2
        YAML

      cfg = Geode.load_manifest(manifest_path)
      ctx = Geode::Core::BuildContext.new(cfg, manifest_path)
      provider = Geode::Providers::Facet3D.new

      units = provider.discover(cfg.pipelines[0], ctx)
      units.size.should eq(1)

      outcome = provider.cook(units[0], ctx)
      outcome.artifacts.size.should eq(2)
      logicals = outcome.artifacts.map(&.logical_path)
      logicals.should contain("res://assets/models/ship.glb")
      logicals.should contain("res://assets/models/ship_lod1.glb")

      diags = provider.check(units[0], ctx)
      diags.select(&.error?).should be_empty

      records = provider.inspect(units[0], ctx)
      records.size.should eq(2)
      records[0].category.should eq("3d")
      records[0].triangles.not_nil!.should be > 0
      records[0].draw_calls.should eq(1)
    end
  end
end
