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
      }

      KNOWN_BUDGETS = Set{
        "max_width",
        "max_height",
        "min_width",
        "min_height",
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
        "strict",
      }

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
        files = Helpers.collect_matching_files(source_path, DEFAULT_GLOBS, pipeline.match, pipeline.exclude)
        out_base = ctx.resolve_output(pipeline.output)
        out_fmt = Strata.parse_output_format(pipeline.option_string("format") || "png")

        files.map do |input_path|
          rel_path = File.file?(source_path) ? File.basename(input_path) : Helpers.relative_posix(input_path, source_path)
          rel_dir = File.dirname(rel_path)
          unit_out_dir = rel_dir == "." ? out_base : File.join(out_base, rel_dir)
          stem = File.basename(input_path, File.extname(input_path))
          out_path = File.expand_path(File.join(unit_out_dir, "#{stem}#{out_fmt.extension}"))

          Core::WorkUnit.new(
            id: "#{pipeline.name}:#{rel_path}",
            pipeline: pipeline,
            provider_name: name,
            inputs: [input_path],
            output_dir: File.expand_path(unit_out_dir),
            expected_outputs: [out_path],
            depends_on_pipelines: pipeline.depends_on.dup,
            meta: {"output_path" => out_path, "rel_path" => rel_path}
          )
        end
      rescue ex : Strata::Error | Luster::Error
        raise ProviderError.new("strata.svg discover failed for '#{pipeline.name}': #{ex.message}")
      end

      def fingerprint(unit : Core::WorkUnit, ctx : Core::BuildContext) : String
        requested = unit.pipeline.option_string("backend") || "auto"
        backend_name = detect_backend_name(requested)
        "strata.svg|#{Helpers.canonical_yaml_signature(unit.pipeline.options)}|backend=#{backend_name}"
      end

      def cook(unit : Core::WorkUnit, ctx : Core::BuildContext) : Core::CookOutcome
        started = Time.instant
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

          cook_opts = build_post_process_options(p)
          if needs_post_process?(cook_opts)
            img = Luster.read(tmp_png, color_space: Luster::ColorSpace::SRGB)
            processed = Strata::Cooker.cook_image(img, cook_opts)
            write_image_atomic(out_path, processed, cook_opts.format, cook_opts.quality)
          else
            File.rename(tmp_png, out_path)
          end
        ensure
          File.delete(tmp_png) if File.file?(tmp_png)
        end

        artifact = Helpers.build_artifact(out_path, name, p.name, ctx, kind: "sprite")
        elapsed = (Time.instant - started).total_milliseconds
        Core::CookOutcome.new(unit_id: unit.id, artifacts: [artifact], duration_ms: elapsed)
      rescue ex : Strata::Error | Luster::Error
        raise ProviderError.new("strata.svg cook failed for '#{unit.id}': #{ex.message}")
      end

      def check(unit : Core::WorkUnit, ctx : Core::BuildContext) : Array(Core::Diagnostic)
        out_path = unit.meta["output_path"]
        return [] of Core::Diagnostic unless File.file?(out_path)

        cfg = build_check_config(unit.pipeline, ctx)
        report = Strata::Checker.run([out_path], cfg)
        report.issues.map do |issue|
          Core::Diagnostic.new(
            severity: Core::Severity.parse(issue.severity.label),
            provider: name,
            pipeline: unit.pipeline.name,
            path: issue.path,
            rule: issue.rule,
            message: issue.message
          )
        end
      rescue ex : Strata::Error | Luster::Error
        raise ProviderError.new("strata.svg check failed for '#{unit.id}': #{ex.message}")
      end

      def inspect(unit : Core::WorkUnit, ctx : Core::BuildContext) : Array(Core::AssetRecord)
        # Skip intermediate cache:// artifacts so atlas-packed HUD assets are not double-counted.
        return [] of Core::AssetRecord if unit.pipeline.output.starts_with?("cache://")

        out_path = unit.meta["output_path"]
        return [] of Core::AssetRecord unless File.file?(out_path)

        info = Strata.inspect_file(out_path)
        ram_bytes = estimate_2d_vram_bytes(out_path, info, ctx)
        [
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
          if d = dpi
            args << "--export-dpi=#{d}"
          end
        end
        args
      end

      private def build_post_process_options(pipeline : Manifest::PipelineEntry) : Strata::CookOptions
        Strata::CookOptions.new(
          format: Strata.parse_output_format(pipeline.option_string("format") || "png"),
          quality: pipeline.option_int("quality") || 90,
          trim: pipeline.option_bool("trim") == true,
          alpha_threshold: (pipeline.option_float("alpha_threshold") || 0.0).to_f32,
          bleed: pipeline.option_bool("bleed") == true,
          bleed_radius: pipeline.option_int("bleed_radius") || 4,
          pot: pipeline.option_bool("pot") == true,
          pot_mode: pipeline.option_string("pot_mode") || "stretch",
          margin: pipeline.option_int("margin") || 0,
          premultiply_alpha: pipeline.option_bool("premultiply_alpha") == true
        )
      end

      private def needs_post_process?(opts : Strata::CookOptions) : Bool
        opts.trim? || opts.bleed? || opts.pot? || opts.margin > 0 || opts.premultiply_alpha? || opts.format != Luster::Format::PNG
      end

      private def write_image_atomic(path : String, image : Luster::Image, format : Luster::Format, quality : Int32) : Nil
        dir = File.dirname(path)
        Helpers.ensure_dir(dir)
        tmp = File.join(dir, ".#{File.basename(path)}.#{Random::Secure.hex(6)}.tmp")
        begin
          Luster.write(tmp, image, format: format, quality: quality)
          File.rename(tmp, path)
        rescue ex
          File.delete(tmp) if File.file?(tmp)
          raise ex
        end
      end

      private def build_check_config(pipeline : Manifest::PipelineEntry, ctx : Core::BuildContext) : Strata::Checker::Config
        expect_premult = pipeline.option_bool("premultiply_alpha") == true ? true : nil
        Strata::Checker::Config.new(
          max_width: pipeline.budget_int("max_width"),
          max_height: pipeline.budget_int("max_height"),
          min_width: pipeline.budget_int("min_width"),
          min_height: pipeline.budget_int("min_height"),
          max_size: pipeline.budget_int("max_size"),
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
          target: ctx.manifest.target,
          strict: ctx.strict? || (pipeline.budget_bool("strict") == true),
          expect_premultiplied: expect_premult
        )
      end

      private def estimate_2d_vram_bytes(path : String, info : Luster::ImageInfo, ctx : Core::BuildContext) : Int64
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
