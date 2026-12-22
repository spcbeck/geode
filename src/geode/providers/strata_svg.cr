require "random/secure"
require "strata"

module Geode
  module Providers
    # Rasterizes `.svg` UI icons and vector art into sprites or `cache://` staging textures
    # via `resvg`, `rsvg-convert`, `magick`, or `inkscape`, with optional `strata` post-processing.
    class StrataSVG < Provider
      DEFAULT_GLOBS = ["**/*.svg"]
      BACKENDS      = ["resvg", "rsvg-convert", "magick", "inkscape"]

      KNOWN_OPTIONS = Set{
        "mode",
        "backend",
        "width",
        "height",
        "scale",
        "dpi",
        "format",
        "quality",
        "trim",
        "alpha_threshold",
        "bleed",
        "bleed_radius",
        "pot",
        "pot_mode",
        "margin",
        "premultiply_alpha",
        "sharpen_amount",
        "sharpen_radius",
        "sharpen_threshold",
        "vignette",
        "vignette_softness",
        "corner_radius",
        "outline_width",
        "outline_color",
        "outline_expand",
        "shadow_offset_x",
        "shadow_offset_y",
        "shadow_blur",
        "shadow_color",
        "shadow_expand",
        "quantize_colors",
        "dither",
        "dither_mode",
        "dither_strength",
        "palette_path",
        "lossless",
        "overlay_path",
        "overlay_fit",
        "strip_opaque_alpha",
        "png_level",
        "png_auto_palette",
        "ktx2_mode",
        "generate_mipmaps",
        "emit_normal",
        "normal_only",
        "normal_strength",
        "normal_bevel_width",
        "normal_luma_weight",
        "normal_filter",
        "lut_path",
        "lut_strength",
        "lut_space",
        "slug_bands_x",
        "slug_bands_y",
        "slug_tolerance",
        "slug_fill_rule",
        "slug_emit_godot",
      }

      KNOWN_BUDGETS = StrataHelpers::SPRITE_BUDGETS | Set{"max_curves"}

      def known_option_keys : Set(String)?
        KNOWN_OPTIONS
      end

      def known_budget_keys : Set(String)?
        KNOWN_BUDGETS
      end

      def name : String
        "strata.svg"
      end

      def version : String
        Strata::VERSION
      end

      def discover(pipeline : Manifest::PipelineEntry, ctx : Core::BuildContext) : Array(Core::WorkUnit)
        source_path = ctx.resolve_pipeline_source(pipeline)
        files = Helpers.collect_matching_files(source_path, DEFAULT_GLOBS, pipeline.match, pipeline.exclude, path_filter: ctx.path_filter)
        out_base = ctx.resolve_output(pipeline.output)

        files.map do |input_path|
          rel_path = File.file?(source_path) ? File.basename(input_path) : Helpers.relative_posix(input_path, source_path)
          unit_pipeline = pipeline.resolve_overrides_for(rel_path)
          is_slug = slug_mode?(unit_pipeline)
          out_fmt = is_slug ? Luster::Format::PNG : Strata.parse_output_format(unit_pipeline.option_string("format") || "png")
          rel_dir = File.dirname(rel_path)
          unit_out_dir = rel_dir == "." ? out_base : File.join(out_base, rel_dir)
          stem = File.basename(input_path, File.extname(input_path))

          if is_slug
            out_prefix = File.expand_path(File.join(unit_out_dir, stem))
            curves_path = "#{out_prefix}_curves.png"
            bands_path = "#{out_prefix}_bands.png"
            meta_path = "#{out_prefix}_slug.json"
            expected = [curves_path, bands_path, meta_path]
            meta = {
              "mode"        => "slug",
              "out_prefix"  => out_prefix,
              "curves_path" => curves_path,
              "bands_path"  => bands_path,
              "meta_path"   => meta_path,
              "rel_path"    => rel_path,
            }
            if slug_emit_godot?(unit_pipeline, ctx)
              shader_path = "#{out_prefix}_slug.gdshader"
              material_path = "#{out_prefix}_slug.tres"
              expected << shader_path << material_path
              meta["shader_path"] = shader_path
              meta["material_path"] = material_path
            end

            Core::WorkUnit.new(
              id: "#{pipeline.name}:#{rel_path}",
              pipeline: unit_pipeline,
              provider_name: name,
              inputs: [input_path],
              output_dir: File.expand_path(unit_out_dir),
              expected_outputs: expected,
              depends_on_pipelines: unit_pipeline.depends_on.dup,
              meta: meta
            )
          else
            out_path = File.expand_path(File.join(unit_out_dir, "#{stem}#{out_fmt.extension}"))
            expected = [out_path]
            meta = {"output_path" => out_path, "rel_path" => rel_path}
            if unit_pipeline.option_bool("emit_normal") == true
              norm_path = File.expand_path(File.join(unit_out_dir, "#{stem}_n#{out_fmt.extension}"))
              expected << norm_path
              meta["normal_output_path"] = norm_path
            end

            inputs = [input_path]
            {"overlay_path", "lut_path", "palette_path"}.each do |sidecar_key|
              if sc_abs = StrataHelpers.resolve_sidecar_path(unit_pipeline.option_string(sidecar_key), ctx)
                inputs << sc_abs if File.file?(sc_abs)
              end
            end

            Core::WorkUnit.new(
              id: "#{pipeline.name}:#{rel_path}",
              pipeline: unit_pipeline,
              provider_name: name,
              inputs: inputs.uniq,
              output_dir: File.expand_path(unit_out_dir),
              expected_outputs: expected,
              depends_on_pipelines: unit_pipeline.depends_on.dup,
              meta: meta
            )
          end
        end
      rescue ex : Strata::Error | Luster::Error
        raise ProviderError.new("strata.svg discover failed for '#{pipeline.name}': #{ex.message}")
      end

      def fingerprint(unit : Core::WorkUnit, ctx : Core::BuildContext) : String
        if slug_mode?(unit.pipeline)
          return "strata.svg|mode=slug|#{Helpers.canonical_yaml_signature(unit.pipeline.options)}"
        end
        requested = unit.pipeline.option_string("backend") || "auto"
        backend_name = detect_backend_name(requested)
        overlay_hash = StrataHelpers.sidecar_file_hash(unit.pipeline.option_string("overlay_path"), ctx)
        lut_hash = StrataHelpers.sidecar_file_hash(unit.pipeline.option_string("lut_path"), ctx)
        pal_hash = StrataHelpers.sidecar_file_hash(unit.pipeline.option_string("palette_path"), ctx)
        "strata.svg|#{Helpers.canonical_yaml_signature(unit.pipeline.options)}|backend=#{backend_name}|overlay=#{overlay_hash}|lut=#{lut_hash}|pal=#{pal_hash}"
      end

      def cook(unit : Core::WorkUnit, ctx : Core::BuildContext) : Core::CookOutcome
        started = Time.instant
        if unit.meta["mode"]? == "slug"
          return cook_slug(unit, ctx, started)
        end
        p = unit.pipeline
        input_path = unit.inputs.first
        out_path = unit.meta["output_path"]

        width = p.option_int("width")
        height = p.option_int("height")
        scale = p.option_float("scale")
        dpi = p.option_float("dpi")
        raise Strata::ValidationError.new("width and height must be > 0") if (width && width <= 0) || (height && height <= 0)
        raise Strata::ValidationError.new("scale must be > 0") if scale && scale <= 0.0
        raise Strata::ValidationError.new("dpi must be > 0") if dpi && dpi <= 0.0

        backend_name, exe_path = resolve_backend(p.option_string("backend") || "auto")
        Helpers.ensure_dir(unit.output_dir)

        stem = File.basename(out_path, File.extname(out_path))
        tmp_png = File.join(unit.output_dir, ".#{stem}.#{Random::Secure.hex(6)}.svg.png")

        begin
          args = build_backend_args(backend_name, input_path, tmp_png, width, height, scale, dpi)
          stdout_io = IO::Memory.new
          stderr_io = IO::Memory.new
          status = Process.run(exe_path, args, output: stdout_io, error: stderr_io)
          unless status.success? && File.file?(tmp_png)
            err = stderr_io.to_s.strip
            err = stdout_io.to_s.strip if err.empty?
            detail = err.empty? ? "exit code #{status.exit_code}" : err
            raise ProviderError.new("strata.svg (#{backend_name}) failed for '#{unit.id}': #{detail}")
          end

          cook_opts = StrataHelpers.build_cook_options(p, ctx: ctx, include_resize: false)
          extra_artifacts = [] of Core::Artifact
          if needs_post_process?(cook_opts)
            if cook_opts.emit_normal? && cook_opts.normal_only?
              raise Strata::ValidationError.new("Cannot combine emit_normal with normal_only")
            end
            if cook_opts.palette_path && cook_opts.quantize_colors
              raise Strata::ValidationError.new("Cannot combine palette_path with quantize_colors")
            end
            img = Luster.read(tmp_png, color_space: Luster::ColorSpace::SRGB)
            fixed_pal = cook_opts.palette_path.try { |pal_p| Strata::Codec::Palette.load_file(pal_p) }
            cooked, normal_img = Strata::Cooker.cook_image_with_normal(img, cook_opts)
            primary = cook_opts.normal_only? ? (normal_img || cooked) : cooked
            StrataHelpers.write_image_atomic(
              out_path,
              primary,
              cook_opts.format,
              cook_opts.quality,
              quantize_colors: cook_opts.normal_only? ? nil : cook_opts.quantize_colors,
              dither: cook_opts.normal_only? ? false : cook_opts.dither?,
              lossless: cook_opts.lossless?,
              strip_opaque_alpha: cook_opts.normal_only? ? false : cook_opts.strip_opaque_alpha?,
              png_level: cook_opts.png_level,
              png_auto_palette: cook_opts.normal_only? ? false : cook_opts.png_auto_palette?,
              ktx2_mode: cook_opts.ktx2_mode,
              generate_mipmaps: cook_opts.generate_mipmaps?,
              is_normal: cook_opts.normal_only?,
              dither_mode: cook_opts.normal_only? ? nil : cook_opts.effective_dither_mode,
              dither_strength: cook_opts.dither_strength,
              fixed_palette: cook_opts.normal_only? ? nil : fixed_pal
            )
            if cook_opts.emit_normal? && (n_img = normal_img)
              ext = File.extname(out_path)
              out_ext = ext.empty? ? cook_opts.format.extension : ext
              norm_path = File.join(File.dirname(out_path), "#{File.basename(out_path, ext)}_n#{out_ext}")
              StrataHelpers.write_image_atomic(
                norm_path,
                n_img,
                cook_opts.format,
                cook_opts.quality,
                quantize_colors: nil,
                dither: false,
                lossless: cook_opts.lossless?,
                strip_opaque_alpha: false,
                png_level: cook_opts.png_level,
                png_auto_palette: false,
                ktx2_mode: cook_opts.ktx2_mode,
                generate_mipmaps: cook_opts.generate_mipmaps?,
                is_normal: true
              )
              extra_artifacts << Helpers.build_artifact(norm_path, name, p.name, ctx, kind: "sprite")
            end
          else
            File.rename(tmp_png, out_path)
          end
        ensure
          File.delete(tmp_png) if File.file?(tmp_png)
        end

        artifacts = [Helpers.build_artifact(out_path, name, p.name, ctx, kind: "sprite")]
        artifacts.concat(extra_artifacts)
        elapsed = (Time.instant - started).total_milliseconds
        Core::CookOutcome.new(unit_id: unit.id, artifacts: artifacts, duration_ms: elapsed)
      rescue ex : Strata::Error | Luster::Error
        raise ProviderError.new("strata.svg cook failed for '#{unit.id}': #{ex.message}")
      end

      def check(unit : Core::WorkUnit, ctx : Core::BuildContext) : Array(Core::Diagnostic)
        if unit.meta["mode"]? == "slug"
          return check_slug(unit, ctx)
        end

        out_path = unit.meta["output_path"]
        return [] of Core::Diagnostic unless File.file?(out_path)

        cfg = StrataHelpers.build_sprite_check_config(unit.pipeline, ctx)
        report = Strata::Checker.run([out_path], cfg)
        diagnostics = StrataHelpers.map_checker_issues(report.issues, name, unit.pipeline.name)
        diagnostics.concat(StrataHelpers.check_extra_budgets([out_path], unit.pipeline, name, ctx))
        diagnostics
      rescue ex : Strata::Error | Luster::Error
        raise ProviderError.new("strata.svg check failed for '#{unit.id}': #{ex.message}")
      end

      def inspect(unit : Core::WorkUnit, ctx : Core::BuildContext) : Array(Core::AssetRecord)
        # Skip intermediate cache:// or staging: true artifacts so packed/final assets are not double-counted.
        return [] of Core::AssetRecord if unit.pipeline.staging?

        if unit.meta["mode"]? == "slug"
          return inspect_slug(unit, ctx)
        end

        out_path = unit.meta["output_path"]
        return [] of Core::AssetRecord unless File.file?(out_path)

        info = Strata.inspect_file(out_path)
        ram_bytes = StrataHelpers.estimate_2d_vram_bytes(out_path, info, ctx)
        records = [
          Core::AssetRecord.new(
            path: out_path,
            logical_path: ctx.logical_path(out_path),
            provider: name,
            pipeline: unit.pipeline.name,
            category: "sprite",
            disk_bytes: info.file_size,
            vram_bytes: ram_bytes,
            width: info.width,
            height: info.height,
            mip_levels: info.mip_levels,
            format: info.format.label,
            meta: {"has_alpha" => info.has_alpha?.to_s, "source_ext" => ".svg"}
          ),
        ]
        if (norm_path = unit.meta["normal_output_path"]?) && File.file?(norm_path)
          n_info = Strata.inspect_file(norm_path)
          n_ram = StrataHelpers.estimate_2d_vram_bytes(norm_path, n_info, ctx)
          records << Core::AssetRecord.new(
            path: norm_path,
            logical_path: ctx.logical_path(norm_path),
            provider: name,
            pipeline: unit.pipeline.name,
            category: "sprite",
            disk_bytes: n_info.file_size,
            vram_bytes: n_ram,
            width: n_info.width,
            height: n_info.height,
            mip_levels: n_info.mip_levels,
            format: n_info.format.label,
            meta: {"has_alpha" => n_info.has_alpha?.to_s, "source_ext" => ".svg", "role" => "normal"}
          )
        end
        records
      rescue ex : Strata::Error | Luster::Error
        raise ProviderError.new("strata.svg inspect failed for '#{unit.id}': #{ex.message}")
      end

      private def detect_backend_name(requested : String) : String
        norm = requested.strip.downcase
        if norm == "auto"
          BACKENDS.find { |cand| Process.find_executable(cand) } || "missing"
        else
          norm
        end
      end

      private def resolve_backend(requested : String) : {String, String}
        norm = requested.strip.downcase
        if norm == "auto"
          BACKENDS.each do |cand|
            if exe = Process.find_executable(cand)
              return {cand, exe}
            end
          end
          raise ProviderError.new(
            "strata.svg requires an SVG rasterizer (resvg, rsvg-convert, magick, or inkscape). Install one (e.g. `brew install resvg`, `brew install librsvg`, or `brew install imagemagick`)."
          )
        end

        unless BACKENDS.includes?(norm)
          raise ProviderError.new("Unsupported strata.svg backend '#{requested}' (expected auto, resvg, rsvg-convert, magick, or inkscape)")
        end

        exe = Process.find_executable(norm)
        unless exe
          raise ProviderError.new("strata.svg backend '#{norm}' not found on PATH")
        end
        {norm, exe}
      end

      private def build_backend_args(
        backend : String,
        input_path : String,
        tmp_png : String,
        width : Int32?,
        height : Int32?,
        scale : Float64?,
        dpi : Float64?,
      ) : Array(String)
        args = [] of String
        case backend
        when "resvg"
          if w = width
            args << "--width" << w.to_s
          end
          if h = height
            args << "--height" << h.to_s
          end
          if width.nil? && height.nil? && scale
            args << "--zoom" << scale.to_s
          end
          if d = dpi
            args << "--dpi" << d.round.to_i32.to_s
          end
          args << input_path << tmp_png
        when "rsvg-convert"
          if w = width
            args << "-w" << w.to_s
          end
          if h = height
            args << "-h" << h.to_s
          end
          if width.nil? && height.nil? && scale
            args << "-z" << scale.to_s
          end
          if d = dpi
            dpi_str = d.to_s
            args << "-d" << dpi_str << "-p" << dpi_str
          end
          args << "-o" << tmp_png << input_path
        when "magick"
          args << "-background" << "none"
          base_dpi = dpi || 96.0
          density = if width || height
                      dpi ? dpi.to_s : "288"
                    else
                      (base_dpi * (scale || 1.0)).round(2).to_s
                    end
          args << "-density" << density << input_path
          if width && height
            args << "-resize" << "#{width}x#{height}!"
          elsif w = width
            args << "-resize" << "#{w}x"
          elsif h = height
            args << "-resize" << "x#{h}"
          end
          args << "PNG32:#{tmp_png}"
        when "inkscape"
          args << input_path << "--export-type=png" << "--export-filename=#{tmp_png}"
          if w = width
            args << "--export-width=#{w}"
          end
          if h = height
            args << "--export-height=#{h}"
          end
          if width.nil? && height.nil? && (dpi || scale)
            effective_dpi = ((dpi || 96.0) * (scale || 1.0)).round(2)
            args << "--export-dpi=#{effective_dpi}"
          elsif d = dpi
            args << "--export-dpi=#{d}"
          end
        end
        args
      end

      private def needs_post_process?(opts : Strata::CookOptions) : Bool
        opts.trim? ||
          opts.bleed? ||
          opts.pot? ||
          opts.margin > 0 ||
          opts.premultiply_alpha? ||
          opts.format != Luster::Format::PNG ||
          !opts.quantize_colors.nil? ||
          !opts.sharpen_amount.nil? ||
          !opts.vignette.nil? ||
          !opts.corner_radius.nil? ||
          opts.outline_width > 0 ||
          opts.shadow_blur > 0.0 ||
          opts.shadow_offset_x != 0 ||
          opts.shadow_offset_y != 0 ||
          opts.lossless? ||
          !opts.overlay_path.nil? ||
          opts.strip_opaque_alpha? ||
          !opts.lut_path.nil? ||
          !opts.palette_path.nil? ||
          opts.emit_normal? ||
          opts.normal_only? ||
          !opts.ktx2_mode.nil? ||
          opts.generate_mipmaps? ||
          opts.png_auto_palette? ||
          opts.png_level != Strata::PngCompressionLevel::Default
      end

      private def slug_mode?(pipeline : Manifest::PipelineEntry) : Bool
        mode = (pipeline.option_string("mode") || "raster").strip.downcase
        unless mode.in?("raster", "slug")
          raise ConfigError.new("Pipeline '#{pipeline.name}' options.mode must be 'raster' or 'slug' (got '#{mode}')")
        end
        mode == "slug"
      end

      private def slug_emit_godot?(pipeline : Manifest::PipelineEntry, ctx : Core::BuildContext) : Bool
        explicit = pipeline.option_bool("slug_emit_godot")
        explicit.nil? ? (ctx.manifest.target == "godot4") : explicit
      end

      private def cook_slug(unit : Core::WorkUnit, ctx : Core::BuildContext, started : Time::Instant) : Core::CookOutcome
        p = unit.pipeline
        opts = Strata::Vector::Slug::Options.new(
          bands_x: p.option_int("slug_bands_x") || 8,
          bands_y: p.option_int("slug_bands_y") || 8,
          tolerance: p.option_float("slug_tolerance") || 0.25,
          fill_rule: p.option_string("slug_fill_rule") || "nonzero",
          emit_godot: slug_emit_godot?(p, ctx),
          res_root: ctx.res_root
        )
        report = Strata::Vector::Slug.compile_file(unit.inputs.first, unit.meta["out_prefix"], opts)

        artifacts = [
          Helpers.build_artifact(report.curve_texture_path, name, p.name, ctx, kind: "sprite"),
          Helpers.build_artifact(report.band_texture_path, name, p.name, ctx, kind: "sprite"),
          Helpers.build_artifact(report.metadata_path, name, p.name, ctx, kind: "metadata"),
        ]
        if sh = report.shader_path
          artifacts << Helpers.build_artifact(sh, name, p.name, ctx, kind: "godot_resource")
        end
        if mat = report.material_path
          artifacts << Helpers.build_artifact(mat, name, p.name, ctx, kind: "godot_resource")
        end

        elapsed = (Time.instant - started).total_milliseconds
        Core::CookOutcome.new(unit_id: unit.id, artifacts: artifacts, duration_ms: elapsed)
      rescue ex : Strata::Error | Luster::Error
        raise ProviderError.new("strata.svg (slug) cook failed for '#{unit.id}': #{ex.message}")
      end

      private def check_slug(unit : Core::WorkUnit, ctx : Core::BuildContext) : Array(Core::Diagnostic)
        curves_path = unit.meta["curves_path"]
        bands_path = unit.meta["bands_path"]
        meta_path = unit.meta["meta_path"]
        return [] of Core::Diagnostic unless File.file?(curves_path) && File.file?(bands_path)

        diagnostics = [] of Core::Diagnostic
        if max_curves_raw = unit.pipeline.budgets["max_curves"]?
          max_curves = case val = max_curves_raw.raw
                       when Int64  then Core::Units.parse_count(val)
                       when String then Core::Units.parse_count(val)
                       end
          if max_curves && File.file?(meta_path)
            curve_count = JSON.parse(File.read(meta_path))["curve_count"].as_i64
            if curve_count > max_curves
              diagnostics << Core::Diagnostic.new(
                severity: Core::Severity::Error,
                provider: name,
                pipeline: unit.pipeline.name,
                path: meta_path,
                rule: "strata.slug.max_curves",
                message: "Slug curve count #{curve_count} exceeds max_curves budget of #{max_curves}"
              )
            end
          end
        end

        cfg = StrataHelpers.build_sprite_check_config(unit.pipeline, ctx)
        report = Strata::Checker.run([curves_path, bands_path], cfg)
        diagnostics.concat(StrataHelpers.map_checker_issues(report.issues, name, unit.pipeline.name))
        diagnostics.concat(StrataHelpers.check_extra_budgets([curves_path, bands_path], unit.pipeline, name, ctx))
        diagnostics
      end

      private def inspect_slug(unit : Core::WorkUnit, ctx : Core::BuildContext) : Array(Core::AssetRecord)
        curves_path = unit.meta["curves_path"]
        bands_path = unit.meta["bands_path"]
        meta_path = unit.meta["meta_path"]
        return [] of Core::AssetRecord unless File.file?(curves_path) && File.file?(bands_path) && File.file?(meta_path)

        slug_json = JSON.parse(File.read(meta_path))
        shared_meta = {
          "mode"       => "slug",
          "source_ext" => ".svg",
          "curves"     => slug_json["curve_count"].as_i.to_s,
          "bands_x"    => slug_json["bands_x"].as_i.to_s,
          "bands_y"    => slug_json["bands_y"].as_i.to_s,
        }

        [curves_path, bands_path].map do |tex_path|
          info = Strata.inspect_file(tex_path)
          ram_bytes = StrataHelpers.estimate_2d_vram_bytes(tex_path, info, ctx)
          Core::AssetRecord.new(
            path: tex_path,
            logical_path: ctx.logical_path(tex_path),
            provider: name,
            pipeline: unit.pipeline.name,
            category: "sprite",
            disk_bytes: info.file_size,
            vram_bytes: ram_bytes,
            width: info.width,
            height: info.height,
            mip_levels: info.mip_levels,
            format: info.format.label,
            meta: shared_meta
          )
        end
      end
    end
  end
end
