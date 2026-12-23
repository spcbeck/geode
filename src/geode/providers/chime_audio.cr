require "chime"

module Geode
  module Providers
    # Built-in game audio cooker and validator backed in-process by the `chime` shard.
    class ChimeAudio < Provider
      {% unless flag?(:without_mpg123) %}
        DEFAULT_GLOBS = ["**/*.wav", "**/*.wave", "**/*.ogg", "**/*.oga", "**/*.flac", "**/*.aiff", "**/*.aif", "**/*.aifc", "**/*.mp3", "**/*.qoa", "**/*.opus"]
      {% else %}
        DEFAULT_GLOBS = ["**/*.wav", "**/*.wave", "**/*.ogg", "**/*.oga", "**/*.flac", "**/*.aiff", "**/*.aif", "**/*.aifc", "**/*.qoa", "**/*.opus"]
      {% end %}

      KNOWN_OPTIONS = Set{
        "format",
        "formats",
        "quality",
        "bitrate",
        "mp3_quality",
        "opus_profile",
        "bit_depth",
        "mono",
        "channels",
        "auto_mono",
        "preset",
        "sample_rate",
        "highpass_hz",
        "lowpass_hz",
        "eq",
        "compress",
        "compress_mode",
        "loop_preroll_ms",
        "pitch_semitones",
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
        "bpm",
        "beat_count",
        "bar_beats",
        "start_sec",
        "duration_sec",
        "end_sec",
        "snap_zero_crossing",
        "snap_window_ms",
        "skip_crossfade_if_looped",
        "respect_chime_tags",
        "write_chime_tags",
        "loop_globs",
        "non_loop_globs",
        "loop_find",
        "loop_find_min_duration",
        "loop_find_max_duration",
        "loop_find_target_duration",
        "loop_find_start_sec",
        "loop_find_end_sec",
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
        "max_loop_seam_rms_db",
        "max_lra_lu",
        "loop_globs",
        "non_loop_globs",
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
        files = Helpers.collect_matching_files(source_path, DEFAULT_GLOBS, pipeline.match, pipeline.exclude, path_filter: ctx.path_filter)
        out_base = ctx.resolve_output(pipeline.output)

        files.map do |input_path|
          rel_path = File.file?(source_path) ? File.basename(input_path) : Helpers.relative_posix(input_path, source_path)
          unit_pipeline = pipeline.resolve_overrides_for(rel_path)
          out_formats = resolve_output_formats(unit_pipeline, ctx)
          rel_dir = File.dirname(rel_path)
          unit_out_dir = rel_dir == "." ? out_base : File.join(out_base, rel_dir)
          stem = File.basename(input_path, File.extname(input_path))
          out_paths = out_formats.map do |fmt|
            File.expand_path(File.join(unit_out_dir, "#{stem}#{fmt.extension}"))
          end

          Core::WorkUnit.new(
            id: "#{pipeline.name}:#{rel_path}",
            pipeline: unit_pipeline,
            provider_name: name,
            inputs: [input_path],
            output_dir: File.expand_path(unit_out_dir),
            expected_outputs: out_paths,
            depends_on_pipelines: unit_pipeline.depends_on.dup,
            meta: {
              "output_path"  => out_paths.first,
              "output_paths" => out_paths.to_json,
              "rel_path"     => rel_path,
            }
          )
        end
      rescue ex : Chime::Error
        raise ProviderError.new("chime.audio discover failed for '#{pipeline.name}': #{ex.message}")
      end

      def fingerprint(unit : Core::WorkUnit, ctx : Core::BuildContext) : String
        "chime.audio|#{Helpers.canonical_yaml_signature(unit.pipeline.options)}|target=#{ctx.manifest.target}"
      end

      def cook(unit : Core::WorkUnit, ctx : Core::BuildContext) : Core::CookOutcome
        started = Time.instant
        input_path = unit.inputs.first
        formats = resolve_output_formats(unit.pipeline, ctx)
        out_paths = unit_output_paths(unit)

        artifacts = [] of Core::Artifact
        warnings = [] of Core::Diagnostic

        loop_find_start : Float64? = nil
        loop_find_end : Float64? = nil
        if unit.pipeline.option_bool("loop_find") == true
          find_opts = Chime::Transforms::LoopFinder::FindOptions.new(
            min_duration_sec: unit.pipeline.option_float("loop_find_min_duration") || 1.0,
            max_duration_sec: unit.pipeline.option_float("loop_find_max_duration") || 4.0,
            target_duration_sec: unit.pipeline.option_float("loop_find_target_duration"),
            start_sec: unit.pipeline.option_float("loop_find_start_sec"),
            end_sec: unit.pipeline.option_float("loop_find_end_sec"),
            top: 1
          )
          buf = Chime.read(input_path)
          candidates = Chime::Transforms::LoopFinder.find(buf, find_opts)
          if candidates.empty?
            raise ProviderError.new("chime.audio loop_find found no loop candidates for '#{input_path}'")
          end
          best = candidates[0]
          loop_find_start = best.start_sec
          loop_find_end = best.end_sec
        end

        formats.each_with_index do |fmt, idx|
          out_path = out_paths[idx]
          opts = build_cook_options(unit.pipeline, ctx, fmt)
          if loop_find_start && loop_find_end
            opts.start_sec = loop_find_start
            opts.end_sec = loop_find_end
            opts.duration_sec = nil
          end
          result = Chime::Cooker.cook_file(input_path, out_path, opts)
          artifacts << Helpers.build_artifact(out_path, name, unit.pipeline.name, ctx, kind: "audio")
          result.warnings.each do |msg|
            warnings << Core::Diagnostic.new(
              severity: Core::Severity::Warning,
              provider: name,
              pipeline: unit.pipeline.name,
              path: out_path,
              rule: "chime.audio.warning",
              message: msg
            )
          end
        end

        elapsed = (Time.instant - started).total_milliseconds
        Core::CookOutcome.new(unit_id: unit.id, artifacts: artifacts, warnings: warnings, duration_ms: elapsed)
      rescue ex : Chime::Error
        raise ProviderError.new("chime.audio cook failed for '#{unit.id}': #{ex.message}")
      end

      def check(unit : Core::WorkUnit, ctx : Core::BuildContext) : Array(Core::Diagnostic)
        existing = unit_output_paths(unit).select { |path| File.file?(path) }
        return [] of Core::Diagnostic if existing.empty?

        cfg = self.class.build_check_config(unit.pipeline, ctx)
        report = Chime::Checker.run(existing, cfg)
        eff_strict = ctx.strict? || (unit.pipeline.budget_bool("strict") == true)
        diagnostics = report.issues.map do |issue|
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

        check_loop_globs(existing, unit.pipeline, ctx, eff_strict, diagnostics)
        diagnostics
      rescue ex : Chime::Error
        raise ProviderError.new("chime.audio check failed for '#{unit.id}': #{ex.message}")
      end

      def inspect(unit : Core::WorkUnit, ctx : Core::BuildContext) : Array(Core::AssetRecord)
        existing = unit_output_paths(unit).select { |path| File.file?(path) }
        return [] of Core::AssetRecord if existing.empty?

        existing.map do |out_path|
          info = ctx.inspect_audio(out_path)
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
          )
        end
      rescue ex : Chime::Error
        raise ProviderError.new("chime.audio inspect failed for '#{unit.id}': #{ex.message}")
      end

      private def resolve_output_formats(pipeline : Manifest::PipelineEntry, ctx : Core::BuildContext) : Array(Chime::Format)
        raw_list = pipeline.option_string_array("formats")
        default_fmt = ctx.manifest.target == "ue5" ? "wav" : "ogg"
        labels = if raw_list && !raw_list.empty?
                   raw_list
                 else
                   [pipeline.option_string("format") || default_fmt]
                 end

        writable_labels = Chime::Format.values.select(&.writable?).map(&.label).join(", ")
        formats = [] of Chime::Format
        seen = Set(Chime::Format).new
        labels.each do |label|
          fmt = Chime::Format.parse(label)
          unless fmt.writable?
            raise ProviderError.new("chime.audio output format '#{fmt.label}' for pipeline '#{pipeline.name}' is read-only (expected #{writable_labels})")
          end
          unless seen.includes?(fmt)
            seen << fmt
            formats << fmt
          end
        end
        formats
      end

      private def unit_output_paths(unit : Core::WorkUnit) : Array(String)
        if raw = unit.meta["output_paths"]?
          Array(String).from_json(raw)
        else
          [unit.meta["output_path"]]
        end
      rescue JSON::ParseException
        [unit.meta["output_path"]]
      end

      private def build_cook_options(
        pipeline : Manifest::PipelineEntry,
        ctx : Core::BuildContext,
        fmt : Chime::Format? = nil,
      ) : Chime::CookOptions
        default_fmt = ctx.manifest.target == "ue5" ? "wav" : "ogg"
        resolved_fmt = fmt || Chime::Format.parse(pipeline.option_string("format") || default_fmt)
        preset_name = pipeline.option_string("preset")
        sample_rate = pipeline.option_int("sample_rate")
        if sample_rate.nil? && preset_name.nil? && ctx.manifest.target == "ue5"
          sample_rate = 48000
        end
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

        opus_profile = if prof_str = pipeline.option_string("opus_profile")
                         Chime::Codec::Opus::Profile.parse(prof_str)
                       else
                         Chime::Codec::Opus::Profile::Music
                       end

        Chime::CookOptions.new(
          format: resolved_fmt,
          quality: quality,
          bitrate: pipeline.option_int("bitrate"),
          mp3_quality: pipeline.option_int("mp3_quality") || Chime::Codec::MP3::DEFAULT_LAME_QUALITY,
          opus_profile: opus_profile,
          bit_depth: bit_depth,
          sample_rate: sample_rate,
          channels: channels,
          auto_mono: pipeline.option_bool("auto_mono") == true,
          highpass_hz: pipeline.option_float("highpass_hz"),
          lowpass_hz: pipeline.option_float("lowpass_hz"),
          eq_bands: parse_eq_bands(pipeline),
          compressor: parse_compressor(pipeline),
          loop_preroll_ms: pipeline.option_float("loop_preroll_ms"),
          pitch_semitones: pipeline.option_float("pitch_semitones"),
          preset: preset_name,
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
          verify_encoded: pipeline.option_bool("verify_encoded").nil? ? true : (pipeline.option_bool("verify_encoded") == true),
          bpm: pipeline.option_float("bpm"),
          beat_count: pipeline.option_int("beat_count"),
          bar_beats: pipeline.option_int("bar_beats"),
          start_sec: pipeline.option_float("start_sec"),
          duration_sec: pipeline.option_float("duration_sec"),
          end_sec: pipeline.option_float("end_sec"),
          snap_zero_crossing: pipeline.option_bool("snap_zero_crossing") == true,
          snap_window_ms: pipeline.option_float("snap_window_ms") || 25.0,
          skip_crossfade_if_looped: pipeline.option_bool("skip_crossfade_if_looped") == true,
          respect_chime_tags: pipeline.option_bool("respect_chime_tags") == true,
          write_chime_tags: pipeline.option_bool("write_chime_tags") != false,
          loop_globs: pipeline.option_string_array("loop_globs") || pipeline.budget_string_array("loop_globs"),
          non_loop_globs: pipeline.option_string_array("non_loop_globs") || pipeline.budget_string_array("non_loop_globs"),
          base_dir: ctx.source_root
        )
      end

      private def parse_eq_bands(pipeline : Manifest::PipelineEntry) : Array(Chime::EQBand)
        val = pipeline.options["eq"]?
        return [] of Chime::EQBand unless val

        raw = val.raw
        unless raw.is_a?(Array)
          raise ConfigError.new("Pipeline '#{pipeline.name}' options.eq must be a list of EQ bands")
        end

        raw.map do |item|
          case iraw = item.raw
          when String
            Chime::EQBand.parse(iraw)
          when Hash
            freq = iraw["freq_hz"]?.try(&.as_f?) || iraw["freq_hz"]?.try(&.as_i?).try(&.to_f64) ||
                   raise ConfigError.new("Pipeline '#{pipeline.name}' options.eq entry missing freq_hz")
            q = iraw["q"]?.try(&.as_f?) || iraw["q"]?.try(&.as_i?).try(&.to_f64) ||
                raise ConfigError.new("Pipeline '#{pipeline.name}' options.eq entry missing q")
            gain = iraw["gain_db"]?.try(&.as_f?) || iraw["gain_db"]?.try(&.as_i?).try(&.to_f64) ||
                   raise ConfigError.new("Pipeline '#{pipeline.name}' options.eq entry missing gain_db")
            Chime::EQBand.new(freq, q, gain)
          else
            raise ConfigError.new("Pipeline '#{pipeline.name}' options.eq entry must be a 'FREQ:Q:GAIN_DB' string or object")
          end
        end
      end

      private def parse_compressor(pipeline : Manifest::PipelineEntry) : Chime::CompressorConfig?
        val = pipeline.options["compress"]?
        det_str = pipeline.option_string("compress_mode")
        det = det_str ? Chime::CompressorDetector.parse(det_str) : nil
        return unless val

        case raw = val.raw
        when String
          Chime::CompressorConfig.parse(raw, detector: det || Chime::CompressorDetector::RMS)
        when Hash
          thresh = raw["threshold_db"]?.try(&.as_f?) || raw["threshold_db"]?.try(&.as_i?).try(&.to_f64) || -18.0
          ratio = raw["ratio"]?.try(&.as_f?) || raw["ratio"]?.try(&.as_i?).try(&.to_f64) || 4.0
          atk = raw["attack_ms"]?.try(&.as_f?) || raw["attack_ms"]?.try(&.as_i?).try(&.to_f64) || 10.0
          rel = raw["release_ms"]?.try(&.as_f?) || raw["release_ms"]?.try(&.as_i?).try(&.to_f64) || 80.0
          makeup = raw["makeup_db"]?.try(&.as_f?) || raw["makeup_db"]?.try(&.as_i?).try(&.to_f64) || 0.0
          knee = raw["knee_db"]?.try(&.as_f?) || raw["knee_db"]?.try(&.as_i?).try(&.to_f64) || 0.0
          raw_det = raw["detector"]?.try(&.raw).try(&.to_s).try { |d_str| Chime::CompressorDetector.parse(d_str) }
          eff_det = det || raw_det || Chime::CompressorDetector::RMS
          Chime::CompressorConfig.new(
            threshold_db: thresh,
            ratio: ratio,
            attack_ms: atk,
            release_ms: rel,
            makeup_db: makeup,
            knee_db: knee,
            detector: eff_det
          )
        else
          raise ConfigError.new("Pipeline '#{pipeline.name}' options.compress must be a spec string or object")
        end
      end

      def self.build_check_config(pipeline : Manifest::PipelineEntry, ctx : Core::BuildContext) : Chime::Checker::Config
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
          max_loop_seam_rms_db: pipeline.budget_float("max_loop_seam_rms_db"),
          max_lra_lu: pipeline.budget_float("max_lra_lu"),
          target: case ctx.manifest.target
          when "godot4" then Chime::Target::Godot4
          when "ue5"    then Chime::Target::UE5
          end,
          loop_globs: pipeline.budget_string_array("loop_globs"),
          non_loop_globs: pipeline.budget_string_array("non_loop_globs"),
          base_dir: File.expand_path(ctx.resolve_output(pipeline.output)),
          strict: ctx.strict? || (pipeline.budget_bool("strict") == true)
        )
      end

      private def check_loop_globs(
        paths : Array(String),
        pipeline : Manifest::PipelineEntry,
        ctx : Core::BuildContext,
        eff_strict : Bool,
        diagnostics : Array(Core::Diagnostic),
      ) : Nil
        loop_globs = pipeline.budget_string_array("loop_globs")
        non_loop_globs = pipeline.budget_string_array("non_loop_globs")
        return if loop_globs.nil? && non_loop_globs.nil?

        out_base = File.expand_path(ctx.resolve_output(pipeline.output))
        max_seam = pipeline.budget_float("max_loop_seam_db")
        is_godot4 = ctx.manifest.target == "godot4"
        warn_sev = eff_strict ? Core::Severity::Error : Core::Severity::Warning

        paths.each do |path|
          rel_pipe = Helpers.relative_posix(path, out_base)
          rel_res = Helpers.relative_posix(path, ctx.res_root)

          forced_loop : Bool? = nil
          if lgs = loop_globs
            if lgs.any? { |pat| Core::Units.glob_match?(pat, rel_pipe) || (!rel_res.starts_with?("..") && Core::Units.glob_match?(pat, rel_res)) }
              forced_loop = true
            end
          end
          if nlgs = non_loop_globs
            if nlgs.any? { |pat| Core::Units.glob_match?(pat, rel_pipe) || (!rel_res.starts_with?("..") && Core::Units.glob_match?(pat, rel_res)) }
              forced_loop = false
            end
          end
          next if forced_loop.nil?

          bytes = Chime.read_bytes(path)
          fmt = Chime::Format.detect(bytes, path)
          info = Chime::Codec.inspect(bytes, filename: path, format: fmt)

          if forced_loop && !Chime.loop_asset?(path, info)
            if max_seam && !(info.format.mp3? && !Chime::Codec::MP3.decode_supported?)
              buf = Chime::Codec.decode(bytes, format: fmt, filename: path)
              metrics = Chime::Analyzer.analyze(buf, loop_region: info.loop_region, compute_loop_seam: true)
              if metrics.loop_seam_db > max_seam
                unless diagnostics.any? { |existing_diag| existing_diag.path == path && existing_diag.rule == "chime.loop_seam" }
                  diagnostics << Core::Diagnostic.new(
                    severity: Core::Severity::Error,
                    provider: name,
                    pipeline: pipeline.name,
                    path: path,
                    rule: "chime.loop_seam",
                    message: "Loop seam discontinuity #{metrics.loop_seam_db.round(2)} dBFS exceeds max #{max_seam} dBFS"
                  )
                end
              end
            end

            if is_godot4
              imp_path = "#{path}.import"
              if File.file?(imp_path)
                parsed = Chime::Godot::ImportAuditor.parse(File.read(imp_path))
                is_wav = File.extname(path).downcase.in?(".wav", ".wave")
                if (is_wav && parsed.param("edit/loop_mode") == "0") || (!is_wav && parsed.param("loop") == "false")
                  unless diagnostics.any? { |existing_diag| existing_diag.path == imp_path && existing_diag.rule == "godot4.loop_disabled" }
                    diagnostics << Core::Diagnostic.new(
                      severity: warn_sev,
                      provider: name,
                      pipeline: pipeline.name,
                      path: imp_path,
                      rule: "godot4.loop_disabled",
                      message: "Looping audio (matched by loop_globs) has loop disabled in .import"
                    )
                  end
                end
              end
            end
          elsif !forced_loop && Chime.loop_asset?(path, info) && is_godot4
            imp_path = "#{path}.import"
            if File.file?(imp_path)
              parsed = Chime::Godot::ImportAuditor.parse(File.read(imp_path))
              is_wav = File.extname(path).downcase.in?(".wav", ".wave")
              if (is_wav && (lm = parsed.param("edit/loop_mode")) && lm.in?("1", "2", "3")) || (!is_wav && parsed.param("loop") == "true")
                unless diagnostics.any? { |existing_diag| existing_diag.path == imp_path && existing_diag.rule == "godot4.non_loop_enabled" }
                  diagnostics << Core::Diagnostic.new(
                    severity: warn_sev,
                    provider: name,
                    pipeline: pipeline.name,
                    path: imp_path,
                    rule: "godot4.non_loop_enabled",
                    message: "Non-looping audio (matched by non_loop_globs) has loop enabled in .import"
                  )
                end
              end
            end
          end
        end
      end

      def self.parse_optional_bytes(val : YAML::Any?) : Int64?
        return unless val
        case raw = val.raw
        when Int64  then Core::Units.parse_bytes(raw)
        when String then Core::Units.parse_bytes(raw)
        end
      end
    end
  end
end
