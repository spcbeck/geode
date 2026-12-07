require "../spec_helper"

describe Geode::Core::Units do
  describe ".parse_bytes" do
    it "parses integer and suffixed byte values" do
      Geode::Core::Units.parse_bytes(1024_i64).should eq(1024_i64)
      Geode::Core::Units.parse_bytes("512B").should eq(512_i64)
      Geode::Core::Units.parse_bytes("2kb").should eq(2048_i64)
      Geode::Core::Units.parse_bytes("5MB").should eq(5_i64 * 1024 * 1024)
      Geode::Core::Units.parse_bytes("1.5GB").should eq((1.5 * 1024 * 1024 * 1024).round.to_i64)
    end

    it "raises ConfigError on negative or malformed byte strings" do
      expect_raises(Geode::ConfigError) { Geode::Core::Units.parse_bytes(-1_i64) }
      expect_raises(Geode::ConfigError) { Geode::Core::Units.parse_bytes("") }
      expect_raises(Geode::ConfigError) { Geode::Core::Units.parse_bytes("10TB") }
      expect_raises(Geode::ConfigError) { Geode::Core::Units.parse_bytes("abc") }
    end
  end

  describe ".parse_count" do
    it "parses integer and k/m suffixed counts" do
      Geode::Core::Units.parse_count(500_i64).should eq(500_i64)
      Geode::Core::Units.parse_count("50k").should eq(50_000_i64)
      Geode::Core::Units.parse_count("1.5M").should eq(1_500_000_i64)
    end

    it "raises ConfigError on negative or malformed counts" do
      expect_raises(Geode::ConfigError) { Geode::Core::Units.parse_count(-5_i64) }
      expect_raises(Geode::ConfigError) { Geode::Core::Units.parse_count("10g") }
    end
  end

  describe ".glob_match?" do
    it "matches *, **, and ? across paths" do
      Geode::Core::Units.glob_match?("*.glb", "ship.glb").should be_true
      Geode::Core::Units.glob_match?("*.glb", "dir/ship.glb").should be_false
      Geode::Core::Units.glob_match?("**/*.glb", "ship.glb").should be_true
      Geode::Core::Units.glob_match?("**/*.glb", "models/ships/hero.glb").should be_true
      Geode::Core::Units.glob_match?("lod_?.glb", "lod_1.glb").should be_true
      Geode::Core::Units.glob_match?("lod_?.glb", "lod_10.glb").should be_false
    end
  end
end

describe Geode::Core::BuildContext do
  it "maps paths under res_root to res:// for godot4 and relative paths for generic" do
    with_temp_dir do |dir|
      manifest_path = File.join(dir, "geode.yml")
      res_root = File.join(dir, "game")
      FileUtils.mkdir_p(File.join(res_root, "assets", "models"))
      target_file = File.join(res_root, "assets", "models", "ship.glb")

      godot_cfg = Geode::Manifest::Config.new(target: "godot4", res_root: "./game")
      godot_ctx = Geode::Core::BuildContext.new(godot_cfg, manifest_path)
      godot_ctx.logical_path(target_file).should eq("res://assets/models/ship.glb")
      godot_ctx.logical_path("/tmp/outside.glb").should eq(File.expand_path("/tmp/outside.glb"))

      generic_cfg = Geode::Manifest::Config.new(target: "generic", res_root: "./game")
      generic_ctx = Geode::Core::BuildContext.new(generic_cfg, manifest_path)
      generic_ctx.logical_path(target_file).should eq("assets/models/ship.glb")
    end
  end
end
