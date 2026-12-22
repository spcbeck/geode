require "luster"
require "prism"

module Geode
  module Providers
    # Built-in offline 2D/3D procedural texture baker backed in-process by `Prism::Bake`.
    class PrismBake < Provider
      DEFAULT_GLOBS = ["**/*.prism.yml", "**/*.prism.yaml"]

      KNOWN_OPTIONS = Set{
        "format",
        "bit_depth",
        "emit_godot_import",
        "scale",
        "vram_compress",
        "mipmaps",
        "normal_map",
      }

      KNOWN_BUDGETS = Set{
        "vram_format",
        "max_vram",
        "max_size",
        "max_file_size",
        "require_pot",
        "strict",
      }

      def known_option_keys : Set(String)?
        KNOWN_OPTIONS
      end

      def known_budget_keys : Set(String)?
        KNOWN_BUDGETS
      end

      def name : String
        "prism.bake"
      end

      def version : String
        Prism::VERSION
      end

      def discover(pipeline : Manifest::PipelineEntry, ctx : Core::BuildContext) : Array(Core::WorkUnit)
        source_path = ctx.resolve_pipeline_source(pipeline)
        files = Helpers.collect_matching_files(source_path, DEFAULT_GLOBS, pipeline.match, pipeline.exclude)
        out_base = ctx.resolve_output(pipeline.output)

        files.map do |input_path|
          rel_path = File.file?(source_path) ? File.basename(input_path) : Helpers.relative_posix(input_path, source_path)
          rel_dir = File.dirname(rel_path)
          unit_out_dir = File.expand_path(rel_dir == "." ? out_base : File.join(out_base, rel_dir))
          recipes = load_overridden_recipes(input_path, pipeline, ctx)
          expected = recipes.map { |r| File.expand_path(r.output_filename, unit_out_dir) }

          Core::WorkUnit.new(
            id: "#{pipeline.name}:#{rel_path}",
            pipeline: pipeline,
            provider_name: name,
            inputs: [input_path],
            output_dir: unit_out_dir,
            expected_outputs: expected,
            depends_on_pipelines: pipeline.depends_on.dup,
            meta: {"recipe_path" => input_path, "rel_path" => rel_path}
          )
        end
      rescue ex : Prism::Error | Luster::Error
        raise ProviderError.new("prism.bake discover failed for '#{pipeline.name}': #{ex.message}")
      end

      def fingerprint(unit : Core::WorkUnit, ctx : Core::BuildContext) : String
        "prism.bake|#{Helpers.canonical_yaml_signature(unit.pipeline.options)}|target=#{ctx.manifest.target}|staging=#{unit.pipeline.staging?}"
      end

      def cook(unit : Core::WorkUnit, ctx : Core::BuildContext) : Core::CookOutcome
        started = Time.instant
        recipe_path = unit.meta["recipe_path"]
        recipes = load_overridden_recipes(recipe_path, unit.pipeline, ctx)
        Helpers.ensure_dir(unit.output_dir)

        artifacts = [] of Core::Artifact
        recipes.each do |recipe|
          res = Prism::Bake::Baker.bake(
            recipe,
            output_dir: unit.output_dir,
            jobs: ctx.unit_jobs(unit),
            res_root: ctx.res_root
          )
          artifacts << Helpers.build_artifact(res.output_path, name, unit.pipeline.name, ctx, kind: "texture")
          imp_path = "#{res.output_path}.import"
          artifacts << Helpers.build_artifact(imp_path, name, unit.pipeline.name, ctx, kind: "import") if File.file?(imp_path)
        end

        elapsed = (Time.instant - started).total_milliseconds
        Core::CookOutcome.new(unit_id: unit.id, artifacts: artifacts, duration_ms: elapsed)
      rescue ex : Prism::Error | Luster::Error
        raise ProviderError.new("prism.bake cook failed for '#{unit.id}': #{ex.message}")
      end

      def check(unit : Core::WorkUnit, ctx : Core::BuildContext) : Array(Core::Diagnostic)
        recipe_path = unit.meta["recipe_path"]
        recipes = load_overridden_recipes(recipe_path, unit.pipeline, ctx)
        p = unit.pipeline

        strict = ctx.strict? || (p.budget_bool("strict") == true)
        max_size = p.budget_int("max_size")
        require_pot = p.budget_bool("require_pot") == true
        max_file_size = LusterHelpers.parse_optional_bytes(p.budgets["max_file_size"]?)
        max_vram = LusterHelpers.parse_optional_bytes(p.budgets["max_vram"]?)
        vram_fmt_str = p.budget_string("vram_format") || ctx.manifest.budgets.try(&.vram_format) || "bc7"
        vram_fmt = Luster::VramFormat.parse(vram_fmt_str)

        diagnostics = [] of Core::Diagnostic

        recipes.each do |recipe|
          out_path = File.expand_path(recipe.output_filename, unit.output_dir)
          next unless File.file?(out_path)

          info = ctx.inspect_image(out_path)
          if limit_sz = max_size
            if info.width > limit_sz || info.height > limit_sz
              diagnostics << diag(p.name, out_path, "prism.bake.max_size", "Baked texture #{info.width}x#{info.height} exceeds max_size #{limit_sz}", strict)
            end
          end

          if require_pot && !(power_of_two?(info.width) && power_of_two?(info.height))
            diagnostics << diag(p.name, out_path, "prism.bake.require_pot", "Baked texture #{info.width}x#{info.height} is not power-of-two", strict)
          end

          if limit_fs = max_file_size
            if info.file_size > limit_fs
              diagnostics << diag(p.name, out_path, "prism.bake.max_file_size", "Baked texture size #{info.file_size} bytes exceeds max_file_size #{limit_fs} bytes", strict)
            end
          end

          if limit_vram = max_vram
            vram_bytes = estimate_recipe_vram(recipe, info, vram_fmt)
            if vram_bytes > limit_vram
              diagnostics << diag(p.name, out_path, "prism.bake.max_vram", "Baked texture VRAM #{vram_bytes} bytes exceeds max_vram #{limit_vram} bytes", strict)
            end
          end
        end

        diagnostics
      rescue ex : Prism::Error | Luster::Error
        raise ProviderError.new("prism.bake check failed for '#{unit.id}': #{ex.message}")
      end

      def inspect(unit : Core::WorkUnit, ctx : Core::BuildContext) : Array(Core::AssetRecord)
        return [] of Core::AssetRecord if unit.pipeline.staging?

        recipe_path = unit.meta["recipe_path"]
        recipes = load_overridden_recipes(recipe_path, unit.pipeline, ctx)
        vram_fmt_str = unit.pipeline.budget_string("vram_format") || ctx.manifest.budgets.try(&.vram_format) || "bc7"
        vram_fmt = Luster::VramFormat.parse(vram_fmt_str)

        records = [] of Core::AssetRecord
        recipes.each do |recipe|
          out_path = File.expand_path(recipe.output_filename, unit.output_dir)
          next unless File.file?(out_path)

          info = ctx.inspect_image(out_path)
          vram_bytes = estimate_recipe_vram(recipe, info, vram_fmt)
          meta = {
            "preset"     => recipe.preset || "custom",
            "dimensions" => recipe.dimensions.join("x"),
            "is_3d"      => recipe.is_3d?.to_s,
          }
          if recipe.is_3d?
            cols, rows = recipe.resolved_slice_layout
            meta["slice_layout"] = "#{cols}x#{rows}"
          end

          records << Core::AssetRecord.new(
            path: out_path,
            logical_path: ctx.logical_path(out_path),
            provider: name,
            pipeline: unit.pipeline.name,
            category: "texture",
            disk_bytes: info.file_size,
            vram_bytes: vram_bytes,
            width: info.width,
            height: info.height,
            mip_levels: info.mip_levels,
            format: info.format.label,
            meta: meta
          )
        end

        records
      rescue ex : Prism::Error | Luster::Error
        raise ProviderError.new("prism.bake inspect failed for '#{unit.id}': #{ex.message}")
      end

      private def load_overridden_recipes(
        recipe_path : String,
        pipeline : Manifest::PipelineEntry,
        ctx : Core::BuildContext,
      ) : Array(Prism::Bake::Recipe)
        base_recipes = Prism::Bake::Recipe.load_file(recipe_path)
        fmt_str = pipeline.option_string("format")
        bit_depth_opt = pipeline.option_int("bit_depth")
        scale_opt = pipeline.option_float("scale")
        emit_imp_opt = pipeline.option_bool("emit_godot_import")
        vram_comp_opt = pipeline.option_bool("vram_compress")
        mipmaps_opt = pipeline.option_bool("mipmaps")
        normal_map_opt = pipeline.option_bool("normal_map")

        fmt_override, depth_from_fmt = resolve_format(fmt_str, bit_depth_opt)
        default_godot_imp = ctx.manifest.target == "godot4" && !pipeline.staging?

        base_recipes.map do |r|
          dims = if scale = scale_opt
                   raise ConfigError.new("Pipeline '#{pipeline.name}' options.scale must be > 0") if scale <= 0.0
                   r.dimensions.map { |dim| Math.max(1, (dim.to_f64 * scale).round.to_i32) }
                 else
                   r.dimensions
                 end
          layout = scale_opt ? nil : r.slice_layout
          emit_imp = emit_imp_opt.nil? ? (r.emit_godot_import? || default_godot_imp) : emit_imp_opt
          vram_comp = vram_comp_opt.nil? ? r.vram_compress? : vram_comp_opt
          mips = mipmaps_opt.nil? ? r.mipmaps? : mipmaps_opt
          normal_map = normal_map_opt.nil? ? r.normal_map? : normal_map_opt
          fmt = fmt_override || r.format
          depth = depth_from_fmt || r.bit_depth

          Prism::Bake::Recipe.new(
            name: r.name,
            preset: r.preset,
            dimensions: dims,
            format: fmt,
            bit_depth: depth,
            slice_layout: layout,
            emit_godot_import: emit_imp,
            vram_compress: vram_comp,
            mipmaps: mips,
            channels: r.channels,
            output: r.output,
            normal_map: normal_map
          )
        end
      end

      private def resolve_format(fmt_str : String?, bit_depth : Int32?) : {Luster::Format?, Int32?}
        return {nil, bit_depth} unless fmt_str
        if fmt_str.strip.downcase == "png16"
          {Luster::Format::PNG, bit_depth || 16}
        else
          {Luster::Format.parse(fmt_str), bit_depth}
        end
      end

      private def estimate_recipe_vram(
        recipe : Prism::Bake::Recipe,
        info : Luster::ImageInfo,
        vram_fmt : Luster::VramFormat,
      ) : Int64
        if recipe.is_3d?
          Luster::VramEstimate.from_dimensions(
            recipe.width,
            recipe.height,
            has_alpha: true,
            face_count: recipe.depth,
            mip_levels: recipe.mipmaps? ? nil : 1
          ).bytes_for(vram_fmt)
        else
          Luster::VramEstimate.from_dimensions(
            info.width,
            info.height,
            has_alpha: info.has_alpha?,
            face_count: 1,
            mip_levels: recipe.mipmaps? ? nil : 1
          ).bytes_for(vram_fmt)
        end
      end

      private def power_of_two?(n : Int32) : Bool
        n > 0 && (n & (n - 1)) == 0
      end

      private def diag(pipeline : String, path : String, rule : String, message : String, strict : Bool) : Core::Diagnostic
        Core::Diagnostic.new(
          severity: strict ? Core::Severity::Error : Core::Severity::Error,
          provider: name,
          pipeline: pipeline,
          path: path,
          rule: rule,
          message: message
        )
      end
    end
  end
end
