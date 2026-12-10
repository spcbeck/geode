require "luster"
require "prism"

module Geode
  module Providers
    # Built-in physical atmosphere LUT precomputer backed in-process by `Prism::Atmo`.
    class PrismAtmo < Provider
      DEFAULT_GLOBS = ["**/*.atmo.yml", "**/*.atmo.yaml"]

      KNOWN_OPTIONS = Set{
        "format",
        "emit_gdshaderinc",
        "include_output_dir",
        "emit_godot_import",
      }

      KNOWN_BUDGETS = Set{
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
        "prism.atmo"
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
          recipe = load_overridden_recipe(input_path, pipeline, ctx)

          ext = recipe.format.extension
          trans_path = File.expand_path("#{recipe.name}_transmittance#{ext}", unit_out_dir)
          multi_path = File.expand_path("#{recipe.name}_multiscatter#{ext}", unit_out_dir)
          expected = [trans_path, multi_path]

          inc_dir = resolve_include_dir(pipeline, ctx, unit_out_dir)
          inc_path = recipe.emit_gdshaderinc? ? File.expand_path("#{recipe.name}_atmo.gdshaderinc", inc_dir) : ""
          expected << inc_path unless inc_path.empty?

          meta = {
            "recipe_path"        => input_path,
            "rel_path"           => rel_path,
            "transmittance_path" => trans_path,
            "multiscatter_path"  => multi_path,
            "include_dir"        => inc_dir,
            "include_path"       => inc_path,
          }

          Core::WorkUnit.new(
            id: "#{pipeline.name}:#{rel_path}",
            pipeline: pipeline,
            provider_name: name,
            inputs: [input_path],
            output_dir: unit_out_dir,
            expected_outputs: expected,
            depends_on_pipelines: pipeline.depends_on.dup,
            meta: meta
          )
        end
      rescue ex : Prism::Error | Luster::Error
        raise ProviderError.new("prism.atmo discover failed for '#{pipeline.name}': #{ex.message}")
      end

      def fingerprint(unit : Core::WorkUnit, ctx : Core::BuildContext) : String
        "prism.atmo|#{Helpers.canonical_yaml_signature(unit.pipeline.options)}|target=#{ctx.manifest.target}|staging=#{unit.pipeline.staging?}"
      end

      def cook(unit : Core::WorkUnit, ctx : Core::BuildContext) : Core::CookOutcome
        started = Time.instant
        recipe = load_overridden_recipe(unit.meta["recipe_path"], unit.pipeline, ctx)
        inc_dir = unit.meta["include_dir"]
        Helpers.ensure_dir(unit.output_dir)
        Helpers.ensure_dir(inc_dir) if recipe.emit_gdshaderinc?

        res = Prism::Atmo::Integrator.bake(
          recipe,
          output_dir: unit.output_dir,
          include_dir: inc_dir,
          jobs: ctx.unit_jobs(unit),
          res_root: ctx.res_root
        )

        artifacts = [] of Core::Artifact
        [res.transmittance_path, res.multiscatter_path].each do |tex_path|
          artifacts << Helpers.build_artifact(tex_path, name, unit.pipeline.name, ctx, kind: "texture")
          imp_path = "#{tex_path}.import"
          artifacts << Helpers.build_artifact(imp_path, name, unit.pipeline.name, ctx, kind: "import") if File.file?(imp_path)
        end
        if inc = res.include_path
          artifacts << Helpers.build_artifact(inc, name, unit.pipeline.name, ctx, kind: "shader_include")
        end

        elapsed = (Time.instant - started).total_milliseconds
        Core::CookOutcome.new(unit_id: unit.id, artifacts: artifacts, duration_ms: elapsed)
      rescue ex : Prism::Error | Luster::Error
        raise ProviderError.new("prism.atmo cook failed for '#{unit.id}': #{ex.message}")
      end

      def check(unit : Core::WorkUnit, ctx : Core::BuildContext) : Array(Core::Diagnostic)
        p = unit.pipeline
        max_file_size = LusterHelpers.parse_optional_bytes(p.budgets["max_file_size"]?)
        max_vram = LusterHelpers.parse_optional_bytes(p.budgets["max_vram"]?)

        diagnostics = [] of Core::Diagnostic
        lut_paths = [unit.meta["transmittance_path"], unit.meta["multiscatter_path"]]
        total_vram = 0_i64

        lut_paths.each do |path|
          next unless File.file?(path)
          info = ctx.inspect_image(path)
          # HDR LUTs must remain uncompressed RGBA16F (8 bytes/texel)
          vram = info.width.to_i64 * info.height.to_i64 * 8_i64
          total_vram += vram

          if limit_fs = max_file_size
            if info.file_size > limit_fs
              diagnostics << Core::Diagnostic.new(
                severity: Core::Severity::Error,
                provider: name,
                pipeline: p.name,
                path: path,
                rule: "prism.atmo.max_file_size",
                message: "LUT file size #{info.file_size} bytes exceeds max_file_size #{limit_fs} bytes"
              )
            end
          end
        end

        if limit_vram = max_vram
          if total_vram > limit_vram
            diagnostics << Core::Diagnostic.new(
              severity: Core::Severity::Error,
              provider: name,
              pipeline: p.name,
              path: unit.meta["transmittance_path"],
              rule: "prism.atmo.max_vram",
              message: "Combined atmosphere LUT RGBA16F VRAM #{total_vram} bytes exceeds max_vram #{limit_vram} bytes"
            )
          end
        end

        diagnostics
      rescue ex : Prism::Error | Luster::Error
        raise ProviderError.new("prism.atmo check failed for '#{unit.id}': #{ex.message}")
      end

      def inspect(unit : Core::WorkUnit, ctx : Core::BuildContext) : Array(Core::AssetRecord)
        return [] of Core::AssetRecord if unit.pipeline.staging?

        records = [] of Core::AssetRecord
        [
          {"transmittance", unit.meta["transmittance_path"]},
          {"multiscatter", unit.meta["multiscatter_path"]},
        ].each do |(role, path)|
          next unless File.file?(path)
          info = ctx.inspect_image(path)
          vram = info.width.to_i64 * info.height.to_i64 * 8_i64
          records << Core::AssetRecord.new(
            path: path,
            logical_path: ctx.logical_path(path),
            provider: name,
            pipeline: unit.pipeline.name,
            category: "texture",
            disk_bytes: info.file_size,
            vram_bytes: vram,
            width: info.width,
            height: info.height,
            mip_levels: 1,
            format: "rgba16f",
            meta: {"role" => role, "file_format" => info.format.label}
          )
        end

        inc_path = unit.meta["include_path"]? || ""
        if !inc_path.empty? && File.file?(inc_path)
          records << Core::AssetRecord.new(
            path: inc_path,
            logical_path: ctx.logical_path(inc_path),
            provider: name,
            pipeline: unit.pipeline.name,
            category: "shader_include",
            disk_bytes: File.size(inc_path).to_i64,
            vram_bytes: 0_i64,
            format: "gdshaderinc"
          )
        end

        records
      rescue ex : Prism::Error | Luster::Error
        raise ProviderError.new("prism.atmo inspect failed for '#{unit.id}': #{ex.message}")
      end

      private def load_overridden_recipe(
        recipe_path : String,
        pipeline : Manifest::PipelineEntry,
        ctx : Core::BuildContext,
      ) : Prism::Atmo::Recipe
        base = Prism::Atmo::Recipe.load_file(recipe_path)
        fmt = pipeline.option_string("format").try { |str| Luster::Format.parse(str) } || base.format
        emit_inc_opt = pipeline.option_bool("emit_gdshaderinc")
        emit_imp_opt = pipeline.option_bool("emit_godot_import")
        default_godot_imp = ctx.manifest.target == "godot4" && !pipeline.staging?

        emit_inc = emit_inc_opt.nil? ? base.emit_gdshaderinc? : emit_inc_opt
        emit_imp = emit_imp_opt.nil? ? (base.emit_godot_import? || default_godot_imp) : emit_imp_opt

        Prism::Atmo::Recipe.new(
          name: base.name,
          planet_radius_km: base.planet_radius_km,
          atmosphere_height_km: base.atmosphere_height_km,
          rayleigh_scattering: base.rayleigh_scattering,
          rayleigh_scale_height_km: base.rayleigh_scale_height_km,
          mie_scattering: base.mie_scattering,
          mie_extinction: base.mie_extinction,
          mie_scale_height_km: base.mie_scale_height_km,
          mie_g: base.mie_g,
          ozone_absorption: base.ozone_absorption,
          ozone_center_km: base.ozone_center_km,
          ozone_width_km: base.ozone_width_km,
          ground_albedo: base.ground_albedo,
          transmittance_size: base.transmittance_size,
          multiscatter_size: base.multiscatter_size,
          format: fmt,
          emit_gdshaderinc: emit_inc,
          emit_godot_import: emit_imp
        )
      end

      private def resolve_include_dir(
        pipeline : Manifest::PipelineEntry,
        ctx : Core::BuildContext,
        unit_out_dir : String,
      ) : String
        if dir = pipeline.option_string("include_output_dir")
          if dir.starts_with?("cache://")
            File.expand_path(ctx.resolve_output(dir))
          else
            File.expand_path(dir, ctx.res_root)
          end
        else
          unit_out_dir
        end
      end
    end
  end
end
