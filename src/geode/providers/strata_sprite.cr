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
        files = Helpers.collect_matching_files(source_path, DEFAULT_GLOBS, pipeline.match, pipeline.exclude)
        out_base = ctx.resolve_output(pipeline.output)
        out_fmt = Strata.parse_output_format(pipeline.option_string("format") || "png")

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
      rescue ex : Strata::Error | Luster::Error
        raise ProviderError.new("strata.sprite discover failed for '#{pipeline.name}': #{ex.message}")
      end

      def fingerprint(unit : Core::WorkUnit, ctx : Core::BuildContext) : String
        "strata.sprite|#{Helpers.canonical_yaml_signature(unit.pipeline.options)}"
      end

      def cook(unit : Core::WorkUnit, ctx : Core::BuildContext) : Core::CookOutcome
        started = Time.instant
        input_path = unit.inputs.first
        out_path = unit.meta["output_path"]
        p = unit.pipeline
        opts = build_cook_options(p)

        result = Strata::Cooker.cook_file(
          input_path,
          out_path,
          opts,
          frame: p.option_int("frame") || 0,
          only_layers: p.option_string_array("layers"),
          exclude_layers: p.option_string_array("exclude_layers"),
          include_hidden: p.option_bool("include_hidden") == true
        )
        artifact = Helpers.build_artifact(out_path, name, unit.pipeline.name, ctx, kind: "sprite")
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
        Core::CookOutcome.new(unit_id: unit.id, artifacts: [artifact], warnings: warnings, duration_ms: elapsed)
      rescue ex : Strata::Error | Luster::Error
        raise ProviderError.new("strata.sprite cook failed for '#{unit.id}': #{ex.message}")
      end

      def check(unit : Core::WorkUnit, ctx : Core::BuildContext) : Array(Core::Diagnostic)
        out_path = unit.meta["output_path"]
        return [] of Core::Diagnostic unless File.file?(out_path)

        cfg = StrataHelpers.build_sprite_check_config(unit.pipeline, ctx)
        report = Strata::Checker.run([out_path], cfg)
        StrataHelpers.map_checker_issues(report.issues, name, unit.pipeline.name)
      rescue ex : Strata::Error | Luster::Error
        raise ProviderError.new("strata.sprite check failed for '#{unit.id}': #{ex.message}")
      end

      def inspect(unit : Core::WorkUnit, ctx : Core::BuildContext) : Array(Core::AssetRecord)
        out_path = unit.meta["output_path"]
        return [] of Core::AssetRecord unless File.file?(out_path)

        info = Strata.inspect_file(out_path)
        ram_bytes = StrataHelpers.estimate_2d_vram_bytes(out_path, info, ctx)
        [
          Core::AssetRecord.new(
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
          ),
        ]
      rescue ex : Strata::Error | Luster::Error
        raise ProviderError.new("strata.sprite inspect failed for '#{unit.id}': #{ex.message}")
      end

      private def build_cook_options(pipeline : Manifest::PipelineEntry) : Strata::CookOptions
        Strata::CookOptions.new(
          format: Luster::Format.parse(pipeline.option_string("format") || "png"),
          quality: pipeline.option_int("quality") || 90,
          max_size: pipeline.option_int("max_size"),
          width: pipeline.option_int("width"),
          height: pipeline.option_int("height"),
          scale: pipeline.option_float("scale"),
          filter: pipeline.option_string("filter") || "lanczos",
          fit_mode: pipeline.option_string("fit_mode") || "stretch",
          trim: pipeline.option_bool("trim") == true,
          alpha_threshold: (pipeline.option_float("alpha_threshold") || 0.0).to_f32,
          bleed: pipeline.option_bool("bleed") == true,
          bleed_radius: pipeline.option_int("bleed_radius") || 4,
          pot: pipeline.option_bool("pot") == true,
          pot_mode: pipeline.option_string("pot_mode") || "stretch",
          margin: pipeline.option_int("margin") || 0,
          premultiply_alpha: pipeline.option_bool("premultiply_alpha") == true,
          sharpen_amount: pipeline.option_float("sharpen_amount"),
          sharpen_radius: pipeline.option_float("sharpen_radius") || 1.0,
          sharpen_threshold: pipeline.option_float("sharpen_threshold") || 0.0,
          vignette: pipeline.option_float("vignette"),
          vignette_softness: pipeline.option_float("vignette_softness") || 0.5,
          corner_radius: pipeline.option_float("corner_radius"),
          outline_width: pipeline.option_int("outline_width") || 0,
          outline_color: pipeline.option_string("outline_color") || "#000000ff",
          outline_expand: pipeline.option_bool("outline_expand") != false,
          shadow_offset_x: pipeline.option_int("shadow_offset_x") || 0,
          shadow_offset_y: pipeline.option_int("shadow_offset_y") || 0,
          shadow_blur: pipeline.option_float("shadow_blur") || 0.0,
          shadow_color: pipeline.option_string("shadow_color") || "#00000080",
          shadow_expand: pipeline.option_bool("shadow_expand") != false
        )
      end
    end
  end
end
