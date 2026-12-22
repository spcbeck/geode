require "luster"
require "prism"

module Geode
  module Providers
    # Built-in offline IBL sky prefiltering provider backed in-process by `Prism::IBL`.
    class PrismIbl < Provider
      DEFAULT_GLOBS = ["**/*.ibl.yml", "**/*.ibl.yaml"]

      KNOWN_OPTIONS = Set{
        "format",
        "ktx2_mode",
        "ktx2_quality",
        "emit_brdf_lut",
        "emit_gdshaderinc",
        "include_output_dir",
        "emit_godot_import",
        "emit_sky_cubemap",
        "sky_face_size",
        "sky_mips",
        "sky_format",
        "sky_ktx2_mode",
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
        "prism.ibl"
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

          irr_path = File.expand_path(recipe.irradiance_filename, unit_out_dir)
          rad_path = File.expand_path(recipe.radiance_filename, unit_out_dir)
          expected = [irr_path, rad_path]

          brdf_path = recipe.emit_brdf_lut? ? File.expand_path(recipe.brdf_lut_filename, unit_out_dir) : ""
          expected << brdf_path unless brdf_path.empty?

          sky_path = recipe.emit_sky_cubemap? ? File.expand_path(recipe.sky_filename, unit_out_dir) : ""
          expected << sky_path unless sky_path.empty?

          inc_dir = resolve_include_dir(pipeline, ctx, unit_out_dir)
          inc_path = recipe.emit_gdshaderinc? ? File.expand_path(recipe.include_filename, inc_dir) : ""
          expected << inc_path unless inc_path.empty?

          src_sky_abs = resolve_source_sky(recipe.source_sky, File.dirname(File.expand_path(input_path)), ctx)
          inputs = [input_path]
          inputs << src_sky_abs if !src_sky_abs.empty? && File.file?(src_sky_abs)

          Core::WorkUnit.new(
            id: "#{pipeline.name}:#{rel_path}",
            pipeline: pipeline,
            provider_name: name,
            inputs: inputs,
            output_dir: unit_out_dir,
            expected_outputs: expected,
            depends_on_pipelines: pipeline.depends_on.dup,
            meta: {
              "recipe_path"      => input_path,
              "rel_path"         => rel_path,
              "source_sky_abs"   => src_sky_abs,
              "irradiance_path"  => irr_path,
              "radiance_path"    => rad_path,
              "brdf_lut_path"    => brdf_path,
              "sky_cubemap_path" => sky_path,
              "include_dir"      => inc_dir,
              "include_path"     => inc_path,
            }
          )
        end
      rescue ex : Prism::Error | Luster::Error
        raise ProviderError.new("prism.ibl discover failed for '#{pipeline.name}': #{ex.message}")
      end

      def fingerprint(unit : Core::WorkUnit, ctx : Core::BuildContext) : String
        src_sky = unit.meta["source_sky_abs"]? || ""
        src_sig = !src_sky.empty? && File.file?(src_sky) ? Engine::CacheStore.hash_file(src_sky) : "none"
        "prism.ibl|#{Helpers.canonical_yaml_signature(unit.pipeline.options)}|target=#{ctx.manifest.target}|staging=#{unit.pipeline.staging?}|src=#{src_sig}"
      end

      def cook(unit : Core::WorkUnit, ctx : Core::BuildContext) : Core::CookOutcome
        started = Time.instant
        recipe = load_overridden_recipe(unit.meta["recipe_path"], unit.pipeline, ctx)
        inc_dir = unit.meta["include_dir"]
        Helpers.ensure_dir(unit.output_dir)
        Helpers.ensure_dir(inc_dir) if recipe.emit_gdshaderinc?

        recipe_dir = File.dirname(File.expand_path(unit.meta["recipe_path"]))
        bake_source_root = if src = recipe.source_sky
                             cand_recipe = File.expand_path(src, recipe_dir)
                             !Path[src].absolute? && File.file?(cand_recipe) ? recipe_dir : ctx.source_root
                           else
                             ctx.source_root
                           end

        res = Prism::IBL::Baker.bake(
          recipe,
          output_dir: unit.output_dir,
          include_dir: inc_dir,
          jobs: ctx.unit_jobs(unit),
          res_root: ctx.res_root,
          source_root: bake_source_root
        )

        artifacts = [] of Core::Artifact
        [res.irradiance_path, res.radiance_path].each do |tex_path|
          artifacts << Helpers.build_artifact(tex_path, name, unit.pipeline.name, ctx, kind: "texture")
          imp_path = "#{tex_path}.import"
          artifacts << Helpers.build_artifact(imp_path, name, unit.pipeline.name, ctx, kind: "import") if File.file?(imp_path)
        end
        if bp = res.brdf_lut_path
          artifacts << Helpers.build_artifact(bp, name, unit.pipeline.name, ctx, kind: "texture")
          imp_path = "#{bp}.import"
          artifacts << Helpers.build_artifact(imp_path, name, unit.pipeline.name, ctx, kind: "import") if File.file?(imp_path)
        end
        if sp = res.sky_cubemap_path
          artifacts << Helpers.build_artifact(sp, name, unit.pipeline.name, ctx, kind: "skybox")
          imp_path = "#{sp}.import"
          artifacts << Helpers.build_artifact(imp_path, name, unit.pipeline.name, ctx, kind: "import") if File.file?(imp_path)
        end
        if inc = res.include_path
          artifacts << Helpers.build_artifact(inc, name, unit.pipeline.name, ctx, kind: "shader_include")
        end

        elapsed = (Time.instant - started).total_milliseconds
        Core::CookOutcome.new(unit_id: unit.id, artifacts: artifacts, duration_ms: elapsed)
      rescue ex : Prism::Error | Luster::Error
        raise ProviderError.new("prism.ibl cook failed for '#{unit.id}': #{ex.message}")
      end

      def check(unit : Core::WorkUnit, ctx : Core::BuildContext) : Array(Core::Diagnostic)
        p = unit.pipeline
        strict = ctx.strict? || (p.budget_bool("strict") == true)
        max_size = p.budget_int("max_size")
        max_file_size = LusterHelpers.parse_optional_bytes(p.budgets["max_file_size"]?)
        max_vram = LusterHelpers.parse_optional_bytes(p.budgets["max_vram"]?)

        diagnostics = [] of Core::Diagnostic
        total_vram = 0_i64
        irr_path = unit.meta["irradiance_path"]
        rad_path = unit.meta["radiance_path"]
        brdf_path = unit.meta["brdf_lut_path"]
        sky_path = unit.meta["sky_cubemap_path"]? || ""

        tex_entries = [{irr_path, false}, {rad_path, true}]
        tex_entries << {brdf_path, false} unless brdf_path.empty?
        tex_entries << {sky_path, true} unless sky_path.empty?

        tex_entries.each do |(path, has_mips)|
          next unless File.file?(path)
          info = ctx.inspect_image(path)
          total_vram += estimate_ibl_vram(info, has_mips)

          if limit_sz = max_size
            if info.width > limit_sz || info.height > limit_sz
              diagnostics << diag(p.name, path, "prism.ibl.max_size", "IBL texture #{info.width}x#{info.height} exceeds max_size #{limit_sz}", strict)
            end
          end
          if limit_fs = max_file_size
            if info.file_size > limit_fs
              diagnostics << diag(p.name, path, "prism.ibl.max_file_size", "IBL texture size #{info.file_size} bytes exceeds max_file_size #{limit_fs} bytes", strict)
            end
          end
        end

        if limit_vram = max_vram
          if total_vram > limit_vram
            diagnostics << diag(p.name, rad_path, "prism.ibl.max_vram", "Combined IBL VRAM #{total_vram} bytes exceeds max_vram #{limit_vram} bytes", strict)
          end
        end

        diagnostics
      rescue ex : Prism::Error | Luster::Error
        raise ProviderError.new("prism.ibl check failed for '#{unit.id}': #{ex.message}")
      end

      def inspect(unit : Core::WorkUnit, ctx : Core::BuildContext) : Array(Core::AssetRecord)
        return [] of Core::AssetRecord if unit.pipeline.staging?

        records = [] of Core::AssetRecord
        [
          {"irradiance", unit.meta["irradiance_path"], false},
          {"radiance", unit.meta["radiance_path"], true},
        ].each do |(role, path, has_mips)|
          next unless File.file?(path)
          info = ctx.inspect_image(path)
          vram = estimate_ibl_vram(info, has_mips)
          fmt_label = info.gpu_format || "rgba16f"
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
            mip_levels: has_mips ? info.mip_levels : 1,
            format: fmt_label,
            meta: {"role" => role, "file_format" => info.format.label}
          )
        end

        brdf_path = unit.meta["brdf_lut_path"]? || ""
        if !brdf_path.empty? && File.file?(brdf_path)
          info = ctx.inspect_image(brdf_path)
          records << Core::AssetRecord.new(
            path: brdf_path,
            logical_path: ctx.logical_path(brdf_path),
            provider: name,
            pipeline: unit.pipeline.name,
            category: "texture",
            disk_bytes: info.file_size,
            vram_bytes: info.width.to_i64 * info.height.to_i64 * 8_i64,
            width: info.width,
            height: info.height,
            mip_levels: 1,
            format: "rgba16",
            meta: {"role" => "brdf_lut", "file_format" => info.format.label}
          )
        end

        sky_path = unit.meta["sky_cubemap_path"]? || ""
        if !sky_path.empty? && File.file?(sky_path)
          info = ctx.inspect_image(sky_path)
          has_mips = info.mip_levels > 1
          vram = estimate_ibl_vram(info, has_mips)
          fmt_label = info.gpu_format || "rgba16f"
          records << Core::AssetRecord.new(
            path: sky_path,
            logical_path: ctx.logical_path(sky_path),
            provider: name,
            pipeline: unit.pipeline.name,
            category: "skybox",
            disk_bytes: info.file_size,
            vram_bytes: vram,
            width: info.width,
            height: info.height,
            mip_levels: info.mip_levels,
            format: fmt_label,
            meta: {
              "role"        => "sky_cubemap",
              "face_count"  => info.face_count.to_s,
              "file_format" => info.format.label,
            }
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
        raise ProviderError.new("prism.ibl inspect failed for '#{unit.id}': #{ex.message}")
      end

      private def load_overridden_recipe(
        recipe_path : String,
        pipeline : Manifest::PipelineEntry,
        ctx : Core::BuildContext,
      ) : Prism::IBL::Recipe
        base = Prism::IBL::Recipe.load_file(recipe_path)
        fmt = pipeline.option_string("format").try { |str| Luster::Format.parse(str) } || base.format
        ktx2_mode = pipeline.option_string("ktx2_mode").try { |str| Luster::Ktx2Mode.parse(str) } || base.ktx2_mode
        ktx2_quality = pipeline.option_int("ktx2_quality") || base.ktx2_quality
        emit_brdf_opt = pipeline.option_bool("emit_brdf_lut")
        emit_inc_opt = pipeline.option_bool("emit_gdshaderinc")
        emit_imp_opt = pipeline.option_bool("emit_godot_import")
        emit_sky_opt = pipeline.option_bool("emit_sky_cubemap")
        sky_face_opt = pipeline.option_int("sky_face_size")
        sky_mips_opt = pipeline.option_bool("sky_mips")
        sky_fmt = pipeline.option_string("sky_format").try { |str| Luster::Format.parse(str) } || base.sky_format
        sky_ktx2_mode = pipeline.option_string("sky_ktx2_mode").try { |str| Luster::Ktx2Mode.parse(str) } || base.sky_ktx2_mode
        default_imp = ctx.manifest.target == "godot4" && !pipeline.staging?

        Prism::IBL::Recipe.new(
          name: base.name,
          preset: base.preset,
          source_sky: base.source_sky,
          source_width: base.source_width,
          source_height: base.source_height,
          irradiance_width: base.irradiance_width,
          irradiance_height: base.irradiance_height,
          radiance_width: base.radiance_width,
          radiance_height: base.radiance_height,
          radiance_samples: base.radiance_samples,
          radiance_roughness: base.radiance_roughness,
          brdf_size: base.brdf_size,
          brdf_samples: base.brdf_samples,
          format: fmt,
          ktx2_mode: ktx2_mode,
          ktx2_quality: ktx2_quality,
          emit_brdf_lut: emit_brdf_opt.nil? ? base.emit_brdf_lut? : emit_brdf_opt,
          emit_gdshaderinc: emit_inc_opt.nil? ? base.emit_gdshaderinc? : emit_inc_opt,
          emit_godot_import: emit_imp_opt.nil? ? (base.emit_godot_import? || default_imp) : emit_imp_opt,
          emit_sky_cubemap: emit_sky_opt.nil? ? base.emit_sky_cubemap? : emit_sky_opt,
          sky_face_size: sky_face_opt || base.sky_face_size,
          sky_mips: sky_mips_opt.nil? ? base.sky_mips? : sky_mips_opt,
          sky_format: sky_fmt,
          sky_ktx2_mode: sky_ktx2_mode,
          star_density_scale: base.star_density_scale,
          nebula_primary: base.nebula_primary,
          nebula_secondary: base.nebula_secondary,
          nebula_intensity: base.nebula_intensity,
          dust_lane_strength: base.dust_lane_strength,
          planet_bounce_color: base.planet_bounce_color,
          star_dir: base.star_dir,
          star_color: base.star_color,
          star_energy: base.star_energy,
          sky_seed: base.sky_seed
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

      private def resolve_source_sky(src : String?, recipe_dir : String, ctx : Core::BuildContext) : String
        return "" unless src
        return src if Path[src].absolute?
        cand_recipe = File.expand_path(src, recipe_dir)
        return cand_recipe if File.file?(cand_recipe)
        File.expand_path(src, ctx.source_root)
      end

      private def estimate_ibl_vram(info : Luster::ImageInfo, has_mips : Bool) : Int64
        if info.gpu_format.try(&.starts_with?("BASIS_UASTC_HDR"))
          return Luster::VramEstimate.from_image_info(info).astc_4x4_bytes
        end
        faces = Math.max(1, info.face_count).to_i64
        base_vram = info.width.to_i64 * info.height.to_i64 * 8_i64 * faces
        use_mips = has_mips && (info.mip_levels > 1 || info.format.hdr?)
        use_mips ? (base_vram * 4_i64) // 3_i64 : base_vram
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
