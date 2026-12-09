require "../spec_helper"

describe "Staging pipelines (cache:// and staging: true)" do
  it "still checks staging pipelines while excluding them from inspect, diff, and aggregate budgets" do
    with_temp_dir do |dir|
      raw_sprites = File.join(dir, "raw", "sprites")
      raw_explicit = File.join(dir, "raw", "explicit_stage")
      FileUtils.mkdir_p(raw_sprites)
      FileUtils.mkdir_p(raw_explicit)

      write_noisy_png(File.join(raw_sprites, "hero.png"), 64, 64)
      write_noisy_png(File.join(raw_explicit, "badge.png"), 32, 32)

      manifest_ok = File.join(dir, "geode_ok.yml")
      File.write(manifest_ok, <<-YAML)
        version: 1
        target: generic
        source_root: ./raw
        res_root: ./dist
        pipelines:
          - name: stage_sprites
            provider: strata.sprite
            source: sprites
            output: cache://stage_sprites
            options:
              format: png
          - name: explicit_stage
            provider: strata.sprite
            source: explicit_stage
            output: tmp_staged
            staging: true
            options:
              format: png
          - name: final_sprites
            provider: exec
            depends_on: [stage_sprites]
            source: cache://stage_sprites
            output: assets/sprites
            match: ["**/*.png"]
            options:
              category: sprite
              output_ext: ".png"
              cook_cmd: "cp {input} {output}"
        budgets:
          vram_format: rgba8
          max_total_vram: "20KB"
          max_total_disk: "64KB"
          forbid_duplicates: true
        YAML

      stdout_io = IO::Memory.new
      stderr_io = IO::Memory.new
      Geode::CLI.run(["build", "-m", manifest_ok], stdout_io, stderr_io).should eq(0)

      # Only final_sprites (64x64 RGBA8 = 16,384 bytes VRAM) is counted; staged 64x64 + 32x32 are excluded.
      snap_path = File.join(dir, "snapshot.json")
      stdout_io.clear
      Geode::CLI.run(["inspect", "-m", manifest_ok, "--snapshot", snap_path, "--json"], stdout_io, stderr_io).should eq(0)
      insp = JSON.parse(stdout_io.to_s)
      insp["total_assets"].as_i.should eq(1)
      insp["total_vram_bytes"].as_i64.should eq(16_384_i64)
      insp["assets"][0]["pipeline"].as_s.should eq("final_sprites")

      # Aggregate budgets (20KB VRAM) and forbid_duplicates pass even though cache://stage_sprites has an identical 64x64 PNG.
      stdout_io.clear
      Geode::CLI.run(["check", "-m", manifest_ok, "--json"], stdout_io, stderr_io).should eq(0)

      # Mutate explicit_stage only and confirm diff sees 0 changes since staging pipelines are excluded.
      write_noisy_png(File.join(raw_explicit, "badge.png"), 48, 48)
      Geode::CLI.run(["build", "-m", manifest_ok], stdout_io, stderr_io).should eq(0)

      stdout_io.clear
      Geode::CLI.run(["diff", "-m", manifest_ok, snap_path, "--json"], stdout_io, stderr_io).should eq(0)
      diff = JSON.parse(stdout_io.to_s)
      diff["added_count"].as_i.should eq(0)
      diff["removed_count"].as_i.should eq(0)
      diff["changed_count"].as_i.should eq(0)
      diff["unchanged_count"].as_i.should eq(1)

      # Staging pipelines MUST still run their own per-pipeline check rules!
      manifest_stage_fail = File.join(dir, "geode_stage_fail.yml")
      File.write(manifest_stage_fail, <<-YAML)
        version: 1
        target: generic
        source_root: ./raw
        res_root: ./dist
        pipelines:
          - name: stage_sprites
            provider: strata.sprite
            source: sprites
            output: cache://stage_sprites
            options:
              format: png
            budgets:
              max_width: 32
          - name: explicit_stage
            provider: strata.sprite
            source: explicit_stage
            output: tmp_staged
            staging: true
            options:
              format: png
            budgets:
              max_width: 16
          - name: final_sprites
            provider: exec
            depends_on: [stage_sprites]
            source: cache://stage_sprites
            output: assets/sprites
            match: ["**/*.png"]
            options:
              category: sprite
              output_ext: ".png"
              cook_cmd: "cp {input} {output}"
        YAML

      stdout_io.clear
      Geode::CLI.run(["check", "-m", manifest_stage_fail, "--json"], stdout_io, stderr_io).should eq(2)
      chk = JSON.parse(stdout_io.to_s)
      failed_pipelines = chk["diagnostics"].as_a.map(&.["pipeline"].as_s).uniq!
      failed_pipelines.should contain("stage_sprites")
      failed_pipelines.should contain("explicit_stage")
    end
  end
end
