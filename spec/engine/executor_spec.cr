require "../spec_helper"

describe Geode::Engine::Executor do
  it "executes multi-wave DAGs, hits cache on rebuild, restores deleted outputs, and supports force" do
    with_temp_dir do |dir|
      raw_tex = File.join(dir, "raw", "tex")
      raw_sfx = File.join(dir, "raw", "sfx")
      res_dir = File.join(dir, "game")
      FileUtils.mkdir_p(raw_tex)
      FileUtils.mkdir_p(raw_sfx)
      FileUtils.mkdir_p(res_dir)
      File.write(File.join(res_dir, "project.godot"), "config_version=5\n")

      write_solid_png(File.join(raw_tex, "panel_albedo.png"), 4, 4, 0.2_f32, 0.5_f32, 0.9_f32)
      File.write(File.join(raw_sfx, "ping.wav"), "wav-bytes")

      manifest_path = File.join(dir, "geode.yml")
      File.write(manifest_path, <<-YAML)
        version: 1
        target: godot4
        source_root: ./raw
        res_root: ./game
        cache_dir: ./.geode-cache
        pipelines:
          - name: textures
            provider: luster.pbr
            source: tex
            output: assets/tex
            options:
              emit_material: false
          - name: audio
            provider: exec
            depends_on: [textures]
            source: sfx
            output: assets/sfx
            match: ["**/*.wav"]
            pre_hooks:
              - "touch {output_dir}/.pre_ran"
            options:
              output_ext: ".ogg"
              cook_cmd: "cp {input} {output}"
        YAML

      registry = Geode.default_registry
      cfg = Geode.load_manifest(manifest_path)
      target = Geode::Targets.resolve(cfg.target)

      ctx1 = Geode::Core::BuildContext.new(cfg, manifest_path, jobs: 2)
      cache = Geode::Engine::CacheStore.new(ctx1.cache_dir)
      plan1 = Geode::Engine::Planner.plan(ctx1, registry)
      report1 = Geode::Engine::Executor.run(plan1, ctx1, registry, target, cache)

      report1.total_units.should eq(2)
      report1.cooked_units.should eq(2)
      report1.cached_units.should eq(0)
      File.file?(File.join(res_dir, "assets/sfx/.pre_ran")).should be_true

      # Second run should hit cache for both waves without running pre_hooks.
      File.delete(File.join(res_dir, "assets/sfx/.pre_ran"))
      report2 = Geode::Engine::Executor.run(plan1, ctx1, registry, target, cache)
      report2.cooked_units.should eq(0)
      report2.cached_units.should eq(2)
      File.file?(File.join(res_dir, "assets/sfx/.pre_ran")).should be_false

      # Delete cooked output and verify cache restoration.
      cooked_ogg = File.join(res_dir, "assets/sfx/ping.ogg")
      File.delete(cooked_ogg)
      report3 = Geode::Engine::Executor.run(plan1, ctx1, registry, target, cache)
      report3.cached_units.should eq(2)
      File.file?(cooked_ogg).should be_true

      # Force rebuild re-cooks all units and runs hooks.
      ctx_force = Geode::Core::BuildContext.new(cfg, manifest_path, jobs: 2, force: true)
      report4 = Geode::Engine::Executor.run(plan1, ctx_force, registry, target, cache)
      report4.cooked_units.should eq(2)
      report4.cached_units.should eq(0)
      File.file?(File.join(res_dir, "assets/sfx/.pre_ran")).should be_true
    end
  end
end
