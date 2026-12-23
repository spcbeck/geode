require "crystalline"
require "facet"

module Geode
  module Providers
    # Built-in procedural 3D geometry synthesizer backed in-process by `Crystalline`.
    class CrystallineGeo < Provider
      DEFAULT_GLOBS = ["**/*.cryst.yml", "**/*.cryst.yaml", "**/*.geo.yml", "**/*.geo.yaml"]

      KNOWN_OPTIONS = Set{
        "output_ext",
        "usda_convert_coords",
        "seed",
        "seed_offset",
        "seed_step",
        "variations",
        "variation_pattern",
        "emit_uv2",
        "uv2_margin",
        "uv2_lightmap_res",
        "uv2_pad_px",
        "emit_physics",
        "physics_shape",
        "physics_mass",
        "collision_convention",
        "emit_sockets",
        "sockets",
        "lumen_safe",
        "min_wall_thickness",
        "grid_snap_cm",
        "pcg_export",
        "tags",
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
        "check_watertight",
        "check_sliver_tris",
        "sliver_aspect_ratio",
        "max_material_slots",
        "check_uv1_non_overlap",
        "max_uv1_overlap",
        "require_tangents",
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
          expected = plan.flat_map do |entry|
            outs = [entry.output_path]
            if pcg = entry.recipe.pcg_export
              dir = File.dirname(entry.output_path)
              stem = Crystalline.stem_from_path(entry.output_path)
              outs << File.join(dir, "#{stem}.pcg.json") if pcg == "json" || pcg == "both"
              outs << File.join(dir, "#{stem}.pcg.csv") if pcg == "csv" || pcg == "both"
            end
            outs
          end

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
          if File.extname(entry.output_path).downcase == ".usda"
            tmp_glb = "#{entry.output_path}.tmp.#{Random::Secure.hex(6)}.glb"
            begin
              Crystalline::GlbWriter.write(doc, tmp_glb)
              facet_doc = Facet.load(tmp_glb, strict: true)
              convert = unit.pipeline.option_bool("usda_convert_coords")
              Facet::USDA.write(
                facet_doc,
                entry.output_path,
                Facet::USDA::WriteOptions.new(convert_coords: convert.nil? ? true : convert)
              )
            ensure
              File.delete?(tmp_glb)
            end
          else
            Crystalline::GlbWriter.write(doc, entry.output_path)
          end
          artifacts << Helpers.build_artifact(entry.output_path, name, unit.pipeline.name, ctx, kind: "mesh")
          if entry.recipe.pcg_export
            Crystalline::PcgExporter.write_for_recipe(doc, entry.recipe, entry.output_path).each do |pcg_path|
              artifacts << Helpers.build_artifact(pcg_path, name, unit.pipeline.name, ctx, kind: "pcg")
            end
          end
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
          ext = File.extname(path).downcase
          next if ext == ".json" || ext == ".csv"
          if ext == ".usda"
            urep = Facet::USDA.inspect(path)
            if max_slots = unit.pipeline.budget_int("max_material_slots")
              if urep.materials > max_slots
                diagnostics << Core::Diagnostic.new(
                  severity: Core::Severity::Error,
                  provider: name,
                  pipeline: unit.pipeline.name,
                  path: path,
                  rule: "crystalline.BUDGET_MAX_MATERIAL_SLOTS",
                  message: "Material count #{urep.materials} exceeds max_material_slots=#{max_slots}"
                )
              end
            end
            next
          end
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
          if File.extname(path).downcase == ".usda"
            urep = Facet::USDA.inspect(path)
            meta_map = {
              "kind"      => entry.recipe.kind,
              "seed"      => entry.seed.to_s,
              "meshes"    => urep.meshes.to_s,
              "materials" => urep.materials.to_s,
            }
            meta_map["uv_channels"] = urep.uv_channels.to_s if urep.uv_channels > 0
            meta_map["ue5_collision_nodes"] = urep.ue5_collision_nodes.join(",") unless urep.ue5_collision_nodes.empty?
            meta_map["socket_nodes"] = urep.socket_nodes.join(",") unless urep.socket_nodes.empty?
            meta_map["material_slots"] = urep.material_names.join(",") unless urep.material_names.empty?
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
              meta: meta_map
            )
            next
          end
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
          ue_cols = report.ue5_collision_nodes
          meta_map["ue5_collision_nodes"] = ue_cols.join(",") unless ue_cols.empty?
          socks = report.socket_nodes
          meta_map["socket_nodes"] = socks.join(",") unless socks.empty?
          meta_map["material_slots"] = report.material_names.join(",") unless report.material_names.empty?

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
        collision_conv_opt = pipeline.option_string("collision_convention").try(&.downcase)
        if collision_conv_opt && !Crystalline::Recipe::VALID_COLLISION_CONVENTIONS.includes?(collision_conv_opt)
          raise ConfigError.new("Pipeline '#{pipeline.name}' options.collision_convention must be gltf or ue5 (got '#{collision_conv_opt}')")
        end
        emit_sockets_opt = pipeline.option_bool("emit_sockets")
        sockets_opt = parse_socket_overrides(pipeline)
        lumen_safe_opt = pipeline.option_bool("lumen_safe")
        min_wall_opt = pipeline.option_float("min_wall_thickness")
        grid_snap_opt = pipeline.option_float("grid_snap_cm")
        uv2_res_opt = pipeline.option_int("uv2_lightmap_res")
        uv2_pad_opt = pipeline.option_float("uv2_pad_px")
        pcg_export_opt = pipeline.option_string("pcg_export").try(&.downcase)
        if pcg_export_opt && !Crystalline::Recipe::VALID_PCG_EXPORTS.includes?(pcg_export_opt)
          raise ConfigError.new("Pipeline '#{pipeline.name}' options.pcg_export must be json, csv, or both (got '#{pcg_export_opt}')")
        end
        tags_opt = pipeline.option_string_array("tags")
        out_ext = pipeline.option_string("output_ext") || ".glb"
        out_ext = ".#{out_ext}" unless out_ext.starts_with?('.')
        out_ext = out_ext.downcase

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
            physics_mass_override: physics_mass_opt,
            collision_convention_override: collision_conv_opt,
            emit_sockets_override: emit_sockets_opt,
            sockets_override: sockets_opt,
            lumen_safe_override: lumen_safe_opt,
            min_wall_thickness_override: min_wall_opt,
            grid_snap_cm_override: grid_snap_opt,
            uv2_lightmap_res_override: uv2_res_opt,
            uv2_pad_px_override: uv2_pad_opt,
            pcg_export_override: pcg_export_opt,
            tags_override: tags_opt
          )
          filename = if variations == 1
                       "#{stem}#{out_ext}"
                     else
                       index_str = (idx + 1).to_s.rjust(width, '0')
                       rendered = pattern
                         .gsub("{stem}", stem)
                         .gsub("{index}", index_str)
                         .gsub("{seed}", var_seed.to_s)
                       rendered.downcase.ends_with?(out_ext) ? rendered : "#{rendered}#{out_ext}"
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

      private def parse_socket_overrides(pipeline : Manifest::PipelineEntry) : Array(Crystalline::Geometry::Socket)?
        raw_opt = pipeline.options["sockets"]?
        return unless raw_opt
        return if raw_opt.raw.nil?
        raw_arr = raw_opt.as_a? || raise ConfigError.new("Pipeline '#{pipeline.name}' options.sockets must be an array of {name, position, rotation?} objects")
        raw_arr.map do |entry_any|
          h = entry_any.as_h? || raise ConfigError.new("Pipeline '#{pipeline.name}' options.sockets entries must be objects")
          raw_name = h["name"]?.try(&.as_s?) || raise ConfigError.new("Pipeline '#{pipeline.name}' socket requires string 'name'")
          sock_name = raw_name.starts_with?("SOCKET_") ? raw_name : "SOCKET_#{raw_name}"
          pos_arr = h["position"]?.try(&.as_a?)
          unless pos_arr && pos_arr.size == 3
            raise ConfigError.new("Pipeline '#{pipeline.name}' socket '#{raw_name}' requires numeric 'position: [x, y, z]'")
          end
          px = pos_arr[0].as_f?.try(&.to_f64) || pos_arr[0].as_i64?.try(&.to_f64) || 0.0
          py = pos_arr[1].as_f?.try(&.to_f64) || pos_arr[1].as_i64?.try(&.to_f64) || 0.0
          pz = pos_arr[2].as_f?.try(&.to_f64) || pos_arr[2].as_i64?.try(&.to_f64) || 0.0
          rot = if r_arr = h["rotation"]?.try(&.as_a?)
                  if r_arr.size == 4
                    {
                      r_arr[0].as_f?.try(&.to_f64) || r_arr[0].as_i64?.try(&.to_f64) || 0.0,
                      r_arr[1].as_f?.try(&.to_f64) || r_arr[1].as_i64?.try(&.to_f64) || 0.0,
                      r_arr[2].as_f?.try(&.to_f64) || r_arr[2].as_i64?.try(&.to_f64) || 0.0,
                      r_arr[3].as_f?.try(&.to_f64) || r_arr[3].as_i64?.try(&.to_f64) || 1.0,
                    }
                  else
                    {0.0, 0.0, 0.0, 1.0}
                  end
                else
                  {0.0, 0.0, 0.0, 1.0}
                end
          Crystalline::Geometry::Socket.new(sock_name, Crystalline::Vec3.new(px, py, pz), rot)
        end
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
          require_physics_collider: pipeline.budget_bool("require_physics_collider") == true,
          check_watertight: pipeline.budget_bool("check_watertight") == true,
          check_sliver_tris: pipeline.budget_bool("check_sliver_tris") == true,
          sliver_aspect_ratio: pipeline.budget_float("sliver_aspect_ratio") || 100.0,
          max_material_slots: pipeline.budget_int("max_material_slots"),
          check_uv1_non_overlap: pipeline.budget_bool("check_uv1_non_overlap") == true,
          max_uv1_overlap: pipeline.budget_float("max_uv1_overlap") || 0.0,
          require_tangents: pipeline.budget_bool("require_tangents") == true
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
