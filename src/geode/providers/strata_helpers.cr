require "strata"

module Geode
  module Providers
    # Shared helpers for `strata.sprite`, `strata.atlas`, `strata.tileset`, and `strata.svg`.
    module StrataHelpers
      SPRITE_BUDGETS = Set{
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
        "max_transparent_ratio",
        "max_wasted_margin_ratio",
        "forbid_unused_alpha",
        "forbid_fully_transparent",
        "forbid_semitransparent",
        "require_lossless",
        "palette",
        "palette_tolerance",
        "palette_alpha_threshold",
        "max_colors",
        "strict",
      }

      def self.estimate_2d_vram_bytes(path : String, info : Luster::ImageInfo, ctx : Core::BuildContext) : Int64
        import_path = "#{path}.import"
        vram_fmt : Luster::VramFormat? = nil
        mipmaps = false

        if File.file?(import_path)
          parsed = Strata::Godot::ImportAuditor.parse(File.read(import_path))
          if parsed.param("compress/mode") == "2"
            vram_str = ctx.manifest.budgets.try(&.vram_format) || "bc7"
            vram_fmt = Luster::VramFormat.parse(vram_str)
          end
          mipmaps = (parsed.param("mipmaps/generate") == "true")
        end

        Strata.estimate_vram_bytes(
          info.width,
          info.height,
          has_alpha: info.has_alpha?,
          vram_format: vram_fmt,
          mipmaps: mipmaps
        )
      end

      def self.parse_optional_bytes(val : YAML::Any?) : Int64?
        return unless val
        case raw = val.raw
        when Int64  then Core::Units.parse_bytes(raw)
        when String then Core::Units.parse_bytes(raw)
        end
      end

      def self.map_checker_issues(
        issues : Array(Strata::Checker::Issue),
        provider : String,
        pipeline : String,
      ) : Array(Core::Diagnostic)
        issues.map do |issue|
          Core::Diagnostic.new(
            severity: Core::Severity.parse(issue.severity.label),
            provider: provider,
            pipeline: pipeline,
            path: issue.path,
            rule: issue.rule,
            message: issue.message
          )
        end
      end

      def self.build_sprite_check_config(
        pipeline : Manifest::PipelineEntry,
        ctx : Core::BuildContext,
      ) : Strata::Checker::Config
        expect_premult = pipeline.option_bool("premultiply_alpha") == true ? true : nil
        aspect_tol = pipeline.budget_float("aspect_tol") || pipeline.budget_float("aspect_ratio_tolerance") || 0.01

        Strata::Checker::Config.new(
          max_width: pipeline.budget_int("max_width"),
          max_height: pipeline.budget_int("max_height"),
          min_width: pipeline.budget_int("min_width"),
          min_height: pipeline.budget_int("min_height"),
          max_size: pipeline.budget_int("max_size"),
          exact_size: parse_checker_exact_size(pipeline.budgets["exact_size"]?),
          aspect_ratio: parse_checker_aspect_ratio(pipeline.budgets["aspect_ratio"]?),
          aspect_tolerance: aspect_tol,
          max_file_size: parse_optional_bytes(pipeline.budgets["max_file_size"]?),
          max_ram_bytes: parse_optional_bytes(pipeline.budgets["max_ram"]?),
          require_pot: pipeline.budget_bool("require_pot") == true,
          require_even_dimensions: pipeline.budget_bool("require_even_dimensions") == true,
          max_transparent_ratio: pipeline.budget_float("max_transparent_ratio"),
          max_wasted_margin_ratio: pipeline.budget_float("max_wasted_margin_ratio"),
          forbid_unused_alpha: pipeline.budget_bool("forbid_unused_alpha") == true,
          forbid_fully_transparent: pipeline.budget_bool("forbid_fully_transparent") == true,
          forbid_semitransparent: pipeline.budget_bool("forbid_semitransparent") == true,
          require_lossless: pipeline.budget_bool("require_lossless") == true,
          target: ctx.manifest.target == "godot4" ? "godot4" : nil,
          strict: ctx.strict? || (pipeline.budget_bool("strict") == true),
          expect_premultiplied: expect_premult,
          palette: resolve_sidecar_path(pipeline.budget_string("palette"), ctx),
          palette_tolerance: pipeline.budget_float("palette_tolerance") || 0.0,
          palette_alpha_threshold: pipeline.budget_int("palette_alpha_threshold") || 128,
          max_colors: pipeline.budget_int("max_colors")
        )
      end

      def self.check_extra_budgets(
        paths : Array(String),
        pipeline : Manifest::PipelineEntry,
        provider : String,
        ctx : Core::BuildContext,
      ) : Array(Core::Diagnostic)
        diagnostics = [] of Core::Diagnostic
        exact_w = pipeline.budget_int("exact_width")
        exact_h = pipeline.budget_int("exact_height")
        req_lossless = pipeline.budget_bool("require_lossless") == true

        return diagnostics if exact_w.nil? && exact_h.nil? && !req_lossless

        paths.each do |path|
          next unless File.file?(path)
          info = ctx.inspect_image(path)

          if ew = exact_w
            if info.width != ew
              diagnostics << Core::Diagnostic.new(
                severity: Core::Severity::Error,
                provider: provider,
                pipeline: pipeline.name,
                path: path,
                rule: "strata.exact_width",
                message: "Width #{info.width}px does not match exact_width #{ew}px"
              )
            end
          end

          if eh = exact_h
            if info.height != eh
              diagnostics << Core::Diagnostic.new(
                severity: Core::Severity::Error,
                provider: provider,
                pipeline: pipeline.name,
                path: path,
                rule: "strata.exact_height",
                message: "Height #{info.height}px does not match exact_height #{eh}px"
              )
            end
          end

          if req_lossless && !info.lossless?
            diagnostics << Core::Diagnostic.new(
              severity: Core::Severity::Error,
              provider: provider,
              pipeline: pipeline.name,
              path: path,
              rule: "strata.require_lossless",
              message: "Image '#{File.basename(path)}' uses lossy #{info.format.label} encoding while require_lossless is true"
            )
          end
        end

        diagnostics
      end

      def self.parse_checker_exact_size(val : YAML::Any?) : Strata::Checker::ExactSize?
        return unless val
        case raw = val.raw
        when Int64
          raise ConfigError.new("exact_size must be positive (got #{raw})") if raw <= 0
          n = raw.to_i32
          Strata::Checker::ExactSize.new(n, n)
        when String
          str = raw.strip.downcase.tr("×", "x")
          if str.includes?('x')
            Strata::Checker::ExactSize.parse(str)
          elsif n = str.to_i32?
            raise ConfigError.new("exact_size must be positive (got '#{raw}')") if n <= 0
            Strata::Checker::ExactSize.new(n, n)
          else
            raise ConfigError.new("Invalid exact_size '#{raw}' (expected N or WxH)")
          end
        else
          raise ConfigError.new("Invalid exact_size value (expected integer or WxH string)")
        end
      end

      def self.parse_checker_aspect_ratio(val : YAML::Any?) : Strata::Checker::AspectRatio?
        return unless val
        case raw = val.raw
        when Int64
          raise ConfigError.new("aspect_ratio must be > 0 (got #{raw})") if raw <= 0
          Strata::Checker::AspectRatio.new(raw.to_f64, 1.0, "#{raw}:1")
        when Float64
          raise ConfigError.new("aspect_ratio must be > 0 (got #{raw})") if !raw.finite? || raw <= 0.0
          Strata::Checker::AspectRatio.new(raw, 1.0, "#{raw}:1")
        when String
          str = raw.strip
          if str.includes?('/') && !str.includes?(':')
            parts = str.split('/')
            raise ConfigError.new("Invalid aspect_ratio '#{raw}'") unless parts.size == 2
            w = parts[0].strip.to_f64? || raise ConfigError.new("Invalid aspect_ratio '#{raw}'")
            h = parts[1].strip.to_f64? || raise ConfigError.new("Invalid aspect_ratio '#{raw}'")
            raise ConfigError.new("aspect_ratio must be > 0 (got '#{raw}')") if w <= 0.0 || h <= 0.0
            Strata::Checker::AspectRatio.new(w, h, "#{parts[0].strip}:#{parts[1].strip}")
          elsif str.includes?(':')
            Strata::Checker::AspectRatio.parse(str)
          elsif f = str.to_f64?
            raise ConfigError.new("aspect_ratio must be > 0 (got '#{raw}')") if !f.finite? || f <= 0.0
            Strata::Checker::AspectRatio.new(f, 1.0, "#{str}:1")
          else
            raise ConfigError.new("Invalid aspect_ratio '#{raw}' (expected W:H or positive number)")
          end
        else
          raise ConfigError.new("Invalid aspect_ratio value")
        end
      end

      def self.resolve_sidecar_path(rel_path : String?, ctx : Core::BuildContext?) : String?
        return if rel_path.nil? || rel_path.empty?
        if ctx
          rel_path.starts_with?("res://") ? File.expand_path(rel_path.lchop("res://"), ctx.res_root) : File.expand_path(rel_path, ctx.base_dir)
        else
          rel_path
        end
      end

      def self.sidecar_file_hash(rel_path : String?, ctx : Core::BuildContext) : String
        return "" if rel_path.nil? || rel_path.empty?
        abs = resolve_sidecar_path(rel_path, ctx) || return ""
        File.file?(abs) ? Engine::CacheStore.hash_file(abs) : "missing"
      end

      def self.build_cook_options(
        pipeline : Manifest::PipelineEntry,
        ctx : Core::BuildContext? = nil,
        include_resize : Bool = true,
      ) : Strata::CookOptions
        overlay_abs = resolve_sidecar_path(pipeline.option_string("overlay_path"), ctx)
        palette_abs = resolve_sidecar_path(pipeline.option_string("palette_path"), ctx)
        lut_abs = resolve_sidecar_path(pipeline.option_string("lut_path"), ctx)

        Strata::CookOptions.new(
          format: Strata.parse_output_format(pipeline.option_string("format") || "png"),
          quality: pipeline.option_int("quality") || 90,
          max_size: include_resize ? pipeline.option_int("max_size") : nil,
          width: include_resize ? pipeline.option_int("width") : nil,
          height: include_resize ? pipeline.option_int("height") : nil,
          scale: include_resize ? pipeline.option_float("scale") : nil,
          filter: include_resize ? (pipeline.option_string("filter") || "lanczos") : "lanczos",
          fit_mode: include_resize ? (pipeline.option_string("fit_mode") || "stretch") : "stretch",
          trim: pipeline.option_bool("trim") == true,
          alpha_threshold: (pipeline.option_float("alpha_threshold") || 0.0).to_f32,
          bleed: pipeline.option_bool("bleed") == true,
          bleed_radius: pipeline.option_int("bleed_radius") || 4,
          pot: pipeline.option_bool("pot") == true,
          pot_mode: pipeline.option_string("pot_mode") || "stretch",
          margin: pipeline.option_int("margin") || 0,
          premultiply_alpha: pipeline.option_bool("premultiply_alpha") == true,
          sharpen_amount: pipeline.option_float("sharpen_amount"),
          sharpen_radius: pipeline.option_float("sharpen_radius") || 1.0,
          sharpen_threshold: pipeline.option_float("sharpen_threshold") || 0.0,
          vignette: pipeline.option_float("vignette"),
          vignette_softness: pipeline.option_float("vignette_softness") || 0.5,
          corner_radius: pipeline.option_float("corner_radius"),
          outline_width: pipeline.option_int("outline_width") || 0,
          outline_color: pipeline.option_string("outline_color") || "#000000ff",
          outline_expand: pipeline.option_bool("outline_expand") != false,
          shadow_offset_x: pipeline.option_int("shadow_offset_x") || 0,
          shadow_offset_y: pipeline.option_int("shadow_offset_y") || 0,
          shadow_blur: pipeline.option_float("shadow_blur") || 0.0,
          shadow_color: pipeline.option_string("shadow_color") || "#00000080",
          shadow_expand: pipeline.option_bool("shadow_expand") != false,
          quantize_colors: pipeline.option_int("quantize_colors"),
          dither: pipeline.option_bool("dither") != false,
          dither_mode: pipeline.option_string("dither_mode"),
          dither_strength: pipeline.option_float("dither_strength") || 1.0,
          palette_path: palette_abs,
          lossless: pipeline.option_bool("lossless") == true,
          overlay_path: overlay_abs,
          overlay_fit: pipeline.option_string("overlay_fit") || "stretch",
          strip_opaque_alpha: pipeline.option_bool("strip_opaque_alpha") == true,
          png_level: pipeline.option_string("png_level") || "default",
          png_auto_palette: pipeline.option_bool("png_auto_palette") == true,
          ktx2_mode: pipeline.option_string("ktx2_mode"),
          generate_mipmaps: pipeline.option_bool("generate_mipmaps") == true,
          emit_normal: pipeline.option_bool("emit_normal") == true,
          normal_only: pipeline.option_bool("normal_only") == true,
          normal_strength: (pipeline.option_float("normal_strength") || 2.0).to_f32,
          normal_bevel_width: pipeline.option_float("normal_bevel_width") || 4.0,
          normal_luma_weight: (pipeline.option_float("normal_luma_weight") || 0.25).to_f32,
          normal_filter: pipeline.option_string("normal_filter") || "sobel",
          lut_path: lut_abs,
          lut_strength: pipeline.option_float("lut_strength") || 1.0,
          lut_space: pipeline.option_string("lut_space") || "srgb"
        )
      end

      def self.write_image_atomic(
        path : String,
        image : Luster::Image,
        format : Luster::Format,
        quality : Int32,
        quantize_colors : Int32? = nil,
        dither : Bool = true,
        lossless : Bool = false,
        strip_opaque_alpha : Bool = false,
        png_level : Strata::PngCompressionLevel = Strata::PngCompressionLevel::Default,
        png_auto_palette : Bool = false,
        ktx2_mode : Luster::Ktx2Mode? = nil,
        generate_mipmaps : Bool = false,
        is_normal : Bool = false,
        dither_mode : Strata::Transforms::Quantize::DitherMode? = nil,
        dither_strength : Float64 = 1.0,
        fixed_palette : Strata::Codec::Palette? = nil,
      ) : Nil
        Strata::Util.write_image_atomic(
          path,
          image,
          format,
          quality,
          quantize_colors: quantize_colors,
          dither: dither,
          lossless: lossless,
          strip_opaque_alpha: strip_opaque_alpha,
          png_level: png_level,
          png_auto_palette: png_auto_palette,
          ktx2_mode: ktx2_mode,
          generate_mipmaps: generate_mipmaps,
          is_normal: is_normal,
          dither_mode: dither_mode,
          dither_strength: dither_strength,
          fixed_palette: fixed_palette
        )
      end
    end
  end
end
