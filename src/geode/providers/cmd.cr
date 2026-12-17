require "chime"
require "facet"
require "file_utils"
require "json"
require "luster"
require "strata"

module Geode
  module Providers
    # Declarative custom command provider (`cmd`) participating in the `geode` DAG and `.geode-cache/`.
    class Cmd < Provider
      DEFAULT_GLOBS = ["**/*"]
      IMAGE_EXTS    = Set{".png", ".webp", ".jpg", ".jpeg", ".tga", ".ktx2", ".dds", ".hdr"}
      AUDIO_EXTS    = Set{".wav", ".wave", ".ogg", ".oga", ".flac", ".aiff", ".aif", ".aifc", ".mp3", ".qoa", ".opus", ".m4a"}
      MODEL_EXTS    = Set{".glb", ".gltf"}

      KNOWN_OPTIONS = Set{
        "command",
        "cook_cmd",
        "inputs",
        "outputs",
        "cwd",
        "env",
        "check_cmd",
        "category",
        "output_ext",
        "per_file",
      }

      KNOWN_BUDGETS = StrataHelpers::SPRITE_BUDGETS | ChimeAudio::KNOWN_BUDGETS

      def known_option_keys : Set(String)?
        KNOWN_OPTIONS
      end

      def known_budget_keys : Set(String)?
        KNOWN_BUDGETS
      end

      def name : String
        "cmd"
      end

      def version : String
        Geode::VERSION
      end

      def discover(pipeline : Manifest::PipelineEntry, ctx : Core::BuildContext) : Array(Core::WorkUnit)
        validate_command!(pipeline)

        if pipeline.option_bool("per_file") == true
          return discover_per_file(pipeline, ctx)
        end

        out_dir = File.expand_path(ctx.resolve_output(pipeline.output))
        resolved_inputs = resolve_aggregate_inputs(pipeline, ctx)
        explicit_outputs, output_globs = resolve_aggregate_outputs(pipeline, out_dir, ctx)

        meta = {
          "mode"         => "aggregate",
          "output_globs" => output_globs.to_json,
        }
        if first_out = explicit_outputs.first?
          meta["output_path"] = first_out
        end

        [
          Core::WorkUnit.new(
            id: "#{pipeline.name}:cmd",
            pipeline: pipeline,
            provider_name: name,
            inputs: resolved_inputs,
            output_dir: out_dir,
            expected_outputs: explicit_outputs,
            depends_on_pipelines: pipeline.depends_on.dup,
            meta: meta
          ),
        ]
      end

      def fingerprint(unit : Core::WorkUnit, ctx : Core::BuildContext) : String
        cmd_str = resolve_command(unit.pipeline) || ""
        outputs = (unit.pipeline.option_string_array("outputs") || unit.pipeline.outputs || [] of String).join(",")
        cwd = unit.pipeline.option_string("cwd") || ""
        env_sig = canonical_env_signature(unit.pipeline)
        "cmd|cmd=#{cmd_str}|outputs=#{outputs}|cwd=#{cwd}|env=#{env_sig}|opts=#{Helpers.canonical_yaml_signature(unit.pipeline.options)}|profile=#{ctx.profile || ""}"
      end

      def cook(unit : Core::WorkUnit, ctx : Core::BuildContext) : Core::CookOutcome
        started = Time.instant
        raw_cmd = resolve_command(unit.pipeline)
        unless raw_cmd
          raise ConfigError.new("Pipeline '#{unit.pipeline.name}' uses provider 'cmd' without command (or options.command)")
        end

        Helpers.ensure_dir(unit.output_dir)
        unit.expected_outputs.each { |outp| Helpers.ensure_dir(File.dirname(outp)) }

        vars = build_template_vars(unit, ctx)
        list_vars = build_template_list_vars(unit)
        cmd = Helpers.expand_shell_template(raw_cmd, vars, raw_list_vars: list_vars)
        chdir = resolve_cwd(unit.pipeline, ctx)
        env_map = resolve_env(unit.pipeline)

        stdout_io = IO::Memory.new
        stderr_io = IO::Memory.new
        status = Process.run("sh", ["-c", cmd], chdir: chdir, env: env_map, output: stdout_io, error: stderr_io)
        unless status.success?
          err = stderr_io.to_s.strip
          out = stdout_io.to_s.strip
          detail = !err.empty? ? err : (out.empty? ? "exit code #{status.exit_code}" : out)
          raise ProviderError.new("cmd cook failed for '#{unit.id}' (#{cmd}): #{detail}")
        end

        warnings = [] of Core::Diagnostic
        stdout_outputs = [] of String
        raw_stdout = stdout_io.to_s.strip
        if !raw_stdout.empty? && raw_stdout.starts_with?('{')
          begin
            parsed = JSON.parse(raw_stdout)
            if diags = parsed["diagnostics"]?.try(&.as_a?)
              default_diag_path = unit.expected_outputs.first? || unit.output_dir
              diags.each { |diag| warnings << parse_json_diagnostic(diag, unit, default_diag_path) }
            end
            if outs = parsed["outputs"]?.try(&.as_a?)
              outs.each do |item|
                if str = item.as_s?
                  stdout_outputs << File.expand_path(str, chdir)
                end
              end
            end
          rescue JSON::ParseException
            # Ignore non-JSON stdout
          end
        end

        unit.expected_outputs.each do |expected|
          unless File.file?(expected)
            raise ProviderError.new("cmd cook for '#{unit.id}' succeeded but declared output is missing: #{expected}")
          end
        end

        produced_paths = collect_produced_outputs(unit, stdout_outputs)
        artifacts = produced_paths.map do |path|
          Helpers.build_artifact(path, name, unit.pipeline.name, ctx, kind: infer_artifact_kind(unit.pipeline, path))
        end

        elapsed = (Time.instant - started).total_milliseconds
        Core::CookOutcome.new(unit_id: unit.id, artifacts: artifacts, warnings: warnings, duration_ms: elapsed)
      end

      def check(unit : Core::WorkUnit, ctx : Core::BuildContext) : Array(Core::Diagnostic)
        diagnostics = [] of Core::Diagnostic
        out_paths = collect_produced_outputs(unit)
        default_path = out_paths.first? || unit.expected_outputs.first? || unit.output_dir

        if check_cmd = unit.pipeline.option_string("check_cmd")
          vars = build_template_vars(unit, ctx)
          list_vars = build_template_list_vars(unit)
          cmd = Helpers.expand_shell_template(check_cmd, vars, raw_list_vars: list_vars)
          chdir = resolve_cwd(unit.pipeline, ctx)
          env_map = resolve_env(unit.pipeline)
          stdout_io = IO::Memory.new
          stderr_io = IO::Memory.new
          status = Process.run("sh", ["-c", cmd], chdir: chdir, env: env_map, output: stdout_io, error: stderr_io)

          raw_stdout = stdout_io.to_s.strip
          cmd_diags = parse_diagnostics_from_json(raw_stdout, unit, default_path)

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
                path: default_path,
                rule: "cmd.check_failed",
                message: msg
              )
            else
              diagnostics.concat(cmd_diags)
            end
          else
            err = stderr_io.to_s.strip
            detail = err.empty? ? "exit code #{status.exit_code}" : err
            raise ProviderError.new("cmd check_cmd error for '#{unit.id}' (#{cmd}): #{detail}")
          end
        end

        unless unit.pipeline.budgets.empty?
          out_paths.each do |out_path|
            next unless File.file?(out_path)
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
        end

        diagnostics
      rescue ex : Strata::Error | Luster::Error | Chime::Error
        raise ProviderError.new("cmd check failed for '#{unit.id}': #{ex.message}")
      end

      def inspect(unit : Core::WorkUnit, ctx : Core::BuildContext) : Array(Core::AssetRecord)
        collect_produced_outputs(unit).compact_map do |out_path|
          next unless File.file?(out_path)
          inspect_single_output(out_path, unit, ctx)
        end
      end

      private def discover_per_file(pipeline : Manifest::PipelineEntry, ctx : Core::BuildContext) : Array(Core::WorkUnit)
        source_path = ctx.resolve_pipeline_source(pipeline)
        files = Helpers.collect_matching_files(
          source_path,
          DEFAULT_GLOBS,
          pipeline.match,
          pipeline.exclude,
          path_filter: ctx.path_filter
        )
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
              "mode"        => "per_file",
              "output_path" => out_path,
              "rel_path"    => rel_path,
              "stem"        => stem,
              "ext"         => ext,
            }
          )
        end
      end

      private def validate_command!(pipeline : Manifest::PipelineEntry) : Nil
        return if resolve_command(pipeline)
        raise ConfigError.new("Pipeline '#{pipeline.name}' uses provider 'cmd' without command (or options.command)")
      end

      private def resolve_command(pipeline : Manifest::PipelineEntry) : String?
        raw = pipeline.option_string("command") || pipeline.option_string("cook_cmd") || pipeline.command
        return unless raw
        stripped = raw.strip
        stripped.empty? ? nil : raw
      end

      private def resolve_aggregate_inputs(pipeline : Manifest::PipelineEntry, ctx : Core::BuildContext) : Array(String)
        raw_inputs = pipeline.option_string_array("inputs") || pipeline.inputs
        if raw_inputs.nil?
          return [] of String if pipeline.source == "."
          source_path = ctx.resolve_pipeline_source(pipeline)
          return Helpers.collect_matching_files(source_path, DEFAULT_GLOBS, pipeline.match, pipeline.exclude)
        end

        collected = Set(String).new
        source_dir = pipeline.source == "." ? nil : ctx.resolve_pipeline_source(pipeline)

        raw_inputs.each do |pattern|
          if glob_pattern?(pattern)
            matches = expand_input_glob(pattern, source_dir, ctx)
            matches.each { |match_path| collected << File.expand_path(match_path) if File.file?(match_path) }
          else
            resolved = resolve_input_literal(pattern, source_dir, ctx)
            unless File.exists?(resolved)
              raise ProviderError.new("cmd input path not found for '#{pipeline.name}': #{pattern} (#{resolved})")
            end
            if File.directory?(resolved)
              Helpers.collect_matching_files(resolved, DEFAULT_GLOBS, pipeline.match, pipeline.exclude).each do |file_path|
                collected << File.expand_path(file_path)
              end
            elsif File.file?(resolved)
              collected << File.expand_path(resolved)
            end
          end
        end

        if ex = pipeline.exclude
          base = source_dir || ctx.base_dir
          collected.reject! do |file_path|
            rel = Helpers.relative_posix(file_path, base)
            ex.any? { |pat| Core::Units.glob_match?(pat, rel) }
          end
        end

        collected.to_a.sort!
      end

      private def expand_input_glob(pattern : String, source_dir : String?, ctx : Core::BuildContext) : Array(String)
        full_pat = if pattern.starts_with?("res://")
                     File.join(ctx.res_root, pattern.lchop("res://"))
                   elsif pattern.starts_with?("cache://")
                     File.join(ctx.cache_dir, pattern.lchop("cache://"))
                   elsif Path[pattern].absolute?
                     pattern
                   elsif source_dir && Dir.exists?(source_dir) && !Dir.glob(File.join(source_dir, pattern)).empty?
                     File.join(source_dir, pattern)
                   else
                     base_pat = File.join(ctx.base_dir, pattern)
                     src_pat = File.join(ctx.source_root, pattern)
                     !Dir.glob(base_pat).empty? ? base_pat : src_pat
                   end
        Dir.glob(full_pat).select { |path| File.file?(path) }
      end

      private def resolve_input_literal(raw : String, source_dir : String?, ctx : Core::BuildContext) : String
        return File.expand_path(raw.lchop("res://"), ctx.res_root) if raw.starts_with?("res://")
        return File.expand_path(raw.lchop("cache://"), ctx.cache_dir) if raw.starts_with?("cache://")
        return File.expand_path(raw) if Path[raw].absolute?

        candidates = [] of String
        if sd = source_dir
          candidates << File.expand_path(raw, sd)
        end
        candidates << File.expand_path(raw, ctx.base_dir)
        candidates << File.expand_path(raw, ctx.source_root)
        candidates.find { |cand| File.exists?(cand) } || candidates.first
      end

      private def resolve_aggregate_outputs(
        pipeline : Manifest::PipelineEntry,
        out_dir : String,
        ctx : Core::BuildContext,
      ) : {Array(String), Array(String)}
        raw_outputs = pipeline.option_string_array("outputs") || pipeline.outputs
        return {[] of String, [] of String} unless raw_outputs

        explicit = [] of String
        globs = [] of String
        raw_outputs.each do |raw|
          if glob_pattern?(raw)
            globs << resolve_output_glob_pattern(raw, out_dir, ctx)
          else
            explicit << File.expand_path(resolve_output_path(raw, out_dir, ctx))
          end
        end
        {explicit.uniq!, globs.uniq!}
      end

      private def resolve_output_path(raw : String, out_dir : String, ctx : Core::BuildContext) : String
        return File.expand_path(raw.lchop("res://"), ctx.res_root) if raw.starts_with?("res://")
        return File.expand_path(raw.lchop("cache://"), ctx.cache_dir) if raw.starts_with?("cache://")
        return File.expand_path(raw) if Path[raw].absolute?
        File.expand_path(raw, out_dir)
      end

      private def resolve_output_glob_pattern(raw : String, out_dir : String, ctx : Core::BuildContext) : String
        return File.join(ctx.res_root, raw.lchop("res://")) if raw.starts_with?("res://")
        return File.join(ctx.cache_dir, raw.lchop("cache://")) if raw.starts_with?("cache://")
        return raw if Path[raw].absolute?
        File.join(out_dir, raw)
      end

      private def collect_produced_outputs(unit : Core::WorkUnit, extra : Array(String) = [] of String) : Array(String)
        found = Set(String).new
        unit.expected_outputs.each { |path| found << File.expand_path(path) if File.file?(path) }
        extra.each { |path| found << File.expand_path(path) if File.file?(path) }

        if globs_json = unit.meta["output_globs"]?
          begin
            globs = Array(String).from_json(globs_json)
            globs.each do |pat|
              Dir.glob(pat).each { |path| found << File.expand_path(path) if File.file?(path) }
            end
          rescue JSON::ParseException
            # Ignore malformed metadata
          end
        end

        found.to_a.sort!
      end

      private def build_template_vars(unit : Core::WorkUnit, ctx : Core::BuildContext) : Hash(String, String)
        vars = Helpers.hook_vars(unit, ctx)
        vars["source_dir"] = ctx.resolve_pipeline_source(unit.pipeline)
        vars["base_dir"] = ctx.base_dir
        vars["cache_dir"] = ctx.cache_dir
        vars["pipeline"] = unit.pipeline.name
        vars
      end

      private def build_template_list_vars(unit : Core::WorkUnit) : Hash(String, Array(String))
        {
          "inputs"  => unit.inputs,
          "outputs" => unit.expected_outputs,
        }
      end

      private def resolve_cwd(pipeline : Manifest::PipelineEntry, ctx : Core::BuildContext) : String
        if cwd = pipeline.option_string("cwd")
          File.expand_path(cwd, ctx.base_dir)
        else
          ctx.base_dir
        end
      end

      private def resolve_env(pipeline : Manifest::PipelineEntry) : Hash(String, String)?
        val = pipeline.options["env"]?
        return unless val
        raw = val.raw
        return unless raw.is_a?(Hash)
        env = {} of String => String
        raw.each do |k, v|
          ks = k.raw.nil? ? next : k.raw.to_s
          env[ks] = v.raw.nil? ? "" : v.raw.to_s
        end
        env.empty? ? nil : env
      end

      private def canonical_env_signature(pipeline : Manifest::PipelineEntry) : String
        env = resolve_env(pipeline)
        return "" unless env
        env.keys.sort!.map { |k| "#{k}=#{env[k]}" }.join(";")
      end

      private def glob_pattern?(str : String) : Bool
        str.includes?('*') || str.includes?('?')
      end

      private def effective_domain(pipeline : Manifest::PipelineEntry, out_path : String) : Symbol?
        case pipeline.option_string("category").try(&.strip).try(&.downcase)
        when "sprite", "texture", "atlas" then return :sprite
        when "audio"                      then return :audio
        when "3d", "mesh", "model"        then return :model
        end

        ext = File.extname(out_path).downcase
        return :sprite if IMAGE_EXTS.includes?(ext)
        return :audio if AUDIO_EXTS.includes?(ext)
        return :model if MODEL_EXTS.includes?(ext)
        nil
      end

      private def infer_artifact_kind(pipeline : Manifest::PipelineEntry, out_path : String) : String
        case effective_domain(pipeline, out_path)
        when :sprite then "texture"
        when :audio  then "audio"
        when :model  then "mesh"
        else              pipeline.option_string("category") || "custom"
        end
      end

      private def inspect_single_output(out_path : String, unit : Core::WorkUnit, ctx : Core::BuildContext) : Core::AssetRecord
        domain = effective_domain(unit.pipeline, out_path)
        case domain
        when :model
          begin
            report = Facet.inspect(out_path)
            vram_fmt_str = ctx.manifest.budgets.try(&.vram_format) || "bc7"
            vram_fmt = Luster::VramFormat.parse(vram_fmt_str)
            vram_bytes = report.image_summaries.sum do |img|
              if (w = img.width) && (h = img.height) && w > 0 && h > 0
                Luster::VramEstimate.from_dimensions(w, h, true).bytes_for(vram_fmt)
              elsif est = img.estimated_vram_bytes
                est
              else
                0_i64
              end
            end
            return Core::AssetRecord.new(
              path: out_path,
              logical_path: ctx.logical_path(out_path),
              provider: name,
              pipeline: unit.pipeline.name,
              category: unit.pipeline.option_string("category") || "3d",
              disk_bytes: report.file_size,
              vram_bytes: vram_bytes,
              triangles: report.triangles,
              draw_calls: report.draw_calls,
              format: report.format
            )
          rescue Facet::Error | Luster::Error
            # Fallback to generic file telemetry
          end
        when :sprite
          begin
            info = ctx.inspect_image(out_path)
            vram_fmt_str = ctx.manifest.budgets.try(&.vram_format) || "bc7"
            vram_fmt = Luster::VramFormat.parse(vram_fmt_str)
            vram_bytes = Luster::VramEstimate.from_dimensions(
              info.width,
              info.height,
              true,
              info.face_count,
              mip_levels: info.mip_levels > 1 ? info.mip_levels : nil
            ).bytes_for(vram_fmt)
            return Core::AssetRecord.new(
              path: out_path,
              logical_path: ctx.logical_path(out_path),
              provider: name,
              pipeline: unit.pipeline.name,
              category: unit.pipeline.option_string("category") || "texture",
              disk_bytes: info.file_size,
              vram_bytes: vram_bytes,
              width: info.width,
              height: info.height,
              mip_levels: info.mip_levels,
              format: info.format.label
            )
          rescue Luster::Error | Strata::Error
            # Fallback to generic file telemetry
          end
        when :audio
          begin
            info = ctx.inspect_audio(out_path)
            return Core::AssetRecord.new(
              path: out_path,
              logical_path: ctx.logical_path(out_path),
              provider: name,
              pipeline: unit.pipeline.name,
              category: unit.pipeline.option_string("category") || "audio",
              disk_bytes: info.file_size,
              format: info.format.label,
              audio_ram_bytes: info.decoded_ram_bytes,
              duration_sec: info.duration_sec.round(4)
            )
          rescue Chime::Error
            # Fallback to generic file telemetry
          end
        end

        Core::AssetRecord.new(
          path: out_path,
          logical_path: ctx.logical_path(out_path),
          provider: name,
          pipeline: unit.pipeline.name,
          category: unit.pipeline.option_string("category") || "custom",
          disk_bytes: File.size(out_path).to_i64,
          format: File.extname(out_path).lstrip('.').downcase
        )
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
        sev = Core::Severity.parse(diag["severity"]?.try(&.as_s?) || "warning")
        path = diag["path"]?.try(&.as_s?).try { |raw_path| File.expand_path(raw_path) } || default_path
        rule = diag["rule"]?.try(&.as_s?) || "cmd.diagnostic"
        msg = diag["message"]?.try(&.as_s?) || "Diagnostic reported by cmd provider"
        Core::Diagnostic.new(
          severity: sev,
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
