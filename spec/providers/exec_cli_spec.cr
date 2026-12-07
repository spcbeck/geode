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
end
