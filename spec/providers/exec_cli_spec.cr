require "../spec_helper"

describe Geode::Providers::ExecCLI do
  it "discovers, cooks via template variables, parses JSON diagnostics, and checks exit codes" do
    with_temp_dir do |dir|
      src_dir = File.join(dir, "raw", "sfx")
      FileUtils.mkdir_p(src_dir)
      File.write(File.join(src_dir, "laser.wav"), "raw-wav")

      manifest_path = File.join(dir, "geode.yml")
      File.write(manifest_path, <<-YAML)
        version: 1
        target: generic
        source_root: ./raw
        res_root: ./dist
        pipelines:
          - name: sfx
            provider: exec
            source: sfx
            output: audio/sfx
            match: ["**/*.wav"]
            options:
              output_ext: ".ogg"
              cook_cmd: "cp {input} {output} && printf '{\\"diagnostics\\":[{\\"severity\\":\\"warning\\",\\"rule\\":\\"sfx.loud\\",\\"message\\":\\"peak -0.5dB\\"}]}'"
              check_cmd: "exit 2"
        YAML

      cfg = Geode.load_manifest(manifest_path)
      ctx = Geode::Core::BuildContext.new(cfg, manifest_path)
      provider = Geode::Providers::ExecCLI.new

      units = provider.discover(cfg.pipelines[0], ctx)
      units.size.should eq(1)
      unit = units[0]

      outcome = provider.cook(unit, ctx)
      outcome.artifacts.size.should eq(1)
      File.file?(outcome.artifacts[0].path).should be_true
      outcome.artifacts[0].logical_path.should eq("audio/sfx/laser.ogg")
      outcome.warnings.size.should eq(1)
      outcome.warnings[0].rule.should eq("sfx.loud")

      diags = provider.check(unit, ctx)
      diags.size.should eq(1)
      diags[0].severity.should eq(Geode::Core::Severity::Error)
      diags[0].rule.should eq("exec.check_failed")

      records = provider.inspect(unit, ctx)
      records.size.should eq(1)
      records[0].disk_bytes.should eq(7_i64)
    end
  end

  it "safely quotes paths containing spaces and shell metacharacters in exec commands and hooks" do
    with_temp_dir do |dir|
      src_dir = File.join(dir, "raw", "my sfx")
      FileUtils.mkdir_p(src_dir)
      File.write(File.join(src_dir, "my laser (v1).wav"), "raw-wav-spaces")

      manifest_path = File.join(dir, "geode.yml")
      File.write(manifest_path, <<-YAML)
        version: 1
        target: generic
        source_root: ./raw
        res_root: ./dist
        pipelines:
          - name: sfx_unquoted
            provider: exec
            source: "my sfx"
            output: "audio out/unquoted"
            match: ["**/*.wav"]
            pre_hooks:
              - "touch {output_dir}/.pre_ran"
            options:
              output_ext: ".ogg"
              cook_cmd: "cp {input} {output}"
              check_cmd: "test -f {output}"
          - name: sfx_quoted
            provider: exec
            source: "my sfx"
            output: "audio out/quoted"
            match: ["**/*.wav"]
            pre_hooks:
              - 'touch "{output_dir}/.pre_ran"'
            options:
              output_ext: ".ogg"
              cook_cmd: 'cp "{input}" "{output}"'
              check_cmd: "test -f '{output}'"
        YAML

      stdout_io = IO::Memory.new
      stderr_io = IO::Memory.new
      Geode::CLI.run(["build", "-m", manifest_path], stdout_io, stderr_io).should eq(0)
      stderr_io.to_s.should be_empty

      File.file?(File.join(dir, "dist", "audio out", "unquoted", ".pre_ran")).should be_true
      File.file?(File.join(dir, "dist", "audio out", "unquoted", "my laser (v1).ogg")).should be_true
      File.file?(File.join(dir, "dist", "audio out", "quoted", ".pre_ran")).should be_true
      File.file?(File.join(dir, "dist", "audio out", "quoted", "my laser (v1).ogg")).should be_true

      Geode::CLI.run(["check", "-m", manifest_path], stdout_io, stderr_io).should eq(0)
    end
  end
end
