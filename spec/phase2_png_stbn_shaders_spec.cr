require "./spec_helper"

describe "Phase 2 integration: PNG Third Edition, STBN, Godot 4.5-4.7 shaders, and godot.bake_shaders" do
  it "cooks HDR sky to 16-bit HDR10 PNG with cICP/mDCV/cLLI via luster.sky" do
    with_temp_dir do |dir|
      raw_dir = File.join(dir, "raw", "sky")
      res_dir = File.join(dir, "game")
      FileUtils.mkdir_p(raw_dir)
      FileUtils.mkdir_p(res_dir)
      File.write(File.join(res_dir, "project.godot"), "config_version=5\n")

      write_solid_hdr(File.join(raw_dir, "nebula.hdr"), 16, 8)

      manifest_path = File.join(dir, "geode.yml")
      File.write(manifest_path, <<-YAML)
        version: 1
        target: godot4
        source_root: ./raw
        res_root: ./game
        pipelines:
          - name: sky_hdr10
            provider: luster.sky
            source: sky
            output: textures/sky
            options:
              to: cross
              face_size: 4
              format: png
              cicp: bt2020_pq
        YAML

      stdout_io = IO::Memory.new
      stderr_io = IO::Memory.new
      Geode::CLI.run(["build", "-m", manifest_path, "--json"], stdout_io, stderr_io).should eq(0)
      out_png = File.join(res_dir, "textures", "sky", "nebula.png")
      File.file?(out_png).should be_true

      info = Luster.inspect_file(out_png)
      info.bit_depth.should eq(16)
      info.cicp.not_nil!.label.should eq("BT.2020/PQ")
      info.mdcv.should_not be_nil
      info.clli.should_not be_nil

      stdout_io.clear
      Geode::CLI.run(["inspect", "-m", manifest_path, "--json"], stdout_io, stderr_io).should eq(0)
      insp = JSON.parse(stdout_io.to_s)
      asset = insp["assets"].as_a.first
      asset["meta"]["cicp"].as_s.should eq("BT.2020/PQ")
    end
  end

  it "cooks stbn 3D blue noise preset via prism.bake with uncompressed Godot 4 .import sidecar" do
    with_temp_dir do |dir|
      raw_bakes = File.join(dir, "raw", "bakes")
      res_dir = File.join(dir, "game")
      FileUtils.mkdir_p(raw_bakes)
      FileUtils.mkdir_p(res_dir)
      File.write(File.join(res_dir, "project.godot"), "config_version=5\n")

      File.write(File.join(raw_bakes, "stbn_vol.prism.yml"), <<-YAML)
        name: stbn_vol
        preset: stbn
        dimensions: [16, 16, 16]
        emit_godot_import: true
        YAML

      manifest_path = File.join(dir, "geode.yml")
      File.write(manifest_path, <<-YAML)
        version: 1
        target: godot4
        source_root: ./raw
        res_root: ./game
        pipelines:
          - name: blue_noise
            provider: prism.bake
            source: bakes
            output: textures/noise
        YAML

      stdout_io = IO::Memory.new
      stderr_io = IO::Memory.new
      Geode::CLI.run(["build", "-m", manifest_path, "--json"], stdout_io, stderr_io).should eq(0)

      out_png = File.join(res_dir, "textures", "noise", "stbn_vol.png")
      out_imp = "#{out_png}.import"
      File.file?(out_png).should be_true
      File.file?(out_imp).should be_true
      imp = File.read(out_imp)
      imp.should contain("type=\"CompressedTexture3D\"")
      imp.should contain("compress/mode=0")
    end
  end

  it "runs Godot 4.5-4.7 shader checks through prism.shader" do
    with_temp_dir do |dir|
      shader_dir = File.join(dir, "raw", "shaders")
      res_dir = File.join(dir, "game")
      FileUtils.mkdir_p(shader_dir)
      FileUtils.mkdir_p(res_dir)
      File.write(File.join(res_dir, "project.godot"), "config_version=5\n")

      File.write(File.join(shader_dir, "fx.gdshader"), <<-GLSL)
        shader_type spatial;
        render_mode depth_test_inverted;
        stencil_mode write_depth_fail, compare_not_equal, 1;
        uniform sampler2D depth_tex : hint_depth_texture;
        void fragment() {
          vec3 glow = vec3(texture(depth_tex, SCREEN_UV).r);
          EMISSION = clamp(glow, 0.0, 1.0);
        }
        GLSL

      manifest_path = File.join(dir, "geode.yml")
      File.write(manifest_path, <<-YAML)
        version: 1
        target: godot4
        source_root: ./raw
        res_root: ./game
        pipelines:
          - name: shaders
            provider: prism.shader
            source: shaders
            output: shaders
            budgets:
              warn_depth_texture_on_mobile: true
              check_stencil: true
              check_hdr_output: true
        profiles:
          mobile:
            pipelines:
              shaders:
                budgets:
                  profile: mobile
        YAML

      stdout_io = IO::Memory.new
      stderr_io = IO::Memory.new
      Geode::CLI.run(["build", "-m", manifest_path, "--json"], stdout_io, stderr_io).should eq(0)

      stdout_io.clear
      Geode::CLI.run(["check", "-m", manifest_path, "--profile", "mobile", "--json"], stdout_io, stderr_io).should eq(0)
      rep = JSON.parse(stdout_io.to_s)
      rules = rep["diagnostics"].as_a.map(&.["rule"].as_s)
      rules.should contain("shader.mobile_depth_texture")
      rules.should contain("shader.mobile_stencil_tbdr")
      rules.should contain("shader.hdr_output_clamp")

      stdout_io.clear
      Geode::CLI.run(["inspect", "-m", manifest_path, "--json"], stdout_io, stderr_io).should eq(0)
      insp = JSON.parse(stdout_io.to_s)
      meta = insp["assets"].as_a.first["meta"]
      meta["uses_stencil"].as_s.should eq("true")
      meta["uses_hdr_output_clamp"].as_s.should eq("true")
    end
  end

  it "runs godot.bake_shaders under release profile without --headless and respects dry-run/strict" do
    with_temp_dir do |dir|
      res_dir = File.join(dir, "game")
      FileUtils.mkdir_p(res_dir)
      File.write(File.join(res_dir, "project.godot"), "config_version=5\n")
      File.write(File.join(res_dir, "export_presets.cfg"), "[preset.0]\nname=\"macOS\"\n")

      args_log = File.join(dir, "mock_godot_args.txt")
      mock_godot = File.join(dir, "mock_godot.sh")
      File.write(mock_godot, <<-SH)
        #!/bin/sh
        printf '%s\\n' "$@" > "#{args_log}"
        exit 0
        SH
      File.chmod(mock_godot, 0o755)

      manifest_path = File.join(dir, "geode.yml")
      File.write(manifest_path, <<-YAML)
        version: 1
        target: godot4
        source_root: ./raw
        res_root: ./game
        pipelines: []
        profiles:
          release:
            godot:
              bake_shaders:
                enabled: true
                export_preset: macOS
                mode: pack
                output_path: builds/shaders.pck
                godot_bin: #{mock_godot}
                strict: true
        YAML
      FileUtils.mkdir_p(File.join(dir, "raw"))

      stdout_io = IO::Memory.new
      stderr_io = IO::Memory.new

      # Dry-run skips shader baker invocation
      Geode::CLI.run(["build", "-m", manifest_path, "--profile", "release", "--dry-run", "--json"], stdout_io, stderr_io).should eq(0)
      File.file?(args_log).should be_false

      # Real release build invokes mock godot without --headless
      stdout_io.clear
      Geode::CLI.run(["build", "-m", manifest_path, "--profile", "release", "--json"], stdout_io, stderr_io).should eq(0)
      build_json = JSON.parse(stdout_io.to_s)
      build_json["target_report"]["shaders_baked"].as_bool.should be_true
      build_json["target_report"]["shader_bake_preset"].as_s.should eq("macOS")

      recorded_args = File.read_lines(args_log)
      recorded_args.should_not contain("--headless")
      recorded_args.should contain("--export-pack")
      recorded_args.should contain("macOS")
      recorded_args.any?(&.ends_with?("builds/shaders.pck")).should be_true

      # Missing export_presets.cfg under strict: true fails the build
      File.delete(File.join(res_dir, "export_presets.cfg"))
      stdout_io.clear
      Geode::CLI.run(["build", "-m", manifest_path, "--profile", "release", "--json"], stdout_io, stderr_io).should eq(2)
      fail_json = JSON.parse(stdout_io.to_s)
      fail_json["passed"].as_bool.should be_false
      fail_rules = fail_json["target_report"]["diagnostics"].as_a.map(&.["rule"].as_s)
      fail_rules.should contain("godot4.bake_shaders.missing_export_presets")
    end
  end
end
