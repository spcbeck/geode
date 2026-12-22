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

  it "rejects unknown providers in build --dry-run and audits unknown options/budgets without wildcard false positives" do
    with_temp_dir do |dir|
      bad_provider = File.join(dir, "bad_provider.yml")
      File.write(bad_provider, <<-YAML)
        version: 1
        pipelines:
          - name: broken
            provider: facet.4d
            source: models
            output: assets/models
        YAML

      stdout_io = IO::Memory.new
      stderr_io = IO::Memory.new
      Geode::CLI.run(["build", "-m", bad_provider, "--dry-run"], stdout_io, stderr_io).should eq(1)
      stderr_io.to_s.should contain("unknown provider 'facet.4d'")

      typo_manifest = File.join(dir, "typo.yml")
      File.write(typo_manifest, <<-YAML)
        version: 1
        target: generic
        source_root: ./raw
        res_root: ./dist
        profiles:
          release:
            pipelines:
              "*":
                options:
                  compress: true
                  strict: true
        pipelines:
          - name: ships
            provider: facet.3d
            source: models
            output: assets/models
            options:
              compres: true
            budgets:
              max_trangles: "10k"
          - name: tex
            provider: luster.pbr
            source: textures
            output: assets/textures
        YAML

      FileUtils.mkdir_p(File.join(dir, "raw", "models"))
      FileUtils.mkdir_p(File.join(dir, "raw", "textures"))

      stdout_io.clear
      stderr_io.clear
      Geode::CLI.run(["check", "-m", typo_manifest, "--strict", "--profile", "release", "--json"], stdout_io, stderr_io).should eq(2)
      chk = JSON.parse(stdout_io.to_s)
      diags = chk["diagnostics"].as_a
      rules = diags.map(&.["rule"].as_s)
      rules.should contain("manifest.unknown_option")
      rules.should contain("manifest.unknown_budget")

      opt_diag = diags.find! { |diag| diag["rule"].as_s == "manifest.unknown_option" }
      opt_diag["message"].as_s.should contain("Did you mean 'compress'?")
      bdg_diag = diags.find! { |diag| diag["rule"].as_s == "manifest.unknown_budget" }
      bdg_diag["message"].as_s.should contain("Did you mean 'max_triangles'?")

      # Wildcard profile option `compress: true` on `luster.pbr` and `strict: true` on `facet.3d` must NOT emit warnings.
      diags.count { |diag| diag["rule"].as_s == "manifest.unknown_option" }.should eq(1)
    end
  end

  it "keeps schemas/geode.schema.json in sync with every built-in provider's known option and budget keys" do
    schema_path = File.expand_path(File.join(__DIR__, "..", "..", "schemas", "geode.schema.json"))
    File.file?(schema_path).should be_true
    schema = JSON.parse(File.read(schema_path))
    defs = schema["$defs"].as_h

    provider_defs = {
      "facet.3d"          => {"facet3dOptions", "facet3dBudgets"},
      "crystalline.geo"   => {"crystallineGeoOptions", "crystallineGeoBudgets"},
      "luster.pbr"        => {"lusterPbrOptions", "lusterBudgets"},
      "luster.sky"        => {"lusterSkyOptions", "lusterBudgets"},
      "luster.transform"  => {"lusterTransformOptions", "lusterBudgets"},
      "luster.volume"     => {"lusterVolumeOptions", "lusterBudgets"},
      "chime.audio"       => {"chimeAudioOptions", "chimeAudioBudgets"},
      "chime.randomizer"  => {"chimeRandomizerOptions", "chimeRandomizerBudgets"},
      "chime.interactive" => {"chimeInteractiveOptions", "chimeInteractiveBudgets"},
      "strata.sprite"     => {"strataSpriteOptions", "strataSpriteBudgets"},
      "strata.atlas"      => {"strataAtlasOptions", "strataAtlasBudgets"},
      "strata.tileset"    => {"strataTileSetOptions", "strataTileSetBudgets"},
      "strata.svg"        => {"strataSvgOptions", "strataSvgBudgets"},
      "prism.bake"        => {"prismBakeOptions", "prismBakeBudgets"},
      "prism.atmo"        => {"prismAtmoOptions", "prismAtmoBudgets"},
      "prism.vol"         => {"prismVolOptions", "prismVolBudgets"},
      "prism.lut"         => {"prismLutOptions", "prismLutBudgets"},
      "prism.ibl"         => {"prismIblOptions", "prismIblBudgets"},
      "prism.shader"      => {"prismShaderOptions", "prismShaderBudgets"},
      "exec"              => {"execOptions", "execBudgets"},
      "cmd"               => {"cmdOptions", "execBudgets"},
    }

    registry = Geode.default_registry
    registry.names.sort.should eq(provider_defs.keys.sort!)

    provider_defs.each do |prov_name, (opt_def, bdg_def)|
      prov = registry.fetch(prov_name)
      schema_opts = defs[opt_def]["properties"].as_h.keys.to_set
      schema_bdgs = defs[bdg_def]["properties"].as_h.keys.to_set

      schema_opts.should eq(prov.known_option_keys.not_nil!)
      schema_bdgs.should eq(prov.known_budget_keys.not_nil!)
    end
  end

  it "parses, merges, and validates top-level and profile decode_limits" do
    with_temp_dir do |dir|
      manifest_path = File.join(dir, "geode.yml")
      File.write(manifest_path, <<-YAML)
        version: 1
        target: generic
        source_root: ./raw
        res_root: ./dist
        decode_limits:
          max_pixels: 4000000
          max_decoded_mb: 64
        profiles:
          tight:
            decode_limits:
              max_pixels: 100000
        pipelines: []
        YAML

      base_cfg = Geode.load_manifest(manifest_path)
      base_dl = base_cfg.decode_limits.not_nil!
      base_dl.max_pixels.should eq(4_000_000_i64)
      base_dl.max_decoded_mb.should eq(64)

      tight_cfg = Geode.load_manifest(manifest_path, profile: "tight")
      tight_dl = tight_cfg.decode_limits.not_nil!
      tight_dl.max_pixels.should eq(100_000_i64)
      tight_dl.max_decoded_mb.should eq(64)

      bad_pixels = File.join(dir, "bad_pixels.yml")
      File.write(bad_pixels, <<-YAML)
        version: 1
        decode_limits:
          max_pixels: 0
        pipelines: []
        YAML
      expect_raises(Geode::ConfigError, /decode_limits\.max_pixels/) do
        Geode.load_manifest(bad_pixels)
      end

      bad_mb = File.join(dir, "bad_mb.yml")
      File.write(bad_mb, <<-YAML)
        version: 1
        decode_limits:
          max_decoded_mb: -4
        pipelines: []
        YAML
      expect_raises(Geode::ConfigError, /decode_limits\.max_decoded_mb/) do
        Geode.load_manifest(bad_mb)
      end
    end
  end
end
