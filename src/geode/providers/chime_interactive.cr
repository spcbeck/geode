require "chime"

module Geode
  module Providers
    # Emits Godot 4 `AudioStreamInteractive` `.tres` resources from YAML/JSON clip and transition manifests.
    class ChimeInteractive < Provider
      DEFAULT_GLOBS = ["**/*.interactive.yml", "**/*.interactive.yaml"]

      KNOWN_OPTIONS = Set{
        "output_suffix",
      }

      KNOWN_BUDGETS = Set{
        "min_clips",
        "max_clips",
        "require_transitions",
        "require_beat_sync_bpm",
        "strict",
      }

      def known_option_keys : Set(String)?
        KNOWN_OPTIONS
      end

      def known_budget_keys : Set(String)?
        KNOWN_BUDGETS
      end

      def name : String
        "chime.interactive"
      end

      def version : String
        Chime::VERSION
      end

      def discover(pipeline : Manifest::PipelineEntry, ctx : Core::BuildContext) : Array(Core::WorkUnit)
        source_path = ctx.resolve_pipeline_source(pipeline)
        files = Helpers.collect_matching_files(source_path, DEFAULT_GLOBS, pipeline.match, pipeline.exclude)
        out_base = File.expand_path(ctx.resolve_output(pipeline.output))
        out_suffix = pipeline.option_string("output_suffix") || ""

        files.map do |manifest_path|
          rel_path = File.file?(source_path) ? File.basename(manifest_path) : Helpers.relative_posix(manifest_path, source_path)
          rel_dir = File.dirname(rel_path)
          unit_out_dir = rel_dir == "." ? out_base : File.expand_path(File.join(out_base, rel_dir))
          stem = strip_interactive_suffix(File.basename(manifest_path))
          tres_path = File.expand_path(File.join(unit_out_dir, "#{stem}#{out_suffix}.tres"))

          refs = Chime::Godot::InteractiveEmitter.resolve_referenced_streams(manifest_path, ctx.res_root)
          unit_inputs = [manifest_path]
          refs.each do |ref_path|
            unit_inputs << ref_path if File.file?(ref_path) && !unit_inputs.includes?(ref_path)
          end

          Core::WorkUnit.new(
            id: "#{pipeline.name}:#{rel_path}",
            pipeline: pipeline,
            provider_name: name,
            inputs: unit_inputs,
            output_dir: unit_out_dir,
            expected_outputs: [tres_path],
            depends_on_pipelines: pipeline.depends_on.dup,
            meta: {"output_path" => tres_path, "manifest_path" => manifest_path}
          )
        end
      rescue ex : Chime::Error
        raise ProviderError.new("chime.interactive discover failed for '#{pipeline.name}': #{ex.message}")
      end

      def fingerprint(unit : Core::WorkUnit, ctx : Core::BuildContext) : String
        "chime.interactive|#{Helpers.canonical_yaml_signature(unit.pipeline.options)}"
      end

      def cook(unit : Core::WorkUnit, ctx : Core::BuildContext) : Core::CookOutcome
        started = Time.instant
        manifest_path = unit.meta["manifest_path"]
        out_path = unit.meta["output_path"]

        Chime::Godot::InteractiveEmitter.emit_from_manifest(
          manifest_path,
          res_root_override: ctx.res_root,
          output_override: out_path
        )
        artifact = Helpers.build_artifact(out_path, name, unit.pipeline.name, ctx, kind: "godot_resource")

        elapsed = (Time.instant - started).total_milliseconds
        Core::CookOutcome.new(unit_id: unit.id, artifacts: [artifact], duration_ms: elapsed)
      rescue ex : Chime::Error
        raise ProviderError.new("chime.interactive cook failed for '#{unit.id}': #{ex.message}")
      end

      def check(unit : Core::WorkUnit, ctx : Core::BuildContext) : Array(Core::Diagnostic)
        out_path = unit.meta["output_path"]
        manifest_path = unit.meta["manifest_path"]
        return [] of Core::Diagnostic unless File.file?(out_path)

        diags = [] of Core::Diagnostic
        File.read(out_path).scan(/path="(res:\/\/[^"]+)"/) do |match|
          res_uri = match[1]
          rel = res_uri.lchop("res://")
          disk_path = File.expand_path(rel, ctx.res_root)
          unless File.file?(disk_path)
            diags << Core::Diagnostic.new(
              severity: Core::Severity::Error,
              provider: name,
              pipeline: unit.pipeline.name,
              path: out_path,
              rule: "chime.interactive.missing_stream",
              message: "AudioStreamInteractive '#{out_path}' references missing stream '#{res_uri}'"
            )
          end
        end

        clip_count, transition_count = Chime::Godot::InteractiveEmitter.inspect_manifest(manifest_path)

        if min_c = unit.pipeline.budget_int("min_clips")
          if clip_count < min_c
            diags << Core::Diagnostic.new(
              severity: Core::Severity::Error,
              provider: name,
              pipeline: unit.pipeline.name,
              path: out_path,
              rule: "chime.interactive.min_clips",
              message: "AudioStreamInteractive '#{out_path}' has #{clip_count} clip(s), below min_clips #{min_c}"
            )
          end
        end

        if max_c = unit.pipeline.budget_int("max_clips")
          if clip_count > max_c
            diags << Core::Diagnostic.new(
              severity: Core::Severity::Error,
              provider: name,
              pipeline: unit.pipeline.name,
              path: out_path,
              rule: "chime.interactive.max_clips",
              message: "AudioStreamInteractive '#{out_path}' has #{clip_count} clip(s), exceeds max_clips #{max_c}"
            )
          end
        end

        if unit.pipeline.budget_bool("require_transitions") == true && transition_count == 0
          diags << Core::Diagnostic.new(
            severity: Core::Severity::Error,
            provider: name,
            pipeline: unit.pipeline.name,
            path: out_path,
            rule: "chime.interactive.require_transitions",
            message: "AudioStreamInteractive '#{out_path}' defines 0 transitions (require_transitions=true)"
          )
        end

        eff_strict = ctx.strict? || (unit.pipeline.budget_bool("strict") == true)
        require_bpm = unit.pipeline.budget_bool("require_beat_sync_bpm") == true
        Chime::Godot::InteractiveEmitter.audit_manifest(manifest_path, res_root_override: ctx.res_root).each do |issue|
          next if issue.rule == "chime.interactive.missing_stream"
          sev = if issue.severity.error? && (issue.rule.in?("chime.interactive.missing_bpm", "chime.interactive.invalid_bar_beats", "chime.interactive.import_bpm_mismatch"))
                  (eff_strict || require_bpm) ? Core::Severity::Error : Core::Severity::Warning
                elsif eff_strict && issue.severity.warning?
                  Core::Severity::Error
                else
                  Core::Severity.parse(issue.severity.label)
                end
          diags << Core::Diagnostic.new(
            severity: sev,
            provider: name,
            pipeline: unit.pipeline.name,
            path: issue.path,
            rule: issue.rule,
            message: issue.message
          )
        end

        diags
      rescue ex : Chime::Error
        raise ProviderError.new("chime.interactive check failed for '#{unit.id}': #{ex.message}")
      end

      def inspect(unit : Core::WorkUnit, ctx : Core::BuildContext) : Array(Core::AssetRecord)
        out_path = unit.meta["output_path"]
        manifest_path = unit.meta["manifest_path"]
        return [] of Core::AssetRecord unless File.file?(out_path)

        clip_count, transition_count = Chime::Godot::InteractiveEmitter.inspect_manifest(manifest_path)
        [
          Core::AssetRecord.new(
            path: out_path,
            logical_path: ctx.logical_path(out_path),
            provider: name,
            pipeline: unit.pipeline.name,
            category: "audio_resource",
            disk_bytes: File.size(out_path).to_i64,
            format: "tres",
            meta: {
              "clips"       => clip_count.to_s,
              "transitions" => transition_count.to_s,
            }
          ),
        ]
      rescue ex : Chime::Error
        raise ProviderError.new("chime.interactive inspect failed for '#{unit.id}': #{ex.message}")
      end

      private def strip_interactive_suffix(filename : String) : String
        lower = filename.downcase
        {".interactive.yml", ".interactive.yaml"}.each do |suffix|
          return filename[0...(-suffix.size)] if lower.ends_with?(suffix)
        end
        File.basename(filename, File.extname(filename))
      end
    end
  end
end
