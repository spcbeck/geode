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

  it "serializes pipelines configured with max_jobs: 1 even when global jobs > 1" do
    with_temp_dir do |dir|
      raw_dir = File.join(dir, "raw", "serial")
      res_dir = File.join(dir, "game")
      lock_dir = File.join(dir, "active.lock")
      FileUtils.mkdir_p(raw_dir)
      FileUtils.mkdir_p(res_dir)
      File.write(File.join(res_dir, "project.godot"), "config_version=5\n")

      3.times do |idx|
        File.write(File.join(raw_dir, "item_#{idx}.txt"), "payload-#{idx}")
      end

      # `mkdir` is atomic on POSIX: if two units overlap, the second `mkdir` fails.
      cook_cmd = "mkdir '#{lock_dir}' && sleep 0.05 && cp {input} {output} && rmdir '#{lock_dir}'"

      manifest_path = File.join(dir, "geode.yml")
      File.write(manifest_path, <<-YAML)
        version: 1
        target: godot4
        source_root: ./raw
        res_root: ./game
        cache_dir: ./.geode-cache
        pipelines:
          - name: serial_exec
            provider: exec
            max_jobs: 1
            source: serial
            output: assets/serial
            match: ["**/*.txt"]
            options:
              output_ext: ".out"
              cook_cmd: "#{cook_cmd}"
        YAML

      registry = Geode.default_registry
      cfg = Geode.load_manifest(manifest_path)
      target = Geode::Targets.resolve(cfg.target)
      ctx = Geode::Core::BuildContext.new(cfg, manifest_path, jobs: 4)
      cache = Geode::Engine::CacheStore.new(ctx.cache_dir)
      plan = Geode::Engine::Planner.plan(ctx, registry)
      report = Geode::Engine::Executor.run(plan, ctx, registry, target, cache)

      report.total_units.should eq(3)
      report.cooked_units.should eq(3)
      Dir.exists?(lock_dir).should be_false
      3.times do |idx|
        File.read(File.join(res_dir, "assets", "serial", "item_#{idx}.out")).should eq("payload-#{idx}")
      end
    end
  end

  it "supports --keep-going across waves, skipping downstream dependents while cooking independent pipelines" do
    with_temp_dir do |dir|
      raw_a = File.join(dir, "raw", "a")
      raw_down = File.join(dir, "raw", "down")
      raw_good = File.join(dir, "raw", "good")
      [raw_a, raw_down, raw_good].each { |path| FileUtils.mkdir_p(path) }

      File.write(File.join(raw_a, "broken.txt"), "x")
      File.write(File.join(raw_down, "child.txt"), "y")
      File.write(File.join(raw_good, "ok.txt"), "good-payload")

      manifest_path = File.join(dir, "geode.yml")
      File.write(manifest_path, <<-YAML)
        version: 1
        target: generic
        source_root: ./raw
        res_root: ./dist
        pipelines:
          - name: bad_a
            provider: exec
            source: a
            output: out_a
            match: ["**/*.txt"]
            options:
              cook_cmd: "echo boom >&2 && exit 1"
          - name: downstream_of_bad_a
            provider: exec
            depends_on: [bad_a]
            source: down
            output: out_down
            match: ["**/*.txt"]
            options:
              cook_cmd: "cp {input} {output}"
          - name: good_b
            provider: exec
            source: good
            output: out_good
            match: ["**/*.txt"]
            options:
              cook_cmd: "cp {input} {output}"
        YAML

      stdout_io = IO::Memory.new
      stderr_io = IO::Memory.new
      code = Geode::CLI.run(["build", "-m", manifest_path, "--keep-going", "--json"], stdout_io, stderr_io)
      code.should eq(1)

      rep = JSON.parse(stdout_io.to_s)
      rep["cooked_units"].as_i.should eq(1)
      rep["failed_units"].as_i.should eq(2)
      failed_ids = rep["failures"].as_a.map(&.["unit_id"].as_s)
      failed_ids.should contain("bad_a:broken.txt")
      failed_ids.should contain("downstream_of_bad_a:*")
      File.file?(File.join(dir, "dist", "out_good", "ok.txt")).should be_true
      File.file?(File.join(dir, "dist", "out_down", "child.txt")).should be_false
    end
  end

  it "preserves prior pipeline_hashes when a pipeline fails and skips downstream discover under --keep-going" do
    with_temp_dir do |dir|
      raw_a = File.join(dir, "raw", "a")
      raw_down = File.join(dir, "raw", "down")
      [raw_a, raw_down].each { |path| FileUtils.mkdir_p(path) }

      input_a = File.join(raw_a, "item.txt")
      File.write(input_a, "good-v1")
      # Deliberately point downstream at a missing source or invalid setup only discoverable if discover ran
      # Instead, pass a valid file initially then break bad_a while keeping downstream dependent on missing config
      File.write(File.join(raw_down, "child.txt"), "child-v1")

      manifest_path = File.join(dir, "geode.yml")
      File.write(manifest_path, <<-YAML)
        version: 1
        target: generic
        source_root: ./raw
        res_root: ./dist
        pipelines:
          - name: bad_a
            provider: exec
            source: a
            output: out_a
            match: ["**/*.txt"]
            options:
              cook_cmd: "cp {input} {output}"
          - name: down_b
            provider: exec
            depends_on: [bad_a]
            source: down
            output: out_down
            match: ["**/*.txt"]
            options:
              cook_cmd: "cp {input} {output}"
        YAML

      stdout_io = IO::Memory.new
      stderr_io = IO::Memory.new
      Geode::CLI.run(["build", "-m", manifest_path, "--json"], stdout_io, stderr_io).should eq(0)

      cache = Geode::Engine::CacheStore.new(File.join(dir, ".geode-cache"))
      v1_hashes = cache.load_ledger.pipeline_hashes.dup
      v1_bad_hash = v1_hashes["bad_a"]?
      v1_bad_hash.should_not be_nil

      # Now mutate bad_a so it fails and remove down_b's source dir (discover would raise ProviderError if called)
      File.write(manifest_path, <<-YAML)
        version: 1
        target: generic
        source_root: ./raw
        res_root: ./dist
        pipelines:
          - name: bad_a
            provider: exec
            source: a
            output: out_a
            match: ["**/*.txt"]
            options:
              cook_cmd: "exit 1"
          - name: down_b
            provider: exec
            depends_on: [bad_a]
            source: missing_down_dir
            output: out_down
            match: ["**/*.txt"]
            options:
              cook_cmd: "cp {input} {output}"
        YAML

      stdout_io.clear
      stderr_io.clear
      code = Geode::CLI.run(["build", "-m", manifest_path, "--keep-going", "--json"], stdout_io, stderr_io)
      code.should eq(1)
      rep = JSON.parse(stdout_io.to_s)
      rep["failed_units"].as_i.should eq(2)
      failed_ids = rep["failures"].as_a.map(&.["unit_id"].as_s)
      failed_ids.should contain("bad_a:item.txt")
      failed_ids.should contain("down_b:*")

      # Previous pipeline hash must be preserved (not overwritten on failure)
      cache.load_ledger.pipeline_hashes["bad_a"]?.should eq(v1_bad_hash)
    end
  end

  it "caches glob_match? regexes, caches BuildContext image/audio inspections across edits, and scales unit_jobs adaptively" do
    # Repeated glob matching via compiled regex cache
    3.times do
      Geode::Core::Units.glob_match?("assets/**/*.png", "assets/ships/fighter.png").should be_true
      Geode::Core::Units.glob_match?("assets/**/*.png", "assets/ships/fighter.wav").should be_false
    end

    with_temp_dir do |dir|
      raw_a = File.join(dir, "raw", "a")
      raw_b = File.join(dir, "raw", "b")
      [raw_a, raw_b].each { |path| FileUtils.mkdir_p(path) }

      File.write(File.join(raw_a, "solo.txt"), "1")
      4.times { |idx| File.write(File.join(raw_b, "wide_#{idx}.txt"), idx.to_s) }

      manifest_path = File.join(dir, "geode.yml")
      File.write(manifest_path, <<-YAML)
        version: 1
        target: generic
        source_root: ./raw
        res_root: ./dist
        pipelines:
          - name: wave1_solo
            provider: exec
            source: a
            output: out_a
            match: ["**/*.txt"]
            options:
              cook_cmd: "cp {input} {output}"
          - name: wave2_wide
            provider: exec
            depends_on: [wave1_solo]
            source: b
            output: out_b
            match: ["**/*.txt"]
            options:
              cook_cmd: "cp {input} {output}"
        YAML

      cfg = Geode.load_manifest(manifest_path)
      ctx = Geode::Core::BuildContext.new(cfg, manifest_path, jobs: 4)
      registry = Geode.default_registry
      target = Geode::Targets.resolve(cfg.target)
      cache = Geode::Engine::CacheStore.new(ctx.cache_dir)

      # inspect_image & inspect_audio cache + invalidation when dimensions/samples change
      png_path = File.join(dir, "sample.png")
      write_solid_png(png_path, 4, 4, 0.2_f32, 0.4_f32, 0.6_f32)
      ctx.inspect_image(png_path).width.should eq(4)
      ctx.inspect_image(png_path).width.should eq(4)
      write_solid_png(png_path, 8, 8, 0.2_f32, 0.4_f32, 0.6_f32)
      ctx.inspect_image(png_path).width.should eq(8)

      wav_path = File.join(dir, "sample.wav")
      buf1 = Chime::AudioBuffer.sine(frames: 4410, sample_rate: 44100, channels: 1, frequency: 440.0, amplitude: 0.2_f32)
      Chime.write(wav_path, buf1, format: Chime::Format::WAV)
      ctx.inspect_audio(wav_path).frames.should eq(4410)
      ctx.inspect_audio(wav_path).frames.should eq(4410)
      buf2 = Chime::AudioBuffer.sine(frames: 8820, sample_rate: 44100, channels: 1, frequency: 440.0, amplitude: 0.2_f32)
      Chime.write(wav_path, buf2, format: Chime::Format::WAV)
      ctx.inspect_audio(wav_path).frames.should eq(8820)

      plan = Geode::Engine::Planner.plan(ctx, registry)
      rep = Geode::Engine::Executor.run(plan, ctx, registry, target, cache)
      rep.failed_units.should eq(0)

      solo_unit = plan.waves[0].units[0]
      ctx.unit_jobs(solo_unit).should eq(4)

      wide_units = registry.fetch("exec").discover(cfg.pipelines[1], ctx)
      wide_units.size.should eq(4)
      wide_units.each { |unit| ctx.unit_jobs(unit).should eq(1) }
    end
  end

  it "incrementally re-cooks only affected downstream units for direct cache:// dependencies while preserving opaque depends_on invalidation" do
    with_temp_dir do |dir|
      raw_dir = File.join(dir, "raw")
      s1_src = File.join(raw_dir, "s1")
      opaque_src = File.join(raw_dir, "opaque")
      FileUtils.mkdir_p(s1_src)
      FileUtils.mkdir_p(opaque_src)

      3.times { |i| File.write(File.join(s1_src, "item_#{i}.txt"), "v1-#{i}") }
      File.write(File.join(opaque_src, "dep.txt"), "opaque-input")

      manifest_path = File.join(dir, "geode.yml")
      File.write(manifest_path, <<-YAML)
        version: 1
        target: generic
        source_root: ./raw
        res_root: ./dist
        cache_dir: ./.geode-cache
        pipelines:
          - name: stage1
            provider: exec
            source: s1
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
          - name: opaque_down
            provider: exec
            depends_on: [stage1]
            source: opaque
            output: opaque_out
            match: ["**/*.txt"]
            options:
              output_ext: ".out"
              cook_cmd: "cp {input} {output}"
        YAML

      registry = Geode.default_registry
      cfg = Geode.load_manifest(manifest_path)
      target = Geode::Targets.resolve(cfg.target)
      ctx = Geode::Core::BuildContext.new(cfg, manifest_path, jobs: 4)
      cache = Geode::Engine::CacheStore.new(ctx.cache_dir)

      # Cold build cooks all 7 units (3 stage1 + 3 stage2 + 1 opaque_down).
      plan1 = Geode::Engine::Planner.plan(ctx, registry, defer_dependent_waves: true)
      rep1 = Geode::Engine::Executor.run(plan1, ctx, registry, target, cache)
      rep1.total_units.should eq(7)
      rep1.cooked_units.should eq(7)
      rep1.cached_units.should eq(0)

      # Mutate 1 of 3 stage1 inputs: stage1 cooks 1, stage2 cooks 1 (per-file!), opaque_down cooks 1 (opaque!).
      future = Time.utc + 5.seconds
      mut_path = File.join(s1_src, "item_0.txt")
      File.write(mut_path, "v2-0-modified")
      File.utime(future, future, mut_path)

      plan2 = Geode::Engine::Planner.plan(ctx, registry, defer_dependent_waves: true)
      rep2 = Geode::Engine::Executor.run(plan2, ctx, registry, target, cache)
      rep2.total_units.should eq(7)
      rep2.cooked_units.should eq(3)
      rep2.cached_units.should eq(4)
      File.read(File.join(dir, "dist", "stage2", "item_0.s2")).should eq("v2-0-modified")
    end
  end
end
