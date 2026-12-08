require "file_utils"
require "json"

module Geode
  module Providers
    # Generic external CLI/JSON provider allowing 2D, audio, or custom tools to plug into `geode`.
    class ExecCLI < Provider
      DEFAULT_GLOBS = ["**/*"]

      KNOWN_OPTIONS = Set{"output_ext", "cook_cmd", "check_cmd", "category"}
      KNOWN_BUDGETS = Set(String).new

      def known_option_keys : Set(String)?
        KNOWN_OPTIONS
      end

      def known_budget_keys : Set(String)?
        KNOWN_BUDGETS
      end

      def name : String
        "exec"
      end

      def version : String
        Geode::VERSION
      end

      def discover(pipeline : Manifest::PipelineEntry, ctx : Core::BuildContext) : Array(Core::WorkUnit)
        source_path = ctx.resolve_pipeline_source(pipeline)
        files = Helpers.collect_matching_files(source_path, DEFAULT_GLOBS, pipeline.match, pipeline.exclude)
        out_base = ctx.resolve_output(pipeline.output)
        out_ext = pipeline.option_string("output_ext")

        files.map do |input_path|
          rel_path = File.file?(source_path) ? File.basename(input_path) : Helpers.relative_posix(input_path, source_path)
          rel_dir = File.dirname(rel_path)
          unit_out_dir = rel_dir == "." ? out_base : File.join(out_base, rel_dir)
          ext = File.extname(input_path)
          stem = File.basename(input_path, ext)
          out_name = out_ext ? "#{stem}#{out_ext}" : File.basename(input_path)
          out_path = File.expand_path(File.join(unit_out_dir, out_name))

          Core::WorkUnit.new(
            id: "#{pipeline.name}:#{rel_path}",
            pipeline: pipeline,
            provider_name: name,
            inputs: [input_path],
            output_dir: File.expand_path(unit_out_dir),
            expected_outputs: [out_path],
            depends_on_pipelines: pipeline.depends_on.dup,
            meta: {
              "output_path" => out_path,
              "rel_path"    => rel_path,
              "stem"        => stem,
              "ext"         => ext,
            }
          )
        end
      end

      def fingerprint(unit : Core::WorkUnit, ctx : Core::BuildContext) : String
        "exec|#{Helpers.canonical_yaml_signature(unit.pipeline.options)}|profile=#{ctx.profile || ""}"
      end

      def cook(unit : Core::WorkUnit, ctx : Core::BuildContext) : Core::CookOutcome
        started = Time.instant
        cook_cmd = unit.pipeline.option_string("cook_cmd")
        unless cook_cmd
          raise ConfigError.new("Pipeline '#{unit.pipeline.name}' uses provider 'exec' without options.cook_cmd")
        end

        Helpers.ensure_dir(unit.output_dir)
        vars = Helpers.hook_vars(unit, ctx)
        cmd = Helpers.expand_shell_template(cook_cmd, vars)

        stdout_io = IO::Memory.new
        stderr_io = IO::Memory.new
        status = Process.run("sh", ["-c", cmd], output: stdout_io, error: stderr_io)
        unless status.success?
          err = stderr_io.to_s.strip
          detail = err.empty? ? "exit code #{status.exit_code}" : err
          raise ProviderError.new("exec cook failed for '#{unit.id}' (#{cmd}): #{detail}")
        end

        out_path = unit.meta["output_path"]
        output_paths = [] of String
        warnings = [] of Core::Diagnostic

        raw_stdout = stdout_io.to_s.strip
        if !raw_stdout.empty? && raw_stdout.starts_with?('{')
          begin
            parsed = JSON.parse(raw_stdout)
            if diags = parsed["diagnostics"]?.try(&.as_a?)
              diags.each do |diag|
                warnings << parse_json_diagnostic(diag, unit, out_path)
              end
            end
            if outs = parsed["outputs"]?.try(&.as_a?)
              outs.each do |item|
                if str = item.as_s?
                  output_paths << File.expand_path(str)
                end
              end
            end
          rescue JSON::ParseException
            # Non-JSON stdout is ignored safely when the command succeeds.
          end
        end

        if output_paths.empty? && File.file?(out_path)
          output_paths << out_path
        end

        artifacts = output_paths.select { |path| File.file?(path) }.map do |path|
          Helpers.build_artifact(path, name, unit.pipeline.name, ctx, kind: "custom")
        end

        elapsed = (Time.instant - started).total_milliseconds
        Core::CookOutcome.new(unit_id: unit.id, artifacts: artifacts, warnings: warnings, duration_ms: elapsed)
      end

      def check(unit : Core::WorkUnit, ctx : Core::BuildContext) : Array(Core::Diagnostic)
        check_cmd = unit.pipeline.option_string("check_cmd")
        return [] of Core::Diagnostic unless check_cmd

        vars = Helpers.hook_vars(unit, ctx)
        cmd = Helpers.expand_shell_template(check_cmd, vars)
        stdout_io = IO::Memory.new
        stderr_io = IO::Memory.new
        status = Process.run("sh", ["-c", cmd], output: stdout_io, error: stderr_io)

        out_path = unit.meta["output_path"]
        raw_stdout = stdout_io.to_s.strip
        diagnostics = parse_diagnostics_from_json(raw_stdout, unit, out_path)

        case status.exit_code
        when 0
          diagnostics
        when 2
          if diagnostics.empty?
            err = stderr_io.to_s.strip
            msg = err.empty? ? "External check failed with exit code 2" : err
            [
              Core::Diagnostic.new(
                severity: Core::Severity::Error,
                provider: name,
                pipeline: unit.pipeline.name,
                path: out_path,
                rule: "exec.check_failed",
                message: msg
              ),
            ]
          else
            diagnostics
          end
        else
          err = stderr_io.to_s.strip
          detail = err.empty? ? "exit code #{status.exit_code}" : err
          raise ProviderError.new("exec check_cmd error for '#{unit.id}' (#{cmd}): #{detail}")
        end
      end

      def inspect(unit : Core::WorkUnit, ctx : Core::BuildContext) : Array(Core::AssetRecord)
        out_path = unit.meta["output_path"]
        return [] of Core::AssetRecord unless File.file?(out_path)

        [
          Core::AssetRecord.new(
            path: out_path,
            logical_path: ctx.logical_path(out_path),
            provider: name,
            pipeline: unit.pipeline.name,
            category: unit.pipeline.option_string("category") || "custom",
            disk_bytes: File.size(out_path).to_i64,
            format: File.extname(out_path).lstrip('.').downcase
          ),
        ]
      end

      private def parse_diagnostics_from_json(
        raw : String,
        unit : Core::WorkUnit,
        default_path : String,
      ) : Array(Core::Diagnostic)
        return [] of Core::Diagnostic if raw.empty? || !raw.starts_with?('{')
        parsed = JSON.parse(raw)
        diags = parsed["diagnostics"]?.try(&.as_a?)
        return [] of Core::Diagnostic unless diags
        diags.map { |diag| parse_json_diagnostic(diag, unit, default_path) }
      rescue JSON::ParseException
        [] of Core::Diagnostic
      end

      private def parse_json_diagnostic(
        diag : JSON::Any,
        unit : Core::WorkUnit,
        default_path : String,
      ) : Core::Diagnostic
        sev_str = diag["severity"]?.try(&.as_s?) || "warning"
        path = diag["path"]?.try(&.as_s?) || default_path
        rule = diag["rule"]?.try(&.as_s?) || "exec.diagnostic"
        msg = diag["message"]?.try(&.as_s?) || "External tool diagnostic"
        Core::Diagnostic.new(
          severity: Core::Severity.parse(sev_str),
          provider: name,
          pipeline: unit.pipeline.name,
          path: path,
          rule: rule,
          message: msg
        )
      end
    end
  end
end
