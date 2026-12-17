require "chime"
require "file_utils"
require "json"
require "strata"

module Geode
  module Providers
    # Generic external CLI/JSON provider allowing 2D, audio, or custom tools to plug into `geode`.
    class ExecCLI < Provider
      DEFAULT_GLOBS = ["**/*"]
      IMAGE_EXTS    = Set{".png", ".webp", ".jpg", ".jpeg", ".tga"}
      AUDIO_EXTS    = Set{".wav", ".wave", ".ogg", ".oga", ".flac", ".aiff", ".aif", ".aifc", ".mp3", ".m4a"}

      KNOWN_OPTIONS = Set{"output_ext", "cook_cmd", "command", "check_cmd", "category"}
      KNOWN_BUDGETS = StrataHelpers::SPRITE_BUDGETS | ChimeAudio::KNOWN_BUDGETS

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
        files = Helpers.collect_matching_files(source_path, DEFAULT_GLOBS, pipeline.match, pipeline.exclude, path_filter: ctx.path_filter)
        out_base = ctx.resolve_output(pipeline.output)

        files.map do |input_path|
          rel_path = File.file?(source_path) ? File.basename(input_path) : Helpers.relative_posix(input_path, source_path)
          unit_pipeline = pipeline.resolve_overrides_for(rel_path)
          out_ext = unit_pipeline.option_string("output_ext")
          rel_dir = File.dirname(rel_path)
          unit_out_dir = rel_dir == "." ? out_base : File.join(out_base, rel_dir)
          ext = File.extname(input_path)
          stem = File.basename(input_path, ext)
          out_name = out_ext ? "#{stem}#{out_ext}" : File.basename(input_path)
          out_path = File.expand_path(File.join(unit_out_dir, out_name))

          Core::WorkUnit.new(
            id: "#{pipeline.name}:#{rel_path}",
            pipeline: unit_pipeline,
            provider_name: name,
            inputs: [input_path],
            output_dir: File.expand_path(unit_out_dir),
            expected_outputs: [out_path],
            depends_on_pipelines: unit_pipeline.depends_on.dup,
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
        cook_cmd = unit.pipeline.option_string("cook_cmd") || unit.pipeline.option_string("command")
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
        out_path = unit.meta["output_path"]
        diagnostics = [] of Core::Diagnostic

        if check_cmd = unit.pipeline.option_string("check_cmd")
          vars = Helpers.hook_vars(unit, ctx)
          cmd = Helpers.expand_shell_template(check_cmd, vars)
          stdout_io = IO::Memory.new
          stderr_io = IO::Memory.new
          status = Process.run("sh", ["-c", cmd], output: stdout_io, error: stderr_io)

          raw_stdout = stdout_io.to_s.strip
          cmd_diags = parse_diagnostics_from_json(raw_stdout, unit, out_path)

          case status.exit_code
          when 0
            diagnostics.concat(cmd_diags)
          when 2
            if cmd_diags.empty?
              err = stderr_io.to_s.strip
              msg = err.empty? ? "External check failed with exit code 2" : err
              diagnostics << Core::Diagnostic.new(
                severity: Core::Severity::Error,
                provider: name,
                pipeline: unit.pipeline.name,
                path: out_path,
                rule: "exec.check_failed",
                message: msg
              )
            else
              diagnostics.concat(cmd_diags)
            end
          else
            err = stderr_io.to_s.strip
            detail = err.empty? ? "exit code #{status.exit_code}" : err
            raise ProviderError.new("exec check_cmd error for '#{unit.id}' (#{cmd}): #{detail}")
          end
        end

        if !unit.pipeline.budgets.empty? && File.file?(out_path)
          case effective_domain(unit.pipeline, out_path)
          when :sprite
            cfg = StrataHelpers.build_sprite_check_config(unit.pipeline, ctx)
            report = Strata::Checker.run([out_path], cfg)
            diagnostics.concat(StrataHelpers.map_checker_issues(report.issues, name, unit.pipeline.name))
          when :audio
            cfg = ChimeAudio.build_check_config(unit.pipeline, ctx)
            report = Chime::Checker.run([out_path], cfg)
            eff_strict = ctx.strict? || (unit.pipeline.budget_bool("strict") == true)
            report.issues.each do |issue|
              sev = if eff_strict && issue.severity.warning?
                      Core::Severity::Error
                    else
                      Core::Severity.parse(issue.severity.label)
                    end
              diagnostics << Core::Diagnostic.new(
                severity: sev,
                provider: name,
                pipeline: unit.pipeline.name,
                path: issue.path,
                rule: issue.rule,
                message: issue.message
              )
            end
          end
        end

        diagnostics
      rescue ex : Strata::Error | Luster::Error | Chime::Error
        raise ProviderError.new("exec check failed for '#{unit.id}': #{ex.message}")
      end

      def inspect(unit : Core::WorkUnit, ctx : Core::BuildContext) : Array(Core::AssetRecord)
        out_path = unit.meta["output_path"]
        return [] of Core::AssetRecord unless File.file?(out_path)

        domain = effective_domain(unit.pipeline, out_path)
        case domain
        when :sprite
          begin
            info = Strata.inspect_file(out_path)
            ram_bytes = StrataHelpers.estimate_2d_vram_bytes(out_path, info, ctx)
            return [
              Core::AssetRecord.new(
                path: out_path,
                logical_path: ctx.logical_path(out_path),
                provider: name,
                pipeline: unit.pipeline.name,
                category: unit.pipeline.option_string("category") || "sprite",
                disk_bytes: info.file_size,
                vram_bytes: ram_bytes,
                width: info.width,
                height: info.height,
                mip_levels: info.mip_levels,
                format: info.format.label,
                meta: {"has_alpha" => info.has_alpha?.to_s}
              ),
            ]
          rescue Strata::Error | Luster::Error
            # Fall back to generic file record when output cannot be parsed as a raster image.
          end
        when :audio
          begin
            info = Chime.inspect_file(out_path)
            stem = File.basename(out_path, File.extname(out_path)).downcase
            has_loop = !info.loop_region.nil? || stem.ends_with?("_loop")
            meta = {
              "sample_rate"       => info.sample_rate.to_s,
              "channels"          => info.channels.to_s,
              "bit_depth"         => info.bit_depth.to_s,
              "duration_sec"      => info.duration_sec.round(4).to_s,
              "decoded_ram_bytes" => info.decoded_ram_bytes.to_s,
              "has_loop"          => has_loop.to_s,
            }
            if br = info.bitrate_bps
              meta["bitrate_bps"] = br.to_s
            end
            return [
              Core::AssetRecord.new(
                path: out_path,
                logical_path: ctx.logical_path(out_path),
                provider: name,
                pipeline: unit.pipeline.name,
                category: unit.pipeline.option_string("category") || "audio",
                disk_bytes: info.file_size,
                format: info.format.label,
                audio_ram_bytes: info.decoded_ram_bytes,
                duration_sec: info.duration_sec.round(4),
                meta: meta
              ),
            ]
          rescue Chime::Error
            # Fall back to generic file record when output (e.g. .m4a or stub file) cannot be parsed by Chime.
          end
        end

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

      private def effective_domain(pipeline : Manifest::PipelineEntry, out_path : String) : Symbol?
        case pipeline.option_string("category").try(&.strip).try(&.downcase)
        when "sprite", "texture", "atlas" then return :sprite
        when "audio"                      then return :audio
        end

        ext = File.extname(out_path).downcase
        return :sprite if IMAGE_EXTS.includes?(ext)
        return :audio if AUDIO_EXTS.includes?(ext)
        nil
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
