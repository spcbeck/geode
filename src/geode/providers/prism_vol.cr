require "luster"
require "prism"

module Geode
  module Providers
    # Built-in offline 3D volumetric occlusion, 6-axis directional shadow, and dual-lobe scattering baker (`Prism::Volume`).
    class PrismVol < Provider
      DEFAULT_GLOBS = ["**/*.vol.yml", "**/*.vol.yaml"]

      KNOWN_OPTIONS = Set{
        "format",
        "mode",
        "scale",
        "emit_scatter_lut",
        "emit_gdshaderinc",
        "include_output_dir",
        "emit_godot_import",
        "vram_compress",
        "exclude_materials",
        "voxel_padding",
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
        "prism.vol"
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

          vol_paths = recipe.output_volume_filenames.map { |fname| File.expand_path(fname, unit_out_dir) }
          expected = vol_paths.dup

          lut_path = recipe.emit_scatter_lut? ? File.expand_path(recipe.scatter_lut_filename, unit_out_dir) : ""
          expected << lut_path unless lut_path.empty?

          inc_dir = resolve_include_dir(pipeline, ctx, unit_out_dir)
          inc_path = recipe.emit_gdshaderinc? ? File.expand_path(recipe.include_filename, inc_dir) : ""
          expected << inc_path unless inc_path.empty?

          src_vol_abs = resolve_source_volume(recipe.source_volume, ctx)
          src_mesh_abs = resolve_source_mesh(recipe.source_mesh, File.dirname(File.expand_path(input_path)), ctx)
          inputs = [input_path]
          inputs << src_vol_abs if !src_vol_abs.empty? && File.file?(src_vol_abs)
          inputs << src_mesh_abs if !src_mesh_abs.empty? && File.file?(src_mesh_abs)

          meta = {
            "recipe_path"       => input_path,
            "rel_path"          => rel_path,
            "source_volume_abs" => src_vol_abs,
            "source_mesh_abs"   => src_mesh_abs,
            "volume_paths"      => vol_paths.join("|"),
            "scatter_lut_path"  => lut_path,
            "include_dir"       => inc_dir,
            "include_path"      => inc_path,
          }

          Core::WorkUnit.new(
            id: "#{pipeline.name}:#{rel_path}",
            pipeline: pipeline,
            provider_name: name,
            inputs: inputs,
            output_dir: unit_out_dir,
            expected_outputs: expected,
            depends_on_pipelines: pipeline.depends_on.dup,
            meta: meta
          )
        end
      rescue ex : Prism::Error | Luster::Error
        raise ProviderError.new("prism.vol discover failed for '#{pipeline.name}': #{ex.message}")
      end

      def fingerprint(unit : Core::WorkUnit, ctx : Core::BuildContext) : String
        src_vol = unit.meta["source_volume_abs"]? || ""
        src_sig = !src_vol.empty? && File.file?(src_vol) ? Engine::CacheStore.hash_file(src_vol) : "none"
        src_mesh = unit.meta["source_mesh_abs"]? || ""
        mesh_sig = !src_mesh.empty? && File.file?(src_mesh) ? Engine::CacheStore.hash_file(src_mesh) : "none"
        "prism.vol|#{Helpers.canonical_yaml_signature(unit.pipeline.options)}|target=#{ctx.manifest.target}|staging=#{unit.pipeline.staging?}|src=#{src_sig}|mesh=#{mesh_sig}"
      end

      def cook(unit : Core::WorkUnit, ctx : Core::BuildContext) : Core::CookOutcome
        started = Time.instant
        recipe = load_overridden_recipe(unit.meta["recipe_path"], unit.pipeline, ctx)
        inc_dir = unit.meta["include_dir"]
        Helpers.ensure_dir(unit.output_dir)
        Helpers.ensure_dir(inc_dir) if recipe.emit_gdshaderinc?

        res = Prism::Volume::Baker.bake(
          recipe,
          output_dir: unit.output_dir,
          include_dir: inc_dir,
          jobs: ctx.unit_jobs(unit),
          res_root: ctx.res_root,
          source_root: ctx.source_root
        )

        artifacts = [] of Core::Artifact
        res.output_paths.each do |path|
          artifacts << Helpers.build_artifact(path, name, unit.pipeline.name, ctx, kind: "texture")
          imp_path = "#{path}.import"
          artifacts << Helpers.build_artifact(imp_path, name, unit.pipeline.name, ctx, kind: "import") if File.file?(imp_path)
        end
        if lp = res.scatter_lut_path
          artifacts << Helpers.build_artifact(lp, name, unit.pipeline.name, ctx, kind: "texture")
          imp_path = "#{lp}.import"
          artifacts << Helpers.build_artifact(imp_path, name, unit.pipeline.name, ctx, kind: "import") if File.file?(imp_path)
        end
        if inc = res.include_path
          artifacts << Helpers.build_artifact(inc, name, unit.pipeline.name, ctx, kind: "shader_include")
        end

        elapsed = (Time.instant - started).total_milliseconds
        Core::CookOutcome.new(unit_id: unit.id, artifacts: artifacts, duration_ms: elapsed)
      rescue ex : Prism::Error | Luster::Error
        raise ProviderError.new("prism.vol cook failed for '#{unit.id}': #{ex.message}")
      end

      def check(unit : Core::WorkUnit, ctx : Core::BuildContext) : Array(Core::Diagnostic)
        recipe = load_overridden_recipe(unit.meta["recipe_path"], unit.pipeline, ctx)
        p = unit.pipeline

        strict = ctx.strict? || (p.budget_bool("strict") == true)
        max_size = p.budget_int("max_size")
        require_pot = p.budget_bool("require_pot") == true
        max_file_size = LusterHelpers.parse_optional_bytes(p.budgets["max_file_size"]?)
        max_vram = LusterHelpers.parse_optional_bytes(p.budgets["max_vram"]?)
        vram_fmt_str = p.budget_string("vram_format") || ctx.manifest.budgets.try(&.vram_format) || "bc7"
        vram_fmt = Luster::VramFormat.parse(vram_fmt_str)

        diagnostics = [] of Core::Diagnostic
        total_vram = 0_i64

        vol_paths = split_paths(unit.meta["volume_paths"]? || "")
        vol_paths.each do |path|
          next unless File.file?(path)
          info = ctx.inspect_image(path)

          if limit_sz = max_size
            if info.width > limit_sz || info.height > limit_sz
              diagnostics << diag(p.name, path, "prism.vol.max_size", "Volume sheet #{info.width}x#{info.height} exceeds max_size #{limit_sz}", strict)
            end
          end

          if require_pot && !(power_of_two?(info.width) && power_of_two?(info.height))
            diagnostics << diag(p.name, path, "prism.vol.require_pot", "Volume sheet #{info.width}x#{info.height} is not power-of-two", strict)
          end

          if limit_fs = max_file_size
            if info.file_size > limit_fs
              diagnostics << diag(p.name, path, "prism.vol.max_file_size", "Volume file size #{info.file_size} bytes exceeds max_file_size #{limit_fs} bytes", strict)
            end
          end

          total_vram += estimate_volume_vram(recipe, vram_fmt)
        end

        lut_path = unit.meta["scatter_lut_path"]? || ""
        if !lut_path.empty? && File.file?(lut_path)
          lut_info = ctx.inspect_image(lut_path)
          if limit_fs = max_file_size
            if lut_info.file_size > limit_fs
              diagnostics << diag(p.name, lut_path, "prism.vol.max_file_size", "Scatter LUT size #{lut_info.file_size} bytes exceeds max_file_size #{limit_fs} bytes", strict)
            end
          end
          total_vram += lut_info.width.to_i64 * lut_info.height.to_i64 * 4_i64
        end

        if limit_vram = max_vram
          if total_vram > limit_vram
            ref_path = vol_paths.first? || unit.meta["recipe_path"]
            diagnostics << diag(p.name, ref_path, "prism.vol.max_vram", "Combined volumetric lighting VRAM #{total_vram} bytes exceeds max_vram #{limit_vram} bytes", strict)
          end
        end

        diagnostics
      rescue ex : Prism::Error | Luster::Error
        raise ProviderError.new("prism.vol check failed for '#{unit.id}': #{ex.message}")
      end

      def inspect(unit : Core::WorkUnit, ctx : Core::BuildContext) : Array(Core::AssetRecord)
        return [] of Core::AssetRecord if unit.pipeline.staging?

        recipe = load_overridden_recipe(unit.meta["recipe_path"], unit.pipeline, ctx)
        vram_fmt_str = unit.pipeline.budget_string("vram_format") || ctx.manifest.budgets.try(&.vram_format) || "bc7"
        vram_fmt = Luster::VramFormat.parse(vram_fmt_str)

        records = [] of Core::AssetRecord
        vol_paths = split_paths(unit.meta["volume_paths"]? || "")
        vol_paths.each do |path|
          next unless File.file?(path)
          info = ctx.inspect_image(path)
          vram_bytes = estimate_volume_vram(recipe, vram_fmt)
          cols, rows = recipe.resolved_output_layout
          records << Core::AssetRecord.new(
            path: path,
            logical_path: ctx.logical_path(path),
            provider: name,
            pipeline: unit.pipeline.name,
            category: "texture",
            disk_bytes: info.file_size,
            vram_bytes: vram_bytes,
            width: info.width,
            height: info.height,
            mip_levels: 1,
            format: info.format.label,
            meta: {
              "mode"              => recipe.mode,
              "role"              => "volume_lighting",
              "volume_dimensions" => recipe.output_dimensions.join("x"),
              "slice_layout"      => "#{cols}x#{rows}",
            }
          )
        end

        lut_path = unit.meta["scatter_lut_path"]? || ""
        if !lut_path.empty? && File.file?(lut_path)
          lut_info = ctx.inspect_image(lut_path)
          lut_vram = lut_info.width.to_i64 * lut_info.height.to_i64 * 4_i64
          records << Core::AssetRecord.new(
            path: lut_path,
            logical_path: ctx.logical_path(lut_path),
            provider: name,
            pipeline: unit.pipeline.name,
            category: "texture",
            disk_bytes: lut_info.file_size,
            vram_bytes: lut_vram,
            width: lut_info.width,
            height: lut_info.height,
            mip_levels: 1,
            format: "rgba8",
            meta: {"role" => "scatter_lut", "mode" => recipe.mode}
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
        raise ProviderError.new("prism.vol inspect failed for '#{unit.id}': #{ex.message}")
      end

      private def load_overridden_recipe(
        recipe_path : String,
        pipeline : Manifest::PipelineEntry,
        ctx : Core::BuildContext,
      ) : Prism::Volume::Recipe
        base = Prism::Volume::Recipe.load_file(recipe_path)
        fmt = pipeline.option_string("format").try { |str| Luster::Format.parse(str) } || base.format
        mode = pipeline.option_string("mode") || base.mode
        scale_opt = pipeline.option_float("scale")
        emit_lut_opt = pipeline.option_bool("emit_scatter_lut")
        emit_inc_opt = pipeline.option_bool("emit_gdshaderinc")
        emit_imp_opt = pipeline.option_bool("emit_godot_import")
        vram_comp_opt = pipeline.option_bool("vram_compress")
        default_godot_imp = ctx.manifest.target == "godot4" && !pipeline.staging?

        out_dims = if scale = scale_opt
                     raise ConfigError.new("Pipeline '#{pipeline.name}' options.scale must be > 0") if scale <= 0.0
                     base.output_dimensions.map { |dim| Math.max(1, (dim.to_f64 * scale).round.to_i32) }
                   else
                     base.output_dimensions
                   end

        src_mesh_resolved = if raw_mesh = base.source_mesh
                              resolve_source_mesh(raw_mesh, File.dirname(File.expand_path(recipe_path)), ctx)
                            end
        excl_opt = pipeline.option_string_array("exclude_materials")
        pad_opt = pipeline.option_float("voxel_padding")
        src_dims = (base.source_mesh && scale_opt) ? out_dims : base.source_dimensions

        Prism::Volume::Recipe.new(
          name: base.name,
          source_volume: base.source_volume,
          preset: base.preset,
          source_mesh: src_mesh_resolved,
          exclude_materials: excl_opt || base.exclude_materials,
          voxel_padding: pad_opt || base.voxel_padding,
          shell_thickness: base.shell_thickness,
          ray_bias_voxels: base.ray_bias_voxels,
          wrap_mode: base.wrap_mode,
          source_dimensions: src_dims,
          source_slice_layout: base.source_slice_layout,
          output_dimensions: out_dims,
          output_slice_layout: scale_opt ? nil : base.output_slice_layout,
          mode: mode,
          density_weights: base.density_weights,
          erosion_weight: base.erosion_weight,
          detail_weight: base.detail_weight,
          density_threshold: base.density_threshold,
          sigma_t: base.sigma_t,
          march_steps: base.march_steps,
          march_distance: base.march_distance,
          ao_rays: base.ao_rays,
          ao_steps: base.ao_steps,
          ao_distance: base.ao_distance,
          multiscatter_sigma_scale: base.multiscatter_sigma_scale,
          hg_forward_g: base.hg_forward_g,
          hg_back_g: base.hg_back_g,
          hg_blend: base.hg_blend,
          scatter_lut_size: base.scatter_lut_size,
          format: fmt,
          emit_scatter_lut: emit_lut_opt.nil? ? base.emit_scatter_lut? : emit_lut_opt,
          emit_gdshaderinc: emit_inc_opt.nil? ? base.emit_gdshaderinc? : emit_inc_opt,
          emit_godot_import: emit_imp_opt.nil? ? (base.emit_godot_import? || default_godot_imp) : emit_imp_opt,
          vram_compress: vram_comp_opt.nil? ? base.vram_compress? : vram_comp_opt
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

      private def resolve_source_volume(source_volume : String?, ctx : Core::BuildContext) : String
        return "" unless src = source_volume
        return src if Path[src].absolute?
        cand_res = File.expand_path(src, ctx.res_root)
        return cand_res if File.file?(cand_res)
        cand_src = File.expand_path(src, ctx.source_root)
        File.file?(cand_src) ? cand_src : cand_res
      end

      private def resolve_source_mesh(source_mesh : String?, recipe_dir : String, ctx : Core::BuildContext) : String
        return "" unless src = source_mesh
        return File.expand_path(ctx.resolve_output(src)) if src.starts_with?("cache://")
        return src if Path[src].absolute?
        cand_res = File.expand_path(src, ctx.res_root)
        return cand_res if File.file?(cand_res)
        cand_recipe = File.expand_path(src, recipe_dir)
        return cand_recipe if File.file?(cand_recipe)
        cand_src = File.expand_path(src, ctx.source_root)
        File.file?(cand_src) ? cand_src : cand_res
      end

      private def split_paths(raw : String) : Array(String)
        return [] of String if raw.empty?
        raw.split('|', remove_empty: true)
      end

      private def estimate_volume_vram(recipe : Prism::Volume::Recipe, vram_fmt : Luster::VramFormat) : Int64
        Luster::VramEstimate.from_dimensions(
          recipe.output_width,
          recipe.output_height,
          has_alpha: true,
          face_count: recipe.output_depth,
          mip_levels: 1
        ).bytes_for(vram_fmt)
      end

      private def power_of_two?(num : Int32) : Bool
        num > 0 && (num & (num - 1)) == 0
      end

      private def diag(pipeline : String, path : String, rule : String, message : String, _strict : Bool) : Core::Diagnostic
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
