require "luster"

module Geode
  module Providers
    # Built-in 3D volume texture converter (2D slice sheet <-> native 3D KTX2 with optional 3D mipmaps)
    # backed in-process by `Luster::Volume` and `Luster::Transforms::Mips.generate_3d`.
    class LusterVolume < Provider
      DEFAULT_GLOBS = ["**/*.png", "**/*.jpg", "**/*.jpeg", "**/*.webp", "**/*.tga", "**/*.hdr", "**/*.ktx2"]

      KNOWN_OPTIONS = Set{
        "to",
        "slice_cols",
        "slice_rows",
        "depth",
        "mips",
        "max_levels",
        "filter",
        "format",
        "pixel_format",
        "supercompression",
        "color_space",
        "quality",
        "bit_depth",
        "lossless",
        "png_compression",
      }

      KNOWN_BUDGETS = LusterHelpers::LUSTER_BUDGETS

      def known_option_keys : Set(String)?
        KNOWN_OPTIONS
      end

      def known_budget_keys : Set(String)?
        KNOWN_BUDGETS
      end

      def name : String
        "luster.volume"
      end

      def version : String
        Luster::VERSION
      end

      def discover(pipeline : Manifest::PipelineEntry, ctx : Core::BuildContext) : Array(Core::WorkUnit)
        source_path = ctx.resolve_pipeline_source(pipeline)
        files = Helpers.collect_matching_files(source_path, DEFAULT_GLOBS, pipeline.match, pipeline.exclude, path_filter: ctx.path_filter)
        out_base = ctx.resolve_output(pipeline.output)

        files.map do |input_path|
          rel_path = File.file?(source_path) ? File.basename(input_path) : Helpers.relative_posix(input_path, source_path)
          unit_pipeline = pipeline.resolve_overrides_for(rel_path)
          to_mode = (unit_pipeline.option_string("to") || "ktx2").strip.downcase
          default_fmt = to_mode == "sheet" ? "png" : "ktx2"
          out_fmt = Luster::Format.parse(unit_pipeline.option_string("format") || default_fmt)
          rel_dir = File.dirname(rel_path)
          unit_out_dir = File.expand_path(rel_dir == "." ? out_base : File.join(out_base, rel_dir))
          stem = File.basename(input_path, File.extname(input_path))
          out_path = File.expand_path(File.join(unit_out_dir, "#{stem}#{out_fmt.extension}"))

          Core::WorkUnit.new(
            id: "#{pipeline.name}:#{rel_path}",
            pipeline: unit_pipeline,
            provider_name: name,
            inputs: [input_path],
            output_dir: unit_out_dir,
            expected_outputs: [out_path],
            depends_on_pipelines: unit_pipeline.depends_on.dup,
            meta: {"output_path" => out_path, "rel_path" => rel_path}
          )
        end
      rescue ex : Luster::Error
        raise ProviderError.new("luster.volume discover failed for '#{pipeline.name}': #{ex.message}")
      end

      def fingerprint(unit : Core::WorkUnit, ctx : Core::BuildContext) : String
        "luster.volume|#{Helpers.canonical_yaml_signature(unit.pipeline.options)}"
      end

      def cook(unit : Core::WorkUnit, ctx : Core::BuildContext) : Core::CookOutcome
        started = Time.instant
        input_path = unit.inputs.first
        out_path = unit.meta["output_path"]
        p = unit.pipeline

        Helpers.ensure_dir(File.dirname(out_path))

        to_mode = (p.option_string("to") || "ktx2").strip.downcase
        default_fmt = to_mode == "sheet" ? "png" : "ktx2"
        fmt = Luster::Format.parse(p.option_string("format") || default_fmt)
        requested_cs = p.option_string("color_space").try { |cs_str| Luster::ColorSpace.parse(cs_str) }

        info = ctx.inspect_image(input_path)
        vol = if info.format.ktx2? && info.depth > 1
                container = Luster.read_container(input_path)
                loaded_vol = container.volume(0)
                loaded_vol.color_space = requested_cs if requested_cs
                loaded_vol
              else
                cols = p.option_int("slice_cols")
                rows = p.option_int("slice_rows")
                if cols.nil? || rows.nil?
                  raise ConfigError.new("Pipeline '#{p.name}' requires options.slice_cols and options.slice_rows when reading a 2D slice sheet")
                end
                depth = p.option_int("depth")
                img = requested_cs ? Luster.read(input_path, color_space: requested_cs) : Luster.read(input_path)
                Luster::Volume.from_slice_sheet(img, cols, rows, depth)
              end

        case to_mode
        when "ktx2"
          unless fmt.ktx2?
            raise ConfigError.new("Pipeline '#{p.name}' luster.volume with to='ktx2' requires format='ktx2' (got '#{fmt.label}')")
          end
          mips = p.option_bool("mips") == true
          max_levels = p.option_int("max_levels")
          filter = if flt_str = p.option_string("filter")
                     Luster::Transforms::Resize::Filter.parse(flt_str)
                   else
                     Luster::Transforms::Resize::Filter::Box
                   end
          pixel_fmt = p.option_string("pixel_format").try { |pf_str| Luster::GPUPixelFormat.parse(pf_str) }
          supercomp = Luster::Codec::KTX2::Supercompression.parse(p.option_string("supercompression") || "none")

          levels = if mips
                     Luster::Transforms::Mips.generate_3d(
                       vol,
                       max_levels: max_levels,
                       filter: filter
                     )
                   else
                     [vol]
                   end
          Luster.write_gpu_container(
            out_path,
            levels,
            format: Luster::Format::KTX2,
            pixel_format: pixel_fmt,
            supercompression: supercomp,
            atomic: true
          )
        when "sheet"
          cols = p.option_int("slice_cols")
          rows = p.option_int("slice_rows")
          if cols.nil? || rows.nil?
            auto_cols = Math.sqrt(vol.depth.to_f64).ceil.to_i32
            auto_rows = (vol.depth + auto_cols - 1) // auto_cols
            cols ||= auto_cols
            rows ||= auto_rows
          end
          sheet = vol.to_slice_sheet(cols, rows)
          quality = p.option_int("quality") || 90
          bit_depth = p.option_int("bit_depth") || 8
          lossless = p.option_bool("lossless")
          png_comp = p.option_string("png_compression").try { |pc_str| Luster::PngCompression.parse(pc_str) } || Luster::PngCompression::Default
          Luster.write(
            out_path,
            sheet,
            format: fmt,
            quality: quality,
            bit_depth: bit_depth,
            lossless: lossless,
            atomic: true,
            png_compression: png_comp
          )
        else
          raise ConfigError.new("Unsupported luster.volume target '#{to_mode}' (expected ktx2 or sheet)")
        end

        artifact = Helpers.build_artifact(out_path, name, p.name, ctx, kind: "texture")
        elapsed = (Time.instant - started).total_milliseconds
        Core::CookOutcome.new(unit_id: unit.id, artifacts: [artifact], duration_ms: elapsed)
      rescue ex : Luster::Error
        raise ProviderError.new("luster.volume cook failed for '#{unit.id}': #{ex.message}")
      end

      def check(unit : Core::WorkUnit, ctx : Core::BuildContext) : Array(Core::Diagnostic)
        out_path = unit.meta["output_path"]
        return [] of Core::Diagnostic unless File.file?(out_path)

        cfg = LusterHelpers.build_checker_config(unit.pipeline, ctx)
        report = Luster::Checker.run([out_path], cfg)
        diagnostics = report.issues.map do |issue|
          Core::Diagnostic.new(
            severity: Core::Severity.parse(issue.severity.label),
            provider: name,
            pipeline: unit.pipeline.name,
            path: issue.path,
            rule: issue.rule,
            message: issue.message
          )
        end
        diagnostics.concat(LusterHelpers.check_extra_budgets([out_path], unit.pipeline, name, ctx))
        diagnostics
      rescue ex : Luster::Error
        raise ProviderError.new("luster.volume check failed for '#{unit.id}': #{ex.message}")
      end

      def inspect(unit : Core::WorkUnit, ctx : Core::BuildContext) : Array(Core::AssetRecord)
        out_path = unit.meta["output_path"]
        return [] of Core::AssetRecord unless File.file?(out_path)

        vram_fmt = if vf = ctx.manifest.budgets.try(&.vram_format)
                     Luster::VramFormat.parse(vf)
                   else
                     Luster::VramFormat::BC7
                   end

        info = ctx.inspect_image(out_path)
        vram = Luster::VramEstimate.from_image_info(info)
        meta = {} of String => String
        meta["depth"] = info.depth.to_s if info.depth > 1

        [
          Core::AssetRecord.new(
            path: out_path,
            logical_path: ctx.logical_path(out_path),
            provider: name,
            pipeline: unit.pipeline.name,
            category: "texture",
            disk_bytes: info.file_size,
            vram_bytes: vram.bytes_for(vram_fmt),
            width: info.width,
            height: info.height,
            mip_levels: info.mip_levels,
            format: info.format.label,
            meta: meta
          ),
        ]
      rescue ex : Luster::Error
        raise ProviderError.new("luster.volume inspect failed for '#{unit.id}': #{ex.message}")
      end
    end
  end
end
