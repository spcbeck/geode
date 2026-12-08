require "chime"

module Geode
  module Providers
    # Emits Godot 4 `AudioStreamRandomizer` `.tres` resources from grouped audio variations.
    class ChimeRandomizer < Provider
      DEFAULT_GLOBS = ["**/*.ogg", "**/*.oga", "**/*.wav", "**/*.wave", "**/*.mp3"]

      KNOWN_OPTIONS = Set{
        "playback_mode",
        "random_pitch",
        "random_volume_offset_db",
        "streams_weight",
        "min_group_size",
      }

      KNOWN_BUDGETS = Set(String).new

      def known_option_keys : Set(String)?
        KNOWN_OPTIONS
      end

      def known_budget_keys : Set(String)?
        KNOWN_BUDGETS
      end

      def name : String
        "chime.randomizer"
      end

      def version : String
        Chime::VERSION
      end

      def discover(pipeline : Manifest::PipelineEntry, ctx : Core::BuildContext) : Array(Core::WorkUnit)
        files = resolve_stream_files(pipeline, ctx)
        return [] of Core::WorkUnit if files.empty?

        min_group = pipeline.option_int("min_group_size") || 2
        groups = Chime::Godot::RandomizerEmitter.detect_groups(files, min_group_size: min_group)
        out_dir = File.expand_path(ctx.resolve_output(pipeline.output))

        groups.map do |prefix, paths|
          tres_path = File.expand_path(File.join(out_dir, "#{prefix}.tres"))
          Core::WorkUnit.new(
            id: "#{pipeline.name}:#{prefix}",
            pipeline: pipeline,
            provider_name: name,
            inputs: paths,
            output_dir: out_dir,
            expected_outputs: [tres_path],
            depends_on_pipelines: pipeline.depends_on.dup,
            meta: {"prefix" => prefix, "output_path" => tres_path}
          )
        end
      rescue ex : Chime::Error
        raise ProviderError.new("chime.randomizer discover failed for '#{pipeline.name}': #{ex.message}")
      end

      def fingerprint(unit : Core::WorkUnit, ctx : Core::BuildContext) : String
        "chime.randomizer|#{Helpers.canonical_yaml_signature(unit.pipeline.options)}"
      end

      def cook(unit : Core::WorkUnit, ctx : Core::BuildContext) : Core::CookOutcome
        started = Time.instant
        out_path = unit.meta["output_path"]
        opts = build_randomizer_options(unit.pipeline)

        Chime::Godot::RandomizerEmitter.write(out_path, unit.inputs, ctx.res_root, opts)
        artifact = Helpers.build_artifact(out_path, name, unit.pipeline.name, ctx, kind: "godot_resource")

        elapsed = (Time.instant - started).total_milliseconds
        Core::CookOutcome.new(unit_id: unit.id, artifacts: [artifact], duration_ms: elapsed)
      rescue ex : Chime::Error
        raise ProviderError.new("chime.randomizer cook failed for '#{unit.id}': #{ex.message}")
      end

      def check(unit : Core::WorkUnit, ctx : Core::BuildContext) : Array(Core::Diagnostic)
        out_path = unit.meta["output_path"]
        return [] of Core::Diagnostic unless File.file?(out_path)

        diags = [] of Core::Diagnostic
        referenced = [] of String
        File.read(out_path).scan(/path="(res:\/\/[^"]+)"/) do |match|
          referenced << match[1]
        end

        if referenced.empty?
          unit.inputs.each do |stream_path|
            unless File.file?(stream_path)
              diags << Core::Diagnostic.new(
                severity: Core::Severity::Error,
                provider: name,
                pipeline: unit.pipeline.name,
                path: out_path,
                rule: "chime.randomizer.missing_stream",
                message: "AudioStreamRandomizer '#{out_path}' references missing stream '#{stream_path}'"
              )
            end
          end
        else
          referenced.each do |res_uri|
            rel = res_uri.lchop("res://")
            disk_path = File.expand_path(rel, ctx.res_root)
            unless File.file?(disk_path)
              diags << Core::Diagnostic.new(
                severity: Core::Severity::Error,
                provider: name,
                pipeline: unit.pipeline.name,
                path: out_path,
                rule: "chime.randomizer.missing_stream",
                message: "AudioStreamRandomizer '#{out_path}' references missing stream '#{res_uri}'"
              )
            end
          end
        end
        diags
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
            category: "audio_resource",
            disk_bytes: File.size(out_path).to_i64,
            format: "tres",
            meta: {
              "prefix"       => unit.meta["prefix"]? || "",
              "stream_count" => unit.inputs.size.to_s,
            }
          ),
        ]
      end

      private def resolve_stream_files(pipeline : Manifest::PipelineEntry, ctx : Core::BuildContext) : Array(String)
        cand = ctx.resolve_pipeline_source(pipeline)
        if File.exists?(cand)
          return Helpers.collect_matching_files(cand, DEFAULT_GLOBS, pipeline.match, pipeline.exclude)
        end

        out_cand = ctx.resolve_output(pipeline.source)
        unless pipeline.depends_on.empty?
          target_dir = File.expand_path(out_cand)
          predicted = [] of String
          ctx.manifest.pipelines.each do |dep|
            next unless pipeline.depends_on.includes?(dep.name) && dep.provider == "chime.audio"
            dep_src = ctx.resolve_pipeline_source(dep)
            next unless File.exists?(dep_src)
            dep_out = File.expand_path(ctx.resolve_output(dep.output))
            dep_fmt = Chime::Format.parse(dep.option_string("format") || "ogg")
            raw_files = Helpers.collect_matching_files(dep_src, ChimeAudio::DEFAULT_GLOBS, dep.match, dep.exclude)

            raw_files.each do |raw_path|
              rel_path = File.file?(dep_src) ? File.basename(raw_path) : Helpers.relative_posix(raw_path, dep_src)
              rel_dir = File.dirname(rel_path)
              unit_out_dir = rel_dir == "." ? dep_out : File.join(dep_out, rel_dir)
              stem = File.basename(raw_path, File.extname(raw_path))
              cooked_path = File.expand_path(File.join(unit_out_dir, "#{stem}#{dep_fmt.extension}"))
              if cooked_path == target_dir || cooked_path.starts_with?(target_dir + File::SEPARATOR)
                predicted << cooked_path
              end
            end
          end

          unless predicted.empty?
            predicted = Helpers.filter_files_by_globs(predicted, target_dir, DEFAULT_GLOBS, pipeline.match, pipeline.exclude)
            return predicted.uniq!.sort!
          end
        end

        raise ProviderError.new("Source path does not exist: #{cand}")
      end

      private def build_randomizer_options(pipeline : Manifest::PipelineEntry) : Chime::Godot::RandomizerEmitter::Options
        mode_str = pipeline.option_string("playback_mode")
        mode = mode_str ? Chime::Godot::RandomizerEmitter::PlaybackMode.parse(mode_str) : Chime::Godot::RandomizerEmitter::PlaybackMode::RandomNoRepeats
        pitch = pipeline.option_float("random_pitch") || 1.1
        vol_db = pipeline.option_float("random_volume_offset_db") || 0.0
        weight = pipeline.option_float("streams_weight") || 1.0
        min_group = pipeline.option_int("min_group_size") || 2

        Chime::Godot::RandomizerEmitter::Options.new(
          playback_mode: mode,
          random_pitch: pitch,
          random_volume_offset_db: vol_db,
          streams_weight: weight,
          min_group_size: min_group
        )
      end
    end
  end
end
