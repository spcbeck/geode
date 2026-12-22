require "strata"

module Geode
  module Providers
    # Built-in extruded grid and Aseprite tileset cooker backed in-process by the `strata` shard.
    class StrataTileSet < Provider
      DEFAULT_GLOBS = ["**/*.png", "**/*.webp", "**/*.jpg", "**/*.jpeg", "**/*.tga", "**/*.ase", "**/*.aseprite"]

      KNOWN_OPTIONS = Set{
        "name",
        "mode",
        "format",
        "quality",
        "tile_width",
        "tile_height",
        "columns",
        "rows",
        "sheet_margin",
        "sheet_spacing",
        "preserve_layout",
        "skip_empty",
        "extrude",
        "padding",
        "bleed",
        "bleed_radius",
        "alpha_threshold",
        "pot",
        "emit_json",
        "emit_godot_tileset",
        "emit_godot_atlas_source",
        "merge_existing",
        "prune_removed_tiles",
        "debug_overlay",
        "tileset_index",
        "tileset_name",
        "layers",
        "exclude_layers",
        "include_hidden",
        "quantize_colors",
        "dither",
        "dither_mode",
        "dither_strength",
        "palette_path",
        "lossless",
        "png_level",
        "png_auto_palette",
        "ktx2_mode",
        "generate_mipmaps",
        "lut_path",
        "lut_strength",
        "lut_space",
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
        "strata.tileset"
      end

      def version : String
        Strata::VERSION
      end

      def discover(pipeline : Manifest::PipelineEntry, ctx : Core::BuildContext) : Array(Core::WorkUnit)
        source_path = ctx.resolve_pipeline_source(pipeline)
        files = Helpers.collect_matching_files(source_path, DEFAULT_GLOBS, pipeline.match, pipeline.exclude)
        return [] of Core::WorkUnit if files.empty?

        mode = (pipeline.option_string("mode") || "sheet").strip.downcase
        unless mode.in?("sheet", "directory")
          raise ProviderError.new("strata.tileset unsupported mode '#{mode}' (expected 'sheet' or 'directory')")
        end

        out_base = File.expand_path(ctx.resolve_output(pipeline.output))
        out_fmt = Strata.parse_output_format(pipeline.option_string("format") || "png")

        if mode == "directory"
          ts_name = pipeline.option_string("name") || pipeline.name
          image_path = File.expand_path(File.join(out_base, "#{ts_name}#{out_fmt.extension}"))
          return [
            Core::WorkUnit.new(
              id: "#{pipeline.name}:#{ts_name}",
              pipeline: pipeline,
              provider_name: name,
              inputs: files.sort!,
              output_dir: out_base,
              expected_outputs: [image_path],
              depends_on_pipelines: pipeline.depends_on.dup,
              meta: {
                "mode"         => "directory",
                "tileset_name" => ts_name,
                "image_path"   => image_path,
                "source_dir"   => File.expand_path(source_path),
              }
            ),
          ]
        end

        opt_name = pipeline.option_string("name")
        files.sort!.map do |input_path|
          rel_path = File.file?(source_path) ? File.basename(input_path) : Helpers.relative_posix(input_path, source_path)
          rel_dir = File.dirname(rel_path)
          unit_out_dir = rel_dir == "." ? out_base : File.expand_path(File.join(out_base, rel_dir))
          stem = File.basename(input_path, File.extname(input_path))
          ts_name = (files.size == 1 && opt_name) ? opt_name : stem
          image_path = File.expand_path(File.join(unit_out_dir, "#{ts_name}#{out_fmt.extension}"))

          Core::WorkUnit.new(
            id: "#{pipeline.name}:#{rel_path}",
            pipeline: pipeline,
            provider_name: name,
            inputs: [input_path],
            output_dir: unit_out_dir,
            expected_outputs: [image_path],
            depends_on_pipelines: pipeline.depends_on.dup,
            meta: {
              "mode"         => "sheet",
              "tileset_name" => ts_name,
              "image_path"   => image_path,
              "rel_path"     => rel_path,
            }
          )
        end
      rescue ex : Strata::Error | Luster::Error
        raise ProviderError.new("strata.tileset discover failed for '#{pipeline.name}': #{ex.message}")
      end

      def fingerprint(unit : Core::WorkUnit, ctx : Core::BuildContext) : String
        rel_out = Helpers.relative_posix(unit.output_dir, ctx.res_root)
        lut_hash = StrataHelpers.sidecar_file_hash(unit.pipeline.option_string("lut_path"), ctx)
        pal_hash = StrataHelpers.sidecar_file_hash(unit.pipeline.option_string("palette_path"), ctx)
        "strata.tileset|#{Helpers.canonical_yaml_signature(unit.pipeline.options)}|target=#{ctx.manifest.target}|rel_out=#{rel_out}|lut=#{lut_hash}|pal=#{pal_hash}"
      end

      def cook(unit : Core::WorkUnit, ctx : Core::BuildContext) : Core::CookOutcome
        started = Time.instant
        p = unit.pipeline
        opts = build_tileset_options(unit, ctx)
        only_layers = p.option_string_array("layers")
        exclude_layers = p.option_string_array("exclude_layers")
        include_hidden = p.option_bool("include_hidden") == true
        slice_margin = p.option_int("sheet_margin") || 0
        slice_spacing = p.option_int("sheet_spacing") || 0
        slice_columns = p.option_int("columns")
        slice_rows = p.option_int("rows")
        preserve_layout = p.option_bool("preserve_layout").nil? ? true : (p.option_bool("preserve_layout") == true)

        result = if unit.meta["mode"]? == "directory"
                   source_dir = unit.meta["source_dir"]
                   is_single = File.file?(source_dir)
                   loaded = Strata::Parallel.map(unit.inputs, jobs: 1) do |path|
                     stem = if is_single
                              File.basename(path, File.extname(path))
                            else
                              Helpers.relative_posix(path, source_dir).sub(/\.[^.\/]+\z/, "")
                            end
                     img = if Strata::Codec::Aseprite.aseprite_file?(path)
                             Strata::Codec::Aseprite.read(
                               path,
                               only_layers: only_layers,
                               exclude_layers: exclude_layers,
                               include_hidden: include_hidden
                             ).frames[0].image
                           else
                             Luster.read(path, color_space: Luster::ColorSpace::SRGB)
                           end
                     {stem, img}
                   end
                   raise Strata::PackError.new("No tile images found in '#{source_dir}'") if loaded.empty?

                   tile_w = opts.tile_width || loaded[0][1].width
                   tile_h = opts.tile_height || loaded[0][1].height
                   loaded.each do |(tile_name, img)|
                     if img.width != tile_w || img.height != tile_h
                       raise Strata::ValidationError.new("Tile '#{tile_name}' has dimensions #{img.width}x#{img.height}, expected uniform #{tile_w}x#{tile_h}")
                     end
                   end

                   out_cols = opts.columns || Math.sqrt(loaded.size.to_f64).ceil.to_i32
                   raise Strata::ValidationError.new("columns must be > 0") if out_cols <= 0
                   out_rows = (loaded.size + out_cols - 1) // out_cols
                   grid_tiles = loaded.map_with_index do |(tile_name, img), idx|
                     {tile_name, idx % out_cols, idx // out_cols, img}
                   end
                   Strata::Atlas::TileSet.pack_tiles(grid_tiles, out_cols, out_rows, tile_w, tile_h, opts)
                 elsif Strata::Codec::Aseprite.aseprite_file?(unit.inputs[0])
                   Strata::Atlas::TileSet.pack_aseprite(
                     unit.inputs[0],
                     opts,
                     tileset_index: p.option_int("tileset_index"),
                     tileset_name: p.option_string("tileset_name"),
                     only_layers: only_layers,
                     exclude_layers: exclude_layers,
                     include_hidden: include_hidden,
                     slice_margin: slice_margin,
                     slice_spacing: slice_spacing,
                     slice_columns: slice_columns,
                     slice_rows: slice_rows,
                     preserve_layout: preserve_layout
                   )
                 else
                   Strata::Atlas::TileSet.pack_sheet(
                     unit.inputs[0],
                     opts,
                     slice_margin: slice_margin,
                     slice_spacing: slice_spacing,
                     slice_columns: slice_columns,
                     slice_rows: slice_rows,
                     preserve_layout: preserve_layout
                   )
                 end

        artifacts = [
          Helpers.build_artifact(result.image_path, name, p.name, ctx, kind: "tileset"),
        ]
        if mp = result.manifest_path
          artifacts << Helpers.build_artifact(mp, name, p.name, ctx, kind: "manifest")
        end
        result.resource_paths.each do |res_path|
          artifacts << Helpers.build_artifact(res_path, name, p.name, ctx, kind: "resource")
        end
        if dbg_path = result.debug_path
          artifacts << Helpers.build_artifact(dbg_path, name, p.name, ctx, kind: "debug")
        end

        warnings = result.warnings.map do |msg|
          Core::Diagnostic.new(
            severity: Core::Severity::Warning,
            provider: name,
            pipeline: p.name,
            path: unit.output_dir,
            rule: "strata.tileset.warning",
            message: msg
          )
        end

        elapsed = (Time.instant - started).total_milliseconds
        Core::CookOutcome.new(unit_id: unit.id, artifacts: artifacts, warnings: warnings, duration_ms: elapsed)
      rescue ex : Strata::Error | Luster::Error
        raise ProviderError.new("strata.tileset cook failed for '#{unit.id}': #{ex.message}")
      end

      def check(unit : Core::WorkUnit, ctx : Core::BuildContext) : Array(Core::Diagnostic)
        image_path = unit.meta["image_path"]
        return [] of Core::Diagnostic unless File.file?(image_path)

        cfg = build_check_config(unit.pipeline, ctx)
        report = Strata::Checker.run([image_path], cfg)
        diagnostics = StrataHelpers.map_checker_issues(report.issues, name, unit.pipeline.name)
        diagnostics.concat(StrataHelpers.check_extra_budgets([image_path], unit.pipeline, name, ctx))
        diagnostics
      rescue ex : Strata::Error | Luster::Error
        raise ProviderError.new("strata.tileset check failed for '#{unit.id}': #{ex.message}")
      end

      def inspect(unit : Core::WorkUnit, ctx : Core::BuildContext) : Array(Core::AssetRecord)
        image_path = unit.meta["image_path"]
        return [] of Core::AssetRecord unless File.file?(image_path)

        info = Strata.inspect_file(image_path)
        ram_bytes = StrataHelpers.estimate_2d_vram_bytes(image_path, info, ctx)
        meta = {} of String => String

        manifest_path = File.join(unit.output_dir, "#{unit.meta["tileset_name"]}.json")
        if manifest = read_tileset_manifest(manifest_path)
          meta["tile_count"] = manifest.tiles.size.to_s
          meta["tile_width"] = manifest.tile_width.to_s
          meta["tile_height"] = manifest.tile_height.to_s
          meta["columns"] = manifest.columns.to_s
          meta["rows"] = manifest.rows.to_s
          meta["extrude"] = manifest.extrude.to_s
        end

        [
          Core::AssetRecord.new(
            path: image_path,
            logical_path: ctx.logical_path(image_path),
            provider: name,
            pipeline: unit.pipeline.name,
            category: "tileset",
            disk_bytes: info.file_size,
            vram_bytes: ram_bytes,
            width: info.width,
            height: info.height,
            mip_levels: info.mip_levels,
            format: info.format.label,
            meta: meta
          ),
        ]
      rescue ex : Strata::Error | Luster::Error
        raise ProviderError.new("strata.tileset inspect failed for '#{unit.id}': #{ex.message}")
      end

      private def read_tileset_manifest(path : String) : Strata::Atlas::TileSetManifest?
        return unless File.file?(path)
        Strata::Atlas::TileSetManifest.from_json(File.read(path))
      rescue JSON::ParseException | File::Error
        nil
      end

      private def build_tileset_options(unit : Core::WorkUnit, ctx : Core::BuildContext) : Strata::Atlas::TileSetOptions
        p = unit.pipeline
        Strata::Atlas::TileSetOptions.new(
          output_dir: unit.output_dir,
          name: unit.meta["tileset_name"],
          tile_width: p.option_int("tile_width"),
          tile_height: p.option_int("tile_height"),
          columns: p.option_int("columns"),
          extrude: p.option_int("extrude") || 2,
          padding: p.option_int("padding") || 0,
          bleed: p.option_bool("bleed").nil? ? true : (p.option_bool("bleed") == true),
          bleed_radius: p.option_int("bleed_radius") || 4,
          alpha_threshold: (p.option_float("alpha_threshold") || 0.0).to_f32,
          pot: p.option_bool("pot") == true,
          skip_empty: p.option_bool("skip_empty").nil? ? true : (p.option_bool("skip_empty") == true),
          format: Strata.parse_output_format(p.option_string("format") || "png"),
          quality: p.option_int("quality") || 90,
          emit_json: p.option_bool("emit_json").nil? ? true : (p.option_bool("emit_json") == true),
          emit_godot_tileset: p.option_bool("emit_godot_tileset") == true,
          emit_godot_atlas_source: p.option_bool("emit_godot_atlas_source") == true,
          merge_existing: p.option_bool("merge_existing").nil? ? true : (p.option_bool("merge_existing") == true),
          prune_removed_tiles: p.option_bool("prune_removed_tiles") == true,
          debug_overlay: p.option_bool("debug_overlay") == true,
          res_root: ctx.manifest.target == "godot4" ? ctx.res_root : nil,
          jobs: 1,
          quantize_colors: p.option_int("quantize_colors"),
          dither: p.option_bool("dither") != false,
          dither_mode: p.option_string("dither_mode"),
          dither_strength: p.option_float("dither_strength") || 1.0,
          palette_path: StrataHelpers.resolve_sidecar_path(p.option_string("palette_path"), ctx),
          lossless: p.option_bool("lossless") == true,
          png_level: p.option_string("png_level") || "default",
          png_auto_palette: p.option_bool("png_auto_palette") == true,
          ktx2_mode: p.option_string("ktx2_mode"),
          generate_mipmaps: p.option_bool("generate_mipmaps") == true,
          lut_path: StrataHelpers.resolve_sidecar_path(p.option_string("lut_path"), ctx),
          lut_strength: p.option_float("lut_strength") || 1.0,
          lut_space: p.option_string("lut_space") || "srgb"
        )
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
          target: ctx.manifest.target == "godot4" ? "godot4" : nil,
          strict: ctx.strict? || (pipeline.budget_bool("strict") == true),
          is_atlas: true,
          palette: StrataHelpers.resolve_sidecar_path(pipeline.budget_string("palette"), ctx),
          palette_tolerance: pipeline.budget_float("palette_tolerance") || 0.0,
          palette_alpha_threshold: pipeline.budget_int("palette_alpha_threshold") || 128,
          max_colors: pipeline.budget_int("max_colors")
        )
      end
    end
  end
end
