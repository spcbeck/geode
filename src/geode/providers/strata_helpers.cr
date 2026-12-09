require "random/secure"
require "strata"

module Geode
  module Providers
    # Shared helpers for `strata.sprite`, `strata.atlas`, `strata.tileset`, and `strata.svg`.
    module StrataHelpers
      SPRITE_BUDGETS = Set{
        "max_width",
        "max_height",
        "min_width",
        "min_height",
        "max_size",
        "max_file_size",
        "max_ram",
        "require_pot",
        "require_even_dimensions",
        "max_transparent_ratio",
        "max_wasted_margin_ratio",
        "forbid_unused_alpha",
        "forbid_fully_transparent",
        "forbid_semitransparent",
        "require_lossless",
        "strict",
      }

      def self.estimate_2d_vram_bytes(path : String, info : Luster::ImageInfo, ctx : Core::BuildContext) : Int64
        import_path = "#{path}.import"
        vram_fmt : Luster::VramFormat? = nil
        mipmaps = false

        if File.file?(import_path)
          parsed = Strata::Godot::ImportAuditor.parse(File.read(import_path))
          if parsed.param("compress/mode") == "2"
            vram_str = ctx.manifest.budgets.try(&.vram_format) || "bc7"
            vram_fmt = Luster::VramFormat.parse(vram_str)
          end
          mipmaps = (parsed.param("mipmaps/generate") == "true")
        end

        Strata.estimate_vram_bytes(
          info.width,
          info.height,
          has_alpha: info.has_alpha?,
          vram_format: vram_fmt,
          mipmaps: mipmaps
        )
      end

      def self.parse_optional_bytes(val : YAML::Any?) : Int64?
        return unless val
        case raw = val.raw
        when Int64  then Core::Units.parse_bytes(raw)
        when String then Core::Units.parse_bytes(raw)
        end
      end

      def self.map_checker_issues(
        issues : Array(Strata::Checker::Issue),
        provider : String,
        pipeline : String,
      ) : Array(Core::Diagnostic)
        issues.map do |issue|
          Core::Diagnostic.new(
            severity: Core::Severity.parse(issue.severity.label),
            provider: provider,
            pipeline: pipeline,
            path: issue.path,
            rule: issue.rule,
            message: issue.message
          )
        end
      end

      def self.build_sprite_check_config(
        pipeline : Manifest::PipelineEntry,
        ctx : Core::BuildContext,
      ) : Strata::Checker::Config
        expect_premult = pipeline.option_bool("premultiply_alpha") == true ? true : nil
        Strata::Checker::Config.new(
          max_width: pipeline.budget_int("max_width"),
          max_height: pipeline.budget_int("max_height"),
          min_width: pipeline.budget_int("min_width"),
          min_height: pipeline.budget_int("min_height"),
          max_size: pipeline.budget_int("max_size"),
          max_file_size: parse_optional_bytes(pipeline.budgets["max_file_size"]?),
          max_ram_bytes: parse_optional_bytes(pipeline.budgets["max_ram"]?),
          require_pot: pipeline.budget_bool("require_pot") == true,
          require_even_dimensions: pipeline.budget_bool("require_even_dimensions") == true,
          max_transparent_ratio: pipeline.budget_float("max_transparent_ratio"),
          max_wasted_margin_ratio: pipeline.budget_float("max_wasted_margin_ratio"),
          forbid_unused_alpha: pipeline.budget_bool("forbid_unused_alpha") == true,
          forbid_fully_transparent: pipeline.budget_bool("forbid_fully_transparent") == true,
          forbid_semitransparent: pipeline.budget_bool("forbid_semitransparent") == true,
          require_lossless: pipeline.budget_bool("require_lossless") == true,
          target: ctx.manifest.target,
          strict: ctx.strict? || (pipeline.budget_bool("strict") == true),
          expect_premultiplied: expect_premult
        )
      end

      def self.write_image_atomic(
        path : String,
        image : Luster::Image,
        format : Luster::Format,
        quality : Int32,
      ) : Nil
        dir = File.dirname(path)
        Helpers.ensure_dir(dir)
        tmp = File.join(dir, ".#{File.basename(path)}.#{Random::Secure.hex(6)}.tmp")
        begin
          Luster.write(tmp, image, format: format, quality: quality)
          File.rename(tmp, path)
        rescue ex
          File.delete(tmp) if File.file?(tmp)
          raise ex
        end
      end
    end
  end
end
