require "strata"

module Geode
  module Providers
    # Built-in MaxRects 2D sprite atlas packer backed in-process by the `strata` shard.
    class StrataAtlas < Provider
      DEFAULT_GLOBS = ["**/*.png", "**/*.webp", "**/*.jpg", "**/*.jpeg", "**/*.tga"]
      IMAGE_EXTS    = Set{".png", ".webp", ".jpg", ".jpeg", ".tga"}

      KNOWN_OPTIONS = Set{
        "name",
        "format",
        "max_width",
        "max_height",
        "padding",
        "extrude",
        "trim",
        "alpha_threshold",
        "bleed",
        "bleed_radius",
        "pot",
        "quality",
        "emit_json",
        "emit_godot_atlas",
        "emit_godot_sprite_frames",
        "fps",
      }

      KNOWN_BUDGETS = Set{
        "max_width",
        "max_height",
        "max_size",
        "max_file_size",
        "max_ram",
        "require_pot",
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
        "strata.atlas"
      end

      def version : String
        Strata::VERSION
      end

      def discover(pipeline : Manifest::PipelineEntry, ctx : Core::BuildContext) : Array(Core::WorkUnit)
        source_path = ctx.resolve_source(pipeline.source)
        files = Helpers.collect_matching_files(source_path, DEFAULT_GLOBS, pipeline.match, pipeline.exclude)
        return [] of Core::WorkUnit if files.empty?

        atlas_name = pipeline.option_string("name") || pipeline.name
        out_dir = File.expand_path(ctx.resolve_output(pipeline.output))
        out_fmt = Luster::Format.parse(pipeline.option_string("format") || "png")
        expected = [File.join(out_dir, "#{atlas_name}_0#{out_fmt.extension}")]

        [
          Core::WorkUnit.new(
            id: "#{pipeline.name}:#{atlas_name}",
            pipeline: pipeline,
            provider_name: name,
            inputs: files.sort!,
            output_dir: out_dir,
            expected_outputs: expected,
            depends_on_pipelines: pipeline.depends_on.dup,
            meta: {
              "atlas_name" => atlas_name,
              "source_dir" => File.expand_path(source_path),
            }
          ),
        ]
      rescue ex : Strata::Error | Luster::Error
        raise ProviderError.new("strata.atlas discover failed for '#{pipeline.name}': #{ex.message}")
      end

      def fingerprint(unit : Core::WorkUnit, ctx : Core::BuildContext) : String
        rel_out = Helpers.relative_posix(unit.output_dir, ctx.res_root)
        "strata.atlas|#{Helpers.canonical_yaml_signature(unit.pipeline.options)}|target=#{ctx.manifest.target}|rel_out=#{rel_out}"
      end

      def cook(unit : Core::WorkUnit, ctx : Core::BuildContext) : Core::CookOutcome
        started = Time.instant
        source_dir = unit.meta["source_dir"]
        inputs = unit.inputs.map do |path|
          stem = if File.file?(source_dir)
                   File.basename(path, File.extname(path))
                 else
                   rel = Helpers.relative_posix(path, source_dir)
                   rel.sub(/\.[^.\/]+\z/, "")
                 end
          img = Luster.read(path, color_space: Luster::ColorSpace::SRGB)
          {stem, img}
        end

        opts = build_pack_options(unit, ctx)
        result = Strata::Atlas::Packer.pack(inputs, opts)

        artifacts = [] of Core::Artifact
        result.page_paths.each do |page_path|
          artifacts << Helpers.build_artifact(page_path, name, unit.pipeline.name, ctx, kind: "atlas")
        end
        if mp = result.manifest_path
          artifacts << Helpers.build_artifact(mp, name, unit.pipeline.name, ctx, kind: "manifest")
        end
        result.resource_paths.each do |res_path|
          artifacts << Helpers.build_artifact(res_path, name, unit.pipeline.name, ctx, kind: "resource")
        end

        warnings = result.warnings.map do |msg|
          Core::Diagnostic.new(
            severity: Core::Severity::Warning,
            provider: name,
            pipeline: unit.pipeline.name,
            path: unit.output_dir,
            rule: "strata.atlas.warning",
            message: msg
          )
        end

        elapsed = (Time.instant - started).total_milliseconds
        Core::CookOutcome.new(unit_id: unit.id, artifacts: artifacts, warnings: warnings, duration_ms: elapsed)
      rescue ex : Strata::Error | Luster::Error
        raise ProviderError.new("strata.atlas cook failed for '#{unit.id}': #{ex.message}")
      end

      def check(unit : Core::WorkUnit, ctx : Core::BuildContext) : Array(Core::Diagnostic)
        pages = existing_page_paths(unit)
        return [] of Core::Diagnostic if pages.empty?

        cfg = build_check_config(unit.pipeline, ctx)
        report = Strata::Checker.run(pages, cfg)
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
        raise ProviderError.new("strata.atlas check failed for '#{unit.id}': #{ex.message}")
      end

      def inspect(unit : Core::WorkUnit, ctx : Core::BuildContext) : Array(Core::AssetRecord)
        existing_page_paths(unit).map do |page_path|
          info = Strata.inspect_file(page_path)
          ram_bytes = info.width.to_i64 * info.height.to_i64 * 4_i64
          Core::AssetRecord.new(
            path: page_path,
            logical_path: ctx.logical_path(page_path),
            provider: name,
            pipeline: unit.pipeline.name,
            category: "atlas",
            disk_bytes: info.file_size,
            vram_bytes: ram_bytes,
            width: info.width,
            height: info.height,
            mip_levels: info.mip_levels,
            format: info.format.label
          )
        end
      rescue ex : Strata::Error | Luster::Error
        raise ProviderError.new("strata.atlas inspect failed for '#{unit.id}': #{ex.message}")
      end

      private def existing_page_paths(unit : Core::WorkUnit) : Array(String)
        return [] of String unless Dir.exists?(unit.output_dir)
        atlas_name = unit.meta["atlas_name"]
        prefix = "#{atlas_name}_"
        Dir.children(unit.output_dir).sort!.compact_map do |entry|
          next unless entry.starts_with?(prefix)
          ext = File.extname(entry).downcase
          next unless IMAGE_EXTS.includes?(ext)
          stem = File.basename(entry, ext)
          suffix = stem.lchop(prefix)
          next unless suffix.to_i?
          full = File.join(unit.output_dir, entry)
          File.file?(full) ? full : nil
        end
      end

      private def build_pack_options(unit : Core::WorkUnit, ctx : Core::BuildContext) : Strata::Atlas::PackOptions
        p = unit.pipeline
        Strata::Atlas::PackOptions.new(
          output_dir: unit.output_dir,
          name: unit.meta["atlas_name"],
          max_width: p.option_int("max_width") || 2048,
          max_height: p.option_int("max_height") || 2048,
          padding: p.option_int("padding") || 2,
          extrude: p.option_int("extrude") || 1,
          trim: p.option_bool("trim").nil? ? true : (p.option_bool("trim") == true),
          alpha_threshold: (p.option_float("alpha_threshold") || 0.0).to_f32,
          bleed: p.option_bool("bleed").nil? ? true : (p.option_bool("bleed") == true),
          bleed_radius: p.option_int("bleed_radius") || 4,
          pot: p.option_bool("pot") == true,
          format: Luster::Format.parse(p.option_string("format") || "png"),
          quality: p.option_int("quality") || 90,
          emit_json: p.option_bool("emit_json").nil? ? true : (p.option_bool("emit_json") == true),
          emit_godot_atlas: p.option_bool("emit_godot_atlas") == true,
          emit_godot_sprite_frames: p.option_bool("emit_godot_sprite_frames") == true,
          fps: p.option_float("fps") || 12.0,
          res_root: ctx.manifest.target == "godot4" ? ctx.res_root : nil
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
