require "chime"
require "facet"
require "luster"

module Geode
  module Manifest
    # Composes legacy `luster.yml`, `chime.yml`, and `facet` pipeline/budget JSON configs into a `Manifest::Config`.
    module LegacyImports
      def self.apply(config : Config, base_dir : String) : Config
        imports = config.imports
        return config unless imports

        result = config.clone
        existing_names = Set(String).new(result.pipelines.map(&.name))

        imports.luster_manifests.each do |rel_path|
          abs_path = File.expand_path(rel_path, base_dir)
          import_luster_manifest(result, abs_path, existing_names)
        end

        imports.chime_manifests.each do |rel_path|
          abs_path = File.expand_path(rel_path, base_dir)
          import_chime_manifest(result, abs_path, existing_names)
        end

        imports.facet_pipelines.each do |rel_path|
          abs_path = File.expand_path(rel_path, base_dir)
          import_facet_pipeline(result, abs_path)
        end

        imports.facet_budgets.each do |rel_path|
          abs_path = File.expand_path(rel_path, base_dir)
          import_facet_budget(result, abs_path)
        end

        result
      end

      private def self.import_luster_manifest(
        config : Config,
        manifest_path : String,
        existing_names : Set(String),
      ) : Nil
        luster_manifest = Luster::PBR::Manifest.load(manifest_path)
        luster_dir = File.dirname(manifest_path)
        defs = luster_manifest.defaults

        luster_manifest.sets.each do |entry|
          if existing_names.includes?(entry.name)
            raise ConfigError.new("Imported luster set '#{entry.name}' from '#{manifest_path}' collides with an existing pipeline name")
          end

          opts = {} of String => YAML::Any
          set_opt_int(opts, "max_size", entry.max_size || defs.try(&.max_size))
          set_opt_int(opts, "color_max_size", entry.color_max_size || defs.try(&.color_max_size))
          set_opt_int(opts, "normal_max_size", entry.normal_max_size || defs.try(&.normal_max_size))
          set_opt_int(opts, "orm_max_size", entry.orm_max_size || defs.try(&.orm_max_size))
          set_opt_int(opts, "emissive_max_size", entry.emissive_max_size || defs.try(&.emissive_max_size))
          set_opt_int(opts, "data_max_size", entry.data_max_size || defs.try(&.data_max_size))
          set_opt_int(opts, "sky_max_size", entry.resolved_sky_max_size || defs.try(&.resolved_sky_max_size))
          set_opt_float(opts, "sky_exposure", (entry.resolved_sky_exposure || defs.try(&.resolved_sky_exposure)).try(&.to_f64))
          set_opt_str(opts, "sky_tonemap", entry.resolved_sky_tonemap || defs.try(&.resolved_sky_tonemap))
          set_opt_str(opts, "sky_format", entry.resolved_sky_format || defs.try(&.resolved_sky_format))
          set_opt_str(opts, "sky_layout", entry.resolved_sky_layout || defs.try(&.resolved_sky_layout))
          set_opt_int(opts, "sky_face_size", entry.resolved_sky_face_size || defs.try(&.resolved_sky_face_size))
          set_opt_str(opts, "format", entry.format || defs.try(&.format))
          set_opt_int(opts, "quality", entry.quality || defs.try(&.quality))
          set_opt_str(opts, "filter", entry.filter || defs.try(&.filter))
          set_opt_str(opts, "normal_convention", entry.normal_convention || defs.try(&.normal_convention))
          set_opt_bool(opts, "bleed", pick_bool(entry.bleed?, defs.try(&.bleed?)))
          set_opt_int(opts, "bleed_radius", entry.bleed_radius || defs.try(&.bleed_radius))
          set_opt_bool(opts, "emit_material", pick_bool(entry.emit_material?, defs.try(&.emit_material?)))
          set_opt_bool(opts, "strict", pick_bool(entry.strict?, defs.try(&.strict?)))
          set_opt_bool(opts, "mips", pick_bool(entry.mips?, defs.try(&.mips?)))
          set_opt_str(opts, "pixel_format", entry.pixel_format || defs.try(&.pixel_format))
          set_opt_str(opts, "supercompression", entry.supercompression || defs.try(&.supercompression))
          set_opt_str(opts, "ktx2_mode", entry.ktx2_mode || defs.try(&.ktx2_mode))
          set_opt_bool(opts, "ktx2_rdo", pick_bool(entry.ktx2_rdo?, defs.try(&.ktx2_rdo?)))
          set_opt_int(opts, "bit_depth", entry.bit_depth || defs.try(&.bit_depth))
          set_opt_bool(opts, "lossless", pick_bool(entry.lossless?, defs.try(&.lossless?)))
          set_opt_str(opts, "png_compression", entry.png_compression || defs.try(&.png_compression))
          set_opt_bool(opts, "height_to_normal", pick_bool(entry.resolved_height_to_normal, defs.try(&.resolved_height_to_normal)))
          set_opt_str(opts, "height_filter", entry.resolved_height_filter || defs.try(&.resolved_height_filter))
          set_opt_float(opts, "height_strength", (entry.resolved_height_strength || defs.try(&.resolved_height_strength)).try(&.to_f64))
          set_opt_bool(opts, "height_wrap", pick_bool(entry.resolved_height_wrap, defs.try(&.resolved_height_wrap)))
          set_opt_bool(opts, "toksvig", pick_bool(entry.toksvig?, defs.try(&.toksvig?)))
          set_opt_float(opts, "toksvig_strength", (entry.toksvig_strength || defs.try(&.toksvig_strength)).try(&.to_f64))
          inc_unmatched = pick_bool(entry.include_unmatched?, pick_bool(defs.try(&.include_unmatched?), luster_manifest.include_unmatched?))
          set_opt_bool(opts, "include_unmatched", inc_unmatched)

          budgets = {} of String => YAML::Any
          if chk = luster_manifest.check
            set_opt_int(budgets, "max_size", chk.max_size)
            set_opt_int(budgets, "color_max_size", chk.color_max_size)
            set_opt_int(budgets, "normal_max_size", chk.normal_max_size)
            set_opt_int(budgets, "orm_max_size", chk.orm_max_size)
            set_opt_int(budgets, "emissive_max_size", chk.emissive_max_size)
            set_opt_int(budgets, "data_max_size", chk.data_max_size)
            set_opt_int(budgets, "sky_max_size", chk.sky_max_size)
            set_opt_bool(budgets, "require_pot", chk.pot?)
            set_opt_str(budgets, "max_vram", chk.max_vram)
            set_opt_str(budgets, "vram_format", chk.vram_format)
            set_opt_bool(budgets, "strict", chk.strict?)
            set_opt_bool(budgets, "check_normal_maps", chk.check_normal_maps?)
            set_opt_bool(budgets, "check_pbr_channels", chk.check_pbr_channels?)
            set_opt_float(budgets, "min_channel_std", chk.min_channel_std)
            set_opt_bool(budgets, "forbid_unused_alpha", chk.forbid_unused_alpha?)
            set_opt_bool(budgets, "include_unmatched", chk.include_unmatched?)
          end

          pipeline = PipelineEntry.new(
            name: entry.name,
            provider: "luster.pbr",
            source: File.expand_path(entry.source, luster_dir),
            output: File.expand_path(entry.output, luster_dir),
            options: opts,
            budgets: budgets
          )
          config.pipelines << pipeline
          existing_names << entry.name
        end
      rescue ex : Luster::Error
        raise ConfigError.new("Failed to import luster manifest '#{manifest_path}': #{ex.message}")
      end

      private def self.import_chime_manifest(
        config : Config,
        manifest_path : String,
        existing_names : Set(String),
      ) : Nil
        chime_manifest = Chime::Manifest.load(manifest_path)
        chime_dir = File.dirname(manifest_path)
        defs = chime_manifest.defaults

        chime_manifest.sets.each do |entry|
          if existing_names.includes?(entry.name)
            raise ConfigError.new("Imported chime set '#{entry.name}' from '#{manifest_path}' collides with an existing pipeline name")
          end

          opts = {} of String => YAML::Any
          set_opt_str(opts, "format", entry.format || defs.try(&.format))
          set_opt_float(opts, "quality", entry.quality || defs.try(&.quality))
          set_opt_int(opts, "bitrate", entry.bitrate || defs.try(&.bitrate))
          set_opt_int(opts, "mp3_quality", entry.mp3_quality || defs.try(&.mp3_quality))
          set_opt_str(opts, "opus_profile", entry.opus_profile || defs.try(&.opus_profile))
          set_opt_int(opts, "bit_depth", entry.bit_depth || defs.try(&.bit_depth))
          set_opt_int(opts, "sample_rate", entry.sample_rate || defs.try(&.sample_rate))
          set_opt_int(opts, "channels", entry.channels || defs.try(&.channels))
          set_opt_bool(opts, "mono", pick_bool(entry.mono?, defs.try(&.mono?)))
          set_opt_bool(opts, "auto_mono", pick_bool(entry.auto_mono?, defs.try(&.auto_mono?)))
          set_opt_str(opts, "preset", entry.preset || defs.try(&.preset))
          set_opt_float(opts, "highpass_hz", entry.highpass_hz || defs.try(&.highpass_hz))
          set_opt_float(opts, "lowpass_hz", entry.lowpass_hz || defs.try(&.lowpass_hz))
          eq_bands = entry.resolved_eq_bands
          eq_bands = defs.resolved_eq_bands if eq_bands.empty? && defs
          unless eq_bands.empty?
            eq_specs = eq_bands.map { |band| YAML::Any.new("#{band.freq_hz}:#{band.q}:#{band.gain_db}") }
            opts["eq"] = YAML::Any.new(eq_specs)
          end
          comp_cfg = entry.resolved_compressor || defs.try(&.resolved_compressor)
          if comp = comp_cfg
            set_opt_str(opts, "compress", "#{comp.threshold_db}:#{comp.ratio}:#{comp.attack_ms}:#{comp.release_ms}:#{comp.makeup_db}")
          end
          comp_mode = entry.compress_mode || defs.try(&.compress_mode) || comp_cfg.try(&.detector.label)
          set_opt_str(opts, "compress_mode", comp_mode)
          set_opt_float(opts, "loop_preroll_ms", entry.loop_preroll_ms || defs.try(&.loop_preroll_ms))
          set_opt_float(opts, "pitch_semitones", entry.pitch_semitones || defs.try(&.pitch_semitones))
          set_opt_bool(opts, "remove_dc", pick_bool(entry.remove_dc?, defs.try(&.remove_dc?)))
          set_opt_bool(opts, "trim_silence", pick_bool(entry.trim_silence?, defs.try(&.trim_silence?)))
          set_opt_float(opts, "trim_threshold_db", entry.trim_threshold_db || defs.try(&.trim_threshold_db))
          set_opt_float(opts, "trim_pad_ms", entry.trim_pad_ms || defs.try(&.trim_pad_ms))
          set_opt_float(opts, "trim_fade_ms", entry.trim_fade_ms || defs.try(&.trim_fade_ms))
          set_opt_float(opts, "fade_in_ms", entry.fade_in_ms || defs.try(&.fade_in_ms))
          set_opt_float(opts, "fade_out_ms", entry.fade_out_ms || defs.try(&.fade_out_ms))
          set_opt_float(opts, "loop_crossfade_ms", entry.loop_crossfade_ms || defs.try(&.loop_crossfade_ms))
          set_opt_float(opts, "auto_loop_crossfade_ms", entry.auto_loop_crossfade_ms || defs.try(&.auto_loop_crossfade_ms))
          set_opt_float(opts, "target_lufs", entry.target_lufs || defs.try(&.target_lufs))
          set_opt_float(opts, "target_peak_db", entry.target_peak_db || defs.try(&.target_peak_db))
          set_opt_float(opts, "ceiling_db", entry.ceiling_db || defs.try(&.ceiling_db))
          set_opt_bool(opts, "no_limiter", pick_bool(entry.no_limiter?, defs.try(&.no_limiter?)))
          set_opt_bool(opts, "true_peak_limit", pick_bool(entry.true_peak_limit?, defs.try(&.true_peak_limit?)))
          set_opt_bool(opts, "auto_headroom", pick_bool(entry.auto_headroom?, defs.try(&.auto_headroom?)))
          set_opt_bool(opts, "dither", pick_bool(entry.dither?, defs.try(&.dither?)))
          set_opt_bool(opts, "preserve_loop_markers", pick_bool(entry.preserve_loop_markers?, defs.try(&.preserve_loop_markers?)))
          set_opt_bool(opts, "verify_encoded", pick_bool(entry.verify_encoded?, defs.try(&.verify_encoded?)))
          set_opt_float(opts, "bpm", entry.bpm || defs.try(&.bpm))
          set_opt_int(opts, "beat_count", entry.beat_count || defs.try(&.beat_count))
          set_opt_int(opts, "bar_beats", entry.bar_beats || defs.try(&.bar_beats))
          set_opt_float(opts, "start_sec", entry.start_sec || defs.try(&.start_sec))
          set_opt_float(opts, "duration_sec", entry.duration_sec || defs.try(&.duration_sec))
          set_opt_float(opts, "end_sec", entry.end_sec || defs.try(&.end_sec))
          set_opt_bool(opts, "snap_zero_crossing", pick_bool(entry.snap_zero_crossing?, defs.try(&.snap_zero_crossing?)))
          set_opt_float(opts, "snap_window_ms", entry.snap_window_ms || defs.try(&.snap_window_ms))
          set_opt_bool(opts, "skip_crossfade_if_looped", pick_bool(entry.skip_crossfade_if_looped?, defs.try(&.skip_crossfade_if_looped?)))
          set_opt_bool(opts, "respect_chime_tags", pick_bool(entry.respect_chime_tags?, defs.try(&.respect_chime_tags?)))
          set_opt_bool(opts, "write_chime_tags", pick_bool(entry.write_chime_tags?, defs.try(&.write_chime_tags?)))
          if lgs_opt = entry.loop_globs || defs.try(&.loop_globs)
            opts["loop_globs"] = YAML::Any.new(lgs_opt.map { |pat| YAML::Any.new(pat) })
          end
          if nlgs_opt = entry.non_loop_globs || defs.try(&.non_loop_globs)
            opts["non_loop_globs"] = YAML::Any.new(nlgs_opt.map { |pat| YAML::Any.new(pat) })
          end

          budgets = {} of String => YAML::Any
          sb = entry.budgets
          db = defs.try(&.budgets)
          set_opt_float(budgets, "max_duration", sb.try(&.max_duration) || db.try(&.max_duration))
          set_opt_float(budgets, "min_duration", sb.try(&.min_duration) || db.try(&.min_duration))
          set_opt_int64(budgets, "max_file_size", sb.try(&.max_file_size) || db.try(&.max_file_size))
          set_opt_int64(budgets, "max_ram", sb.try(&.max_ram) || db.try(&.max_ram))
          set_opt_int(budgets, "sample_rate", sb.try(&.sample_rate) || db.try(&.sample_rate))
          set_opt_int(budgets, "channels", sb.try(&.channels) || db.try(&.channels))
          set_opt_bool(budgets, "require_mono", pick_bool(sb.try(&.require_mono?), db.try(&.require_mono?)))
          set_opt_float(budgets, "max_peak_db", sb.try(&.max_peak_db) || db.try(&.max_peak_db))
          set_opt_float(budgets, "max_true_peak_dbtp", sb.try(&.max_true_peak_dbtp) || db.try(&.max_true_peak_dbtp))
          set_opt_float(budgets, "min_lufs", sb.try(&.min_lufs) || db.try(&.min_lufs))
          set_opt_float(budgets, "max_lufs", sb.try(&.max_lufs) || db.try(&.max_lufs))
          set_opt_float(budgets, "min_rms_db", sb.try(&.min_rms_db) || db.try(&.min_rms_db))
          set_opt_float(budgets, "max_rms_db", sb.try(&.max_rms_db) || db.try(&.max_rms_db))
          set_opt_bool(budgets, "forbid_clipping", pick_bool(sb.try(&.forbid_clipping?), db.try(&.forbid_clipping?)))
          set_opt_float(budgets, "max_dc_offset", sb.try(&.max_dc_offset) || db.try(&.max_dc_offset))
          set_opt_float(budgets, "max_leading_silence_ms", sb.try(&.max_leading_silence_ms) || db.try(&.max_leading_silence_ms))
          set_opt_float(budgets, "max_trailing_silence_ms", sb.try(&.max_trailing_silence_ms) || db.try(&.max_trailing_silence_ms))
          set_opt_bool(budgets, "forbid_fake_stereo", pick_bool(sb.try(&.forbid_fake_stereo?), db.try(&.forbid_fake_stereo?)))
          set_opt_float(budgets, "min_stereo_correlation", sb.try(&.min_stereo_correlation) || db.try(&.min_stereo_correlation))
          set_opt_float(budgets, "max_loop_seam_db", sb.try(&.max_loop_seam_db) || db.try(&.max_loop_seam_db))
          set_opt_float(budgets, "max_loop_seam_rms_db", sb.try(&.max_loop_seam_rms_db) || db.try(&.max_loop_seam_rms_db))
          set_opt_float(budgets, "max_lra_lu", sb.try(&.max_lra_lu) || db.try(&.max_lra_lu))
          if lgs = sb.try(&.loop_globs) || db.try(&.loop_globs) || chime_manifest.loop_globs
            budgets["loop_globs"] = YAML::Any.new(lgs.map { |pat| YAML::Any.new(pat) })
          end
          if nlgs = sb.try(&.non_loop_globs) || db.try(&.non_loop_globs)
            budgets["non_loop_globs"] = YAML::Any.new(nlgs.map { |pat| YAML::Any.new(pat) })
          end
          set_opt_bool(budgets, "strict", pick_bool(sb.try(&.strict?), db.try(&.strict?)))

          src_abs = File.expand_path(entry.source, chime_dir)
          raw_out_abs = File.expand_path(entry.output, chime_dir)
          is_single_file = File.file?(src_abs)
          out_abs = if is_single_file && !Dir.exists?(raw_out_abs) && Chime::Format.from_extension?(raw_out_abs)
                      File.dirname(raw_out_abs)
                    else
                      raw_out_abs
                    end

          pipeline = PipelineEntry.new(
            name: entry.name,
            provider: "chime.audio",
            source: src_abs,
            output: out_abs,
            options: opts,
            budgets: budgets
          )
          config.pipelines << pipeline
          existing_names << entry.name

          if !is_single_file && pick_bool(entry.emit_randomizer?, defs.try(&.emit_randomizer?)) == true
            rand_name = "#{entry.name}_randomizer"
            if existing_names.includes?(rand_name)
              raise ConfigError.new("Imported chime randomizer '#{rand_name}' from '#{manifest_path}' collides with an existing pipeline name")
            end
            rand_opts = {} of String => YAML::Any
            set_opt_str(rand_opts, "playback_mode", entry.randomizer_mode || defs.try(&.randomizer_mode))
            set_opt_float(rand_opts, "random_pitch", entry.random_pitch || defs.try(&.random_pitch))
            set_opt_float(rand_opts, "random_volume_offset_db", entry.random_volume_offset_db || defs.try(&.random_volume_offset_db))
            set_opt_str(rand_opts, "group_suffix_regex", entry.group_suffix_regex || defs.try(&.group_suffix_regex))
            set_opt_str(rand_opts, "output_suffix", entry.output_suffix || defs.try(&.output_suffix))

            config.pipelines << PipelineEntry.new(
              name: rand_name,
              provider: "chime.randomizer",
              source: out_abs,
              output: out_abs,
              depends_on: [entry.name],
              options: rand_opts
            )
            existing_names << rand_name
          end
        end
      rescue ex : Chime::Error
        raise ConfigError.new("Failed to import chime manifest '#{manifest_path}': #{ex.message}")
      end

      private def self.import_facet_pipeline(config : Config, json_path : String) : Nil
        facet_cfg = Facet::PipelineConfig.load(json_path)
        config.imported_facet_pipelines << facet_cfg
      rescue ex : Facet::Error
        raise ConfigError.new("Failed to import facet pipeline config '#{json_path}': #{ex.message}")
      end

      private def self.import_facet_budget(config : Config, json_path : String) : Nil
        budget_cfg = Facet::BudgetConfig.load(json_path)
        config.imported_facet_budgets << budget_cfg
      rescue ex : Facet::Error
        raise ConfigError.new("Failed to import facet budget config '#{json_path}': #{ex.message}")
      end

      private def self.pick_bool(primary : Bool?, fallback : Bool?) : Bool?
        primary.nil? ? fallback : primary
      end

      private def self.set_opt_int(opts : Hash(String, YAML::Any), key : String, val : Int32?) : Nil
        opts[key] = YAML::Any.new(val.to_i64) if val
      end

      private def self.set_opt_int64(opts : Hash(String, YAML::Any), key : String, val : Int64?) : Nil
        opts[key] = YAML::Any.new(val) if val
      end

      private def self.set_opt_float(opts : Hash(String, YAML::Any), key : String, val : Float64?) : Nil
        opts[key] = YAML::Any.new(val) if val
      end

      private def self.set_opt_str(opts : Hash(String, YAML::Any), key : String, val : String?) : Nil
        opts[key] = YAML::Any.new(val) if val
      end

      private def self.set_opt_bool(opts : Hash(String, YAML::Any), key : String, val : Bool?) : Nil
        opts[key] = YAML::Any.new(val) unless val.nil?
      end
    end
  end
end
