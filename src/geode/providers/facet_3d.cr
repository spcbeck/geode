require "facet"
require "file_utils"

module Geode
  module Providers
    # Built-in 3D/glTF 2.0 provider backed in-process by the `facet` shard.
    class Facet3D < Provider
      DEFAULT_GLOBS = ["**/*.glb", "**/*.gltf"]

      def name : String
        "facet.3d"
      end

      def version : String
        Facet::VERSION
      end

      def discover(pipeline : Manifest::PipelineEntry, ctx : Core::BuildContext) : Array(Core::WorkUnit)
        source_path = ctx.resolve_source(pipeline.source)
        files = Helpers.collect_matching_files(source_path, DEFAULT_GLOBS, pipeline.match, pipeline.exclude)
        out_base = ctx.resolve_output(pipeline.output)
        out_ext = pipeline.option_string("output_ext") || ".glb"
        out_ext = ".#{out_ext}" unless out_ext.starts_with?('.')

        files.map do |input_path|
          rel_path = File.file?(source_path) ? File.basename(input_path) : Helpers.relative_posix(input_path, source_path)
          rel_dir = File.dirname(rel_path)
          unit_out_dir = rel_dir == "." ? out_base : File.join(out_base, rel_dir)
          stem = File.basename(input_path, File.extname(input_path))
          out_path = File.expand_path(File.join(unit_out_dir, "#{stem}#{out_ext}"))

          Core::WorkUnit.new(
            id: "#{pipeline.name}:#{rel_path}",
            pipeline: pipeline,
            provider_name: name,
            inputs: [input_path],
            output_dir: File.expand_path(unit_out_dir),
            expected_outputs: [out_path],
            depends_on_pipelines: pipeline.depends_on.dup,
            meta: {
              "output_path" => out_path,
              "rel_path"    => rel_path,
              "stem"        => stem,
            }
          )
        end
      end

      def fingerprint(unit : Core::WorkUnit, ctx : Core::BuildContext) : String
        "facet.3d|#{Helpers.canonical_yaml_signature(unit.pipeline.options)}|target=#{ctx.manifest.target}"
      end

      def cook(unit : Core::WorkUnit, ctx : Core::BuildContext) : Core::CookOutcome
        started = Time.instant
        input_path = unit.inputs.first
        out_path = unit.meta["output_path"]
        Helpers.ensure_dir(unit.output_dir)

        opt_opts = build_optimize_options(unit.pipeline)
        Facet.optimize(input_path, out_path, opt_opts, cache_dir: nil)

        artifacts = [Helpers.build_artifact(out_path, name, unit.pipeline.name, ctx, kind: "mesh")]

        if lod_spec = unit.pipeline.option_string("lod_tiers")
          unless lod_spec.strip.empty?
            lod_opts = build_lod_options(unit.pipeline, lod_spec, unit.output_dir)
            lod_report = Facet.lod(out_path, lod_opts)
            lod_report.tiers.each do |tier|
              artifacts << Helpers.build_artifact(tier.output, name, unit.pipeline.name, ctx, kind: "lod")
            end
          end
        end

        elapsed = (Time.instant - started).total_milliseconds
        Core::CookOutcome.new(unit_id: unit.id, artifacts: artifacts, duration_ms: elapsed)
      rescue ex : Facet::Error
        raise ProviderError.new("facet.3d failed on '#{unit.inputs.first?}': #{ex.message}")
      end

      def check(unit : Core::WorkUnit, ctx : Core::BuildContext) : Array(Core::Diagnostic)
        paths = existing_outputs(unit)
        return [] of Core::Diagnostic if paths.empty?

        base_cfg = build_check_config(unit.pipeline, ctx)
        imported_budgets = ctx.manifest.imported_facet_budgets
        explicit_keys = Set(String).new(unit.pipeline.budgets.keys)
        explicit_keys << "check_animation_overlaps" if explicit_keys.includes?("no_anim_overlaps")
        explicit_keys << "strict" if ctx.strict?

        diagnostics = [] of Core::Diagnostic

        paths.each do |path|
          cfg = resolve_check_config_for(path, base_cfg, explicit_keys, imported_budgets)
          result = Facet.check(path, cfg)
          result.issues.each do |issue|
            sev = case issue.severity.downcase
                  when "warning" then Core::Severity::Warning
                  when "info"    then Core::Severity::Info
                  else                Core::Severity::Error
                  end
            diagnostics << Core::Diagnostic.new(
              severity: sev,
              provider: name,
              pipeline: unit.pipeline.name,
              path: path,
              rule: "facet.#{issue.code}",
              message: issue.message
            )
          end
        end

        diagnostics
      rescue ex : Facet::Error
        raise ProviderError.new("facet.3d check failed for '#{unit.id}': #{ex.message}")
      end

      def inspect(unit : Core::WorkUnit, ctx : Core::BuildContext) : Array(Core::AssetRecord)
        paths = existing_outputs(unit)
        paths.map do |path|
          report = Facet.inspect(path)
          Core::AssetRecord.new(
            path: path,
            logical_path: ctx.logical_path(path),
            provider: name,
            pipeline: unit.pipeline.name,
            category: "3d",
            disk_bytes: report.file_size,
            vram_bytes: report.byte_breakdown.total_estimated_vram_bytes,
            triangles: report.triangles,
            draw_calls: report.draw_calls,
            format: report.format,
            meta: {
              "meshes"    => report.meshes.to_s,
              "materials" => report.materials.to_s,
              "images"    => report.images.to_s,
            }
          )
        end
      rescue ex : Facet::Error
        raise ProviderError.new("facet.3d inspect failed for '#{unit.id}': #{ex.message}")
      end

      private def existing_outputs(unit : Core::WorkUnit) : Array(String)
        out_path = unit.meta["output_path"]
        paths = [] of String
        paths << out_path if File.file?(out_path)

        stem = unit.meta["stem"]? || File.basename(out_path, File.extname(out_path))
        ext = File.extname(out_path)
        Dir.glob(File.join(unit.output_dir, "#{stem}_lod*#{ext}")).sort!.each do |lod_path|
          paths << lod_path if File.file?(lod_path) && lod_path != out_path
        end
        paths
      end

      private def build_optimize_options(pipeline : Manifest::PipelineEntry) : Facet::Transforms::OptimizeOptions
        Facet::Transforms::OptimizeOptions.new(
          dedup: pick_bool(pipeline.option_bool("dedup"), true),
          join: pick_bool(pipeline.option_bool("join"), false),
          join_keep_nodes: pick_bool(pipeline.option_bool("join_keep_nodes"), false),
          join_keep_largest_name: pick_bool(pipeline.option_bool("join_keep_largest_name"), false),
          join_preserve_prefixes: pipeline.option_string_array("preserve_prefixes") || [] of String,
          join_preserve_nodes: pipeline.option_string_array("preserve_nodes") || [] of String,
          join_preserve_globs: pipeline.option_string_array("preserve_globs") || [] of String,
          join_preserve_markers: pipeline.option_string_array("preserve_markers") || [] of String,
          join_preserve_materials: pipeline.option_string_array("preserve_materials") || [] of String,
          join_merge_identical_anims: pick_bool(pipeline.option_bool("merge_identical_anims"), false),
          weld: pick_bool(pipeline.option_bool("weld"), true),
          weld_tolerance: pipeline.option_float("weld_tolerance") || 1e-4,
          simplify_ratio: pipeline.option_float("simplify_ratio"),
          simplify_error: pipeline.option_float("simplify_error") || 0.01,
          simplify_lock_border: pick_bool(pipeline.option_bool("simplify_lock_border"), false),
          tangents: pick_bool(pipeline.option_bool("tangents"), false),
          reorder: pick_bool(pipeline.option_bool("reorder"), true),
          anim_resample: pick_bool(pipeline.option_bool("anim_resample"), false),
          anim_tolerance: pipeline.option_float("anim_tolerance") || 1e-4,
          prune: pick_bool(pipeline.option_bool("prune"), true),
          strip_default_extensions: pick_bool(pipeline.option_bool("strip_default_extensions"), false),
          resize_max_size: pipeline.option_int("max_texture_size"),
          resize_format: pipeline.option_string("format"),
          resize_quality: pipeline.option_int("quality") || 85,
          resize_filter: pipeline.option_string("filter") || "lanczos",
          resize_pow2: pick_bool(pipeline.option_bool("pow2"), false),
          resize_lossless: pick_bool(pipeline.option_bool("lossless"), false),
          resize_lossless_data: pick_bool(pipeline.option_bool("lossless_data"), false),
          resize_ktx2_mode: pipeline.option_string("ktx2_mode") || "auto",
          resize_color_max_size: pipeline.option_int("color_max_size"),
          resize_normal_max_size: pipeline.option_int("normal_max_size"),
          resize_orm_max_size: pipeline.option_int("orm_max_size"),
          resize_emissive_max_size: pipeline.option_int("emissive_max_size"),
          normalize: pick_bool(pipeline.option_bool("normalize"), false),
          normalize_center: pick_bool(pipeline.option_bool("normalize_center"), true),
          normalize_ground: pick_bool(pipeline.option_bool("normalize_ground"), false),
          normalize_scale_to: pipeline.option_float("normalize_scale_to"),
          quantize: pick_bool(pipeline.option_bool("quantize"), false),
          compress: pick_bool(pipeline.option_bool("compress"), false)
        )
      end

      private def build_lod_options(
        pipeline : Manifest::PipelineEntry,
        lod_spec : String,
        output_dir : String,
      ) : Facet::Transforms::LodOptions
        tiers = Facet::Transforms::Lod.parse_tiers(lod_spec)
        Facet::Transforms::LodOptions.new(
          tiers: tiers,
          error: pipeline.option_float("lod_error") || 0.01,
          lock_border: pick_bool(pipeline.option_bool("lod_lock_border"), false),
          weld: pick_bool(pipeline.option_bool("weld"), true),
          join: pick_bool(pipeline.option_bool("lod_join"), false),
          preserve_prefixes: pipeline.option_string_array("lod_preserve_prefixes") || pipeline.option_string_array("preserve_prefixes") || [] of String,
          preserve_nodes: pipeline.option_string_array("preserve_nodes") || [] of String,
          preserve_globs: pipeline.option_string_array("lod_preserve_globs") || pipeline.option_string_array("preserve_globs") || [] of String,
          preserve_markers: pipeline.option_string_array("lod_preserve_markers") || pipeline.option_string_array("preserve_markers") || [] of String,
          preserve_materials: pipeline.option_string_array("lod_preserve_materials") || pipeline.option_string_array("preserve_materials") || [] of String,
          merge_identical_anims: pick_bool(pipeline.option_bool("lod_merge_identical_anims"), false),
          texture_format: pipeline.option_string("format"),
          texture_quality: pipeline.option_int("quality") || 85,
          texture_filter: pipeline.option_string("filter") || "bilinear",
          pow2: pick_bool(pipeline.option_bool("pow2"), false),
          lossless: pick_bool(pipeline.option_bool("lossless"), false),
          lossless_data: pick_bool(pipeline.option_bool("lossless_data"), false),
          ktx2_mode: pipeline.option_string("ktx2_mode") || "auto",
          color_max_size: pipeline.option_int("color_max_size"),
          normal_max_size: pipeline.option_int("normal_max_size"),
          orm_max_size: pipeline.option_int("orm_max_size"),
          emissive_max_size: pipeline.option_int("emissive_max_size"),
          tangents: pick_bool(pipeline.option_bool("tangents"), false),
          quantize: pick_bool(pipeline.option_bool("quantize"), false),
          compress: pick_bool(pipeline.option_bool("compress"), false),
          output_dir: output_dir
        )
      end

      private def resolve_check_config_for(
        path : String,
        base_cfg : Facet::Checker::CheckConfig,
        explicit_keys : Set(String),
        imported_budgets : Array(Facet::BudgetConfig::BudgetConfigFile),
      ) : Facet::Checker::CheckConfig
        return base_cfg if imported_budgets.empty?
        if imported_budgets.size == 1
          return Facet::BudgetConfig.resolve_for(path, imported_budgets[0], base_cfg, explicit_keys)
        end

        combined_rules = [] of Facet::BudgetConfig::RuleConfig
        imported_budgets.each do |budget_file|
          if defs = budget_file.defaults
            cloned_def = Facet::BudgetConfig::RuleConfig.from_json(defs.to_json)
            cloned_def.match = "**/*"
            combined_rules << cloned_def
          end
          if rules = budget_file.rules
            combined_rules.concat(rules)
          end
        end

        combined = Facet::BudgetConfig::BudgetConfigFile.new(rules: combined_rules)
        Facet::BudgetConfig.resolve_for(path, combined, base_cfg, explicit_keys)
      end

      private def build_check_config(pipeline : Manifest::PipelineEntry, ctx : Core::BuildContext) : Facet::Checker::CheckConfig
        max_tris = parse_optional_count(pipeline.budgets["max_triangles"]?)
        min_tris = parse_optional_count(pipeline.budgets["min_triangles"]?)
        max_file = parse_optional_bytes(pipeline.budgets["max_file_size"]?)
        target_len = if val = pipeline.budgets["target_length"]?
                       case raw = val.raw
                       when Float64 then raw
                       when Int64   then raw.to_f64
                       end
                     end

        Facet::Checker::CheckConfig.new(
          max_triangles: max_tris,
          min_triangles: min_tris,
          max_draw_calls: pipeline.budget_int("max_draw_calls"),
          max_texture_size: pipeline.budget_int("max_texture_size"),
          max_file_size: max_file,
          require_pow2: pipeline.budget_bool("require_pow2") == true,
          strict: ctx.strict? || (pipeline.budget_bool("strict") == true),
          deep: pipeline.budget_bool("deep") == true,
          require_nodes: budget_string_array(pipeline, "require_nodes"),
          require_animations: budget_string_array(pipeline, "require_animations"),
          require_normals: pipeline.budget_bool("require_normals") == true,
          require_uvs: pipeline.budget_string("require_uvs"),
          target_length: target_len,
          check_animation_overlaps: pipeline.budget_bool("no_anim_overlaps") == true
        )
      end

      private def parse_optional_count(val : YAML::Any?) : Int64?
        return unless val
        case raw = val.raw
        when Int64  then Core::Units.parse_count(raw)
        when String then Core::Units.parse_count(raw)
        end
      end

      private def parse_optional_bytes(val : YAML::Any?) : Int64?
        return unless val
        case raw = val.raw
        when Int64  then Core::Units.parse_bytes(raw)
        when String then Core::Units.parse_bytes(raw)
        end
      end

      private def budget_string_array(pipeline : Manifest::PipelineEntry, key : String) : Array(String)
        return [] of String unless val = pipeline.budgets[key]?
        raw = val.raw
        return [] of String unless raw.is_a?(Array)
        raw.compact_map { |item| item.raw.nil? ? nil : item.raw.to_s }
      end

      private def pick_bool(val : Bool?, default : Bool) : Bool
        val.nil? ? default : val
      end
    end
  end
end
