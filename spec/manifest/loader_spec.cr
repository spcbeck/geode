require "../spec_helper"

describe Geode::Manifest::Loader do
  it "loads a valid geode.yml and computes topological waves" do
    with_temp_dir do |dir|
      path = File.join(dir, "geode.yml")
      File.write(path, <<-YAML)
        version: 1
        target: godot4
        source_root: ./src_assets
        res_root: ./game
        pipelines:
          - name: textures
            provider: luster.pbr
            source: tex
            output: assets/tex
          - name: skyboxes
            provider: luster.sky
            source: sky
            output: assets/sky
          - name: ships
            provider: facet.3d
            depends_on: [textures]
            source: models
            output: assets/models
        budgets:
          vram_format: bc7
          max_total_vram: "128MB"
          max_total_disk: "256MB"
        YAML

      cfg = Geode::Manifest::Loader.load(path)
      cfg.version.should eq(1)
      cfg.target.should eq("godot4")
      cfg.pipelines.size.should eq(3)

      waves = Geode::Manifest::Loader.topological_order(cfg.pipelines)
      waves.size.should eq(2)
      waves[0].map(&.name).should eq(["textures", "skyboxes"])
      waves[1].map(&.name).should eq(["ships"])
    end
  end

  it "rejects unsupported version or target" do
    with_temp_dir do |dir|
      bad_ver = File.join(dir, "bad_ver.yml")
      File.write(bad_ver, "version: 2\ntarget: godot4\npipelines: []\n")
      expect_raises(Geode::ConfigError, /Unsupported geode.yml version/) do
        Geode::Manifest::Loader.load(bad_ver)
      end

      bad_target = File.join(dir, "bad_target.yml")
      File.write(bad_target, "version: 1\ntarget: unreal\npipelines: []\n")
      expect_raises(Geode::ConfigError, /Unsupported target/) do
        Geode::Manifest::Loader.load(bad_target)
      end
    end
  end

  it "rejects duplicate pipeline names, missing dependencies, and dependency cycles" do
    with_temp_dir do |dir|
      dup_path = File.join(dir, "dup.yml")
      File.write(dup_path, <<-YAML)
        version: 1
        pipelines:
          - name: a
            provider: exec
            source: a
            output: a
          - name: a
            provider: exec
            source: b
            output: b
        YAML
      expect_raises(Geode::PlanError, /Duplicate pipeline name/) do
        Geode::Manifest::Loader.load(dup_path)
      end

      missing_dep = File.join(dir, "missing_dep.yml")
      File.write(missing_dep, <<-YAML)
        version: 1
        pipelines:
          - name: a
            provider: exec
            depends_on: [ghost]
            source: a
            output: a
        YAML
      expect_raises(Geode::PlanError, /unknown pipeline 'ghost'/) do
        Geode::Manifest::Loader.load(missing_dep)
      end

      cycle_path = File.join(dir, "cycle.yml")
      File.write(cycle_path, <<-YAML)
        version: 1
        pipelines:
          - name: a
            provider: exec
            depends_on: [b]
            source: a
            output: a
          - name: b
            provider: exec
            depends_on: [a]
            source: b
            output: b
        YAML
      expect_raises(Geode::PlanError, /Dependency cycle detected/) do
        Geode::Manifest::Loader.load(cycle_path)
      end
    end
  end

  it "validates project budget formats and byte thresholds" do
    with_temp_dir do |dir|
      bad_vram = File.join(dir, "bad_vram.yml")
      File.write(bad_vram, <<-YAML)
        version: 1
        budgets:
          vram_format: dxt99
        YAML
      expect_raises(Geode::ConfigError) do
        Geode::Manifest::Loader.load(bad_vram)
      end

      bad_size = File.join(dir, "bad_size.yml")
      File.write(bad_size, <<-YAML)
        version: 1
        budgets:
          max_total_disk: "not-a-size"
        YAML
      expect_raises(Geode::ConfigError) do
        Geode::Manifest::Loader.load(bad_size)
      end
    end
  end

  it "validates pipeline max_jobs and supports profile overrides" do
    with_temp_dir do |dir|
      valid_path = File.join(dir, "valid.yml")
      File.write(valid_path, <<-YAML)
        version: 1
        profiles:
          serial:
            pipelines:
              serial_tool:
                max_jobs: 1
        pipelines:
          - name: serial_tool
            provider: exec
            source: in
            output: out
            max_jobs: 2
        YAML

      base_cfg = Geode::Manifest::Loader.load(valid_path)
      base_cfg.pipelines[0].max_jobs.should eq(2)

      serial_cfg = Geode::Manifest::Loader.load(valid_path, profile: "serial")
      serial_cfg.pipelines[0].max_jobs.should eq(1)

      bad_path = File.join(dir, "bad.yml")
      File.write(bad_path, <<-YAML)
        version: 1
        pipelines:
          - name: bad_tool
            provider: exec
            source: in
            output: out
            max_jobs: 0
        YAML
      expect_raises(Geode::ConfigError, /max_jobs must be >= 1/) do
        Geode::Manifest::Loader.load(bad_path)
      end
    end
  end
end
