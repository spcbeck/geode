require "luster"
require "prism"

module Geode
  module Providers
    # Built-in offline 3D/2D color-grading LUT baker backed in-process by `Prism::Lut`.
    class PrismLut < Provider
      DEFAULT_GLOBS = ["**/*.lut.yml", "**/*.lut.yaml", "**/*.cube"]

      KNOWN_OPTIONS = Set{
        "size",
        "layout",
        "format",
        "bit_depth",
        "emit_godot_import",
      }

      KNOWN_BUDGETS = Set{
        "max_size",
        "max_vram",
        "max_file_size",
        "strict",
      }

      def known_option_keys : Set(String)?
        KNOWN_OPTIONS
      end

      def known_budget_keys : Set(String)?
        KNOWN_BUDGETS
      end

      def name : String
        "prism.lut"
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
          expected = recipes.map { |rec| File.expand_path(rec.output_filename, unit_out_dir) }
          cube_list = recipes.compact_map(&.source_cube).uniq!.sort!
          cube_paths = cube_list.join("|")
          inputs = [input_path]
          cube_list.each do |cpath|
            inputs << cpath if File.file?(cpath)
          end

          Core::WorkUnit.new(
            id: "#{pipeline.name}:#{rel_path}",
            pipeline: pipeline,
            provider_name: name,
            inputs: inputs,
            output_dir: unit_out_dir,
            expected_outputs: expected,
            depends_on_pipelines: pipeline.depends_on.dup,
            meta: {
              "recipe_path" => input_path,
              "rel_path"    => rel_path,
              "cube_paths"  => cube_paths,
            }
          )
        end
      rescue ex : Prism::Error | Luster::Error
        raise ProviderError.new("prism.lut discover failed for '#{pipeline.name}': #{ex.message}")
      end

      def fingerprint(unit : Core::WorkUnit, ctx : Core::BuildContext) : String
        cube_list = (unit.meta["cube_paths"]? || "").split('|', remove_empty: true)
        cube_sigs = cube_list.map do |cpath|
          File.file?(cpath) ? Engine::CacheStore.hash_file(cpath) : "missing"
        end.join(",")
        "prism.lut|#{Helpers.canonical_yaml_signature(unit.pipeline.options)}|target=#{ctx.manifest.target}|staging=#{unit.pipeline.staging?}|cubes=#{cube_sigs}"
      end

      def cook(unit : Core::WorkUnit, ctx : Core::BuildContext) : Core::CookOutcome
        started = Time.instant
        recipes = load_overridden_recipes(unit.meta["recipe_path"], unit.pipeline, ctx)
        Helpers.ensure_dir(unit.output_dir)

        artifacts = [] of Core::Artifact
        recipes.each do |recipe|
          res = Prism::Lut::Baker.bake(recipe, output_dir: unit.output_dir, jobs: ctx.unit_jobs(unit), res_root: ctx.res_root)
          artifacts << Helpers.build_artifact(res.output_path, name, unit.pipeline.name, ctx, kind: "texture")
          imp_path = "#{res.output_path}.import"
          artifacts << Helpers.build_artifact(imp_path, name, unit.pipeline.name, ctx, kind: "import") if File.file?(imp_path)
        end

        elapsed = (Time.instant - started).total_milliseconds
        Core::CookOutcome.new(unit_id: unit.id, artifacts: artifacts, duration_ms: elapsed)
      rescue ex : Prism::Error | Luster::Error
        raise ProviderError.new("prism.lut cook failed for '#{unit.id}': #{ex.message}")
      end

      def check(unit : Core::WorkUnit, ctx : Core::BuildContext) : Array(Core::Diagnostic)
        recipes = load_overridden_recipes(unit.meta["recipe_path"], unit.pipeline, ctx)
        p = unit.pipeline
        strict = ctx.strict? || (p.budget_bool("strict") == true)
        max_size = p.budget_int("max_size")
        max_file_size = LusterHelpers.parse_optional_bytes(p.budgets["max_file_size"]?)
        max_vram = LusterHelpers.parse_optional_bytes(p.budgets["max_vram"]?)

        diagnostics = [] of Core::Diagnostic
        recipes.each do |recipe|
          out_path = File.expand_path(recipe.output_filename, unit.output_dir)
          next unless File.file?(out_path)
          info = ctx.inspect_image(out_path)

          if limit_sz = max_size
            if info.width > limit_sz || info.height > limit_sz
              diagnostics << diag(p.name, out_path, "prism.lut.max_size", "LUT texture #{info.width}x#{info.height} exceeds max_size #{limit_sz}", strict)
            end
          end

          if limit_fs = max_file_size
            if info.file_size > limit_fs
              diagnostics << diag(p.name, out_path, "prism.lut.max_file_size", "LUT size #{info.file_size} bytes exceeds max_file_size #{limit_fs} bytes", strict)
            end
          end

          if limit_vram = max_vram
            vram_bytes = estimate_lut_vram(recipe)
            if vram_bytes > limit_vram
              diagnostics << diag(p.name, out_path, "prism.lut.max_vram", "LUT uncompressed VRAM #{vram_bytes} bytes exceeds max_vram #{limit_vram} bytes", strict)
            end
          end
        end

        diagnostics
      rescue ex : Prism::Error | Luster::Error
        raise ProviderError.new("prism.lut check failed for '#{unit.id}': #{ex.message}")
      end

      def inspect(unit : Core::WorkUnit, ctx : Core::BuildContext) : Array(Core::AssetRecord)
        return [] of Core::AssetRecord if unit.pipeline.staging?
        recipes = load_overridden_recipes(unit.meta["recipe_path"], unit.pipeline, ctx)

        records = [] of Core::AssetRecord
        recipes.each do |recipe|
          out_path = File.expand_path(recipe.output_filename, unit.output_dir)
          next unless File.file?(out_path)
          info = ctx.inspect_image(out_path)
          records << Core::AssetRecord.new(
            path: out_path,
            logical_path: ctx.logical_path(out_path),
            provider: name,
            pipeline: unit.pipeline.name,
            category: "texture",
            disk_bytes: info.file_size,
            vram_bytes: estimate_lut_vram(recipe),
            width: info.width,
            height: info.height,
            mip_levels: 1,
            format: recipe.bit_depth == 16 ? "rgba16" : "rgba8",
            meta: {
              "lut_size" => recipe.size.to_s,
              "layout"   => recipe.layout,
              "preset"   => recipe.preset || "custom",
            }
          )
        end
        records
      rescue ex : Prism::Error | Luster::Error
        raise ProviderError.new("prism.lut inspect failed for '#{unit.id}': #{ex.message}")
      end

      private def load_overridden_recipes(
        recipe_path : String,
        pipeline : Manifest::PipelineEntry,
        ctx : Core::BuildContext,
      ) : Array(Prism::Lut::Recipe)
        base = Prism::Lut::Recipe.load_file(recipe_path)
        recipe_dir = File.dirname(File.expand_path(recipe_path))
        size_opt = pipeline.option_int("size")
        layout_opt = pipeline.option_string("layout")
        fmt_str = pipeline.option_string("format")
        bit_opt = pipeline.option_int("bit_depth")
        emit_imp_opt = pipeline.option_bool("emit_godot_import")
        default_imp = ctx.manifest.target == "godot4" && !pipeline.staging?

        fmt_override, depth_from_fmt = resolve_format(fmt_str, bit_opt)

        base.map do |rec|
          emit_imp = emit_imp_opt.nil? ? (rec.emit_godot_import? || default_imp) : emit_imp_opt
          resolved_cube = resolve_source_cube(rec.source_cube, recipe_dir, ctx)
          Prism::Lut::Recipe.new(
            name: rec.name,
            preset: rec.preset,
            source_cube: resolved_cube,
            size: size_opt || rec.size,
            layout: layout_opt || rec.layout,
            format: fmt_override || rec.format,
            bit_depth: depth_from_fmt || rec.bit_depth,
            emit_godot_import: emit_imp,
            grade: rec.grade,
            output: rec.output
          )
        end
      end

      private def resolve_source_cube(src : String?, recipe_dir : String, ctx : Core::BuildContext) : String?
        return unless src
        return src if Path[src].absolute?
        cand_recipe = File.expand_path(src, recipe_dir)
        return cand_recipe if File.file?(cand_recipe)
        cand_src = File.expand_path(src, ctx.source_root)
        return cand_src if File.file?(cand_src)
        src
      end

      private def resolve_format(fmt_str : String?, bit_depth : Int32?) : {Luster::Format?, Int32?}
        return {nil, bit_depth} unless fmt_str
        if fmt_str.strip.downcase == "png16"
          {Luster::Format::PNG, bit_depth || 16}
        else
          {Luster::Format.parse(fmt_str), bit_depth}
        end
      end

      private def estimate_lut_vram(recipe : Prism::Lut::Recipe) : Int64
        n = recipe.size.to_i64
        n * n * n * (recipe.bit_depth == 16 ? 8_i64 : 4_i64)
      end

      private def diag(pipeline : String, path : String, rule : String, message : String, strict : Bool) : Core::Diagnostic
        _ = strict
        Core::Diagnostic.new(
          severity: Core::Severity::Error,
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
