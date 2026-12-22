require "strata"

module Geode
  module Providers
    # Built-in 2D sprite and UI texture cooker backed in-process by the `strata` shard.
    class StrataSprite < Provider
      DEFAULT_GLOBS = ["**/*.png", "**/*.webp", "**/*.jpg", "**/*.jpeg", "**/*.tga", "**/*.ase", "**/*.aseprite"]

      KNOWN_OPTIONS = Set{
        "format",
        "quality",
        "max_size",
        "width",
        "height",
        "scale",
        "filter",
        "fit_mode",
        "trim",
        "alpha_threshold",
        "bleed",
        "bleed_radius",
        "pot",
        "pot_mode",
        "margin",
        "premultiply_alpha",
        "sharpen_amount",
        "sharpen_radius",
        "sharpen_threshold",
        "vignette",
        "vignette_softness",
        "corner_radius",
        "outline_width",
        "outline_color",
        "outline_expand",
        "shadow_offset_x",
        "shadow_offset_y",
        "shadow_blur",
        "shadow_color",
        "shadow_expand",
        "quantize_colors",
        "dither",
        "dither_mode",
        "dither_strength",
        "palette_path",
        "lossless",
        "overlay_path",
        "overlay_fit",
        "strip_opaque_alpha",
        "png_level",
        "png_auto_palette",
        "ktx2_mode",
        "generate_mipmaps",
        "emit_normal",
        "normal_only",
        "normal_strength",
        "normal_bevel_width",
        "normal_luma_weight",
        "normal_filter",
        "lut_path",
        "lut_strength",
        "lut_space",
        "frame",
        "layers",
        "exclude_layers",
        "include_hidden",
      }

      KNOWN_BUDGETS = StrataHelpers::SPRITE_BUDGETS

      def known_option_keys : Set(String)?
        KNOWN_OPTIONS
      end

      def known_budget_keys : Set(String)?
        KNOWN_BUDGETS
      end

      def name : String
        "strata.sprite"
      end

      def version : String
        Strata::VERSION
      end

      def discover(pipeline : Manifest::PipelineEntry, ctx : Core::BuildContext) : Array(Core::WorkUnit)
        source_path = ctx.resolve_pipeline_source(pipeline)
        files = Helpers.collect_matching_files(source_path, DEFAULT_GLOBS, pipeline.match, pipeline.exclude, path_filter: ctx.path_filter)
        out_base = ctx.resolve_output(pipeline.output)

        files.map do |input_path|
          rel_path = File.file?(source_path) ? File.basename(input_path) : Helpers.relative_posix(input_path, source_path)
          unit_pipeline = pipeline.resolve_overrides_for(rel_path)
          out_fmt = Strata.parse_output_format(unit_pipeline.option_string("format") || "png")
          rel_dir = File.dirname(rel_path)
          unit_out_dir = rel_dir == "." ? out_base : File.join(out_base, rel_dir)
          stem = File.basename(input_path, File.extname(input_path))
          out_path = File.expand_path(File.join(unit_out_dir, "#{stem}#{out_fmt.extension}"))
          expected = [out_path]
          meta = {"output_path" => out_path, "rel_path" => rel_path}

          if unit_pipeline.option_bool("emit_normal") == true
            normal_path = File.expand_path(File.join(unit_out_dir, "#{stem}_n#{out_fmt.extension}"))
            expected << normal_path
            meta["normal_output_path"] = normal_path
          end

          inputs = [input_path]
          {"overlay_path", "lut_path", "palette_path"}.each do |sidecar_key|
            if sc_abs = StrataHelpers.resolve_sidecar_path(unit_pipeline.option_string(sidecar_key), ctx)
              inputs << sc_abs if File.file?(sc_abs)
            end
          end

          Core::WorkUnit.new(
            id: "#{pipeline.name}:#{rel_path}",
            pipeline: unit_pipeline,
            provider_name: name,
            inputs: inputs.uniq,
            output_dir: File.expand_path(unit_out_dir),
            expected_outputs: expected,
            depends_on_pipelines: unit_pipeline.depends_on.dup,
            meta: meta
          )
        end
      rescue ex : Strata::Error | Luster::Error
        raise ProviderError.new("strata.sprite discover failed for '#{pipeline.name}': #{ex.message}")
      end

      def fingerprint(unit : Core::WorkUnit, ctx : Core::BuildContext) : String
        overlay_hash = StrataHelpers.sidecar_file_hash(unit.pipeline.option_string("overlay_path"), ctx)
        lut_hash = StrataHelpers.sidecar_file_hash(unit.pipeline.option_string("lut_path"), ctx)
        pal_hash = StrataHelpers.sidecar_file_hash(unit.pipeline.option_string("palette_path"), ctx)
        "strata.sprite|#{Helpers.canonical_yaml_signature(unit.pipeline.options)}|overlay=#{overlay_hash}|lut=#{lut_hash}|pal=#{pal_hash}"
      end

      def cook(unit : Core::WorkUnit, ctx : Core::BuildContext) : Core::CookOutcome
        started = Time.instant
        input_path = unit.inputs.first
        out_path = unit.meta["output_path"]
        p = unit.pipeline
        opts = StrataHelpers.build_cook_options(p, ctx: ctx, include_resize: true)

        result = Strata::Cooker.cook_file(
          input_path,
          out_path,
          opts,
          frame: p.option_int("frame") || 0,
          only_layers: p.option_string_array("layers"),
          exclude_layers: p.option_string_array("exclude_layers"),
          include_hidden: p.option_bool("include_hidden") == true
        )
        artifacts = [Helpers.build_artifact(out_path, name, unit.pipeline.name, ctx, kind: "sprite")]
        if (norm_path = result.normal_output_path) && File.file?(norm_path)
          artifacts << Helpers.build_artifact(norm_path, name, unit.pipeline.name, ctx, kind: "sprite")
        end
        warnings = result.warnings.map do |msg|
          Core::Diagnostic.new(
            severity: Core::Severity::Warning,
            provider: name,
            pipeline: unit.pipeline.name,
            path: out_path,
            rule: "strata.sprite.warning",
            message: msg
          )
        end

        elapsed = (Time.instant - started).total_milliseconds
        Core::CookOutcome.new(unit_id: unit.id, artifacts: artifacts, warnings: warnings, duration_ms: elapsed)
      rescue ex : Strata::Error | Luster::Error
        raise ProviderError.new("strata.sprite cook failed for '#{unit.id}': #{ex.message}")
      end

      def check(unit : Core::WorkUnit, ctx : Core::BuildContext) : Array(Core::Diagnostic)
        out_path = unit.meta["output_path"]
        return [] of Core::Diagnostic unless File.file?(out_path)

        cfg = StrataHelpers.build_sprite_check_config(unit.pipeline, ctx)
        report = Strata::Checker.run([out_path], cfg)
        diagnostics = StrataHelpers.map_checker_issues(report.issues, name, unit.pipeline.name)
        diagnostics.concat(StrataHelpers.check_extra_budgets([out_path], unit.pipeline, name, ctx))
        diagnostics
      rescue ex : Strata::Error | Luster::Error
        raise ProviderError.new("strata.sprite check failed for '#{unit.id}': #{ex.message}")
      end

      def inspect(unit : Core::WorkUnit, ctx : Core::BuildContext) : Array(Core::AssetRecord)
        out_path = unit.meta["output_path"]
        return [] of Core::AssetRecord unless File.file?(out_path)

        records = [] of Core::AssetRecord
        info = Strata.inspect_file(out_path)
        ram_bytes = StrataHelpers.estimate_2d_vram_bytes(out_path, info, ctx)
        records << Core::AssetRecord.new(
          path: out_path,
          logical_path: ctx.logical_path(out_path),
          provider: name,
          pipeline: unit.pipeline.name,
          category: "sprite",
          disk_bytes: info.file_size,
          vram_bytes: ram_bytes,
          width: info.width,
          height: info.height,
          mip_levels: info.mip_levels,
          format: info.format.label,
          meta: {"has_alpha" => info.has_alpha?.to_s}
        )

        if (norm_path = unit.meta["normal_output_path"]?) && File.file?(norm_path)
          n_info = Strata.inspect_file(norm_path)
          n_ram = StrataHelpers.estimate_2d_vram_bytes(norm_path, n_info, ctx)
          records << Core::AssetRecord.new(
            path: norm_path,
            logical_path: ctx.logical_path(norm_path),
            provider: name,
            pipeline: unit.pipeline.name,
            category: "sprite",
            disk_bytes: n_info.file_size,
            vram_bytes: n_ram,
            width: n_info.width,
            height: n_info.height,
            mip_levels: n_info.mip_levels,
            format: n_info.format.label,
            meta: {"has_alpha" => n_info.has_alpha?.to_s, "role" => "normal"}
          )
        end

        records
      rescue ex : Strata::Error | Luster::Error
        raise ProviderError.new("strata.sprite inspect failed for '#{unit.id}': #{ex.message}")
      end
    end
  end
end
