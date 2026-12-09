require "../spec_helper"

describe "Geode manifest templates, tags, and profile provider/tag overrides" do
  it "resolves templates, extends chains, vars substitution, null deletion, and preserves hook placeholders" do
    with_temp_dir do |dir|
      manifest_path = File.join(dir, "geode.yml")
      File.write(manifest_path, <<-YAML)
        version: 1
        target: godot4
        source_root: ./raw
        res_root: ./game
        templates:
          base_pack:
            tags: [pack]
            options:
              format: png
              quality: 90
              legacy_flag: true
            budgets:
              require_pot: true
              strict: false
            post_hooks:
              - "echo {input} -> {output} ({pack_id})"
          pack_pbr:
            extends: base_pack
            provider: luster.pbr
            source: "packs/${pack_id}/textures"
            output: "packs/{pack_id}/textures"
            groups: [textures]
            options:
              recursive: true
              max_size: 4096
        pipelines:
          - name: alpha_pbr
            extends: pack_pbr
            vars:
              pack_id: alpha
            tags: [core-sandbox]
            options:
              legacy_flag: null
              max_size: 2048
            budgets:
              strict: null
        YAML

      cfg = Geode::Manifest::Loader.load(manifest_path)
      cfg.pipelines.size.should eq(1)
      pipe = cfg.pipelines[0]
      pipe.name.should eq("alpha_pbr")
      pipe.provider.should eq("luster.pbr")
      pipe.source.should eq("packs/alpha/textures")
      pipe.output.should eq("packs/alpha/textures")
      pipe.all_tags.should eq(["pack", "core-sandbox", "textures"])
      pipe.option_string("format").should eq("png")
      pipe.option_int("max_size").should eq(2048)
      pipe.option_bool("recursive").should be_true
      pipe.options.has_key?("legacy_flag").should be_false
      pipe.budget_bool("require_pot").should be_true
      pipe.budgets.has_key?("strict").should be_false
      pipe.post_hooks.should eq(["echo {input} -> {output} (alpha)"])
    end
  end

  it "detects template cycles, unknown templates, and missing required fields" do
    with_temp_dir do |dir|
      cycle_path = File.join(dir, "cycle.yml")
      File.write(cycle_path, <<-YAML)
        version: 1
        templates:
          a:
            extends: b
          b:
            extends: a
        pipelines: []
        YAML
      expect_raises(Geode::ConfigError, /cycle/) do
        Geode::Manifest::Loader.load(cycle_path)
      end

      unknown_path = File.join(dir, "unknown.yml")
      File.write(unknown_path, <<-YAML)
        version: 1
        pipelines:
          - name: p1
            extends: missing_tmpl
        YAML
      expect_raises(Geode::ConfigError, /unknown template 'missing_tmpl'/i) do
        Geode::Manifest::Loader.load(unknown_path)
      end

      missing_field_path = File.join(dir, "missing_field.yml")
      File.write(missing_field_path, <<-YAML)
        version: 1
        templates:
          partial:
            provider: luster.pbr
        pipelines:
          - name: p1
            extends: partial
            source: tex
        YAML
      expect_raises(Geode::ConfigError, /missing required field 'output'/) do
        Geode::Manifest::Loader.load(missing_field_path)
      end
    end
  end

  it "applies profile providers:, tags:, budgets:, and godot.import_rules overrides in specificity order" do
    with_temp_dir do |dir|
      manifest_path = File.join(dir, "geode.yml")
      File.write(manifest_path, <<-YAML)
        version: 1
        target: godot4
        source_root: ./raw
        res_root: ./game
        templates:
          pack_pbr:
            provider: luster.pbr
            source: "packs/${pack}/tex"
            output: "packs/${pack}/tex"
            options:
              max_size: 4096
              format: png
          pack_sprite:
            provider: strata.sprite
            source: "packs/${pack}/ui"
            output: "packs/${pack}/ui"
            options:
              max_size: 2048
          pack_models:
            provider: facet.3d
            source: "packs/${pack}/models"
            output: "packs/${pack}/models"
            options:
              max_texture_size: 4096
              format: webp
        pipelines:
          - name: core_tex
            extends: pack_pbr
            vars: { pack: core }
            tags: [core-sandbox]
          - name: core_ui
            extends: pack_sprite
            vars: { pack: core }
            tags: [core-sandbox]
          - name: core_models
            extends: pack_models
            vars: { pack: core }
            tags: [core-sandbox]
        godot:
          import_rules:
            defaults:
              kind: auto
              max_size: 4096
        profiles:
          release-ios:
            providers:
              luster.pbr:
                options:
                  max_size: 1024
              strata.sprite:
                options:
                  max_size: 1024
              facet.3d:
                options:
                  max_texture_size: 1024
                  lod_tiers: "0.5@1024,0.25@512"
            tags:
              core-sandbox:
                options:
                  quality: 80
            pipelines:
              core_tex:
                options:
                  max_size: 2048
            budgets:
              vram_format: astc_4x4
              max_pck_estimate: "3.5GB"
            godot:
              import_rules:
                defaults:
                  max_size: 1024
        YAML

      ios_cfg = Geode::Manifest::Loader.load(manifest_path, profile: "release-ios")
      core_tex = ios_cfg.pipelines.find! { |pipe| pipe.name == "core_tex" }
      core_ui = ios_cfg.pipelines.find! { |pipe| pipe.name == "core_ui" }
      core_models = ios_cfg.pipelines.find! { |pipe| pipe.name == "core_models" }

      # Exact pipeline override (2048) wins over provider override (1024); tag override sets quality=80.
      core_tex.option_int("max_size").should eq(2048)
      core_tex.option_int("quality").should eq(80)

      # Provider override applies to strata.sprite and facet.3d.
      core_ui.option_int("max_size").should eq(1024)
      core_ui.option_int("quality").should eq(80)
      core_models.option_int("max_texture_size").should eq(1024)
      core_models.option_string("lod_tiers").should eq("0.5@1024,0.25@512")

      ios_cfg.budgets.not_nil!.vram_format.should eq("astc_4x4")
      ios_cfg.budgets.not_nil!.max_pck_estimate.should eq("3.5GB")
      ios_cfg.godot.not_nil!.import_rules.not_nil!.defaults.not_nil!.max_size.should eq(1024)
      ios_cfg.godot.not_nil!.import_rules.not_nil!.defaults.not_nil!.kind.should eq("auto")
    end
  end

  it "filters build, check, inspect, and diff by --tag and --group" do
    with_temp_dir do |dir|
      raw_a = File.join(dir, "raw", "pack_a")
      raw_b = File.join(dir, "raw", "pack_b")
      res_dir = File.join(dir, "game")
      [raw_a, raw_b, res_dir].each { |path| FileUtils.mkdir_p(path) }
      File.write(File.join(res_dir, "project.godot"), "config_version=5\n")

      write_solid_png(File.join(raw_a, "icon_a.png"), 4, 4, 0.9_f32, 0.1_f32, 0.1_f32)
      write_solid_png(File.join(raw_b, "icon_b.png"), 4, 4, 0.1_f32, 0.9_f32, 0.1_f32)

      manifest_path = File.join(dir, "geode.yml")
      File.write(manifest_path, <<-YAML)
        version: 1
        target: godot4
        source_root: ./raw
        res_root: ./game
        pipelines:
          - name: pack_a_ui
            provider: strata.sprite
            source: pack_a
            output: packs/a/ui
            tags: [core-sandbox]
          - name: pack_b_ui
            provider: strata.sprite
            source: pack_b
            output: packs/b/ui
            groups: [dlc-expansion]
        YAML

      stdout_io = IO::Memory.new
      stderr_io = IO::Memory.new

      Geode::CLI.run(["build", "-m", manifest_path, "--tag", "core-sandbox", "--json"], stdout_io, stderr_io).should eq(0)
      File.file?(File.join(res_dir, "packs/a/ui/icon_a.png")).should be_true
      File.file?(File.join(res_dir, "packs/b/ui/icon_b.png")).should be_false

      stdout_io.clear
      Geode::CLI.run(["inspect", "-m", manifest_path, "--group", "core-sandbox", "--json"], stdout_io, stderr_io).should eq(0)
      snap = JSON.parse(stdout_io.to_s)
      snap["total_assets"].as_i.should eq(1)
      snap["assets"][0]["logical_path"].as_s.should eq("res://packs/a/ui/icon_a.png")

      stdout_io.clear
      Geode::CLI.run(["check", "-m", manifest_path, "--tag", "core-sandbox", "--json"], stdout_io, stderr_io).should eq(0)

      stderr_io.clear
      Geode::CLI.run(["build", "-m", manifest_path, "--tag", "nonexistent"], stdout_io, stderr_io).should eq(1)
      stderr_io.to_s.should contain("Unknown tag 'nonexistent'")
    end
  end

  it "exposes templates, tags, PCK budgets, duplicate_mode, and audio_import_rules in geode.schema.json" do
    schema_path = File.expand_path(File.join(__DIR__, "..", "..", "schemas", "geode.schema.json"))
    schema = JSON.parse(File.read(schema_path))
    top_props = schema["properties"].as_h
    defs = schema["$defs"].as_h

    top_props.has_key?("templates").should be_true
    defs.has_key?("pipelineTemplate").should be_true
    defs.has_key?("tagBudget").should be_true
    defs.has_key?("godotAudioImportRules").should be_true

    pipe_props = defs["pipeline"]["properties"].as_h
    pipe_props.has_key?("tags").should be_true
    pipe_props.has_key?("groups").should be_true
    pipe_props.has_key?("extends").should be_true
    pipe_props.has_key?("vars").should be_true

    profile_props = defs["profileOverride"]["properties"].as_h
    profile_props.has_key?("providers").should be_true
    profile_props.has_key?("tags").should be_true

    budget_props = defs["projectBudgets"]["properties"].as_h
    {"max_pck_estimate", "max_bundle_bytes", "duplicate_mode", "forbid_unused_assets", "by_tag"}.each do |key|
      budget_props.has_key?(key).should be_true
    end
  end
end
