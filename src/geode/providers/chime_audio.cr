require "chime"

module Geode
  module Providers
    # Built-in game audio cooker and validator backed in-process by the `chime` shard.
    class ChimeAudio < Provider
      {% unless flag?(:without_mpg123) %}
        DEFAULT_GLOBS = ["**/*.wav", "**/*.wave", "**/*.ogg", "**/*.oga", "**/*.flac", "**/*.aiff", "**/*.aif", "**/*.aifc", "**/*.mp3"]
      {% else %}
        DEFAULT_GLOBS = ["**/*.wav", "**/*.wave", "**/*.ogg", "**/*.oga", "**/*.flac", "**/*.aiff", "**/*.aif", "**/*.aifc"]
      {% end %}

      KNOWN_OPTIONS = Set{
        "format",
        "quality",
        "bit_depth",
        "mono",
        "channels",
        "auto_mono",
        "sample_rate",
        "highpass_hz",
        "remove_dc",
        "trim_silence",
        "trim_threshold_db",
        "trim_pad_ms",
        "trim_fade_ms",
        "fade_in_ms",
        "fade_out_ms",
        "loop_crossfade_ms",
        "auto_loop_crossfade_ms",
        "target_lufs",
        "target_peak_db",
        "ceiling_db",
        "no_limiter",
        "true_peak_limit",
        "auto_headroom",
        "dither",
        "preserve_loop_markers",
        "verify_encoded",
      }

      KNOWN_BUDGETS = Set{
        "max_duration",
        "min_duration",
        "max_file_size",
        "max_ram",
        "sample_rate",
        "channels",
        "require_mono",
        "max_peak_db",
        "max_true_peak_dbtp",
        "min_lufs",
        "max_lufs",
        "min_rms_db",
        "max_rms_db",
        "forbid_clipping",
        "max_dc_offset",
        "max_leading_silence_ms",
        "max_trailing_silence_ms",
        "forbid_fake_stereo",
        "min_stereo_correlation",
        "max_loop_seam_db",
        "max_lra_lu",
        "strict",
      }

      def known_option_keys : Set(String)?
        KNOWN_OPTIONS
      end

      def known_budget_keys : Set(String)?
        KNOWN_BUDGETS
      end

      def name : String
        "chime.audio"
      end

      def version : String
        Chime::VERSION
      end

      def discover(pipeline : Manifest::PipelineEntry, ctx : Core::BuildContext) : Array(Core::WorkUnit)
        source_path = ctx.resolve_pipeline_source(pipeline)
        files = Helpers.collect_matching_files(source_path, DEFAULT_GLOBS, pipeline.match, pipeline.exclude)
        out_base = ctx.resolve_output(pipeline.output)
        out_fmt = Chime::Format.parse(pipeline.option_string("format") || "ogg")
        unless out_fmt.writable?
          raise ProviderError.new("chime.audio output format '#{out_fmt.label}' for pipeline '#{pipeline.name}' is read-only (expected ogg, wav, or aiff)")
        end

        files.map do |input_path|
          rel_path = File.file?(source_path) ? File.basename(input_path) : Helpers.relative_posix(input_path, source_path)
          rel_dir = File.dirname(rel_path)
          unit_out_dir = rel_dir == "." ? out_base : File.join(out_base, rel_dir)
          stem = File.basename(input_path, File.extname(input_path))
          out_path = File.expand_path(File.join(unit_out_dir, "#{stem}#{out_fmt.extension}"))

          Core::WorkUnit.new(
            id: "#{pipeline.name}:#{rel_path}",
            pipeline: pipeline,
            provider_name: name,
            inputs: [input_path],
            output_dir: File.expand_path(unit_out_dir),
            expected_outputs: [out_path],
            depends_on_pipelines: pipeline.depends_on.dup,
            meta: {"output_path" => out_path, "rel_path" => rel_path}
          )
        end
      rescue ex : Chime::Error
        raise ProviderError.new("chime.audio discover failed for '#{pipeline.name}': #{ex.message}")
      end

      def fingerprint(unit : Core::WorkUnit, ctx : Core::BuildContext) : String
        "chime.audio|#{Helpers.canonical_yaml_signature(unit.pipeline.options)}"
      end

      def cook(unit : Core::WorkUnit, ctx : Core::BuildContext) : Core::CookOutcome
        started = Time.instant
        input_path = unit.inputs.first
        out_path = unit.meta["output_path"]
        opts = build_cook_options(unit.pipeline)

        result = Chime::Cooker.cook_file(input_path, out_path, opts)
        artifact = Helpers.build_artifact(out_path, name, unit.pipeline.name, ctx, kind: "audio")
        warnings = result.warnings.map do |msg|
          Core::Diagnostic.new(
            severity: Core::Severity::Warning,
            provider: name,
            pipeline: unit.pipeline.name,
            path: out_path,
            rule: "chime.audio.warning",
            message: msg
          )
        end

        elapsed = (Time.instant - started).total_milliseconds
        Core::CookOutcome.new(unit_id: unit.id, artifacts: [artifact], warnings: warnings, duration_ms: elapsed)
      rescue ex : Chime::Error
        raise ProviderError.new("chime.audio cook failed for '#{unit.id}': #{ex.message}")
      end

      def check(unit : Core::WorkUnit, ctx : Core::BuildContext) : Array(Core::Diagnostic)
        out_path = unit.meta["output_path"]
        return [] of Core::Diagnostic unless File.file?(out_path)

        cfg = build_check_config(unit.pipeline, ctx)
        report = Chime::Checker.run([out_path], cfg)
        eff_strict = ctx.strict? || (unit.pipeline.budget_bool("strict") == true)
        report.issues.map do |issue|
          sev = if eff_strict && issue.severity.warning?
                  Core::Severity::Error
                else
                  Core::Severity.parse(issue.severity.label)
                end
          Core::Diagnostic.new(
            severity: sev,
            provider: name,
            pipeline: unit.pipeline.name,
            path: issue.path,
            rule: issue.rule,
            message: issue.message
          )
        end
      rescue ex : Chime::Error
        raise ProviderError.new("chime.audio check failed for '#{unit.id}': #{ex.message}")
      end

      def inspect(unit : Core::WorkUnit, ctx : Core::BuildContext) : Array(Core::AssetRecord)
        out_path = unit.meta["output_path"]
        return [] of Core::AssetRecord unless File.file?(out_path)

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

        [
          Core::AssetRecord.new(
            path: out_path,
            logical_path: ctx.logical_path(out_path),
            provider: name,
            pipeline: unit.pipeline.name,
            category: "audio",
            disk_bytes: info.file_size,
            format: info.format.label,
            audio_ram_bytes: info.decoded_ram_bytes,
            duration_sec: info.duration_sec.round(4),
            meta: meta
          ),
        ]
      rescue ex : Chime::Error
        raise ProviderError.new("chime.audio inspect failed for '#{unit.id}': #{ex.message}")
      end

      private def build_cook_options(pipeline : Manifest::PipelineEntry) : Chime::CookOptions
        fmt = Chime::Format.parse(pipeline.option_string("format") || "ogg")
        quality = (pipeline.option_float("quality") || 0.6).to_f32
        bit_depth = pipeline.option_int("bit_depth") || 16
        channels = if pipeline.option_bool("mono") == true
                     1
                   else
                     pipeline.option_int("channels")
                   end
        no_limiter = (pipeline.option_bool("no_limiter") == true) ||
                     (pipeline.options.has_key?("ceiling_db") && pipeline.options["ceiling_db"].raw.nil?)
        ceiling_db = no_limiter ? nil : (pipeline.option_float("ceiling_db") || -1.0)

        Chime::CookOptions.new(
          format: fmt,
          quality: quality,
          bit_depth: bit_depth,
          sample_rate: pipeline.option_int("sample_rate"),
          channels: channels,
          auto_mono: pipeline.option_bool("auto_mono") == true,
          highpass_hz: pipeline.option_float("highpass_hz"),
          remove_dc: pipeline.option_bool("remove_dc").nil? ? true : (pipeline.option_bool("remove_dc") == true),
          trim_silence: pipeline.option_bool("trim_silence") == true,
          trim_threshold_db: pipeline.option_float("trim_threshold_db") || -60.0,
          trim_pad_ms: pipeline.option_float("trim_pad_ms") || 10.0,
          trim_fade_ms: pipeline.option_float("trim_fade_ms") || 5.0,
          fade_in_ms: pipeline.option_float("fade_in_ms"),
          fade_out_ms: pipeline.option_float("fade_out_ms"),
          loop_crossfade_ms: pipeline.option_float("loop_crossfade_ms"),
          auto_loop_crossfade_ms: pipeline.option_float("auto_loop_crossfade_ms"),
          target_lufs: pipeline.option_float("target_lufs"),
          target_peak_db: pipeline.option_float("target_peak_db"),
          ceiling_db: ceiling_db,
          true_peak_limit: pipeline.option_bool("true_peak_limit").nil? ? true : (pipeline.option_bool("true_peak_limit") == true),
          auto_headroom: pipeline.option_bool("auto_headroom").nil? ? true : (pipeline.option_bool("auto_headroom") == true),
          dither: pipeline.option_bool("dither") == true,
          preserve_loop_markers: pipeline.option_bool("preserve_loop_markers").nil? ? true : (pipeline.option_bool("preserve_loop_markers") == true),
          verify_encoded: pipeline.option_bool("verify_encoded").nil? ? true : (pipeline.option_bool("verify_encoded") == true)
        )
      end

      private def build_check_config(pipeline : Manifest::PipelineEntry, ctx : Core::BuildContext) : Chime::Checker::Config
        Chime::Checker::Config.new(
          max_duration_sec: pipeline.budget_float("max_duration"),
          min_duration_sec: pipeline.budget_float("min_duration"),
          max_file_size: parse_optional_bytes(pipeline.budgets["max_file_size"]?),
          max_ram_bytes: parse_optional_bytes(pipeline.budgets["max_ram"]?),
          expected_sample_rate: pipeline.budget_int("sample_rate"),
          expected_channels: pipeline.budget_int("channels"),
          require_mono: pipeline.budget_bool("require_mono") == true,
          max_peak_db: pipeline.budget_float("max_peak_db"),
          max_true_peak_dbtp: pipeline.budget_float("max_true_peak_dbtp"),
          min_lufs: pipeline.budget_float("min_lufs"),
          max_lufs: pipeline.budget_float("max_lufs"),
          min_rms_db: pipeline.budget_float("min_rms_db"),
          max_rms_db: pipeline.budget_float("max_rms_db"),
          forbid_clipping: pipeline.budget_bool("forbid_clipping") == true,
          max_dc_offset: pipeline.budget_float("max_dc_offset"),
          max_leading_silence_ms: pipeline.budget_float("max_leading_silence_ms"),
          max_trailing_silence_ms: pipeline.budget_float("max_trailing_silence_ms"),
          forbid_fake_stereo: pipeline.budget_bool("forbid_fake_stereo") == true,
          min_stereo_correlation: pipeline.budget_float("min_stereo_correlation"),
          max_loop_seam_db: pipeline.budget_float("max_loop_seam_db"),
          max_lra_lu: pipeline.budget_float("max_lra_lu"),
          target: ctx.manifest.target == "godot4" ? Chime::Target::Godot4 : nil,
          strict: ctx.strict? || (pipeline.budget_bool("strict") == true)
        )
      end

      private def parse_optional_bytes(val : YAML::Any?) : Int64?
        return unless val
        case raw = val.raw
        when Int64  then Core::Units.parse_bytes(raw)
        when String then Core::Units.parse_bytes(raw)
        end
      end
    end
  end
end
