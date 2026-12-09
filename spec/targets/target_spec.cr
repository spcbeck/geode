require "../spec_helper"

describe Geode::Targets do
  it "resolves godot4, generic, and web targets and rejects unknown targets" do
    Geode::Targets.resolve("godot4").name.should eq("godot4")
    Geode::Targets.resolve("generic").name.should eq("generic")
    Geode::Targets.resolve("web").name.should eq("web")

    expect_raises(Geode::ConfigError, /Unsupported target/) do
      Geode::Targets.resolve("unity")
    end
  end

  it "validates project.godot presence in Targets::Godot4" do
    with_temp_dir do |dir|
      manifest_path = File.join(dir, "geode.yml")
      res_root = File.join(dir, "game")
      FileUtils.mkdir_p(res_root)

      cfg = Geode::Manifest::Config.new(target: "godot4", res_root: "./game")
      ctx = Geode::Core::BuildContext.new(cfg, manifest_path)
      target = Geode::Targets::Godot4.new

      missing = target.validate_project(ctx)
      missing.size.should eq(1)
      missing[0].rule.should eq("godot4.missing_project_file")
      missing[0].severity.should eq(Geode::Core::Severity::Warning)

      File.write(File.join(res_root, "project.godot"), "config_version=5\n")
      target.validate_project(ctx).should be_empty
    end
  end
end
