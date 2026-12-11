require "./spec_helper"

describe "Phase 5 integration: Slug GPU vector pipeline via strata.svg" do
  it "compiles SVGs into curve/band PNG16 textures and Godot 4 shader/material without external rasterizers" do
    with_temp_dir do |dir|
      raw_icons = File.join(dir, "raw", "icons")
      res_dir = File.join(dir, "game")
      FileUtils.mkdir_p(raw_icons)
      FileUtils.mkdir_p(res_dir)
      File.write(File.join(res_dir, "project.godot"), "config_version=5\n")

      File.write(File.join(raw_icons, "emblem.svg"), <<-SVG)
          <svg xmlns="http://www.w3.org/2000/svg" viewBox="0 0 100 100">
            <path d="M 10 10 L 90 10 C 90 50 50 90 10 90 Z" />
            <circle cx="50" cy="40" r="15" />
          </svg>
        SVG

      manifest_path = File.join(dir, "geode.yml")
      File.write(manifest_path, <<-YAML)
          version: 1
          target: godot4
          source_root: ./raw
          res_root: ./game
          pipelines:
            - name: slug_icons
              provider: strata.svg
              source: icons
              output: ui/slug_icons
              options:
                mode: slug
                slug_bands_x: 6
                slug_bands_y: 6
                slug_tolerance: 0.25
                slug_fill_rule: evenodd
              budgets:
                max_curves: 100
        YAML

      stdout_io = IO::Memory.new
      stderr_io = IO::Memory.new
      Geode::CLI.run(["build", "-m", manifest_path, "--json"], stdout_io, stderr_io).should eq(0)

      out_dir = File.join(res_dir, "ui", "slug_icons")
      curves_png = File.join(out_dir, "emblem_curves.png")
      bands_png = File.join(out_dir, "emblem_bands.png")
      slug_json = File.join(out_dir, "emblem_slug.json")
      slug_shader = File.join(out_dir, "emblem_slug.gdshader")
      slug_tres = File.join(out_dir, "emblem_slug.tres")

      [curves_png, bands_png, slug_json, slug_shader, slug_tres].each { |path| File.file?(path).should be_true }

      stdout_io.clear
      Geode::CLI.run(["check", "-m", manifest_path, "--json"], stdout_io, stderr_io).should eq(0)

      stdout_io.clear
      Geode::CLI.run(["inspect", "-m", manifest_path, "--json"], stdout_io, stderr_io).should eq(0)
      insp = JSON.parse(stdout_io.to_s)
      assets = insp["assets"].as_a
      assets.size.should eq(2)
      assets.all? { |entry| entry["meta"]["mode"].as_s == "slug" }.should be_true
      assets.first["meta"]["curves"].as_s.to_i.should be > 5

      strict_manifest = File.join(dir, "geode_fail.yml")
      File.write(strict_manifest, <<-YAML)
          version: 1
          target: godot4
          source_root: ./raw
          res_root: ./game
          pipelines:
            - name: slug_icons
              provider: strata.svg
              source: icons
              output: ui/slug_icons
              options:
                mode: slug
              budgets:
                max_curves: 2
        YAML

      stdout_io.clear
      Geode::CLI.run(["check", "-m", strict_manifest, "--json"], stdout_io, stderr_io).should eq(2)
      fail_json = JSON.parse(stdout_io.to_s)
      fail_json["diagnostics"].as_a.any? { |diag| diag["rule"].as_s == "strata.slug.max_curves" }.should be_true
    end
  end
end
