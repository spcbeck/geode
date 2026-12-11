require "./spec_helper"

describe "Crystal 1.22 runtime features" do
  it "enables multi-threaded execution context by default in geode doctor" do
    with_temp_dir do |dir|
      raw_dir = File.join(dir, "raw")
      res_dir = File.join(dir, "game")
      FileUtils.mkdir_p(raw_dir)
      FileUtils.mkdir_p(res_dir)
      File.write(File.join(res_dir, "project.godot"), "config_version=5\n")

      manifest_path = File.join(dir, "geode.yml")
      File.write(manifest_path, <<-YAML)
        version: 1
        target: godot4
        source_root: ./raw
        res_root: ./game
        pipelines: []
        YAML

      report = Geode::Reporting::Doctor.run(manifest_path: manifest_path, manifest_explicit: true)
      report.passed?.should be_true
      report.execution_context?.should be_true
      rt_check = report.checks.find! { |chk| chk.name == "runtime.execution_context" }
      rt_check.status.should eq("ok")
      rt_check.detail.should contain("Multi-threaded execution contexts active")
    end
  end

  it "runs Geode::Engine::Parallel.map across multiple workers, preserving order and errors" do
    items = (0...24).to_a
    mapped = Geode::Engine::Parallel.map(items, jobs: 4) { |n| n * 3 + 1 }
    mapped.should eq(items.map { |n| n * 3 + 1 })

    expect_raises(Exception, "boom-17") do
      Geode::Engine::Parallel.map(items, jobs: 4) do |n|
        raise "boom-#{n}" if n == 17
        n
      end
    end
  end

  it "enables Crystal 1.22 broken-pipe handling on STDOUT" do
    STDOUT.exit_on_broken_pipe?.should be_true
  end

  it "exposes active SIMD backends in luster, chime, and prism" do
    Luster::SIMD.backend.should_not be_empty
    Chime::SIMD.backend.should_not be_empty
    Prism::SIMD.backend.should_not be_empty
    {% if flag?(:aarch64) %}
      Luster::SIMD.backend.should eq("neon")
      Chime::SIMD.backend.should eq("neon")
      Prism::SIMD.backend.should eq("neon")
    {% end %}
  end
end
