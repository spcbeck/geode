require "crystalline"
require "facet"

module Geode
  module Providers
    # Built-in procedural 3D geometry synthesizer backed in-process by `Crystalline`.
    class CrystallineGeo < Provider
      DEFAULT_GLOBS = ["**/*.cryst.yml", "**/*.cryst.yaml", "**/*.geo.yml", "**/*.geo.yaml"]

      KNOWN_OPTIONS = Set{
        "seed",
        "seed_offset",
        "seed_step",
        "variations",
        "variation_pattern",
        "emit_uv2",
        "uv2_margin",
        "emit_physics",
        "physics_shape",
        "physics_mass",
        "params",
      }

      KNOWN_BUDGETS = Set{
        "max_triangles",
        "min_triangles",
        "max_draw_calls",
        "max_file_size",
        "require_normals",
        "require_uvs",
        "check_degenerate_tris",
        "check_non_manifold",
        "require_physics_collider",
        "deep",
        "strict",
      }

      private record PlannedVariation,
        recipe : Crystalline::Recipe,
        output_path : String,
        seed : UInt64

      def known_option_keys : Set(String)?
        KNOWN_OPTIONS
      end

      def known_budget_keys : Set(String)?
        KNOWN_BUDGETS
      end

      def name : String
        "crystalline.geo"
      end

      def version : String
        Crystalline::VERSION
      end

      def discover(pipeline : Manifest::PipelineEntry, ctx : Core::BuildContext) : Array(Core::WorkUnit)
        source_path = ctx.resolve_pipeline_source(pipeline)
        files = Helpers.collect_matching_files(source_path, DEFAULT_GLOBS, pipeline.match, pipeline.exclude, path_filter: ctx.path_filter)
        out_base = ctx.resolve_output(pipeline.output)

        files.map do |input_path|
          rel_path = File.file?(source_path) ? File.basename(input_path) : Helpers.relative_posix(input_path, source_path)
          unit_pipeline = pipeline.resolve_overrides_for(rel_path)
          rel_dir = File.dirname(rel_path)
          unit_out_dir = File.expand_path(rel_dir == "." ? out_base : File.join(out_base, rel_dir))
          plan = resolve_recipe_plan(input_path, unit_out_dir, unit_pipeline)
          expected = plan.map(&.output_path)

          Core::WorkUnit.new(
            id: "#{pipeline.name}:#{rel_path}",
            pipeline: unit_pipeline,
            provider_name: name,
            inputs: [input_path],
            output_dir: unit_out_dir,
            expected_outputs: expected,
            depends_on_pipelines: unit_pipeline.depends_on.dup,
            meta: {"recipe_path" => input_path, "rel_path" => rel_path}
          )
        end
      rescue ex : Crystalline::Error
        raise ProviderError.new("crystalline.geo discover failed for '#{pipeline.name}': #{ex.message}")
      end

      def fingerprint(unit : Core::WorkUnit, ctx : Core::BuildContext) : String
        "crystalline.geo|#{Helpers.canonical_yaml_signature(unit.pipeline.options)}|target=#{ctx.manifest.target}|staging=#{unit.pipeline.staging?}"
      end

      def cook(unit : Core::WorkUnit, ctx : Core::BuildContext) : Core::CookOutcome
        started = Time.instant
        recipe_path = unit.meta["recipe_path"]
        plan = resolve_recipe_plan(recipe_path, unit.output_dir, unit.pipeline)
        Helpers.ensure_dir(unit.output_dir)

        artifacts = [] of Core::Artifact
        plan.each do |entry|
          Helpers.ensure_dir(File.dirname(entry.output_path))
          doc = Crystalline.generate(entry.recipe)
          Crystalline::GlbWriter.write(doc, entry.output_path)
          artifacts << Helpers.build_artifact(entry.output_path, name, unit.pipeline.name, ctx, kind: "mesh")
        end

        elapsed = (Time.instant - started).total_milliseconds
        Core::CookOutcome.new(unit_id: unit.id, artifacts: artifacts, duration_ms: elapsed)
      rescue ex : Crystalline::Error
        raise ProviderError.new("crystalline.geo cook failed for '#{unit.id}': #{ex.message}")
      end

      def check(unit : Core::WorkUnit, ctx : Core::BuildContext) : Array(Core::Diagnostic)
        diagnostics = [] of Core::Diagnostic
        unit.expected_outputs.each do |path|
          next unless File.file?(path)
          cfg = build_check_config(unit.pipeline, ctx)
          result = Facet.check(path, cfg)
          result.issues.each do |issue|
            sev = case issue.severity.downcase
                  when "warning" then Core::Severity::Warning
                  when "info"    then Core::Severity::Info
                  else                Core::Severity::Error
                  end
            msg = issue.path.empty? ? issue.message : "#{issue.path}: #{issue.message}"
            diagnostics << Core::Diagnostic.new(
              severity: sev,
              provider: name,
              pipeline: unit.pipeline.name,
              path: path,
              rule: "crystalline.#{issue.code}",
              message: msg
            )
          end
        end
        diagnostics
      rescue ex : Facet::Error | Crystalline::Error
        raise ProviderError.new("crystalline.geo check failed for '#{unit.id}': #{ex.message}")
      end

      def inspect(unit : Core::WorkUnit, ctx : Core::BuildContext) : Array(Core::AssetRecord)
        return [] of Core::AssetRecord if unit.pipeline.staging?

        recipe_path = unit.meta["recipe_path"]
        plan = resolve_recipe_plan(recipe_path, unit.output_dir, unit.pipeline)
        records = [] of Core::AssetRecord

        plan.each do |entry|
          path = entry.output_path
          next unless File.file?(path)
          report = Facet.inspect(path)

          meta_map = {
            "kind"      => entry.recipe.kind,
            "seed"      => entry.seed.to_s,
            "meshes"    => report.meshes.to_s,
            "materials" => report.materials.to_s,
          }
          meta_map["uv_channels"] = report.uv_channels.to_s if report.uv_channels > 0
          meta_map["physics_rigid_bodies"] = report.physics_rigid_bodies.to_s if report.physics_rigid_bodies > 0
          meta_map["physics_colliders"] = report.physics_colliders.to_s if report.physics_colliders > 0
          meta_map["implicit_shapes"] = report.implicit_shapes.to_s if report.implicit_shapes > 0

          records << Core::AssetRecord.new(
            path: path,
            logical_path: ctx.logical_path(path),
            provider: name,
            pipeline: unit.pipeline.name,
            category: "3d",
            disk_bytes: report.file_size,
            vram_bytes: 0_i64,
            triangles: report.triangles,
            draw_calls: report.draw_calls,
            format: report.format,
            meta: meta_map
          )
        end

        records
      rescue ex : Facet::Error | Crystalline::Error
        raise ProviderError.new("crystalline.geo inspect failed for '#{unit.id}': #{ex.message}")
      end

      private def resolve_recipe_plan(
        recipe_path : String,
        unit_out_dir : String,
        pipeline : Manifest::PipelineEntry,
      ) : Array(PlannedVariation)
        base_recipe = Crystalline::Recipe.load(recipe_path)
        param_overrides = parse_param_overrides(pipeline)

        seed_opt = pipeline.option_int64("seed")
        if seed_opt && seed_opt < 0_i64
          raise ConfigError.new("Pipeline '#{pipeline.name}' options.seed must be >= 0 (got #{seed_opt})")
        end

        seed_base = seed_opt ? seed_opt.to_u64 : base_recipe.seed
        if offset_opt = pipeline.option_int64("seed_offset")
          seed_base = seed_base &+ offset_opt.to_u64!
        end

        variations = pipeline.option_int("variations") || base_recipe.variations
        if variations < 1
          raise ConfigError.new("Pipeline '#{pipeline.name}' options.variations must be >= 1 (got #{variations})")
        end

        seed_step = pipeline.option_int64("seed_step") || 1_i64
        if seed_step < 1_i64
          raise ConfigError.new("Pipeline '#{pipeline.name}' options.seed_step must be >= 1 (got #{seed_step})")
        end

        stem = resolve_output_stem(base_recipe, recipe_path)
        pattern = pipeline.option_string("variation_pattern") || "{stem}_v{index}"
        emit_uv2_opt = pipeline.option_bool("emit_uv2")
        uv2_margin_opt = pipeline.option_float("uv2_margin")
        if uv2_margin_opt && (uv2_margin_opt < 0.0 || uv2_margin_opt >= 0.25)
          raise ConfigError.new("Pipeline '#{pipeline.name}' options.uv2_margin must be in [0.0, 0.25) (got #{uv2_margin_opt})")
        end
        emit_physics_opt = pipeline.option_bool("emit_physics")
        physics_shape_opt = pipeline.option_string("physics_shape").try(&.downcase)
        if physics_shape_opt && !Crystalline::Recipe::VALID_PHYSICS_SHAPES.includes?(physics_shape_opt)
          raise ConfigError.new("Pipeline '#{pipeline.name}' options.physics_shape must be auto, box, sphere, or capsule (got '#{physics_shape_opt}')")
        end
        physics_mass_opt = pipeline.option_float("physics_mass")
        if physics_mass_opt && (physics_mass_opt <= 0.0 || !physics_mass_opt.finite?)
          raise ConfigError.new("Pipeline '#{pipeline.name}' options.physics_mass must be > 0.0 (got #{physics_mass_opt})")
        end

        unit_out_abs = File.expand_path(unit_out_dir)
        width = variations >= 100 ? 3 : 2
        seen_paths = Set(String).new

        entries = [] of PlannedVariation
        variations.times do |idx|
          var_seed = seed_base &+ (idx.to_u64 * seed_step.to_u64)
          var_recipe = base_recipe.with_overrides(
            seed_override: var_seed,
            param_overrides: param_overrides,
            variations_override: 1,
            emit_uv2_override: emit_uv2_opt,
            uv2_margin_override: uv2_margin_opt,
            emit_physics_override: emit_physics_opt,
            physics_shape_override: physics_shape_opt,
            physics_mass_override: physics_mass_opt
          )
          filename = if variations == 1
                       "#{stem}.glb"
                     else
                       index_str = (idx + 1).to_s.rjust(width, '0')
                       rendered = pattern
                         .gsub("{stem}", stem)
                         .gsub("{index}", index_str)
                         .gsub("{seed}", var_seed.to_s)
                       rendered.downcase.ends_with?(".glb") ? rendered : "#{rendered}.glb"
                     end
          out_path = File.expand_path(filename, unit_out_abs)
          unless out_path.starts_with?(unit_out_abs + File::SEPARATOR)
            raise ConfigError.new("Pipeline '#{pipeline.name}' resolved output path '#{out_path}' escapes output directory '#{unit_out_abs}'")
          end
          if seen_paths.includes?(out_path)
            raise ConfigError.new("Pipeline '#{pipeline.name}' variation_pattern '#{pattern}' produced colliding output '#{out_path}'; include {index} or {seed}")
          end
          seen_paths << out_path

          entries << PlannedVariation.new(
            recipe: var_recipe,
            output_path: out_path,
            seed: var_seed
          )
        end
        entries
      end

      private def resolve_output_stem(recipe : Crystalline::Recipe, recipe_path : String) : String
        if out_name = recipe.output
          cleaned = out_name.strip
          unless cleaned.empty?
            return File.basename(cleaned, File.extname(cleaned))
          end
        end
        Crystalline.stem_from_path(recipe_path)
      end

      private def parse_param_overrides(pipeline : Manifest::PipelineEntry) : Hash(String, YAML::Any)?
        raw_opt = pipeline.options["params"]?
        return unless raw_opt
        return if raw_opt.raw.nil?
        raw_map = raw_opt.as_h? || raise ConfigError.new("Pipeline '#{pipeline.name}' options.params must be a YAML mapping")
        overrides = {} of String => YAML::Any
        raw_map.each do |key_any, val_any|
          key_str = key_any.as_s? || raise ConfigError.new("Pipeline '#{pipeline.name}' options.params keys must be strings")
          overrides[key_str] = val_any
        end
        overrides
      end

      private def build_check_config(
        pipeline : Manifest::PipelineEntry,
        ctx : Core::BuildContext,
      ) : Facet::Checker::CheckConfig
        Facet::Checker::CheckConfig.new(
          max_triangles: parse_optional_count(pipeline.budgets["max_triangles"]?),
          min_triangles: parse_optional_count(pipeline.budgets["min_triangles"]?),
          max_draw_calls: pipeline.budget_int("max_draw_calls"),
          max_file_size: parse_optional_bytes(pipeline.budgets["max_file_size"]?),
          strict: ctx.strict? || (pipeline.budget_bool("strict") == true),
          deep: pipeline.budget_bool("deep") == true,
          require_normals: pipeline.budget_bool("require_normals") == true,
          require_uvs: pipeline.budget_string("require_uvs"),
          check_degenerate_tris: pipeline.budget_bool("check_degenerate_tris") == true,
          check_non_manifold: pipeline.budget_bool("check_non_manifold") == true,
          require_physics_collider: pipeline.budget_bool("require_physics_collider") == true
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
    end
  end
end
