require "../spec_helper"

describe "Godot 4 imports enforcement and auditing" do
  it "audits non-compliant .import files and orphans, then fixes and prunes them" do
    with_temp_dir do |dir|
      res_dir = File.join(dir, "game")
      tex_dir = File.join(res_dir, "assets", "textures")
      imported_dir = File.join(res_dir, ".godot", "imported")
      FileUtils.mkdir_p(tex_dir)
      FileUtils.mkdir_p(imported_dir)
      File.write(File.join(res_dir, "project.godot"), "config_version=5\n")

      normal_png = File.join(tex_dir, "hull_normal.png")
      write_solid_png(normal_png, 512, 512, 0.5_f32, 0.5_f32, 1.0_f32, color_space: Luster::ColorSpace::Linear)

      import_file = "#{normal_png}.import"
      File.write(import_file, <<-IMPORT + "\n")
        [remap]
        path="res://.godot/imported/hull_normal.png-111.ctex"

        [params]
        compress/mode=0
        compress/normal_map=0
        process/normal_map_invert_y=true
        mipmaps/generate=false
        IMPORT

      File.write(File.join(imported_dir, "hull_normal.png-111.ctex"), "active-ctex")
      orphan_ctex = File.join(imported_dir, "orphan.png-999.ctex")
      File.write(orphan_ctex, "orphan-ctex-bytes")

      manifest_path = File.join(dir, "geode.yml")
      File.write(manifest_path, <<-YAML)
        version: 1
        target: godot4
        source_root: ./raw
        res_root: ./game
        pipelines: []
        budgets:
          forbid_orphan_imports: true
        godot:
          enforce_imports_on_build: true
          import_rules:
            defaults:
              kind: auto
              compress_mode: 2
              mipmaps: true
              max_size: 2048
            rules:
              - match: "**/*_normal.png.import"
                kind: normal
                normal_map: 1
                extra_params:
                  process/normal_map_invert_y: "false"
        YAML

      stdout_io = IO::Memory.new
      stderr_io = IO::Memory.new

      # Check mode fails with exit code 2 and reports non-compliance, invert_y, and orphan.
      code = Geode::CLI.run(["imports", "-m", manifest_path, "--check", "--json"], stdout_io, stderr_io)
      code.should eq(2)
      check_json = JSON.parse(stdout_io.to_s)
      rules = check_json["diagnostics"].as_a.map(&.["rule"].as_s)
      rules.should contain("godot4.import_noncompliant")
      rules.should contain("godot4.normal_invert_y")
      rules.should contain("godot4.orphan_imported_files")
      File.file?(orphan_ctex).should be_true

      # Enforce + prune fixes the .import file and removes the orphan.
      stdout_io.clear
      code = Geode::CLI.run(["imports", "-m", manifest_path, "--prune-orphans", "--json"], stdout_io, stderr_io)
      code.should eq(0)
      enforce_json = JSON.parse(stdout_io.to_s)
      enforce_json["modified_files"].as_i.should eq(1)
      enforce_json["orphans_removed"].as_i.should eq(1)
      File.file?(orphan_ctex).should be_false

      # Subsequent check passes cleanly.
      stdout_io.clear
      code = Geode::CLI.run(["imports", "-m", manifest_path, "--check", "--json"], stdout_io, stderr_io)
      code.should eq(0), "Expected exit 0, got #{code} with output: #{stdout_io}"

      # Also verify enforce_imports_on_build hooks into geode build.
      File.write(orphan_ctex, "new-orphan")
      File.write(import_file, File.read(import_file).gsub("compress/mode=2", "compress/mode=0"))
      stdout_io.clear
      Geode::CLI.run(["build", "-m", manifest_path, "--json"], stdout_io, stderr_io).should eq(0)
      build_json = JSON.parse(stdout_io.to_s)
      build_json["target_report"]["imports_modified"].as_i.should eq(1)
    end
  end
end
