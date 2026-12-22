require "strata"

module Geode
  module Providers
    # Built-in MaxRects 2D sprite atlas packer backed in-process by the `strata` shard.
    class StrataAtlas < Provider
      DEFAULT_GLOBS = ["**/*.png", "**/*.webp", "**/*.jpg", "**/*.jpeg", "**/*.tga", "**/*.ase", "**/*.aseprite"]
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
        "godot_filter_clip",
        "anim_config",
        "preserve_subdirs",
        "group_by_dir",
        "heuristic",
        "compact",
        "deduplicate",
        "allow_rotation",
        "clean_stale",
        "debug_overlay",
        "fps",
        "nine_slice_config",
        "tile_width",
        "tile_height",
        "columns",
        "rows",
        "sheet_margin",
        "sheet_spacing",
        "sheet_prefix",
        "skip_empty",
        "layers",
        "exclude_layers",
        "include_hidden",
        "extract_slices",
        "quantize_colors",
        "dither",
        "dither_mode",
        "dither_strength",
        "palette_path",
        "companion_suffixes",
        "emit_godot_canvas_texture",
        "emit_godot_polygon_mesh",
        "polygon_max_vertices",
        "lossless",
        "png_level",
        "png_auto_palette",
        "ktx2_mode",
        "generate_mipmaps",
        "auto_normal",
        "normal_strength",
        "normal_bevel_width",
        "normal_luma_weight",
        "normal_filter",
        "lut_path",
        "lut_strength",
        "lut_space",
        "emit_anchor_metrics",
        "anchor_alpha_threshold",
        "anchor_min_row_pixels",
        "emit_caster_mask",
        "caster_alpha_threshold",
        "pivots",
        "user_data",
      }

      KNOWN_BUDGETS = Set{
        "max_width",
        "max_height",
        "min_width",
        "min_height",
        "exact_width",
        "exact_height",
        "exact_size",
        "aspect_ratio",
        "aspect_ratio_tolerance",
        "aspect_tol",
        "max_size",
        "max_file_size",
        "max_ram",
        "require_pot",
        "require_even_dimensions",
        "require_lossless",
        "forbid_unused_alpha",
        "forbid_fully_transparent",
        "max_pages",
        "min_fill_ratio",
        "palette",
        "palette_tolerance",
        "palette_alpha_threshold",
        "max_colors",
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
        source_path = ctx.resolve_pipeline_source(pipeline)
        files = Helpers.collect_matching_files(source_path, DEFAULT_GLOBS, pipeline.match, pipeline.exclude)
        return [] of Core::WorkUnit if files.empty?

        out_base = File.expand_path(ctx.resolve_output(pipeline.output))
        out_fmt = Strata.parse_output_format(pipeline.option_string("format") || "png")

        if pipeline.option_bool("group_by_dir") == true && Dir.exists?(source_path)
          grouped = Hash(String, Array(String)).new { |hash, key| hash[key] = [] of String }
          files.sort!.each do |path|
            rel = Helpers.relative_posix(path, source_path)
            top = rel.includes?('/') ? rel.split('/').first : ""
            grouped[top] << path
          end

          units = [] of Core::WorkUnit
          if root_files = grouped[""]?
            atlas_name = pipeline.option_string("name") || pipeline.name
            root_id = grouped.has_key?(atlas_name) ? "#{pipeline.name}:__root__" : "#{pipeline.name}:#{atlas_name}"
            units << Core::WorkUnit.new(
              id: root_id,
              pipeline: pipeline,
              provider_name: name,
              inputs: root_files,
              output_dir: out_base,
              expected_outputs: [File.join(out_base, "#{atlas_name}_0#{out_fmt.extension}")],
              depends_on_pipelines: pipeline.depends_on.dup,
              meta: {
                "atlas_name" => atlas_name,
                "source_dir" => File.expand_path(source_path),
              }
            )
          end

          grouped.keys.reject(&.empty?).sort!.each do |sub|
            sub_files = grouped[sub]
            sub_out = File.expand_path(File.join(out_base, sub))
            sub_src = File.expand_path(File.join(source_path, sub))
            units << Core::WorkUnit.new(
              id: "#{pipeline.name}:#{sub}",
              pipeline: pipeline,
              provider_name: name,
              inputs: sub_files,
              output_dir: sub_out,
              expected_outputs: [File.join(sub_out, "#{sub}_0#{out_fmt.extension}")],
              depends_on_pipelines: pipeline.depends_on.dup,
              meta: {
                "atlas_name" => sub,
                "source_dir" => sub_src,
              }
            )
          end

          return units
        end

        atlas_name = pipeline.option_string("name") || pipeline.name
        expected = [File.join(out_base, "#{atlas_name}_0#{out_fmt.extension}")]

        [
          Core::WorkUnit.new(
            id: "#{pipeline.name}:#{atlas_name}",
            pipeline: pipeline,
            provider_name: name,
            inputs: files.sort!,
            output_dir: out_base,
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
        anim_hash = sidecar_hash(unit.pipeline.option_string("anim_config"), ctx)
        ns_hash = sidecar_hash(unit.pipeline.option_string("nine_slice_config"), ctx)
        lut_hash = StrataHelpers.sidecar_file_hash(unit.pipeline.option_string("lut_path"), ctx)
        pal_hash = StrataHelpers.sidecar_file_hash(unit.pipeline.option_string("palette_path"), ctx)
        "strata.atlas|#{Helpers.canonical_yaml_signature(unit.pipeline.options)}|target=#{ctx.manifest.target}|rel_out=#{rel_out}|anim_cfg=#{anim_hash}|ns_cfg=#{ns_hash}|lut=#{lut_hash}|pal=#{pal_hash}"
      end

      def cook(unit : Core::WorkUnit, ctx : Core::BuildContext) : Core::CookOutcome
        started = Time.instant
        p = unit.pipeline
        opts = build_pack_options(unit, ctx)
        has_slice_opts = !(p.option_int("tile_width").nil? && p.option_int("tile_height").nil? &&
                           p.option_int("columns").nil? && p.option_int("rows").nil?)

        only_layers = p.option_string_array("layers")
        exclude_layers = p.option_string_array("exclude_layers")
        include_hidden = p.option_bool("include_hidden") == true
        extract_slices = p.option_bool("extract_slices") == true

        result = if unit.inputs.size == 1 && Strata::Codec::Aseprite.aseprite_file?(unit.inputs[0])
                   Strata::Atlas::Packer.pack_aseprite(
                     unit.inputs[0],
                     opts,
                     only_layers: only_layers,
                     exclude_layers: exclude_layers,
                     include_hidden: include_hidden,
                     extract_slices: extract_slices,
                     prefix: p.option_string("sheet_prefix")
                   )
                 elsif unit.inputs.size == 1 && has_slice_opts
                   slice_opts = Strata::Transforms::Slice::SliceOptions.new(
                     tile_width: p.option_int("tile_width"),
                     tile_height: p.option_int("tile_height"),
                     columns: p.option_int("columns"),
                     rows: p.option_int("rows"),
                     margin: p.option_int("sheet_margin") || 0,
                     spacing: p.option_int("sheet_spacing") || 0,
                     prefix: p.option_string("sheet_prefix"),
                     skip_empty: p.option_bool("skip_empty").nil? ? true : (p.option_bool("skip_empty") == true)
                   )
                   Strata::Atlas::Packer.pack_sheet(unit.inputs[0], slice_opts, opts)
                 else
                   source_dir = unit.meta["source_dir"]
                   Strata::Atlas::Packer.pack_files(
                     unit.inputs,
                     source_dir,
                     opts,
                     only_layers: only_layers,
                     exclude_layers: exclude_layers,
                     include_hidden: include_hidden
                   )
                 end

        artifacts = [] of Core::Artifact
        result.page_paths.each do |page_path|
          artifacts << Helpers.build_artifact(page_path, name, unit.pipeline.name, ctx, kind: "atlas")
        end
        result.companion_paths.each do |comp_path|
          artifacts << Helpers.build_artifact(comp_path, name, unit.pipeline.name, ctx, kind: "atlas")
        end
        result.mask_paths.each do |mask_path|
          artifacts << Helpers.build_artifact(mask_path, name, unit.pipeline.name, ctx, kind: "mask")
        end
        if mp = result.manifest_path
          artifacts << Helpers.build_artifact(mp, name, unit.pipeline.name, ctx, kind: "manifest")
        end
        result.resource_paths.each do |res_path|
          artifacts << Helpers.build_artifact(res_path, name, unit.pipeline.name, ctx, kind: "resource")
        end
        result.debug_paths.each do |dbg_path|
          artifacts << Helpers.build_artifact(dbg_path, name, unit.pipeline.name, ctx, kind: "debug")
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
        cfg = build_check_config(unit.pipeline, ctx)
        manifest_path = File.join(unit.output_dir, "#{unit.meta["atlas_name"]}.json")
        pages = existing_page_paths(unit)
        report = if File.file?(manifest_path)
                   Strata::Checker.check_atlas_manifest(manifest_path, cfg)
                 else
                   return [] of Core::Diagnostic if pages.empty?
                   Strata::Checker.run(pages, cfg)
                 end
        diagnostics = StrataHelpers.map_checker_issues(report.issues, name, unit.pipeline.name)
        diagnostics.concat(StrataHelpers.check_extra_budgets(pages, unit.pipeline, name, ctx))
        diagnostics
      rescue ex : Strata::Error | Luster::Error
        raise ProviderError.new("strata.atlas check failed for '#{unit.id}': #{ex.message}")
      end

      def inspect(unit : Core::WorkUnit, ctx : Core::BuildContext) : Array(Core::AssetRecord)
        manifest_path = File.join(unit.output_dir, "#{unit.meta["atlas_name"]}.json")
        manifest = Strata::Atlas::Packer.read_manifest(manifest_path)
        pages = existing_page_paths(unit)

        pages.map_with_index do |page_path, idx|
          info = Strata.inspect_file(page_path)
          ram_bytes = StrataHelpers.estimate_2d_vram_bytes(page_path, info, ctx)
          meta = {} of String => String
          if manifest
            page_info = manifest.pages.find { |page| page.index == idx } || manifest.pages[idx]?
            meta["page_index"] = (page_info ? page_info.index : idx).to_s
            meta["page_count"] = manifest.pages.size.to_s
            meta["deduplicated_count"] = manifest.deduplicated_count.to_s
            if page_info
              meta["sprite_count"] = page_info.sprite_count.to_s
              meta["fill_ratio"] = page_info.fill_ratio.to_s
            end
          end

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
            format: info.format.label,
            meta: meta
          )
        end
      rescue ex : Strata::Error | Luster::Error
        raise ProviderError.new("strata.atlas inspect failed for '#{unit.id}': #{ex.message}")
      end

      private def existing_page_paths(unit : Core::WorkUnit) : Array(String)
        return [] of String unless Dir.exists?(unit.output_dir)
        atlas_name = unit.meta["atlas_name"]
        manifest_path = File.join(unit.output_dir, "#{atlas_name}.json")
        if manifest = Strata::Atlas::Packer.read_manifest(manifest_path)
          return manifest.pages.compact_map do |page|
            resolved = File.expand_path(page.path, unit.output_dir)
            File.file?(resolved) ? resolved : nil
          end
        end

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
        heuristic = if h = p.option_string("heuristic")
                      Strata::Atlas::Heuristic.parse(h)
                    else
                      Strata::Atlas::Heuristic::Best
                    end

        anim_configs = if anim_rel = p.option_string("anim_config")
                         anim_abs = File.expand_path(anim_rel, ctx.base_dir)
                         Strata::Godot::AtlasEmitter.load_animation_configs(anim_abs)
                       end
        ns_configs = if ns_rel = p.option_string("nine_slice_config")
                       ns_abs = File.expand_path(ns_rel, ctx.base_dir)
                       Strata::Godot::AtlasEmitter.load_nine_slice_configs(ns_abs)
                     end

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
          format: Strata.parse_output_format(p.option_string("format") || "png"),
          quality: p.option_int("quality") || 90,
          emit_json: p.option_bool("emit_json").nil? ? true : (p.option_bool("emit_json") == true),
          emit_godot_atlas: p.option_bool("emit_godot_atlas") == true,
          emit_godot_sprite_frames: p.option_bool("emit_godot_sprite_frames") == true,
          preserve_subdirs: p.option_bool("preserve_subdirs") == true,
          godot_filter_clip: p.option_bool("godot_filter_clip") == true,
          animation_configs: anim_configs,
          nine_slice_configs: ns_configs,
          heuristic: heuristic,
          compact: p.option_bool("compact").nil? ? true : (p.option_bool("compact") == true),
          deduplicate: p.option_bool("deduplicate").nil? ? true : (p.option_bool("deduplicate") == true),
          allow_rotation: p.option_bool("allow_rotation") == true,
          clean_stale: p.option_bool("clean_stale").nil? ? true : (p.option_bool("clean_stale") == true),
          debug_overlay: p.option_bool("debug_overlay") == true,
          jobs: 1,
          fps: p.option_float("fps") || 12.0,
          res_root: ctx.manifest.target == "godot4" ? ctx.res_root : nil,
          quantize_colors: p.option_int("quantize_colors"),
          dither: p.option_bool("dither") != false,
          dither_mode: p.option_string("dither_mode"),
          dither_strength: p.option_float("dither_strength") || 1.0,
          palette_path: StrataHelpers.resolve_sidecar_path(p.option_string("palette_path"), ctx),
          companion_suffixes: p.option_string_array("companion_suffixes"),
          emit_godot_canvas_texture: p.option_bool("emit_godot_canvas_texture") == true,
          emit_godot_polygon_mesh: p.option_bool("emit_godot_polygon_mesh") == true,
          polygon_max_vertices: p.option_int("polygon_max_vertices") || 8,
          pivots: parse_pivots(p),
          user_data: parse_user_data(p),
          lossless: p.option_bool("lossless") == true,
          emit_anchor_metrics: p.option_bool("emit_anchor_metrics") == true,
          anchor_alpha_threshold: parse_alpha_threshold_u8(p, "anchor_alpha_threshold", 200_u8),
          anchor_min_row_pixels: p.option_int("anchor_min_row_pixels") || 2,
          emit_caster_mask: p.option_bool("emit_caster_mask") == true,
          caster_alpha_threshold: parse_alpha_threshold_u8(p, "caster_alpha_threshold", 200_u8),
          png_level: p.option_string("png_level") || "default",
          png_auto_palette: p.option_bool("png_auto_palette") == true,
          ktx2_mode: p.option_string("ktx2_mode"),
          generate_mipmaps: p.option_bool("generate_mipmaps") == true,
          auto_normal: p.option_bool("auto_normal") == true,
          normal_strength: (p.option_float("normal_strength") || 2.0).to_f32,
          normal_bevel_width: p.option_float("normal_bevel_width") || 4.0,
          normal_luma_weight: (p.option_float("normal_luma_weight") || 0.25).to_f32,
          normal_filter: p.option_string("normal_filter") || "sobel",
          lut_path: StrataHelpers.resolve_sidecar_path(p.option_string("lut_path"), ctx),
          lut_strength: p.option_float("lut_strength") || 1.0,
          lut_space: p.option_string("lut_space") || "srgb"
        )
      end

      private def parse_alpha_threshold_u8(p : Manifest::PipelineEntry, key : String, default : UInt8) : UInt8
        val = p.option_int(key)
        return default unless val
        if val < 0 || val > 255
          raise ConfigError.new("Pipeline '#{p.name}' options.#{key} must be in 0..255 (got #{val})")
        end
        val.to_u8
      end

      private def parse_pivots(p : Manifest::PipelineEntry) : Hash(String, {Int32, Int32})?
        val = p.options["pivots"]?
        return unless val
        raw = val.raw
        unless raw.is_a?(Hash)
          raise ConfigError.new("Pipeline '#{p.name}' options.pivots must be a map of sprite => [x, y] or {x, y}")
        end

        out = {} of String => {Int32, Int32}
        raw.each do |k_any, v_any|
          key = k_any.raw.try(&.to_s)
          next if key.nil? || key.empty?
          coords = case vraw = v_any.raw
                   when Array
                     raise ConfigError.new("Pipeline '#{p.name}' pivot '#{key}' must have [x, y]") unless vraw.size == 2
                     px = vraw[0].as_i? || raise ConfigError.new("Pipeline '#{p.name}' pivot '#{key}' x must be an integer")
                     py = vraw[1].as_i? || raise ConfigError.new("Pipeline '#{p.name}' pivot '#{key}' y must be an integer")
                     {px, py}
                   when Hash
                     px = vraw["x"]?.try(&.as_i?) || raise ConfigError.new("Pipeline '#{p.name}' pivot '#{key}' missing integer x")
                     py = vraw["y"]?.try(&.as_i?) || raise ConfigError.new("Pipeline '#{p.name}' pivot '#{key}' missing integer y")
                     {px, py}
                   else
                     raise ConfigError.new("Pipeline '#{p.name}' pivot '#{key}' must be [x, y] or {x, y}")
                   end
          out[key] = coords
        end
        out
      end

      private def parse_user_data(p : Manifest::PipelineEntry) : Hash(String, String)?
        val = p.options["user_data"]?
        return unless val
        raw = val.raw
        unless raw.is_a?(Hash)
          raise ConfigError.new("Pipeline '#{p.name}' options.user_data must be a string map")
        end

        out = {} of String => String
        raw.each do |k_any, v_any|
          key = k_any.raw.try(&.to_s)
          v = v_any.raw.try(&.to_s)
          out[key] = v if key && !key.empty? && !v.nil?
        end
        out
      end

      private def build_check_config(pipeline : Manifest::PipelineEntry, ctx : Core::BuildContext) : Strata::Checker::Config
        aspect_tol = pipeline.budget_float("aspect_tol") || pipeline.budget_float("aspect_ratio_tolerance") || 0.01

        Strata::Checker::Config.new(
          max_width: pipeline.budget_int("max_width"),
          max_height: pipeline.budget_int("max_height"),
          min_width: pipeline.budget_int("min_width"),
          min_height: pipeline.budget_int("min_height"),
          max_size: pipeline.budget_int("max_size"),
          exact_size: StrataHelpers.parse_checker_exact_size(pipeline.budgets["exact_size"]?),
          aspect_ratio: StrataHelpers.parse_checker_aspect_ratio(pipeline.budgets["aspect_ratio"]?),
          aspect_tolerance: aspect_tol,
          max_file_size: StrataHelpers.parse_optional_bytes(pipeline.budgets["max_file_size"]?),
          max_ram_bytes: StrataHelpers.parse_optional_bytes(pipeline.budgets["max_ram"]?),
          require_pot: pipeline.budget_bool("require_pot") == true,
          require_even_dimensions: pipeline.budget_bool("require_even_dimensions") == true,
          require_lossless: pipeline.budget_bool("require_lossless") == true,
          forbid_unused_alpha: pipeline.budget_bool("forbid_unused_alpha") == true,
          forbid_fully_transparent: pipeline.budget_bool("forbid_fully_transparent") == true,
          max_pages: pipeline.budget_int("max_pages"),
          min_fill_ratio: pipeline.budget_float("min_fill_ratio"),
          target: ctx.manifest.target == "godot4" ? "godot4" : nil,
          strict: ctx.strict? || (pipeline.budget_bool("strict") == true),
          is_atlas: true,
          palette: StrataHelpers.resolve_sidecar_path(pipeline.budget_string("palette"), ctx),
          palette_tolerance: pipeline.budget_float("palette_tolerance") || 0.0,
          palette_alpha_threshold: pipeline.budget_int("palette_alpha_threshold") || 128,
          max_colors: pipeline.budget_int("max_colors")
        )
      end

      private def sidecar_hash(rel_path : String?, ctx : Core::BuildContext) : String
        return "" unless rel_path
        abs = File.expand_path(rel_path, ctx.base_dir)
        File.file?(abs) ? Engine::CacheStore.hash_file(abs) : "missing"
      end
    end
  end
end
