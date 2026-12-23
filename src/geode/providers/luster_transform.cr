require "json"
require "luster"

module Geode
  module Providers
    # Built-in 2D texture geometry transform (crop, flip, rotate, pad) and channel/ORM unpacker
    # backed in-process by `Luster::Transforms::Geometry` and `Luster::Transforms::Unpack`.
    class LusterTransform < Provider
      DEFAULT_GLOBS = ["**/*.png", "**/*.jpg", "**/*.jpeg", "**/*.webp", "**/*.tga", "**/*.hdr", "**/*.ktx2", "**/*.dds"]

      KNOWN_OPTIONS = Set{
        "crop",
        "flip_h",
        "flip_v",
        "rotate",
        "pad_width",
        "pad_height",
        "pad_mode",
        "pad_color",
        "pad_anchor",
        "normal_map",
        "normal_convention",
        "unpack_channel",
        "unpack_invert",
        "unpack_orm",
        "max_size",
        "width",
        "height",
        "filter",
        "format",
        "quality",
        "bit_depth",
        "lossless",
        "png_compression",
        "color_space",
        "mips",
        "pixel_format",
        "supercompression",
        "ktx2_mode",
        "no_rdo",
      }

      KNOWN_BUDGETS = LusterHelpers::LUSTER_BUDGETS

      def known_option_keys : Set(String)?
        KNOWN_OPTIONS
      end

      def known_budget_keys : Set(String)?
        KNOWN_BUDGETS
      end

      def name : String
        "luster.transform"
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
          out_fmt = resolve_output_format(input_path, unit_pipeline)
          rel_dir = File.dirname(rel_path)
          unit_out_dir = File.expand_path(rel_dir == "." ? out_base : File.join(out_base, rel_dir))
          stem = File.basename(input_path, File.extname(input_path))

          out_paths = if unit_pipeline.option_bool("unpack_orm") == true
                        [
                          File.expand_path(File.join(unit_out_dir, "#{stem}_ao#{out_fmt.extension}")),
                          File.expand_path(File.join(unit_out_dir, "#{stem}_roughness#{out_fmt.extension}")),
                          File.expand_path(File.join(unit_out_dir, "#{stem}_metallic#{out_fmt.extension}")),
                        ]
                      else
                        [File.expand_path(File.join(unit_out_dir, "#{stem}#{out_fmt.extension}"))]
                      end

          Core::WorkUnit.new(
            id: "#{pipeline.name}:#{rel_path}",
            pipeline: unit_pipeline,
            provider_name: name,
            inputs: [input_path],
            output_dir: unit_out_dir,
            expected_outputs: out_paths,
            depends_on_pipelines: unit_pipeline.depends_on.dup,
            meta: {
              "output_path"  => out_paths.first,
              "output_paths" => out_paths.to_json,
              "rel_path"     => rel_path,
            }
          )
        end
      rescue ex : Luster::Error
        raise ProviderError.new("luster.transform discover failed for '#{pipeline.name}': #{ex.message}")
      end

      def fingerprint(unit : Core::WorkUnit, ctx : Core::BuildContext) : String
        "luster.transform|#{Helpers.canonical_yaml_signature(unit.pipeline.options)}"
      end

      def cook(unit : Core::WorkUnit, ctx : Core::BuildContext) : Core::CookOutcome
        started = Time.instant
        input_path = unit.inputs.first
        p = unit.pipeline
        out_paths = unit_output_paths(unit)
        out_fmt = resolve_output_format(input_path, p)

        Helpers.ensure_dir(unit.output_dir)

        normal_map = p.option_bool("normal_map") == true
        norm_conv = if conv_str = p.option_string("normal_convention")
                      Luster::PBR::NormalConvention.parse(conv_str)
                    else
                      Luster::PBR::NormalConvention::GL
                    end
        requested_cs = p.option_string("color_space").try { |cs_str| Luster::ColorSpace.parse(cs_str) }
        effective_cs = normal_map ? Luster::ColorSpace::Linear : requested_cs

        img = effective_cs ? Luster.read(input_path, color_space: effective_cs) : Luster.read(input_path)

        if crop_rect = parse_crop(p)
          cx, cy, cw, ch = crop_rect
          img = Luster::Transforms::Geometry.crop(img, cx, cy, cw, ch)
        end

        flip_h = p.option_bool("flip_h") == true
        flip_v = p.option_bool("flip_v") == true
        if flip_h || flip_v
          img = Luster::Transforms::Geometry.flip(img, horizontal: flip_h, vertical: flip_v, normal_map: normal_map)
        end

        if deg = p.option_int("rotate")
          img = Luster::Transforms::Geometry.rotate(img, deg, normal_map: normal_map, convention: norm_conv)
        end

        resize_w = p.option_int("width")
        resize_h = p.option_int("height")
        resize_max = p.option_int("max_size")
        if resize_w || resize_h || resize_max
          filter = if flt_str = p.option_string("filter")
                     Luster::Transforms::Resize::Filter.parse(flt_str)
                   else
                     Luster::Transforms::Resize::Filter::Lanczos
                   end
          img = Luster::Transforms::Resize.call(
            img,
            width: resize_w,
            height: resize_h,
            max_size: resize_max,
            filter: filter
          )
        end

        pad_w = p.option_int("pad_width")
        pad_h = p.option_int("pad_height")
        if pad_w || pad_h
          target_w = pad_w || img.width
          target_h = pad_h || img.height
          pad_mode, pad_color = parse_pad_mode_and_color(p)
          anchor = if anc_str = p.option_string("pad_anchor")
                     Luster::Transforms::Geometry::Anchor.parse(anc_str)
                   else
                     Luster::Transforms::Geometry::Anchor::TopLeft
                   end
          img = Luster::Transforms::Geometry.pad(img, target_w, target_h, mode: pad_mode, color: pad_color, anchor: anchor)
        end

        quality = p.option_int("quality") || 90
        bit_depth = p.option_int("bit_depth") || 8
        lossless = p.option_bool("lossless")
        png_comp = p.option_string("png_compression").try { |pc_str| Luster::PngCompression.parse(pc_str) } || Luster::PngCompression::Default
        mips = p.option_bool("mips") == true
        pixel_fmt = p.option_string("pixel_format").try { |pf_str| Luster::GPUPixelFormat.parse(pf_str) }
        supercomp = Luster::Codec::KTX2::Supercompression.parse(p.option_string("supercompression") || "none")
        ktx2_mode = p.option_string("ktx2_mode").try { |km_str| Luster::Ktx2Mode.parse(km_str) }
        rdo = p.option_bool("no_rdo") != true
        luster_target = LusterHelpers.luster_target(ctx)

        artifacts = [] of Core::Artifact
        if p.option_bool("unpack_orm") == true
          ao_img, rough_img, metal_img = Luster::Transforms::Unpack.orm(img)
          {ao_img, rough_img, metal_img}.each_with_index do |chan_img, idx|
            out_path = out_paths[idx]
            write_image(out_path, chan_img, out_fmt, quality, bit_depth, lossless, png_comp, mips, pixel_fmt, supercomp, ktx2_mode, rdo, is_normal: false, target: luster_target)
            artifacts << Helpers.build_artifact(out_path, name, p.name, ctx, kind: "texture")
          end
        elsif ch_str = p.option_string("unpack_channel")
          selector = Luster::Transforms::Pack::ChannelSelector.parse?(ch_str)
          unless selector
            raise ConfigError.new("Pipeline '#{p.name}' options.unpack_channel '#{ch_str}' must be r, g, b, a, or luma")
          end
          invert = p.option_bool("unpack_invert") == true
          chan_img = Luster::Transforms::Unpack.channel(img, selector, invert: invert)
          out_path = out_paths.first
          write_image(out_path, chan_img, out_fmt, quality, bit_depth, lossless, png_comp, mips, pixel_fmt, supercomp, ktx2_mode, rdo, is_normal: false, target: luster_target)
          artifacts << Helpers.build_artifact(out_path, name, p.name, ctx, kind: "texture")
        else
          out_path = out_paths.first
          write_image(out_path, img, out_fmt, quality, bit_depth, lossless, png_comp, mips, pixel_fmt, supercomp, ktx2_mode, rdo, is_normal: normal_map, target: luster_target)
          artifacts << Helpers.build_artifact(out_path, name, p.name, ctx, kind: "texture")
        end

        elapsed = (Time.instant - started).total_milliseconds
        Core::CookOutcome.new(unit_id: unit.id, artifacts: artifacts, duration_ms: elapsed)
      rescue ex : Luster::Error
        raise ProviderError.new("luster.transform cook failed for '#{unit.id}': #{ex.message}")
      end

      def check(unit : Core::WorkUnit, ctx : Core::BuildContext) : Array(Core::Diagnostic)
        existing = unit_output_paths(unit).select { |path| File.file?(path) }
        return [] of Core::Diagnostic if existing.empty?

        cfg = LusterHelpers.build_checker_config(unit.pipeline, ctx)
        report = Luster::Checker.run(existing, cfg)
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
        diagnostics.concat(LusterHelpers.check_extra_budgets(existing, unit.pipeline, name, ctx))
        diagnostics
      rescue ex : Luster::Error
        raise ProviderError.new("luster.transform check failed for '#{unit.id}': #{ex.message}")
      end

      def inspect(unit : Core::WorkUnit, ctx : Core::BuildContext) : Array(Core::AssetRecord)
        existing = unit_output_paths(unit).select { |path| File.file?(path) }
        return [] of Core::AssetRecord if existing.empty?

        vram_fmt = if vf = ctx.manifest.budgets.try(&.vram_format)
                     Luster::VramFormat.parse(vf)
                   else
                     Luster::VramFormat::BC7
                   end

        existing.map do |path|
          info = ctx.inspect_image(path)
          vram = Luster::VramEstimate.from_image_info(info)
          Core::AssetRecord.new(
            path: path,
            logical_path: ctx.logical_path(path),
            provider: name,
            pipeline: unit.pipeline.name,
            category: "texture",
            disk_bytes: info.file_size,
            vram_bytes: vram.bytes_for(vram_fmt),
            width: info.width,
            height: info.height,
            mip_levels: info.mip_levels,
            format: info.format.label
          )
        end
      rescue ex : Luster::Error
        raise ProviderError.new("luster.transform inspect failed for '#{unit.id}': #{ex.message}")
      end

      private def resolve_output_format(input_path : String, pipeline : Manifest::PipelineEntry) : Luster::Format
        if str = pipeline.option_string("format")
          return Luster::Format.parse(str)
        end
        if ext_fmt = Luster::Format.from_extension?(input_path)
          return ext_fmt
        end
        Luster::Format::PNG
      end

      private def unit_output_paths(unit : Core::WorkUnit) : Array(String)
        if raw = unit.meta["output_paths"]?
          Array(String).from_json(raw)
        else
          [unit.meta["output_path"]]
        end
      rescue JSON::ParseException
        [unit.meta["output_path"]]
      end

      private def parse_crop(pipeline : Manifest::PipelineEntry) : {Int32, Int32, Int32, Int32}?
        val = pipeline.options["crop"]?
        return unless val
        return if val.raw.nil?

        case raw = val.raw
        when String
          parts = raw.split(',').map(&.strip)
          unless parts.size == 4
            raise ConfigError.new("Pipeline '#{pipeline.name}' options.crop must be 'X,Y,W,H' (got '#{raw}')")
          end
          cx = parts[0].to_i32? || raise ConfigError.new("Pipeline '#{pipeline.name}' options.crop invalid x '#{parts[0]}'")
          cy = parts[1].to_i32? || raise ConfigError.new("Pipeline '#{pipeline.name}' options.crop invalid y '#{parts[1]}'")
          cw = parts[2].to_i32? || raise ConfigError.new("Pipeline '#{pipeline.name}' options.crop invalid width '#{parts[2]}'")
          ch = parts[3].to_i32? || raise ConfigError.new("Pipeline '#{pipeline.name}' options.crop invalid height '#{parts[3]}'")
          {cx, cy, cw, ch}
        when Hash
          cx = raw["x"]?.try(&.as_i?) || raise ConfigError.new("Pipeline '#{pipeline.name}' options.crop missing integer x")
          cy = raw["y"]?.try(&.as_i?) || raise ConfigError.new("Pipeline '#{pipeline.name}' options.crop missing integer y")
          cw = raw["width"]?.try(&.as_i?) || raise ConfigError.new("Pipeline '#{pipeline.name}' options.crop missing integer width")
          ch = raw["height"]?.try(&.as_i?) || raise ConfigError.new("Pipeline '#{pipeline.name}' options.crop missing integer height")
          {cx, cy, cw, ch}
        else
          raise ConfigError.new("Pipeline '#{pipeline.name}' options.crop must be 'X,Y,W,H' string or {x, y, width, height} object")
        end
      end

      private def parse_pad_mode_and_color(
        pipeline : Manifest::PipelineEntry,
      ) : {Luster::Transforms::Geometry::PadMode, {Float32, Float32, Float32, Float32}?}
        mode_str = pipeline.option_string("pad_mode")
        color_str = pipeline.option_string("pad_color")

        parsed_color = color_str.try { |hex| parse_hex_rgba(hex, pipeline.name, "pad_color") }
        return {Luster::Transforms::Geometry::PadMode::Color, parsed_color} if parsed_color && mode_str.nil?

        if ms = mode_str
          trimmed = ms.strip
          if trimmed.starts_with?('#')
            return {Luster::Transforms::Geometry::PadMode::Color, parse_hex_rgba(trimmed, pipeline.name, "pad_mode")}
          end
          mode = Luster::Transforms::Geometry::PadMode.parse(trimmed)
          return {mode, parsed_color}
        end

        {Luster::Transforms::Geometry::PadMode::Transparent, nil}
      end

      private def parse_hex_rgba(hex : String, pipeline_name : String, opt_name : String) : {Float32, Float32, Float32, Float32}
        clean = hex.strip.lstrip('#')
        unless clean.matches?(/\A[0-9A-Fa-f]{6}([0-9A-Fa-f]{2})?\z/)
          raise ConfigError.new("Pipeline '#{pipeline_name}' options.#{opt_name} must be #RRGGBB or #RRGGBBAA (got '#{hex}')")
        end
        r = clean[0, 2].to_u8(16).to_f32 / 255.0_f32
        g = clean[2, 2].to_u8(16).to_f32 / 255.0_f32
        b = clean[4, 2].to_u8(16).to_f32 / 255.0_f32
        a = clean.size == 8 ? (clean[6, 2].to_u8(16).to_f32 / 255.0_f32) : 1.0_f32
        {r, g, b, a}
      end

      private def write_image(
        out_path : String,
        img : Luster::Image,
        fmt : Luster::Format,
        quality : Int32,
        bit_depth : Int32,
        lossless : Bool?,
        png_comp : Luster::PngCompression,
        mips : Bool,
        pixel_fmt : Luster::GPUPixelFormat?,
        supercomp : Luster::Codec::KTX2::Supercompression,
        ktx2_mode : Luster::Ktx2Mode?,
        rdo : Bool,
        is_normal : Bool,
        target : Luster::Target? = nil,
      ) : Nil
        if fmt.ktx2? && (km = ktx2_mode)
          if km.hdr?
            levels = mips ? Luster::Transforms::Mips.generate(img, normal_map: is_normal).map { |lvl| [lvl] } : [[img]]
            Luster.atomic_write(out_path) do |io|
              Luster::Codec::BasisU.encode_ktx2_hdr(levels, io, mode: km, quality: quality, gen_mips: mips)
            end
          else
            Luster.write_basisu_ktx2(
              out_path,
              img,
              mode: km,
              is_data: img.color_space.linear?,
              is_normal: is_normal,
              quality: quality,
              gen_mips: mips,
              atomic: true,
              rdo: rdo
            )
          end
        elsif fmt.gpu_container?
          levels = mips ? Luster::Transforms::Mips.generate(img, normal_map: is_normal).map { |lvl| [lvl] } : [[img]]
          Luster.write_gpu_container(out_path, levels, format: fmt, pixel_format: pixel_fmt, supercompression: supercomp, atomic: true, quality: quality, target: target)
        else
          Luster.write(out_path, img, format: fmt, quality: quality, bit_depth: bit_depth, lossless: lossless, atomic: true, png_compression: png_comp)
        end
      end
    end
  end
end
