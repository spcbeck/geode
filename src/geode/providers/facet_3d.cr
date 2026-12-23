require "facet"
require "file_utils"
require "luster"

module Geode
  module Providers
    # Built-in 3D/glTF 2.0 provider backed in-process by the `facet` shard.
    class Facet3D < Provider
      DEFAULT_GLOBS = ["**/*.glb", "**/*.gltf"]

      KNOWN_OPTIONS = Set{
        "output_ext",
        "dedup",
        "join",
        "join_keep_nodes",
        "join_keep_largest_name",
        "preserve_prefixes",
        "preserve_nodes",
        "preserve_globs",
        "preserve_markers",
        "preserve_materials",
        "merge_identical_anims",
        "weld",
        "weld_tolerance",
        "simplify_ratio",
        "simplify_error",
        "simplify_lock_border",
        "tangents",
        "reorder",
        "anim_resample",
        "anim_tolerance",
        "prune",
        "strip_default_extensions",
        "max_texture_size",
        "format",
        "quality",
        "filter",
        "pow2",
        "lossless",
        "lossless_data",
        "ktx2_mode",
        "renormalize_normals",
        "color_max_size",
        "normal_max_size",
        "orm_max_size",
        "emissive_max_size",
        "normalize",
        "normalize_center",
        "normalize_ground",
        "normalize_scale_to",
        "normalize_preset",
        "nanite",
        "usda_convert_coords",
        "quantize",
        "compress",
        "lod_tiers",
        "lod_error",
        "lod_lock_border",
        "lod_join",
        "lod_preserve_prefixes",
        "lod_preserve_globs",
        "lod_preserve_markers",
        "lod_preserve_materials",
        "lod_merge_identical_anims",
        "emit_lods",
        "simplify_skip_materials",
        "simplify_protect_prefixes",
        "lod_skip_materials",
        "lod_protect_prefixes",
        "lod_output_dir",
        "lod_remesh_resolution",
        "externalize_images",
        "replace_images",
        "bind_slots",
        "bind_orms",
        "replace_material_slots",
        "replace_preserve_format",
        "replace_lossless",
        "replace_quality",
        "materials",
        "atlas",
        "collider",
        "bake_maps",
        "bake_size",
        "bake_samples",
        "bake_bias",
        "bake_distance",
        "bake_bleed",
        "bake_pack_orm",
        "bake_format",
        "bake_uv_set",
        "bake_normal_space",
        "bake_embed",
        "bake_output_dir",
        "bake_curvature_strength",
        "bake_ao_strength",
      }

      KNOWN_BUDGETS = Set{
        "max_triangles",
        "min_triangles",
        "max_draw_calls",
        "max_texture_size",
        "max_file_size",
        "require_pow2",
        "strict",
        "deep",
        "require_nodes",
        "require_animations",
        "require_normals",
        "require_uvs",
        "target_length",
        "length_axis",
        "length_tol",
        "no_anim_overlaps",
        "check_animation_overlaps",
        "forbid_node_prefixes",
        "require_node_prefixes",
        "check_uv_bounds",
        "min_uv_utilization",
        "check_degenerate_tris",
        "check_textures",
        "check_normal_maps",
        "min_texture_std",
        "max_uv_overlap",
        "min_texel_density",
        "max_texel_density",
        "check_non_manifold",
        "include_metrics",
        "max_splats",
        "forbid_uncompressed_splats",
        "require_physics_collider",
        "min_y",
        "max_y",
        "y_tol",
        "min_y_min",
        "min_y_max",
        "max_y_min",
        "max_y_max",
        "center_x_tol",
        "center_z_tol",
        "require_materials",
        "require_material_prefixes",
        "forbid_material_prefixes",
        "forbid_material_regexes",
        "forbid_untextured_materials",
        "allow_untextured_materials",
        "check_watertight",
        "check_sliver_tris",
        "sliver_aspect_ratio",
        "max_material_slots",
        "max_bone_influences",
        "require_single_root_bone",
        "check_uv1_non_overlap",
        "max_uv1_overlap",
        "require_tangents",
      }

      def known_option_keys : Set(String)?
        KNOWN_OPTIONS
      end

      def known_budget_keys : Set(String)?
        KNOWN_BUDGETS
      end

      def name : String
        "facet.3d"
      end

      def version : String
        Facet::VERSION
      end

      def discover(pipeline : Manifest::PipelineEntry, ctx : Core::BuildContext) : Array(Core::WorkUnit)
        source_path = ctx.resolve_pipeline_source(pipeline)
        files = Helpers.collect_matching_files(source_path, DEFAULT_GLOBS, pipeline.match, pipeline.exclude, path_filter: ctx.path_filter)
        out_base = ctx.resolve_output(pipeline.output)

        imported_pipelines = ctx.manifest.imported_facet_pipelines
        has_overrides = !pipeline.overrides.empty?
        base_replacement_paths = resolve_external_texture_inputs(pipeline, ctx)

        files.compact_map do |input_path|
          if imported_pipelines.any? { |cfg| Facet::PipelineConfig.excluded?(input_path, cfg) }
            next
          end

          rel_path = File.file?(source_path) ? File.basename(input_path) : Helpers.relative_posix(input_path, source_path)
          unit_pipeline = pipeline.resolve_overrides_for(rel_path)
          out_ext = unit_pipeline.option_string("output_ext") || ".glb"
          out_ext = ".#{out_ext}" unless out_ext.starts_with?('.')
          rel_dir = File.dirname(rel_path)
          unit_out_dir = rel_dir == "." ? out_base : File.join(out_base, rel_dir)
          stem = File.basename(input_path, File.extname(input_path))
          out_path = File.expand_path(File.join(unit_out_dir, "#{stem}#{out_ext}"))

          ext_deps = begin
            Facet.external_dependencies(input_path).select { |dep| File.file?(dep) }
          rescue Facet::Error
            [] of String
          end
          replacement_paths = if has_overrides && !unit_pipeline.same?(pipeline)
                                resolve_external_texture_inputs(unit_pipeline, ctx)
                              else
                                base_replacement_paths
                              end
          inputs = ([input_path] + ext_deps + replacement_paths).uniq

          Core::WorkUnit.new(
            id: "#{pipeline.name}:#{rel_path}",
            pipeline: unit_pipeline,
            provider_name: name,
            inputs: inputs,
            output_dir: File.expand_path(unit_out_dir),
            expected_outputs: [out_path],
            depends_on_pipelines: unit_pipeline.depends_on.dup,
            meta: {
              "output_path" => out_path,
              "rel_path"    => rel_path,
              "stem"        => stem,
            }
          )
        end
      end

      def fingerprint(unit : Core::WorkUnit, ctx : Core::BuildContext) : String
        imported = ctx.manifest.imported_facet_pipelines
        if imported.empty?
          "facet.3d|#{Helpers.canonical_yaml_signature(unit.pipeline.options)}|target=#{ctx.manifest.target}"
        else
          "facet.3d|#{Helpers.canonical_yaml_signature(unit.pipeline.options)}|imported=#{imported.to_json}|target=#{ctx.manifest.target}"
        end
      end

      def cook(unit : Core::WorkUnit, ctx : Core::BuildContext) : Core::CookOutcome
        started = Time.instant
        input_path = unit.inputs.first
        out_path = unit.meta["output_path"]
        stem = unit.meta["stem"]? || File.basename(out_path, File.extname(out_path))
        Helpers.ensure_dir(unit.output_dir)

        opt_opts = build_optimize_options(unit.pipeline, input_path, ctx)
        lod_opts = build_lod_options(unit.pipeline, unit.output_dir, input_path, opt_opts, ctx)
        bake_opts = build_bake_options(unit.pipeline, unit.output_dir, opt_opts, ctx)
        ext_opts = build_externalize_images_options(unit.pipeline, ctx)
        replace_opts = build_replace_image_options(unit.pipeline, ctx)
        mat_edits = build_mat_options(unit.pipeline)
        atlas_opts = build_atlas_options(unit.pipeline)
        collider_opts = build_collider_options(unit.pipeline)

        artifacts = [] of Core::Artifact
        warnings = [] of Core::Diagnostic

        if lod_opts
          base_doc = Facet.load(input_path, strict: true)
          input_bytes = File.size(input_path).to_i64
          prep_opts = build_prep_optimize_options(opt_opts)

          if b_opts = bake_opts
            apply_pre_optimize_transforms!(base_doc, replace_opts, mat_edits, atlas_opts, nil)
            Facet::Transforms::Optimize.apply(base_doc, build_pre_bake_optimize_options(prep_opts))
            bake_rep = Facet::Transforms::Bake.apply(base_doc, b_opts, output_path: out_path, input_label: input_path, input_bytes: input_bytes)
            append_bake_sidecar_artifacts(artifacts, bake_rep, unit.pipeline.name, ctx)
            apply_pre_optimize_transforms!(base_doc, nil, [] of Facet::Transforms::MatOptions, nil, collider_opts)
            Facet::Transforms::Optimize.apply(base_doc, build_post_bake_prep_optimize_options(prep_opts))
          else
            apply_pre_optimize_transforms!(base_doc, replace_opts, mat_edits, atlas_opts, collider_opts)
            # Prepare geometry/scene transforms without texture encoding, quantization, or meshopt compression
            # so both LOD0 and simplified LOD tiers branch from full-precision float geometry & raw textures.
            Facet::Transforms::Optimize.apply(base_doc, prep_opts)
          end

          lod0_doc = base_doc.deep_clone
          finalize_opts = build_finalize_optimize_options(opt_opts)
          Facet::Transforms::Optimize.apply(lod0_doc, finalize_opts)
          if ext = ext_opts
            ext_report = Facet::Transforms::ExternalizeImages.apply(lod0_doc, out_path, ext, input_label: input_path)
            save_mesh_output(lod0_doc, out_path, unit.pipeline, opt_opts, keep_external_images: true)
            append_externalized_artifacts(artifacts, ext_report, unit.pipeline.name, ctx)
          else
            save_mesh_output(lod0_doc, out_path, unit.pipeline, opt_opts)
          end
          append_output_artifacts(artifacts, out_path, unit.pipeline.name, ctx, kind: "mesh")

          if l_out = lod_opts.output_dir
            Helpers.ensure_dir(l_out)
          end
          effective_lod_opts = adjust_lod_options_after_prep(lod_opts, prep_opts)
          lod_report = Facet::Transforms::Lod.generate(
            base_doc,
            stem: stem,
            ext: File.extname(out_path),
            options: effective_lod_opts,
            input_label: input_path,
            input_bytes: input_bytes
          )
          lod_report.tiers.each do |tier|
            append_output_artifacts(artifacts, tier.output, unit.pipeline.name, ctx, kind: "lod")
            if tier.ratio < 1.0 && tier.triangles_before > 0 && tier.triangles_after >= tier.triangles_before
              warnings << Core::Diagnostic.new(
                severity: Core::Severity::Warning,
                provider: name,
                pipeline: unit.pipeline.name,
                path: tier.output,
                rule: "facet.lod_no_reduction",
                message: "LOD tier ratio #{tier.ratio} achieved 0% triangle reduction (#{tier.triangles_after} triangles); try increasing lod_error or enabling weld"
              )
            end
          end
        elsif b_opts = bake_opts
          doc = Facet.load(input_path, strict: true)
          input_bytes = File.size(input_path).to_i64
          apply_pre_optimize_transforms!(doc, replace_opts, mat_edits, atlas_opts, nil)
          Facet::Transforms::Optimize.apply(doc, build_pre_bake_optimize_options(opt_opts))
          bake_rep = Facet::Transforms::Bake.apply(doc, b_opts, output_path: out_path, input_label: input_path, input_bytes: input_bytes)
          append_bake_sidecar_artifacts(artifacts, bake_rep, unit.pipeline.name, ctx)
          apply_pre_optimize_transforms!(doc, nil, [] of Facet::Transforms::MatOptions, nil, collider_opts)
          Facet::Transforms::Optimize.apply(doc, build_post_bake_full_optimize_options(opt_opts))
          if ext = ext_opts
            ext_report = Facet::Transforms::ExternalizeImages.apply(doc, out_path, ext, input_label: input_path)
            save_mesh_output(doc, out_path, unit.pipeline, opt_opts, keep_external_images: true)
            append_externalized_artifacts(artifacts, ext_report, unit.pipeline.name, ctx)
          else
            save_mesh_output(doc, out_path, unit.pipeline, opt_opts)
          end
          append_output_artifacts(artifacts, out_path, unit.pipeline.name, ctx, kind: "mesh")
        elsif replace_opts || !mat_edits.empty? || atlas_opts || collider_opts || !ext_opts.nil? || usda_output?(out_path)
          doc = Facet.load(input_path, strict: true)
          apply_pre_optimize_transforms!(doc, replace_opts, mat_edits, atlas_opts, collider_opts)
          Facet::Transforms::Optimize.apply(doc, opt_opts)
          if ext = ext_opts
            ext_report = Facet::Transforms::ExternalizeImages.apply(doc, out_path, ext, input_label: input_path)
            save_mesh_output(doc, out_path, unit.pipeline, opt_opts, keep_external_images: true)
            append_externalized_artifacts(artifacts, ext_report, unit.pipeline.name, ctx)
          else
            save_mesh_output(doc, out_path, unit.pipeline, opt_opts)
          end
          append_output_artifacts(artifacts, out_path, unit.pipeline.name, ctx, kind: "mesh")
        else
          Facet.optimize(input_path, out_path, opt_opts, cache_dir: nil)
          append_output_artifacts(artifacts, out_path, unit.pipeline.name, ctx, kind: "mesh")
        end

        elapsed = (Time.instant - started).total_milliseconds
        Core::CookOutcome.new(unit_id: unit.id, artifacts: artifacts, warnings: warnings, duration_ms: elapsed)
      rescue ex : Facet::Error
        raise ProviderError.new("facet.3d failed on '#{unit.inputs.first?}': #{ex.message}")
      end

      def check(unit : Core::WorkUnit, ctx : Core::BuildContext) : Array(Core::Diagnostic)
        paths = existing_outputs(unit, ctx)
        return [] of Core::Diagnostic if paths.empty?

        diagnostics = [] of Core::Diagnostic

        paths.each do |path|
          if usda_output?(path)
            diagnostics.concat(check_usda(path, unit.pipeline))
            next
          end
          cfg = build_check_config(unit.pipeline, path, ctx)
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
              rule: "facet.#{issue.code}",
              message: msg
            )
          end
        end

        diagnostics
      rescue ex : Facet::Error
        raise ProviderError.new("facet.3d check failed for '#{unit.id}': #{ex.message}")
      end

      def inspect(unit : Core::WorkUnit, ctx : Core::BuildContext) : Array(Core::AssetRecord)
        vram_fmt = project_vram_format(ctx)
        paths = existing_outputs(unit, ctx)
        out_path = unit.meta["output_path"]
        sidecar_paths = existing_baked_sidecar_paths(unit, ctx)
        sidecar_set = sidecar_paths.to_set
        is_godot4 = ctx.manifest.target == "godot4"
        records = [] of Core::AssetRecord

        paths.each do |path|
          if usda_output?(path)
            urep = Facet::USDA.inspect(path)
            umeta = {
              "meshes"    => urep.meshes.to_s,
              "materials" => urep.materials.to_s,
            }
            umeta["uv_channels"] = urep.uv_channels.to_s if urep.uv_channels > 0
            umeta["ue5_collision_nodes"] = urep.ue5_collision_nodes.join(",") unless urep.ue5_collision_nodes.empty?
            umeta["socket_nodes"] = urep.socket_nodes.join(",") unless urep.socket_nodes.empty?
            umeta["material_slots"] = urep.material_names.join(",") unless urep.material_names.empty?
            records << Core::AssetRecord.new(
              path: path,
              logical_path: ctx.logical_path(path),
              provider: name,
              pipeline: unit.pipeline.name,
              category: "3d",
              disk_bytes: urep.file_size,
              vram_bytes: 0_i64,
              triangles: urep.triangles,
              draw_calls: urep.meshes,
              format: "usda",
              meta: umeta
            )
            next
          end
          report = Facet.inspect(path)
          vram_bytes = estimate_report_vram(report, vram_fmt)
          emb_image_bytes = report.image_summaries.sum(&.byte_size)
          glb_logical = ctx.logical_path(path)

          record_meta = {
            "meshes"               => report.meshes.to_s,
            "materials"            => report.materials.to_s,
            "images"               => report.images.to_s,
            "embedded_image_bytes" => emb_image_bytes.to_s,
          }
          append_phase3_meta(record_meta, report)

          records << Core::AssetRecord.new(
            path: path,
            logical_path: glb_logical,
            provider: name,
            pipeline: unit.pipeline.name,
            category: "3d",
            disk_bytes: report.file_size,
            vram_bytes: vram_bytes,
            triangles: report.triangles,
            draw_calls: report.draw_calls,
            format: report.format,
            meta: record_meta
          )

          if is_godot4 && File.extname(path).downcase == ".glb"
            Targets::Godot4GlbSync.discover_extracted_siblings(path, ctx.res_root).each do |sib_path|
              next unless File.file?(sib_path)
              next if sidecar_set.includes?(File.expand_path(sib_path))
              info = ctx.inspect_image(sib_path)
              sib_vram = Luster::VramEstimate.from_dimensions(
                info.width,
                info.height,
                info.has_alpha?,
                info.face_count
              ).bytes_for(vram_fmt)

              records << Core::AssetRecord.new(
                path: sib_path,
                logical_path: ctx.logical_path(sib_path),
                provider: name,
                pipeline: unit.pipeline.name,
                category: "glb_extracted_texture",
                disk_bytes: info.file_size,
                vram_bytes: 0_i64,
                width: info.width,
                height: info.height,
                mip_levels: info.mip_levels,
                format: info.format.label,
                meta: {
                  "parent_glb"           => glb_logical,
                  "extracted_vram_bytes" => sib_vram.to_s,
                }
              )
            end
          end

          if File.expand_path(path) == File.expand_path(out_path)
            sidecar_paths.each do |sc_path|
              next unless File.file?(sc_path)
              info = ctx.inspect_image(sc_path)
              sc_vram = Luster::VramEstimate.from_dimensions(
                info.width,
                info.height,
                info.has_alpha?,
                info.face_count
              ).bytes_for(vram_fmt)
              records << Core::AssetRecord.new(
                path: sc_path,
                logical_path: ctx.logical_path(sc_path),
                provider: name,
                pipeline: unit.pipeline.name,
                category: "texture",
                disk_bytes: info.file_size,
                vram_bytes: sc_vram,
                width: info.width,
                height: info.height,
                mip_levels: info.mip_levels,
                format: info.format.label,
                meta: {"parent_glb" => glb_logical}
              )
            end
          end
        end

        records
      rescue ex : Facet::Error | Luster::Error
        raise ProviderError.new("facet.3d inspect failed for '#{unit.id}': #{ex.message}")
      end

      private def existing_outputs(unit : Core::WorkUnit, ctx : Core::BuildContext) : Array(String)
        out_path = unit.meta["output_path"]
        paths = [] of String
        paths << out_path if File.file?(out_path)

        stem = unit.meta["stem"]? || File.basename(out_path, File.extname(out_path))
        ext = File.extname(out_path)
        search_dirs = [unit.output_dir]
        if lod_rel = unit.pipeline.option_string("lod_output_dir")
          lod_abs = File.expand_path(lod_rel, ctx.base_dir)
          search_dirs << lod_abs unless search_dirs.includes?(lod_abs)
        end
        search_dirs.each do |dir|
          Dir.glob(File.join(dir, "#{stem}_lod*#{ext}")).sort!.each do |lod_path|
            if File.file?(lod_path) && lod_path != out_path && !paths.includes?(lod_path)
              paths << lod_path
            end
          end
        end
        paths
      end

      private def project_vram_format(ctx : Core::BuildContext) : Luster::VramFormat
        raw = ctx.manifest.budgets.try(&.vram_format) || "bc7"
        Luster::VramFormat.parse(raw)
      rescue ex : Luster::Error
        raise ConfigError.new("Invalid budgets.vram_format '#{ctx.manifest.budgets.try(&.vram_format)}': #{ex.message}")
      end

      private def estimate_report_vram(report : Facet::Inspector::Report, vram_fmt : Luster::VramFormat) : Int64
        total = 0_i64
        report.image_summaries.each do |img|
          if (w = img.width) && (h = img.height) && w > 0 && h > 0
            total += Luster::VramEstimate.from_dimensions(w, h, true).bytes_for(vram_fmt)
          elsif est = img.estimated_vram_bytes
            total += est
          end
        end
        total
      end

      private def build_optimize_options(
        pipeline : Manifest::PipelineEntry,
        input_path : String,
        ctx : Core::BuildContext,
      ) : Facet::Transforms::OptimizeOptions
        explicit = Facet::Transforms::OptimizeOptions.new(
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
          simplify_skip_materials: pipeline.option_string_array("simplify_skip_materials") || [] of String,
          simplify_protect_prefixes: pipeline.option_string_array("simplify_protect_prefixes") || [] of String,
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
          resize_renormalize_normals: pick_bool(pipeline.option_bool("renormalize_normals"), true),
          resize_color_max_size: pipeline.option_int("color_max_size"),
          resize_normal_max_size: pipeline.option_int("normal_max_size"),
          resize_orm_max_size: pipeline.option_int("orm_max_size"),
          resize_emissive_max_size: pipeline.option_int("emissive_max_size"),
          normalize: pick_bool(pipeline.option_bool("normalize"), false),
          normalize_center: pick_bool(pipeline.option_bool("normalize_center"), true),
          normalize_ground: pick_bool(pipeline.option_bool("normalize_ground"), false),
          normalize_scale_to: pipeline.option_float("normalize_scale_to"),
          normalize_preset: pipeline.option_string("normalize_preset"),
          nanite: pick_bool(pipeline.option_bool("nanite"), false),
          quantize: pick_bool(pipeline.option_bool("quantize"), false),
          compress: pick_bool(pipeline.option_bool("compress"), false),
          lod_remesh_resolution: pipeline.option_int("lod_remesh_resolution"),
          jobs: 1
        )

        imported = ctx.manifest.imported_facet_pipelines
        return explicit if imported.empty?

        explicit_set = Set(String).new(pipeline.options.keys)
        resolved = explicit
        imported.each do |cfg|
          resolved = Facet::PipelineConfig.resolve_optimize(input_path, cfg, resolved, explicit_set)
        end
        resolved
      end

      private def build_pre_bake_optimize_options(opt : Facet::Transforms::OptimizeOptions) : Facet::Transforms::OptimizeOptions
        Facet::Transforms::OptimizeOptions.new(
          dedup: opt.dedup?,
          join: opt.join?,
          join_keep_nodes: opt.join_keep_nodes?,
          join_keep_largest_name: opt.join_keep_largest_name?,
          join_preserve_prefixes: opt.join_preserve_prefixes,
          join_preserve_nodes: opt.join_preserve_nodes,
          join_preserve_globs: opt.join_preserve_globs,
          join_preserve_markers: opt.join_preserve_markers,
          join_preserve_materials: opt.join_preserve_materials,
          join_merge_identical_anims: opt.join_merge_identical_anims?,
          weld: opt.weld?,
          weld_tolerance: opt.weld_tolerance,
          simplify_ratio: nil,
          tangents: opt.tangents?,
          reorder: false,
          anim_resample: opt.anim_resample?,
          anim_tolerance: opt.anim_tolerance,
          prune: false,
          strip_default_extensions: false,
          normalize: opt.normalize?,
          normalize_center: opt.normalize_center?,
          normalize_ground: opt.normalize_ground?,
          normalize_scale_to: opt.normalize_scale_to,
          normalize_preset: opt.normalize_preset,
          nanite: opt.nanite?,
          quantize: false,
          compress: false,
          jobs: 1
        )
      end

      private def build_post_bake_prep_optimize_options(opt : Facet::Transforms::OptimizeOptions) : Facet::Transforms::OptimizeOptions
        Facet::Transforms::OptimizeOptions.new(
          dedup: false,
          join: false,
          weld: false,
          simplify_ratio: opt.simplify_ratio,
          simplify_error: opt.simplify_error,
          simplify_lock_border: opt.simplify_lock_border?,
          simplify_skip_materials: opt.simplify_skip_materials,
          simplify_protect_prefixes: opt.simplify_protect_prefixes,
          tangents: false,
          reorder: opt.reorder?,
          anim_resample: false,
          prune: opt.prune?,
          strip_default_extensions: opt.strip_default_extensions?,
          normalize: false,
          quantize: false,
          compress: false,
          jobs: 1
        )
      end

      private def build_post_bake_full_optimize_options(opt : Facet::Transforms::OptimizeOptions) : Facet::Transforms::OptimizeOptions
        Facet::Transforms::OptimizeOptions.new(
          dedup: false,
          join: false,
          weld: false,
          simplify_ratio: opt.simplify_ratio,
          simplify_error: opt.simplify_error,
          simplify_lock_border: opt.simplify_lock_border?,
          simplify_skip_materials: opt.simplify_skip_materials,
          simplify_protect_prefixes: opt.simplify_protect_prefixes,
          tangents: false,
          reorder: opt.reorder?,
          anim_resample: false,
          prune: opt.prune?,
          strip_default_extensions: opt.strip_default_extensions?,
          resize_max_size: opt.resize_max_size,
          resize_format: opt.resize_format,
          resize_quality: opt.resize_quality,
          resize_filter: opt.resize_filter,
          resize_pow2: opt.resize_pow2?,
          resize_lossless: opt.resize_lossless?,
          resize_lossless_data: opt.resize_lossless_data?,
          resize_ktx2_mode: opt.resize_ktx2_mode,
          resize_renormalize_normals: opt.resize_renormalize_normals?,
          resize_color_max_size: opt.resize_color_max_size,
          resize_normal_max_size: opt.resize_normal_max_size,
          resize_orm_max_size: opt.resize_orm_max_size,
          resize_emissive_max_size: opt.resize_emissive_max_size,
          normalize: false,
          quantize: opt.quantize?,
          compress: opt.compress?,
          jobs: 1
        )
      end

      private def build_bake_options(
        pipeline : Manifest::PipelineEntry,
        unit_out_dir : String,
        opt_opts : Facet::Transforms::OptimizeOptions,
        ctx : Core::BuildContext,
      ) : Facet::Transforms::BakeOptions?
        maps = if val = pipeline.options["bake_maps"]?
                 case raw = val.raw
                 when Nil
                   [] of String
                 when String
                   raw.split(',').map(&.strip).reject(&.empty?)
                 when Array
                   raw.compact_map { |item| item.raw.nil? ? nil : item.raw.to_s.strip }.reject(&.empty?)
                 else
                   raise ConfigError.new("Pipeline '#{pipeline.name}' options.bake_maps must be a string or array of map names")
                 end
               else
                 [] of String
               end

        return if maps.empty?
        pack_orm = pipeline.option_bool("bake_pack_orm") == true

        explicit_fmt = pipeline.option_string("bake_format")
        fmt = if explicit_fmt && !explicit_fmt.strip.empty?
                explicit_fmt.strip.downcase
              elsif (rf = opt_opts.resize_format) && (rf.downcase == "png" || rf.downcase == "webp")
                rf.downcase
              else
                "png"
              end

        lossless = (pipeline.option_bool("lossless") == false && pipeline.option_bool("lossless_data") != true) ? false : true
        embed_opt = pipeline.option_bool("bake_embed")
        embed_val = embed_opt.nil? ? true : embed_opt

        maps_dir = if rel = pipeline.option_string("bake_output_dir")
                     rel.strip.empty? ? unit_out_dir : File.expand_path(rel, ctx.base_dir)
                   else
                     unit_out_dir
                   end

        Facet::Transforms::BakeOptions.new(
          maps: maps,
          size: pipeline.option_int("bake_size") || 1024,
          samples: pipeline.option_int("bake_samples") || 32,
          bias: pipeline.option_float("bake_bias"),
          distance: pipeline.option_float("bake_distance"),
          bleed: pipeline.option_int("bake_bleed") || 8,
          uv_set: pipeline.option_int("bake_uv_set") || 0,
          format: fmt,
          quality: opt_opts.resize_quality,
          lossless: lossless,
          embed: embed_val,
          maps_dir: maps_dir,
          pack_orm: pack_orm,
          normal_space: pipeline.option_string("bake_normal_space") || "tangent",
          curvature_strength: pipeline.option_float("bake_curvature_strength") || 1.0,
          ao_strength: pipeline.option_float("bake_ao_strength") || 1.0,
          jobs: 1
        )
      end

      private def append_bake_sidecar_artifacts(
        artifacts : Array(Core::Artifact),
        report : Facet::Transforms::BakeReport,
        pipeline_name : String,
        ctx : Core::BuildContext,
      ) : Nil
        report.outputs.each do |out_entry|
          next if out_entry.embedded?
          if path = out_entry.path
            next unless File.file?(path)
            artifacts << Helpers.build_artifact(path, name, pipeline_name, ctx, kind: "texture")
          end
        end
      end

      private def existing_baked_sidecar_paths(unit : Core::WorkUnit, ctx : Core::BuildContext) : Array(String)
        p = unit.pipeline
        return [] of String unless p.options.has_key?("bake_maps")
        out_path = unit.meta["output_path"]
        stem = unit.meta["stem"]? || File.basename(out_path, File.extname(out_path))
        bake_dir = if rel = p.option_string("bake_output_dir")
                     rel.strip.empty? ? unit.output_dir : File.expand_path(rel, ctx.base_dir)
                   else
                     unit.output_dir
                   end
        return [] of String unless Dir.exists?(bake_dir)

        suffixes = {"_ao", "_orm", "_curvature", "_thickness", "_bent_normal"}
        exts = {".png", ".webp"}
        found = Set(String).new
        Dir.children(bake_dir).sort!.each do |entry|
          ext = File.extname(entry).downcase
          next unless exts.includes?(ext)
          base = File.basename(entry, ext)
          next unless base.starts_with?("#{stem}_")
          next unless suffixes.any? { |sfx| base.ends_with?(sfx) }
          full = File.expand_path(File.join(bake_dir, entry))
          found << full if File.file?(full)
        end
        found.to_a.sort!
      end

      private def build_prep_optimize_options(opt : Facet::Transforms::OptimizeOptions) : Facet::Transforms::OptimizeOptions
        Facet::Transforms::OptimizeOptions.new(
          dedup: opt.dedup?,
          join: opt.join?,
          join_keep_nodes: opt.join_keep_nodes?,
          join_keep_largest_name: opt.join_keep_largest_name?,
          join_preserve_prefixes: opt.join_preserve_prefixes,
          join_preserve_nodes: opt.join_preserve_nodes,
          join_preserve_globs: opt.join_preserve_globs,
          join_preserve_markers: opt.join_preserve_markers,
          join_preserve_materials: opt.join_preserve_materials,
          join_merge_identical_anims: opt.join_merge_identical_anims?,
          weld: opt.weld?,
          weld_tolerance: opt.weld_tolerance,
          simplify_ratio: opt.simplify_ratio,
          simplify_error: opt.simplify_error,
          simplify_lock_border: opt.simplify_lock_border?,
          simplify_skip_materials: opt.simplify_skip_materials,
          simplify_protect_prefixes: opt.simplify_protect_prefixes,
          tangents: opt.tangents?,
          reorder: opt.reorder?,
          anim_resample: opt.anim_resample?,
          anim_tolerance: opt.anim_tolerance,
          prune: opt.prune?,
          strip_default_extensions: opt.strip_default_extensions?,
          normalize: opt.normalize?,
          normalize_center: opt.normalize_center?,
          normalize_ground: opt.normalize_ground?,
          normalize_scale_to: opt.normalize_scale_to,
          normalize_preset: opt.normalize_preset,
          nanite: opt.nanite?,
          quantize: false,
          compress: false,
          jobs: 1
        )
      end

      private def build_finalize_optimize_options(opt : Facet::Transforms::OptimizeOptions) : Facet::Transforms::OptimizeOptions
        Facet::Transforms::OptimizeOptions.new(
          dedup: false,
          join: false,
          weld: false,
          simplify_ratio: nil,
          tangents: false,
          reorder: false,
          anim_resample: false,
          prune: false,
          strip_default_extensions: false,
          resize_max_size: opt.resize_max_size,
          resize_format: opt.resize_format,
          resize_quality: opt.resize_quality,
          resize_filter: opt.resize_filter,
          resize_pow2: opt.resize_pow2?,
          resize_lossless: opt.resize_lossless?,
          resize_lossless_data: opt.resize_lossless_data?,
          resize_ktx2_mode: opt.resize_ktx2_mode,
          resize_renormalize_normals: opt.resize_renormalize_normals?,
          resize_color_max_size: opt.resize_color_max_size,
          resize_normal_max_size: opt.resize_normal_max_size,
          resize_orm_max_size: opt.resize_orm_max_size,
          resize_emissive_max_size: opt.resize_emissive_max_size,
          normalize: false,
          normalize_center: false,
          normalize_ground: false,
          normalize_scale_to: nil,
          quantize: opt.quantize?,
          compress: opt.compress?,
          jobs: 1
        )
      end

      private def adjust_lod_options_after_prep(
        lod_opts : Facet::Transforms::LodOptions,
        prep_opts : Facet::Transforms::OptimizeOptions,
      ) : Facet::Transforms::LodOptions
        Facet::Transforms::LodOptions.new(
          tiers: lod_opts.tiers,
          error: lod_opts.error,
          lock_border: lod_opts.lock_border?,
          weld: prep_opts.weld? ? false : lod_opts.weld?,
          join: prep_opts.join? ? false : lod_opts.join?,
          preserve_prefixes: lod_opts.preserve_prefixes,
          preserve_nodes: lod_opts.preserve_nodes,
          preserve_globs: lod_opts.preserve_globs,
          preserve_markers: lod_opts.preserve_markers,
          preserve_materials: lod_opts.preserve_materials,
          merge_identical_anims: lod_opts.merge_identical_anims?,
          texture_format: lod_opts.texture_format,
          texture_quality: lod_opts.texture_quality,
          texture_filter: lod_opts.texture_filter,
          pow2: lod_opts.pow2?,
          lossless: lod_opts.lossless?,
          lossless_data: lod_opts.lossless_data?,
          ktx2_mode: lod_opts.ktx2_mode,
          renormalize_normals: lod_opts.renormalize_normals?,
          max_texture_size: lod_opts.max_texture_size,
          color_max_size: lod_opts.color_max_size,
          normal_max_size: lod_opts.normal_max_size,
          orm_max_size: lod_opts.orm_max_size,
          emissive_max_size: lod_opts.emissive_max_size,
          tangents: prep_opts.tangents? ? false : lod_opts.tangents?,
          quantize: lod_opts.quantize?,
          compress: lod_opts.compress?,
          skip_materials: lod_opts.skip_materials,
          protect_prefixes: lod_opts.protect_prefixes,
          output_dir: lod_opts.output_dir,
          jobs: 1,
          remesh_resolution: lod_opts.remesh_resolution
        )
      end

      private def build_lod_options(
        pipeline : Manifest::PipelineEntry,
        output_dir : String,
        input_path : String,
        opt_opts : Facet::Transforms::OptimizeOptions,
        ctx : Core::BuildContext,
      ) : Facet::Transforms::LodOptions?
        return if opt_opts.nanite?
        emit_lods_opt = pipeline.option_bool("emit_lods")
        return if emit_lods_opt == false

        has_lod_key = pipeline.options.has_key?("lod_tiers")
        lod_spec = pipeline.option_string("lod_tiers")
        if has_lod_key && (lod_spec.nil? || lod_spec.strip.empty?) && emit_lods_opt != true
          return
        end

        tiers = if lod_spec && !lod_spec.strip.empty?
                  Facet::Transforms::Lod.parse_tiers(lod_spec)
                elsif emit_lods_opt == true
                  [Facet::Transforms::LodTierSpec.new(0.5), Facet::Transforms::LodTierSpec.new(0.25)]
                end

        imported = ctx.manifest.imported_facet_pipelines
        return if tiers.nil? && imported.empty?

        resolved_lod_out = if lod_out_rel = pipeline.option_string("lod_output_dir")
                             File.expand_path(lod_out_rel, ctx.base_dir)
                           else
                             output_dir
                           end
        skip_mats = pipeline.option_string_array("lod_skip_materials") || opt_opts.simplify_skip_materials
        protect_prefs = pipeline.option_string_array("lod_protect_prefixes") || opt_opts.simplify_protect_prefixes

        explicit_opts = Facet::Transforms::LodOptions.new(
          tiers: tiers || [Facet::Transforms::LodTierSpec.new(0.5)],
          error: pipeline.option_float("lod_error") || 0.01,
          lock_border: pick_bool(pipeline.option_bool("lod_lock_border"), false),
          weld: opt_opts.weld?,
          join: pick_bool(pipeline.option_bool("lod_join"), false),
          preserve_prefixes: pipeline.option_string_array("lod_preserve_prefixes") || opt_opts.join_preserve_prefixes,
          preserve_nodes: opt_opts.join_preserve_nodes,
          preserve_globs: pipeline.option_string_array("lod_preserve_globs") || opt_opts.join_preserve_globs,
          preserve_markers: pipeline.option_string_array("lod_preserve_markers") || opt_opts.join_preserve_markers,
          preserve_materials: pipeline.option_string_array("lod_preserve_materials") || opt_opts.join_preserve_materials,
          merge_identical_anims: pick_bool(pipeline.option_bool("lod_merge_identical_anims"), false),
          texture_format: opt_opts.resize_format,
          texture_quality: opt_opts.resize_quality,
          texture_filter: pipeline.option_string("filter") || "bilinear",
          pow2: opt_opts.resize_pow2?,
          lossless: opt_opts.resize_lossless?,
          lossless_data: opt_opts.resize_lossless_data?,
          ktx2_mode: opt_opts.resize_ktx2_mode,
          renormalize_normals: opt_opts.resize_renormalize_normals?,
          max_texture_size: opt_opts.resize_max_size,
          color_max_size: opt_opts.resize_color_max_size,
          normal_max_size: opt_opts.resize_normal_max_size,
          orm_max_size: opt_opts.resize_orm_max_size,
          emissive_max_size: opt_opts.resize_emissive_max_size,
          tangents: opt_opts.tangents?,
          quantize: opt_opts.quantize?,
          compress: opt_opts.compress?,
          skip_materials: skip_mats,
          protect_prefixes: protect_prefs,
          output_dir: resolved_lod_out,
          jobs: 1,
          remesh_resolution: opt_opts.lod_remesh_resolution
        )

        return explicit_opts if imported.empty?

        cli_set = build_lod_cli_set(pipeline)
        resolved : Facet::Transforms::LodOptions? = tiers ? explicit_opts : nil
        imported.each do |cfg|
          base = resolved || explicit_opts
          if candidate = Facet::PipelineConfig.resolve_lod(input_path, cfg, base, cli_set)
            resolved = candidate
          end
        end
        resolved
      end

      private def build_lod_cli_set(pipeline : Manifest::PipelineEntry) : Set(String)
        set = Set(String).new
        pipeline.options.each_key do |k|
          case k
          when "lod_tiers"                 then set << "tiers"
          when "lod_error"                 then set << "error"
          when "lod_lock_border"           then set << "lock_border"
          when "lod_join"                  then set << "join"
          when "lod_preserve_prefixes"     then set << "preserve_prefixes"
          when "lod_preserve_globs"        then set << "preserve_globs"
          when "lod_preserve_markers"      then set << "preserve_markers"
          when "lod_preserve_materials"    then set << "preserve_materials"
          when "lod_merge_identical_anims" then set << "merge_identical_anims"
          when "lod_skip_materials"        then set << "skip_materials"
          when "lod_protect_prefixes"      then set << "protect_prefixes"
          when "simplify_skip_materials"   then set << "skip_materials"
          when "simplify_protect_prefixes" then set << "protect_prefixes"
          when "lod_output_dir"            then set << "lod_output_dir"
          when "lod_remesh_resolution"     then set << "remesh_resolution"
          when "preserve_prefixes", "preserve_globs", "preserve_markers", "preserve_materials", "merge_identical_anims"
            set << k
          else
            set << k
          end
        end
        set
      end

      private def build_check_config(
        pipeline : Manifest::PipelineEntry,
        file_path : String,
        ctx : Core::BuildContext,
      ) : Facet::Checker::CheckConfig
        max_tris = parse_optional_count(pipeline.budgets["max_triangles"]?)
        min_tris = parse_optional_count(pipeline.budgets["min_triangles"]?)
        max_file = parse_optional_bytes(pipeline.budgets["max_file_size"]?)
        axis = parse_length_axis(pipeline.budgets["length_axis"]?)

        anim_overlaps = (pipeline.budget_bool("no_anim_overlaps") == true) ||
                        (pipeline.budget_bool("check_animation_overlaps") == true)

        explicit = Facet::Checker::CheckConfig.new(
          max_triangles: max_tris,
          min_triangles: min_tris,
          max_draw_calls: pipeline.budget_int("max_draw_calls"),
          max_texture_size: pipeline.budget_int("max_texture_size"),
          max_file_size: max_file,
          require_pow2: pipeline.budget_bool("require_pow2") == true,
          strict: ctx.strict? || (pipeline.budget_bool("strict") == true),
          deep: pipeline.budget_bool("deep") == true,
          require_nodes: pipeline.budget_string_array("require_nodes") || [] of String,
          require_animations: pipeline.budget_string_array("require_animations") || [] of String,
          require_normals: pipeline.budget_bool("require_normals") == true,
          require_uvs: pipeline.budget_string("require_uvs"),
          target_length: pipeline.budget_float("target_length"),
          length_axis: axis,
          length_tol: pipeline.budget_float("length_tol") || 0.25,
          check_animation_overlaps: anim_overlaps,
          forbid_node_prefixes: pipeline.budget_string_array("forbid_node_prefixes") || [] of String,
          require_node_prefixes: parse_require_node_prefixes(pipeline.budgets["require_node_prefixes"]?),
          check_uv_bounds: pipeline.budget_bool("check_uv_bounds") == true,
          min_uv_utilization: pipeline.budget_float("min_uv_utilization"),
          check_degenerate_tris: pipeline.budget_bool("check_degenerate_tris") == true,
          check_textures: pipeline.budget_bool("check_textures") == true,
          check_normal_maps: pipeline.budget_bool("check_normal_maps") == true,
          min_texture_std: pipeline.budget_float("min_texture_std") || 0.005,
          max_uv_overlap: pipeline.budget_float("max_uv_overlap"),
          min_texel_density: pipeline.budget_float("min_texel_density"),
          max_texel_density: pipeline.budget_float("max_texel_density"),
          check_non_manifold: pipeline.budget_bool("check_non_manifold") == true,
          include_metrics: pipeline.budget_bool("include_metrics") == true,
          max_splats: parse_optional_count(pipeline.budgets["max_splats"]?),
          forbid_uncompressed_splats: pipeline.budget_bool("forbid_uncompressed_splats") == true,
          require_physics_collider: pipeline.budget_bool("require_physics_collider") == true,
          min_y: pipeline.budget_float("min_y"),
          max_y: pipeline.budget_float("max_y"),
          y_tol: pipeline.budget_float("y_tol") || 0.02,
          min_y_min: pipeline.budget_float("min_y_min"),
          min_y_max: pipeline.budget_float("min_y_max"),
          max_y_min: pipeline.budget_float("max_y_min"),
          max_y_max: pipeline.budget_float("max_y_max"),
          center_x_tol: pipeline.budget_float("center_x_tol"),
          center_z_tol: pipeline.budget_float("center_z_tol"),
          require_materials: pipeline.budget_string_array("require_materials") || [] of String,
          require_material_prefixes: parse_require_node_prefixes(pipeline.budgets["require_material_prefixes"]?),
          forbid_material_prefixes: pipeline.budget_string_array("forbid_material_prefixes") || [] of String,
          forbid_material_regexes: pipeline.budget_string_array("forbid_material_regexes") || [] of String,
          forbid_untextured_materials: pipeline.budget_bool("forbid_untextured_materials") == true,
          allow_untextured_materials: pipeline.budget_string_array("allow_untextured_materials") || [] of String,
          check_watertight: pipeline.budget_bool("check_watertight") == true,
          check_sliver_tris: pipeline.budget_bool("check_sliver_tris") == true,
          sliver_aspect_ratio: pipeline.budget_float("sliver_aspect_ratio") || 100.0,
          max_material_slots: pipeline.budget_int("max_material_slots"),
          max_bone_influences: pipeline.budget_int("max_bone_influences"),
          require_single_root_bone: pipeline.budget_bool("require_single_root_bone") == true,
          check_uv1_non_overlap: pipeline.budget_bool("check_uv1_non_overlap") == true,
          max_uv1_overlap: pipeline.budget_float("max_uv1_overlap") || 0.0,
          require_tangents: pipeline.budget_bool("require_tangents") == true
        )

        imported = ctx.manifest.imported_facet_budgets
        return explicit if imported.empty?

        cli_set = Set(String).new
        pipeline.budgets.each_key do |k|
          cli_set << (k == "no_anim_overlaps" ? "check_animation_overlaps" : k)
        end
        cli_set << "strict" if ctx.strict?

        merged_cfg = merge_budget_configs(imported)
        Facet::BudgetConfig.resolve_for(file_path, merged_cfg, explicit, cli_set)
      end

      private def merge_budget_configs(
        configs : Array(Facet::BudgetConfig::BudgetConfigFile),
      ) : Facet::BudgetConfig::BudgetConfigFile
        return configs[0] if configs.size == 1

        merged_defs : Facet::BudgetConfig::RuleConfig? = nil
        merged_rules = [] of Facet::BudgetConfig::RuleConfig
        configs.each do |cfg|
          if defs = cfg.defaults
            cur = merged_defs ||= Facet::BudgetConfig::RuleConfig.new
            copy_non_nil_budget_fields(cur, defs)
          end
          if rules = cfg.rules
            merged_rules.concat(rules)
          end
        end

        Facet::BudgetConfig::BudgetConfigFile.new(
          defaults: merged_defs,
          rules: merged_rules.empty? ? nil : merged_rules
        )
      end

      private def copy_non_nil_budget_fields(
        dst : Facet::BudgetConfig::RuleConfig,
        src : Facet::BudgetConfig::RuleConfig,
      ) : Nil
        dst.max_triangles = src.max_triangles unless src.max_triangles.nil?
        dst.min_triangles = src.min_triangles unless src.min_triangles.nil?
        dst.max_draw_calls = src.max_draw_calls unless src.max_draw_calls.nil?
        dst.max_texture_size = src.max_texture_size unless src.max_texture_size.nil?
        dst.max_file_size = src.max_file_size unless src.max_file_size.nil?
        dst.require_pow2 = src.require_pow2 unless src.require_pow2.nil?
        dst.strict = src.strict unless src.strict.nil?
        dst.deep = src.deep unless src.deep.nil?
        dst.require_nodes = src.require_nodes unless src.require_nodes.nil?
        dst.require_animations = src.require_animations unless src.require_animations.nil?
        dst.require_normals = src.require_normals unless src.require_normals.nil?
        dst.require_uvs = src.require_uvs unless src.require_uvs.nil?
        dst.target_length = src.target_length unless src.target_length.nil?
        dst.length_axis = src.length_axis unless src.length_axis.nil?
        dst.length_tol = src.length_tol unless src.length_tol.nil?
        dst.no_anim_overlaps = src.no_anim_overlaps unless src.no_anim_overlaps.nil?
        dst.check_animation_overlaps = src.check_animation_overlaps unless src.check_animation_overlaps.nil?
        dst.forbid_node_prefixes = src.forbid_node_prefixes unless src.forbid_node_prefixes.nil?
        dst.require_node_prefixes = src.require_node_prefixes unless src.require_node_prefixes.nil?
        dst.check_uv_bounds = src.check_uv_bounds unless src.check_uv_bounds.nil?
        dst.min_uv_utilization = src.min_uv_utilization unless src.min_uv_utilization.nil?
        dst.check_degenerate_tris = src.check_degenerate_tris unless src.check_degenerate_tris.nil?
        dst.check_textures = src.check_textures unless src.check_textures.nil?
        dst.check_normal_maps = src.check_normal_maps unless src.check_normal_maps.nil?
        dst.min_texture_std = src.min_texture_std unless src.min_texture_std.nil?
        dst.max_uv_overlap = src.max_uv_overlap unless src.max_uv_overlap.nil?
        dst.min_texel_density = src.min_texel_density unless src.min_texel_density.nil?
        dst.max_texel_density = src.max_texel_density unless src.max_texel_density.nil?
        dst.check_non_manifold = src.check_non_manifold unless src.check_non_manifold.nil?
        dst.include_metrics = src.include_metrics unless src.include_metrics.nil?
        dst.max_splats = src.max_splats unless src.max_splats.nil?
        dst.forbid_uncompressed_splats = src.forbid_uncompressed_splats unless src.forbid_uncompressed_splats.nil?
        dst.require_physics_collider = src.require_physics_collider unless src.require_physics_collider.nil?
        dst.min_y = src.min_y unless src.min_y.nil?
        dst.max_y = src.max_y unless src.max_y.nil?
        dst.y_tol = src.y_tol unless src.y_tol.nil?
        dst.min_y_min = src.min_y_min unless src.min_y_min.nil?
        dst.min_y_max = src.min_y_max unless src.min_y_max.nil?
        dst.max_y_min = src.max_y_min unless src.max_y_min.nil?
        dst.max_y_max = src.max_y_max unless src.max_y_max.nil?
        dst.center_x_tol = src.center_x_tol unless src.center_x_tol.nil?
        dst.center_z_tol = src.center_z_tol unless src.center_z_tol.nil?
        dst.require_materials = src.require_materials unless src.require_materials.nil?
        dst.require_material_prefixes = src.require_material_prefixes unless src.require_material_prefixes.nil?
        dst.forbid_material_prefixes = src.forbid_material_prefixes unless src.forbid_material_prefixes.nil?
        dst.forbid_material_regexes = src.forbid_material_regexes unless src.forbid_material_regexes.nil?
        dst.forbid_untextured_materials = src.forbid_untextured_materials unless src.forbid_untextured_materials.nil?
        dst.allow_untextured_materials = src.allow_untextured_materials unless src.allow_untextured_materials.nil?
        dst.check_watertight = src.check_watertight unless src.check_watertight.nil?
        dst.check_sliver_tris = src.check_sliver_tris unless src.check_sliver_tris.nil?
        dst.sliver_aspect_ratio = src.sliver_aspect_ratio unless src.sliver_aspect_ratio.nil?
        dst.max_material_slots = src.max_material_slots unless src.max_material_slots.nil?
        dst.max_bone_influences = src.max_bone_influences unless src.max_bone_influences.nil?
        dst.require_single_root_bone = src.require_single_root_bone unless src.require_single_root_bone.nil?
        dst.check_uv1_non_overlap = src.check_uv1_non_overlap unless src.check_uv1_non_overlap.nil?
        dst.max_uv1_overlap = src.max_uv1_overlap unless src.max_uv1_overlap.nil?
        dst.require_tangents = src.require_tangents unless src.require_tangents.nil?
      end

      private def build_externalize_images_options(
        pipeline : Manifest::PipelineEntry,
        ctx : Core::BuildContext,
      ) : Facet::Transforms::ExternalizeImagesOptions?
        val = pipeline.options["externalize_images"]?
        return unless val

        case raw = val.raw
        when Bool
          raw ? Facet::Transforms::ExternalizeImagesOptions.new : nil
        when Hash
          ext_dir = raw["external_dir"]?.try(&.raw).try do |dir_raw|
            dir_str = dir_raw.to_s
            dir_str.empty? ? nil : File.expand_path(dir_str, ctx.base_dir)
          end
          pixel_hash = raw["pixel_hash"]?.try(&.as_bool?) == true
          link_only = raw["link_only"]?.try(&.as_bool?) == true
          format = raw["format"]?.try(&.raw).try(&.to_s) || "keep"
          quality = raw["quality"]?.try(&.as_i?) || 90
          lossless = raw["lossless"]?.try(&.as_bool?) == true
          materials = parse_yaml_string_array(raw["materials"]?)
          slots = parse_yaml_string_array(raw["slots"]?)
          Facet::Transforms::ExternalizeImagesOptions.new(
            external_dir: ext_dir,
            pixel_hash: pixel_hash,
            link_only: link_only,
            format: format,
            quality: quality,
            lossless: lossless,
            materials: materials,
            slots: slots
          )
        else
          raise ConfigError.new("Pipeline '#{pipeline.name}' options.externalize_images must be a boolean or object")
        end
      end

      private def parse_yaml_string_array(val : YAML::Any?) : Array(String)
        return [] of String unless val
        case raw = val.raw
        when Array
          raw.compact_map(&.raw.try(&.to_s))
        when String
          [raw]
        else
          [] of String
        end
      end

      private def append_externalized_artifacts(
        artifacts : Array(Core::Artifact),
        report : Facet::Transforms::ExternalizeImagesReport,
        pipeline_name : String,
        ctx : Core::BuildContext,
      ) : Nil
        report.images.each do |img|
          next unless img.action == "extracted"
          if tp = img.target_path
            next unless File.file?(tp)
            artifacts << Helpers.build_artifact(tp, name, pipeline_name, ctx, kind: "texture")
          end
        end
      end

      private def parse_require_node_prefixes(val : YAML::Any?) : Hash(String, Int32)
        result = Hash(String, Int32).new
        return result unless val
        case raw = val.raw
        when Hash
          raw.each do |k_any, v_any|
            key = k_any.raw.try(&.to_s)
            count = v_any.as_i?
            result[key] = count if key && !key.empty? && count
          end
        when Array
          raw.each do |entry_any|
            entry = entry_any.raw.try(&.to_s) || next
            next if entry.empty?
            if eq_idx = entry.rindex('=') || entry.rindex(':')
              pref = entry[0...eq_idx]
              min_val = entry[(eq_idx + 1)..].to_i32?
              if !pref.empty? && min_val && min_val >= 0
                result[pref] = min_val
              else
                raise ConfigError.new("Invalid require_node_prefixes entry '#{entry}' (expected PREFIX=MIN)")
              end
            else
              result[entry] = 1
            end
          end
        end
        result
      end

      private def resolve_external_texture_inputs(
        pipeline : Manifest::PipelineEntry,
        ctx : Core::BuildContext,
      ) : Array(String)
        paths = [] of String
        resolve_replace_images(pipeline, ctx).each do |rep|
          paths << rep.file_path if File.file?(rep.file_path)
        end
        resolve_replace_material_slots(pipeline, ctx).each do |rep|
          paths << rep.file_path if File.file?(rep.file_path)
        end
        resolve_bind_slots(pipeline, ctx).each do |spec|
          paths << spec.file_path if File.file?(spec.file_path)
        end
        resolve_bind_orms(pipeline, ctx).each do |spec|
          if (ao = spec.ao_path) && File.file?(ao)
            paths << ao
          end
          if (rough = spec.roughness_path) && File.file?(rough)
            paths << rough
          end
          if (metal = spec.metallic_path) && File.file?(metal)
            paths << metal
          end
        end
        paths.uniq
      end

      private def build_replace_image_options(
        pipeline : Manifest::PipelineEntry,
        ctx : Core::BuildContext,
      ) : Facet::Transforms::ReplaceImageOptions?
        replacements = resolve_replace_images(pipeline, ctx)
        material_slots = resolve_replace_material_slots(pipeline, ctx)
        bind_slots = resolve_bind_slots(pipeline, ctx)
        bind_orms = resolve_bind_orms(pipeline, ctx)
        return if replacements.empty? && material_slots.empty? && bind_slots.empty? && bind_orms.empty?

        Facet::Transforms::ReplaceImageOptions.new(
          replacements: replacements,
          material_slots: material_slots,
          bind_slots: bind_slots,
          bind_orms: bind_orms,
          preserve_format: pipeline.option_bool("replace_preserve_format") == true,
          lossless: pipeline.option_bool("replace_lossless") == true,
          quality: pipeline.option_int("replace_quality") || 90
        )
      end

      private def resolve_replace_images(
        pipeline : Manifest::PipelineEntry,
        ctx : Core::BuildContext,
      ) : Array(Facet::Transforms::ImageReplacement)
        val = pipeline.options["replace_images"]?
        return [] of Facet::Transforms::ImageReplacement unless val
        raw = val.raw
        unless raw.is_a?(Hash)
          raise ConfigError.new("Pipeline '#{pipeline.name}' options.replace_images must be a map of target => path")
        end

        replacements = [] of Facet::Transforms::ImageReplacement
        raw.each do |target_any, path_any|
          target_key = target_any.raw.try(&.to_s)
          path_raw = path_any.raw.try(&.to_s)
          next if target_key.nil? || path_raw.nil? || target_key.empty? || path_raw.empty?
          resolved = resolve_asset_reference(path_raw, ctx)
          replacements << Facet::Transforms::ImageReplacement.new(target_key, resolved)
        end
        replacements
      end

      private def resolve_replace_material_slots(
        pipeline : Manifest::PipelineEntry,
        ctx : Core::BuildContext,
      ) : Array(Facet::Transforms::MaterialSlotReplacement)
        val = pipeline.options["replace_material_slots"]?
        return [] of Facet::Transforms::MaterialSlotReplacement unless val
        raw = val.raw
        unless raw.is_a?(Array)
          raise ConfigError.new("Pipeline '#{pipeline.name}' options.replace_material_slots must be an array of {material, slot, path} objects")
        end

        result = [] of Facet::Transforms::MaterialSlotReplacement
        raw.each do |entry_any|
          entry = entry_any.raw
          unless entry.is_a?(Hash)
            raise ConfigError.new("Pipeline '#{pipeline.name}' options.replace_material_slots entries must be objects")
          end
          mat = entry["material"]?.try(&.raw).try(&.to_s)
          slot = entry["slot"]?.try(&.raw).try(&.to_s)
          path_raw = entry["path"]?.try(&.raw).try(&.to_s)
          if mat.nil? || mat.empty? || slot.nil? || slot.empty? || path_raw.nil? || path_raw.empty?
            raise ConfigError.new("Pipeline '#{pipeline.name}' options.replace_material_slots entry requires non-empty material, slot, and path")
          end
          new_name = entry["new_name"]?.try(&.raw).try(&.to_s)
          result << Facet::Transforms::MaterialSlotReplacement.new(
            material_glob: mat,
            slot: slot,
            file_path: resolve_asset_reference(path_raw, ctx),
            new_name: new_name
          )
        end
        result
      end

      private def resolve_bind_slots(
        pipeline : Manifest::PipelineEntry,
        ctx : Core::BuildContext,
      ) : Array(Facet::Transforms::SlotBindingSpec)
        val = pipeline.options["bind_slots"]?
        return [] of Facet::Transforms::SlotBindingSpec unless val
        raw = val.raw
        unless raw.is_a?(Array)
          raise ConfigError.new("Pipeline '#{pipeline.name}' options.bind_slots must be an array of 'MATERIAL_GLOB:SLOT=PATH' strings or objects")
        end

        result = [] of Facet::Transforms::SlotBindingSpec
        raw.each do |entry_any|
          case entry = entry_any.raw
          when String
            eq_idx = entry.index('=')
            unless eq_idx
              raise ConfigError.new("Pipeline '#{pipeline.name}' options.bind_slots entry '#{entry}' must be 'MATERIAL_GLOB:SLOT=PATH'")
            end
            lhs = entry[0...eq_idx]
            path_raw = entry[(eq_idx + 1)..].strip
            colon_idx = lhs.rindex(':')
            if colon_idx.nil? || path_raw.empty?
              raise ConfigError.new("Pipeline '#{pipeline.name}' options.bind_slots entry '#{entry}' must be 'MATERIAL_GLOB:SLOT=PATH'")
            end
            mat = lhs[0...colon_idx].strip
            slot = lhs[(colon_idx + 1)..].strip
            if mat.empty? || slot.empty?
              raise ConfigError.new("Pipeline '#{pipeline.name}' options.bind_slots entry '#{entry}' must be 'MATERIAL_GLOB:SLOT=PATH'")
            end
            result << Facet::Transforms::SlotBindingSpec.new(
              material_glob: mat,
              slot: slot,
              file_path: resolve_asset_reference(path_raw, ctx)
            )
          when Hash
            mat = entry["material"]?.try(&.raw).try(&.to_s)
            slot = entry["slot"]?.try(&.raw).try(&.to_s)
            path_raw = entry["path"]?.try(&.raw).try(&.to_s)
            if mat.nil? || mat.empty? || slot.nil? || slot.empty? || path_raw.nil? || path_raw.empty?
              raise ConfigError.new("Pipeline '#{pipeline.name}' options.bind_slots entry requires non-empty material, slot, and path")
            end
            image_name = entry["image_name"]?.try(&.raw).try(&.to_s)
            result << Facet::Transforms::SlotBindingSpec.new(
              material_glob: mat,
              slot: slot,
              file_path: resolve_asset_reference(path_raw, ctx),
              image_name: image_name
            )
          else
            raise ConfigError.new("Pipeline '#{pipeline.name}' options.bind_slots entries must be strings or objects")
          end
        end
        result
      end

      private def resolve_bind_orms(
        pipeline : Manifest::PipelineEntry,
        ctx : Core::BuildContext,
      ) : Array(Facet::Transforms::OrmBindingSpec)
        val = pipeline.options["bind_orms"]?
        return [] of Facet::Transforms::OrmBindingSpec unless val
        raw = val.raw
        unless raw.is_a?(Array)
          raise ConfigError.new("Pipeline '#{pipeline.name}' options.bind_orms must be an array of objects")
        end

        result = [] of Facet::Transforms::OrmBindingSpec
        raw.each do |entry_any|
          entry = entry_any.raw
          unless entry.is_a?(Hash)
            raise ConfigError.new("Pipeline '#{pipeline.name}' options.bind_orms entries must be objects")
          end
          mat = entry["material"]?.try(&.raw).try(&.to_s)
          if mat.nil? || mat.empty?
            raise ConfigError.new("Pipeline '#{pipeline.name}' options.bind_orms entry requires non-empty material")
          end
          ao_path = entry["ao"]?.try(&.raw).try(&.to_s).try { |p_str| p_str.empty? ? nil : resolve_asset_reference(p_str, ctx) }
          rough_path = entry["roughness"]?.try(&.raw).try(&.to_s).try { |p_str| p_str.empty? ? nil : resolve_asset_reference(p_str, ctx) }
          metal_path = entry["metallic"]?.try(&.raw).try(&.to_s).try { |p_str| p_str.empty? ? nil : resolve_asset_reference(p_str, ctx) }
          format = entry["format"]?.try(&.raw).try(&.to_s) || "png"
          quality = entry["quality"]?.try(&.as_i?) || 90
          image_name = entry["image_name"]?.try(&.raw).try(&.to_s)
          result << Facet::Transforms::OrmBindingSpec.new(
            material_glob: mat,
            ao_path: ao_path,
            roughness_path: rough_path,
            metallic_path: metal_path,
            format: format,
            quality: quality,
            image_name: image_name
          )
        end
        result
      end

      private def build_mat_options(pipeline : Manifest::PipelineEntry) : Array(Facet::Transforms::MatOptions)
        val = pipeline.options["materials"]?
        return [] of Facet::Transforms::MatOptions unless val
        raw = val.raw
        unless raw.is_a?(Array)
          raise ConfigError.new("Pipeline '#{pipeline.name}' options.materials must be an array of material edit objects")
        end

        result = [] of Facet::Transforms::MatOptions
        raw.each do |entry_any|
          entry = entry_any.raw
          unless entry.is_a?(Hash)
            raise ConfigError.new("Pipeline '#{pipeline.name}' options.materials entries must be objects")
          end
          match_globs = if m_any = entry["match"]?
                          parsed = parse_yaml_string_array(m_any)
                          parsed.empty? ? ["*"] : parsed
                        else
                          ["*"]
                        end
          result << Facet::Transforms::MatOptions.new(
            match_globs: match_globs,
            roughness: optional_yaml_float(entry["roughness"]?),
            roughness_min: optional_yaml_float(entry["roughness_min"]?),
            roughness_max: optional_yaml_float(entry["roughness_max"]?),
            metallic: optional_yaml_float(entry["metallic"]?),
            metallic_min: optional_yaml_float(entry["metallic_min"]?),
            metallic_max: optional_yaml_float(entry["metallic_max"]?),
            double_sided: entry["double_sided"]?.try(&.as_bool?),
            alpha_mode: entry["alpha_mode"]?.try(&.raw).try(&.to_s),
            alpha_cutoff: optional_yaml_float(entry["alpha_cutoff"]?),
            remove_extensions: parse_yaml_string_array(entry["remove_extensions"]?)
          )
        end
        result
      end

      private def build_atlas_options(pipeline : Manifest::PipelineEntry) : Facet::Transforms::AtlasOptions?
        val = pipeline.options["atlas"]?
        return unless val

        case raw = val.raw
        when Nil
          nil
        when Bool
          raw ? Facet::Transforms::AtlasOptions.new : nil
        when Hash
          max_size = raw["max_size"]?.try(&.as_i?) || 4096
          padding = raw["padding"]?.try(&.as_i?) || 4
          format = raw["format"]?.try(&.raw).try(&.to_s) || "png"
          quality = raw["quality"]?.try(&.as_i?) || 90
          lossless = raw["lossless"]?.try(&.as_bool?)
          join = raw["join"]?.try(&.as_bool?)
          inc_untex = raw["include_untextured"]?.try(&.as_bool?)
          Facet::Transforms::AtlasOptions.new(
            max_size: max_size,
            padding: padding,
            format: format,
            quality: quality,
            lossless: lossless.nil? ? true : lossless,
            join: join.nil? ? true : join,
            include_untextured: inc_untex.nil? ? true : inc_untex,
            preserve_materials: parse_yaml_string_array(raw["preserve_materials"]?),
            preserve_nodes: parse_yaml_string_array(raw["preserve_nodes"]?)
          )
        else
          raise ConfigError.new("Pipeline '#{pipeline.name}' options.atlas must be a boolean or object")
        end
      end

      private def optional_yaml_float(val : YAML::Any?) : Float64?
        return unless val
        return if val.raw.nil?
        val.as_f? || val.as_i?.try(&.to_f64)
      end

      private def resolve_asset_reference(raw : String, ctx : Core::BuildContext) : String
        return File.expand_path(raw.lchop("res://"), ctx.res_root) if raw.starts_with?("res://")
        out_cand = ctx.resolve_output(raw)
        return out_cand if File.file?(out_cand)
        src_cand = ctx.resolve_source(raw)
        return src_cand if File.file?(src_cand)
        File.expand_path(raw, ctx.base_dir)
      end

      private def build_collider_options(pipeline : Manifest::PipelineEntry) : Facet::Transforms::ColliderOptions?
        val = pipeline.options["collider"]?
        return unless val

        case raw = val.raw
        when Nil
          nil
        when String
          mode = raw.strip.downcase
          return if mode.empty?
          Facet::Transforms::ColliderOptions.new(mode: mode, embed: true)
        when Hash
          mode = (raw["mode"]?.try(&.raw.try(&.to_s)) || "convex").strip.downcase
          ratio = raw["ratio"]?.try { |item| item.as_f? || item.as_i?.try(&.to_f64) } || 0.15
          error = raw["error"]?.try { |item| item.as_f? || item.as_i?.try(&.to_f64) } || 0.05
          embed = raw["embed"]?.try(&.as_bool?)
          embed_val = embed.nil? ? true : embed
          name = raw["name"]?.try(&.raw.try(&.to_s))
          max_verts = raw["max_verts"]?.try(&.as_i?) || 64
          resolution = raw["resolution"]?.try(&.as_i?) || 32
          shell = raw["shell"]?.try(&.as_bool?) == true
          solve = raw["solve"]?.try(&.as_bool?) == true
          khr_physics = raw["khr_physics"]?.try(&.as_bool?) == true
          convention = (raw["convention"]?.try(&.raw.try(&.to_s)) || "gltf").strip.downcase
          unless {"gltf", "ue5"}.includes?(convention)
            raise ConfigError.new("Pipeline '#{pipeline.name}' options.collider.convention must be 'gltf' or 'ue5' (got '#{convention}')")
          end
          physics_mass = if mass_any = raw["mass"]?
                           if mass_any.raw.nil?
                             nil
                           else
                             parsed_mass = mass_any.as_f? || mass_any.as_i?.try(&.to_f64)
                             if parsed_mass.nil? || parsed_mass <= 0.0 || !parsed_mass.finite?
                               raise ConfigError.new("Pipeline '#{pipeline.name}' options.collider.mass must be a positive finite number")
                             end
                             parsed_mass
                           end
                         end
          Facet::Transforms::ColliderOptions.new(
            mode: mode,
            ratio: ratio,
            error: error,
            embed: embed_val,
            name: name,
            max_verts: max_verts,
            resolution: resolution,
            shell: shell,
            solve: solve,
            khr_physics: khr_physics,
            physics_mass: physics_mass,
            convention: convention
          )
        else
          raise ConfigError.new("Pipeline '#{pipeline.name}' options.collider must be a mode string or collider config object")
        end
      end

      private def append_phase3_meta(meta : Hash(String, String), report : Facet::Inspector::Report) : Nil
        meta["uv_channels"] = report.uv_channels.to_s if report.uv_channels > 0
        meta["splats"] = report.splats.to_s if report.splats > 0
        meta["splat_primitives"] = report.splat_primitives.to_s if report.splat_primitives > 0
        meta["compressed_splat_primitives"] = report.compressed_splat_primitives.to_s if report.compressed_splat_primitives > 0
        meta["physics_rigid_bodies"] = report.physics_rigid_bodies.to_s if report.physics_rigid_bodies > 0
        meta["physics_colliders"] = report.physics_colliders.to_s if report.physics_colliders > 0
        meta["implicit_shapes"] = report.implicit_shapes.to_s if report.implicit_shapes > 0
        ue_cols = report.ue5_collision_nodes
        meta["ue5_collision_nodes"] = ue_cols.join(",") unless ue_cols.empty?
        socks = report.socket_nodes
        meta["socket_nodes"] = socks.join(",") unless socks.empty?
        meta["material_slots"] = report.material_names.join(",") unless report.material_names.empty?
      end

      private def usda_output?(path : String) : Bool
        File.extname(path).downcase == ".usda"
      end

      private def save_mesh_output(
        doc : Facet::Document,
        out_path : String,
        pipeline : Manifest::PipelineEntry,
        opt_opts : Facet::Transforms::OptimizeOptions,
        keep_external_images : Bool = false,
      ) : Nil
        if usda_output?(out_path)
          default_convert = opt_opts.normalize_preset.try(&.downcase) != "ue5"
          convert = pick_bool(pipeline.option_bool("usda_convert_coords"), default_convert)
          Facet::USDA.write(doc, out_path, Facet::USDA::WriteOptions.new(convert_coords: convert))
        else
          Facet::Packer.save_document(doc, out_path, keep_external_images: keep_external_images)
        end
      end

      private def check_usda(path : String, pipeline : Manifest::PipelineEntry) : Array(Core::Diagnostic)
        diags = [] of Core::Diagnostic
        rep = Facet::USDA.inspect(path)
        if rep.up_axis != "Z"
          diags << Core::Diagnostic.new(
            severity: Core::Severity::Warning,
            provider: name,
            pipeline: pipeline.name,
            path: path,
            rule: "facet.USDA_UP_AXIS",
            message: "Expected upAxis = \"Z\" for UE5 USDA export (got #{rep.up_axis.inspect})"
          )
        end
        if mpu = rep.meters_per_unit
          if (mpu - 0.01).abs > 1e-6
            diags << Core::Diagnostic.new(
              severity: Core::Severity::Warning,
              provider: name,
              pipeline: pipeline.name,
              path: path,
              rule: "facet.USDA_METERS_PER_UNIT",
              message: "Expected metersPerUnit = 0.01 for UE5 USDA export (got #{mpu})"
            )
          end
        end
        if max_tris = parse_optional_count(pipeline.budgets["max_triangles"]?)
          if rep.triangles > max_tris
            diags << Core::Diagnostic.new(
              severity: Core::Severity::Error,
              provider: name,
              pipeline: pipeline.name,
              path: path,
              rule: "facet.BUDGET_MAX_TRIANGLES",
              message: "Triangle count #{rep.triangles} exceeds budget of #{max_tris}"
            )
          end
        end
        if max_slots = pipeline.budget_int("max_material_slots")
          if rep.materials > max_slots
            diags << Core::Diagnostic.new(
              severity: Core::Severity::Error,
              provider: name,
              pipeline: pipeline.name,
              path: path,
              rule: "facet.BUDGET_MAX_MATERIAL_SLOTS",
              message: "Material count #{rep.materials} exceeds max_material_slots=#{max_slots}"
            )
          end
        end
        diags
      end

      private def apply_pre_optimize_transforms!(
        doc : Facet::Document,
        replace_opts : Facet::Transforms::ReplaceImageOptions?,
        mat_edits : Array(Facet::Transforms::MatOptions),
        atlas_opts : Facet::Transforms::AtlasOptions?,
        collider_opts : Facet::Transforms::ColliderOptions?,
      ) : Nil
        if rep = replace_opts
          Facet::Transforms::ReplaceImage.apply(doc, rep)
        end
        mat_edits.each do |mat_opts|
          Facet::Transforms::Mat.apply(doc, mat_opts)
        end
        if ao = atlas_opts
          Facet::Transforms::Atlas.apply(doc, ao)
        end
        if opts = collider_opts
          Facet::Transforms::Collider.apply(doc, opts)
        end
      end

      private def append_output_artifacts(
        artifacts : Array(Core::Artifact),
        main_path : String,
        pipeline_name : String,
        ctx : Core::BuildContext,
        kind : String,
      ) : Nil
        artifacts << Helpers.build_artifact(main_path, name, pipeline_name, ctx, kind: kind)
        return unless File.extname(main_path).downcase == ".gltf" && File.file?(main_path)

        Facet.external_dependencies(main_path).each do |dep|
          next unless File.file?(dep)
          dep_kind = File.extname(dep).downcase == ".bin" ? "bin" : "texture"
          artifacts << Helpers.build_artifact(dep, name, pipeline_name, ctx, kind: dep_kind)
        end
      end

      private def parse_length_axis(val : YAML::Any?) : Int32
        return 2 unless val
        case raw = val.raw
        when Int64
          raw.to_i32
        when String
          case raw.strip.downcase
          when "x", "0" then 0
          when "y", "1" then 1
          when "z", "2" then 2
          else
            raise ConfigError.new("Invalid length_axis '#{raw}' (expected x, y, z, or 0..2)")
          end
        else
          2
        end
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

      private def pick_bool(val : Bool?, default : Bool) : Bool
        val.nil? ? default : val
      end
    end
  end
end
