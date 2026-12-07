require "../spec_helper"

describe Geode::Reporting::Checker do
  it "passes valid budgets and fails with exit code 2 on per-pipeline, aggregate, and duplicate violations" do
    with_temp_dir do |dir|
      tex_a = File.join(dir, "raw", "tex_a")
      tex_b = File.join(dir, "raw", "tex_b")
      res_dir = File.join(dir, "game")
      FileUtils.mkdir_p(tex_a)
      FileUtils.mkdir_p(tex_b)
      FileUtils.mkdir_p(res_dir)
      File.write(File.join(res_dir, "project.godot"), "config_version=5\n")

      # Write identical >1KB PNGs into two sets so duplicate detection triggers reliably.
      write_noisy_png(File.join(tex_a, "panel_albedo.png"), 64, 64)
      write_noisy_png(File.join(tex_b, "clone_albedo.png"), 64, 64)

      manifest_ok = File.join(dir, "geode_ok.yml")
      File.write(manifest_ok, <<-YAML)
        version: 1
        target: godot4
        source_root: ./raw
        res_root: ./game
        pipelines:
          - name: tex_a
            provider: luster.pbr
            source: tex_a
            output: assets/tex_a
            options:
              emit_material: false
            budgets:
              max_size: 64
              require_pot: true
        budgets:
          vram_format: bc7
          max_total_vram: "1MB"
          max_total_disk: "1MB"
        YAML

      stdout_io = IO::Memory.new
      stderr_io = IO::Memory.new
      Geode::CLI.run(["build", "-m", manifest_ok], stdout_io, stderr_io).should eq(0)

      stdout_io.clear
      Geode::CLI.run(["check", "-m", manifest_ok, "--json"], stdout_io, stderr_io).should eq(0)
      ok_json = JSON.parse(stdout_io.to_s)
      ok_json["passed"].as_bool.should be_true

      # Per-pipeline max_size failure (32 < 64) + aggregate max_total_disk failure (100B).
      manifest_budget_fail = File.join(dir, "geode_fail_budget.yml")
      File.write(manifest_budget_fail, <<-YAML)
        version: 1
        target: godot4
        source_root: ./raw
        res_root: ./game
        pipelines:
          - name: tex_a
            provider: luster.pbr
            source: tex_a
            output: assets/tex_a
            options:
              emit_material: false
            budgets:
              max_size: 32
        budgets:
          vram_format: bc7
          max_total_disk: "100B"
        YAML

      stdout_io.clear
      Geode::CLI.run(["check", "-m", manifest_budget_fail, "--json"], stdout_io, stderr_io).should eq(2)
      fail_json = JSON.parse(stdout_io.to_s)
      rules = fail_json["diagnostics"].as_a.map(&.["rule"].as_s)
      rules.should contain("budget.max_size")
      rules.should contain("budget.max_total_disk")

      # Duplicate detection across cooked texture outputs.
      manifest_dup = File.join(dir, "geode_dup.yml")
      File.write(manifest_dup, <<-YAML)
        version: 1
        target: godot4
        source_root: ./raw
        res_root: ./game
        pipelines:
          - name: tex_a
            provider: luster.pbr
            source: tex_a
            output: assets/tex_a
            options:
              emit_material: false
          - name: tex_b
            provider: luster.pbr
            source: tex_b
            output: assets/tex_b
            options:
              emit_material: false
        budgets:
          forbid_duplicates: true
        YAML

      stdout_io.clear
      Geode::CLI.run(["build", "-m", manifest_dup], stdout_io, stderr_io).should eq(0)
      stdout_io.clear
      Geode::CLI.run(["check", "-m", manifest_dup, "--json"], stdout_io, stderr_io).should eq(2)
      dup_json = JSON.parse(stdout_io.to_s)
      dup_json["duplicate_image_groups"].as_i.should eq(1)
      dup_rules = dup_json["diagnostics"].as_a.map(&.["rule"].as_s)
      dup_rules.should contain("budget.duplicate_image")
    end
  end
end
