require "luster"

module Geode
  module Providers
    # Shared budget rules and normal/ORM validation helpers for `luster.pbr` and `luster.sky`.
    module LusterHelpers
      LUSTER_BUDGETS = Set{
        "vram_format",
        "max_vram",
        "max_size",
        "color_max_size",
        "normal_max_size",
        "orm_max_size",
        "emissive_max_size",
        "data_max_size",
        "sky_max_size",
        "min_size",
        "max_file_size",
        "require_pot",
        "check_normal_maps",
        "check_pbr_channels",
        "check_orm",
        "min_channel_std",
        "forbid_unused_alpha",
        "include_unmatched",
        "strict",
      }

      def self.luster_target(ctx : Core::BuildContext) : Luster::Target?
        case ctx.manifest.target
        when "godot4" then Luster::Target::Godot4
        when "ue5"    then Luster::Target::UE5
        end
      end

      def self.build_checker_config(
        pipeline : Manifest::PipelineEntry,
        ctx : Core::BuildContext,
      ) : Luster::Checker::Config
        vram_fmt_str = pipeline.budget_string("vram_format") || ctx.manifest.budgets.try(&.vram_format) || "bc7"
        vram_fmt = Luster::VramFormat.parse(vram_fmt_str)
        max_vram = parse_optional_bytes(pipeline.budgets["max_vram"]?)

        Luster::Checker::Config.new(
          max_size: pipeline.budget_int("max_size"),
          color_max_size: pipeline.budget_int("color_max_size"),
          normal_max_size: pipeline.budget_int("normal_max_size"),
          orm_max_size: pipeline.budget_int("orm_max_size"),
          emissive_max_size: pipeline.budget_int("emissive_max_size"),
          data_max_size: pipeline.budget_int("data_max_size"),
          sky_max_size: pipeline.budget_int("sky_max_size"),
          require_pot: pipeline.budget_bool("require_pot") == true,
          max_vram_bytes: max_vram,
          vram_format: vram_fmt,
          target: luster_target(ctx),
          strict: ctx.strict? || (pipeline.budget_bool("strict") == true),
          check_normal_maps: pipeline.budget_bool("check_normal_maps") == true,
          check_pbr_channels: (pipeline.budget_bool("check_pbr_channels") == true) || (pipeline.budget_bool("check_orm") == true),
          min_channel_std: pipeline.budget_float("min_channel_std") || 0.005,
          forbid_unused_alpha: pipeline.budget_bool("forbid_unused_alpha") == true,
          include_unmatched: (pipeline.budget_bool("include_unmatched") == true) || (pipeline.option_bool("include_unmatched") == true),
          jobs: 1
        )
      end

      def self.check_extra_budgets(
        images : Array(String),
        pipeline : Manifest::PipelineEntry,
        provider : String,
        ctx : Core::BuildContext,
      ) : Array(Core::Diagnostic)
        diagnostics = [] of Core::Diagnostic
        min_size = pipeline.budget_int("min_size")
        max_file_size = parse_optional_bytes(pipeline.budgets["max_file_size"]?)

        return diagnostics if min_size.nil? && max_file_size.nil?

        images.each do |path|
          next unless File.file?(path)
          info = ctx.inspect_image(path)

          if min_px = min_size
            if info.width < min_px || info.height < min_px
              diagnostics << Core::Diagnostic.new(
                severity: Core::Severity::Error,
                provider: provider,
                pipeline: pipeline.name,
                path: path,
                rule: "luster.min_size",
                message: "Dimensions #{info.width}x#{info.height} are below min_size #{min_px}"
              )
            end
          end

          if max_fs = max_file_size
            if info.file_size > max_fs
              diagnostics << Core::Diagnostic.new(
                severity: Core::Severity::Error,
                provider: provider,
                pipeline: pipeline.name,
                path: path,
                rule: "luster.max_file_size",
                message: "File size #{info.file_size} bytes exceeds max_file_size #{max_fs} bytes"
              )
            end
          end
        end

        diagnostics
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
