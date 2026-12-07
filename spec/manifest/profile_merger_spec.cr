require "../spec_helper"

describe Geode::Manifest::ProfileMerger do
  it "applies wildcard and exact pipeline overrides with null-key deletion and nested merges" do
    with_temp_dir do |dir|
      path = File.join(dir, "geode.yml")
      File.write(path, <<-YAML)
        version: 1
        target: godot4
        pipelines:
          - name: hero_ships
            provider: facet.3d
            source: models
            output: assets/models
            options:
              max_texture_size: 2048
              compress: true
              lod_tiers: "0.5@1024,0.2@512"
              nested:
                a: 1
                b: 2
          - name: props
            provider: facet.3d
            source: props
            output: assets/props
            options:
              max_texture_size: 1024
              compress: true
        profiles:
          dev:
            pipelines:
              "*":
                options:
                  compress: false
                  lod_tiers: null
              hero_ships:
                options:
                  max_texture_size: 512
                  nested:
                    b: 99
                    c: 3
            budgets:
              max_total_vram: "512MB"
            godot:
              prune_orphans: false
        YAML

      dev_cfg = Geode::Manifest::Loader.load(path, profile: "dev")
      hero = dev_cfg.pipelines.find! { |pipeline| pipeline.name == "hero_ships" }
      props = dev_cfg.pipelines.find! { |pipeline| pipeline.name == "props" }

      hero.option_bool("compress").should be_false
      hero.option_int("max_texture_size").should eq(512)
      hero.options.has_key?("lod_tiers").should be_false

      nested = hero.options["nested"].as_h
      nested[YAML::Any.new("a")].as_i.should eq(1)
      nested[YAML::Any.new("b")].as_i.should eq(99)
      nested[YAML::Any.new("c")].as_i.should eq(3)

      props.option_bool("compress").should be_false
      props.option_int("max_texture_size").should eq(1024)

      dev_cfg.budgets.not_nil!.max_total_vram.should eq("512MB")
      dev_cfg.godot.not_nil!.prune_orphans.should be_false
    end
  end

  it "raises ConfigError for an unknown profile" do
    with_temp_dir do |dir|
      path = File.join(dir, "geode.yml")
      File.write(path, "version: 1\npipelines: []\n")

      expect_raises(Geode::ConfigError, /Unknown profile 'release'/) do
        Geode::Manifest::Loader.load(path, profile: "release")
      end
    end
  end
end
