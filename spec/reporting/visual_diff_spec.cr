require "../spec_helper"

private def write_asymmetric_sprite(path : String, width : Int32, height : Int32, accent_r : Float32, accent_g : Float32, accent_b : Float32) : Nil
  img = Luster::Image.new(width, height, Luster::ColorSpace::SRGB)
  height.times do |y|
    width.times do |x|
      if x < width // 2 && y < height // 2
        img.set_pixel(x, y, accent_r, accent_g, accent_b, 1.0_f32)
      elsif x > (width * 2) // 3
        img.set_pixel(x, y, 0.2_f32, 0.6_f32, 0.9_f32, 1.0_f32)
      else
        img.set_pixel(x, y, 0.0_f32, 0.0_f32, 0.0_f32, 0.0_f32)
      end
    end
  end
  Luster.write(path, img, format: Luster::Format::PNG)
end

describe "Geode visual diffing (geode diff --visual)" do
  it "compares cooked images against --baseline-dir, emits heatmaps/montage, and gates --min-ssim" do
    with_temp_dir do |dir|
      src_ui = File.join(dir, "raw", "ui")
      res_dir = File.join(dir, "game")
      baseline_out = File.join(dir, "baseline_out")
      heat_dir = File.join(dir, "heatmaps")
      montage_path = File.join(dir, "montage", "diff_sheet.png")
      [src_ui, res_dir, baseline_out].each { |path| FileUtils.mkdir_p(path) }

      write_noisy_png(File.join(src_ui, "unchanged.png"), 32, 32)
      write_asymmetric_sprite(File.join(src_ui, "hero.png"), 32, 32, 0.9_f32, 0.2_f32, 0.2_f32)

      manifest_path = File.join(dir, "geode.yml")
      File.write(manifest_path, <<-YAML)
        version: 1
        target: generic
        source_root: ./raw
        res_root: ./game
        pipelines:
          - name: ui
            provider: strata.sprite
            source: ui
            output: assets/ui
            options:
              format: png
        YAML

      stdout_io = IO::Memory.new
      stderr_io = IO::Memory.new
      Geode::CLI.run(["build", "-m", manifest_path, "--output-root", baseline_out], stdout_io, stderr_io).should eq(0)

      # Mutate hero.png significantly while keeping unchanged.png identical.
      write_asymmetric_sprite(File.join(src_ui, "hero.png"), 32, 32, 0.1_f32, 0.95_f32, 0.2_f32)
      stdout_io.clear
      stderr_io.clear
      Geode::CLI.run(["build", "-m", manifest_path], stdout_io, stderr_io).should eq(0)

      stdout_io.clear
      stderr_io.clear
      code_ok = Geode::CLI.run(
        [
          "diff", "-m", manifest_path,
          "--visual",
          "--baseline-dir", baseline_out,
          "--heatmap-dir", heat_dir,
          "--montage", montage_path,
          "--json",
        ],
        stdout_io,
        stderr_io
      )
      code_ok.should eq(0)

      parsed = JSON.parse(stdout_io.to_s)
      parsed["passed"].as_bool.should be_true
      vis = parsed["visual"]
      vis["compared_count"].as_i.should eq(2)
      vis["identical_count"].as_i.should eq(1)
      vis["changed_count"].as_i.should eq(1)
      vis["failed_count"].as_i.should eq(0)
      vis["min_ssim"].as_f.should be < 1.0

      items = vis["items"].as_a
      items.size.should eq(1)
      items[0]["name"].as_s.should eq("assets/ui/hero.png")
      items[0]["kind"].as_s.should eq("image")
      items[0]["passed"].as_bool.should be_true
      heat_file = items[0]["heatmap"].as_s
      File.file?(heat_file).should be_true
      heat_magic = Bytes.new(4)
      File.open(heat_file, "rb", &.read_fully(heat_magic))
      heat_magic.should eq(Bytes[0x89, 0x50, 0x4e, 0x47])

      montage_out = vis["montage"].as_s
      File.file?(montage_out).should be_true
      montage_magic = Bytes.new(4)
      File.open(montage_out, "rb", &.read_fully(montage_magic))
      montage_magic.should eq(Bytes[0x89, 0x50, 0x4e, 0x47])

      # Strict threshold fails with exit code 2 and emits diff.visual_regression violation.
      stdout_io.clear
      stderr_io.clear
      code_fail = Geode::CLI.run(
        [
          "diff", "-m", manifest_path,
          "--baseline-dir", baseline_out,
          "--min-ssim", "0.999",
          "--json",
        ],
        stdout_io,
        stderr_io
      )
      code_fail.should eq(2)
      fail_json = JSON.parse(stdout_io.to_s)
      fail_json["passed"].as_bool.should be_false
      fail_json["visual"]["failed_count"].as_i.should eq(1)
      fail_json["violations"].as_a.any? { |viol| viol["rule"].as_s == "diff.visual_regression" }.should be_true

      # Text formatter output renders visual summary and item line.
      stdout_io.clear
      stderr_io.clear
      Geode::CLI.run(
        ["diff", "-m", manifest_path, "--baseline-dir", baseline_out, "--min-ssim", "0.999"],
        stdout_io,
        stderr_io
      ).should eq(2)
      text_out = stdout_io.to_s
      text_out.should contain("visual:")
      text_out.should contain("quality:")
      text_out.should contain("[FAIL]")
      text_out.should contain("assets/ui/hero.png")
    end
  end

  it "diffs strata.atlas sprites by name across repacks and rotation" do
    with_temp_dir do |dir|
      src_sprites = File.join(dir, "raw", "sprites")
      res_dir = File.join(dir, "game")
      baseline_out = File.join(dir, "baseline_out")
      [src_sprites, res_dir, baseline_out].each { |path| FileUtils.mkdir_p(path) }

      write_asymmetric_sprite(File.join(src_sprites, "ship.png"), 64, 16, 0.85_f32, 0.3_f32, 0.2_f32)
      write_asymmetric_sprite(File.join(src_sprites, "badge.png"), 24, 40, 0.9_f32, 0.8_f32, 0.1_f32)

      manifest_path = File.join(dir, "geode.yml")
      File.write(manifest_path, <<-YAML)
        version: 1
        target: generic
        source_root: ./raw
        res_root: ./game
        pipelines:
          - name: hud_atlas
            provider: strata.atlas
            source: sprites
            output: assets/atlases
            options:
              name: hud
              format: png
              pot: true
              trim: true
              allow_rotation: true
              emit_json: true
        YAML

      stdout_io = IO::Memory.new
      stderr_io = IO::Memory.new
      Geode::CLI.run(["build", "-m", manifest_path, "--output-root", baseline_out], stdout_io, stderr_io).should eq(0)

      # Add a large sprite to force MaxRects repacking / page resize, and mutate only badge.png.
      write_noisy_png(File.join(src_sprites, "panel.png"), 96, 64)
      write_asymmetric_sprite(File.join(src_sprites, "badge.png"), 24, 40, 0.1_f32, 0.2_f32, 0.95_f32)

      stdout_io.clear
      stderr_io.clear
      Geode::CLI.run(["build", "-m", manifest_path], stdout_io, stderr_io).should eq(0)

      stdout_io.clear
      stderr_io.clear
      code = Geode::CLI.run(
        [
          "diff", "-m", manifest_path,
          "--visual",
          "--baseline-dir", baseline_out,
          "--json",
        ],
        stdout_io,
        stderr_io
      )
      code.should eq(0)

      parsed = JSON.parse(stdout_io.to_s)
      vis = parsed["visual"]
      vis["atlas_sprites_compared"].as_i.should eq(2)
      vis["atlas_sprites_added"].as_i.should eq(1)
      vis["atlas_sprites_removed"].as_i.should eq(0)
      vis["identical_count"].as_i.should eq(1)
      vis["changed_count"].as_i.should eq(1)

      items = vis["items"].as_a
      items.size.should eq(1)
      items[0]["kind"].as_s.should eq("atlas_sprite")
      items[0]["name"].as_s.should end_with("#badge")
      items[0]["ssim"].as_f.should be < 1.0
    end
  end

  it "reads baseline images and atlas manifests from --git-ref" do
    with_temp_dir do |dir|
      src_ui = File.join(dir, "raw", "ui")
      res_dir = File.join(dir, "game")
      [src_ui, res_dir].each { |path| FileUtils.mkdir_p(path) }
      File.write(File.join(res_dir, "project.godot"), "config_version=5\n")

      write_asymmetric_sprite(File.join(src_ui, "icon.png"), 32, 32, 0.9_f32, 0.2_f32, 0.2_f32)

      manifest_path = File.join(dir, "geode.yml")
      snapshot_file = File.join(dir, "baseline.json")
      File.write(manifest_path, <<-YAML)
        version: 1
        target: godot4
        source_root: ./raw
        res_root: ./game
        snapshot_path: ./baseline.json
        pipelines:
          - name: ui
            provider: strata.sprite
            source: ui
            output: assets/ui
            options:
              format: png
        YAML

      stdout_io = IO::Memory.new
      stderr_io = IO::Memory.new
      Geode::CLI.run(["build", "-m", manifest_path], stdout_io, stderr_io).should eq(0)
      Geode::CLI.run(["inspect", "-m", manifest_path, "--snapshot", snapshot_file], stdout_io, stderr_io).should eq(0)

      Process.run("git", ["-C", dir, "init"]).success?.should be_true
      Process.run("git", ["-C", dir, "config", "user.email", "test@example.com"]).success?.should be_true
      Process.run("git", ["-C", dir, "config", "user.name", "Test"]).success?.should be_true
      Process.run("git", ["-C", dir, "add", "baseline.json", "geode.yml", "game/assets/ui/icon.png"]).success?.should be_true
      Process.run("git", ["-C", dir, "commit", "-m", "baseline"]).success?.should be_true

      write_asymmetric_sprite(File.join(src_ui, "icon.png"), 32, 32, 0.1_f32, 0.85_f32, 0.9_f32)
      stdout_io.clear
      stderr_io.clear
      Geode::CLI.run(["build", "-m", manifest_path], stdout_io, stderr_io).should eq(0)

      stdout_io.clear
      stderr_io.clear
      Geode::CLI.run(
        ["diff", "-m", manifest_path, "--visual", "--git-ref", "HEAD", "--json"],
        stdout_io,
        stderr_io
      ).should eq(0)

      parsed = JSON.parse(stdout_io.to_s)
      vis = parsed["visual"]
      vis["baseline_source"].as_s.should eq("git:HEAD")
      vis["changed_count"].as_i.should eq(1)
      vis["items"][0]["name"].as_s.should eq("res://assets/ui/icon.png")
      vis["items"][0]["ssim"].as_f.should be < 1.0
    end
  end

  it "validates --visual baseline requirements and threshold flag ranges" do
    with_temp_dir do |dir|
      manifest_path = File.join(dir, "geode.yml")
      File.write(manifest_path, <<-YAML)
        version: 1
        target: generic
        source_root: ./raw
        res_root: ./game
        pipelines: []
        YAML

      stdout_io = IO::Memory.new
      stderr_io = IO::Memory.new
      Geode::CLI.run(["diff", "-m", manifest_path, "--visual", "--json"], stdout_io, stderr_io).should eq(1)
      err_json = JSON.parse(stdout_io.to_s)
      err_json["passed"].as_bool.should be_false
      err_json["kind"].as_s.should eq("config_error")
      err_json["error"].as_s.should contain("--baseline-dir")

      stdout_io.clear
      stderr_io.clear
      Geode::CLI.run(["diff", "-m", manifest_path, "--baseline-dir", dir, "--min-ssim", "1.5"], stdout_io, stderr_io).should eq(1)
    end
  end
end
