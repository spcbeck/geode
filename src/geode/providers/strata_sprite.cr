require "strata"

module Geode
  module Providers
    # Built-in 2D sprite and UI texture cooker backed in-process by the `strata` shard.
    class StrataSprite < Provider
      DEFAULT_GLOBS = ["**/*.png", "**/*.webp", "**/*.jpg", "**/*.jpeg", "**/*.tga"]

      KNOWN_OPTIONS = Set{
        "format",
        "quality",
        "max_size",
        "width",
        "height",
        "filter",
        "trim",
        "alpha_threshold",
        "bleed",
        "bleed_radius",
        "pot",
      }

      KNOWN_BUDGETS = Set{
        "max_width",
        "max_height",
        "max_size",
        "max_file_size",
        "max_ram",
        "require_pot",
        "max_transparent_ratio",
        "max_wasted_margin_ratio",
        "forbid_unused_alpha",
        "require_lossless",
        "strict",
      }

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
        source_path = ctx.resolve_source(pipeline.source)
        files = Helpers.collect_matching_files(source_path, DEFAULT_GLOBS, pipeline.match, pipeline.exclude)
        out_base = ctx.resolve_output(pipeline.output)
        out_fmt = Luster::Format.parse(pipeline.option_string("format") || "png")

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
        opts = build_cook_options(unit.pipeline)

        result = Strata::Cooker.cook_file(input_path, out_path, opts)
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

        cfg = build_check_config(unit.pipeline, ctx)
        report = Strata::Checker.run([out_path], cfg)
        report.issues.map do |issue|
          Core::Diagnostic.new(
            severity: Core::Severity.parse(issue.severity),
            provider: name,
            pipeline: unit.pipeline.name,
            path: issue.path,
            rule: issue.rule,
            message: issue.message
          )
        end
      rescue ex : Strata::Error | Luster::Error
        raise ProviderError.new("strata.sprite check failed for '#{unit.id}': #{ex.message}")
      end

      def inspect(unit : Core::WorkUnit, ctx : Core::BuildContext) : Array(Core::AssetRecord)
        out_path = unit.meta["output_path"]
        return [] of Core::AssetRecord unless File.file?(out_path)

        info = Strata.inspect_file(out_path)
        ram_bytes = info.width.to_i64 * info.height.to_i64 * 4_i64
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
            format: info.format.label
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
          filter: pipeline.option_string("filter") || "lanczos",
          trim: pipeline.option_bool("trim") == true,
          alpha_threshold: (pipeline.option_float("alpha_threshold") || 0.0).to_f32,
          bleed: pipeline.option_bool("bleed") == true,
          bleed_radius: pipeline.option_int("bleed_radius") || 4,
          pot: pipeline.option_bool("pot") == true
        )
      end

      private def build_check_config(pipeline : Manifest::PipelineEntry, ctx : Core::BuildContext) : Strata::Checker::Config
        Strata::Checker::Config.new(
          max_width: pipeline.budget_int("max_width"),
          max_height: pipeline.budget_int("max_height"),
          max_size: pipeline.budget_int("max_size"),
          max_file_size: parse_optional_bytes(pipeline.budgets["max_file_size"]?),
          max_ram_bytes: parse_optional_bytes(pipeline.budgets["max_ram"]?),
          require_pot: pipeline.budget_bool("require_pot") == true,
          max_transparent_ratio: pipeline.budget_float("max_transparent_ratio"),
          max_wasted_margin_ratio: pipeline.budget_float("max_wasted_margin_ratio"),
          forbid_unused_alpha: pipeline.budget_bool("forbid_unused_alpha") == true,
          require_lossless: pipeline.budget_bool("require_lossless") == true,
          target: ctx.manifest.target,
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
