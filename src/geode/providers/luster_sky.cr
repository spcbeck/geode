require "file_utils"
require "luster"

module Geode
  module Providers
    # Built-in HDR skybox and cubemap provider backed in-process by `Luster::Transforms::Sky`.
    class LusterSky < Provider
      DEFAULT_GLOBS = ["**/*.hdr", "**/*.png", "**/*.jpg", "**/*.jpeg", "**/*.tga", "**/*.ktx2", "**/*.dds"]

      KNOWN_OPTIONS = Set{
        "format",
        "exposure",
        "tonemap",
        "to",
        "face_size",
        "mips",
        "seam_aware",
        "quality",
        "pixel_format",
        "supercompression",
        "ktx2_mode",
        "no_rdo",
        "width",
        "height",
        "color_space",
        "bit_depth",
        "lossless",
        "png_compression",
        "cicp",
        "max_cll",
        "max_fall",
      }

      KNOWN_BUDGETS = LusterHelpers::LUSTER_BUDGETS

      def known_option_keys : Set(String)?
        KNOWN_OPTIONS
      end

      def known_budget_keys : Set(String)?
        KNOWN_BUDGETS
      end

      def name : String
        "luster.sky"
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
          out_fmt = Luster::Format.parse(unit_pipeline.option_string("format") || "ktx2")
          rel_dir = File.dirname(rel_path)
          unit_out_dir = rel_dir == "." ? out_base : File.join(out_base, rel_dir)
          stem = File.basename(input_path, File.extname(input_path))
          out_path = File.expand_path(File.join(unit_out_dir, "#{stem}#{out_fmt.extension}"))

          Core::WorkUnit.new(
            id: "#{pipeline.name}:#{rel_path}",
            pipeline: unit_pipeline,
            provider_name: name,
            inputs: [input_path],
            output_dir: File.expand_path(unit_out_dir),
            expected_outputs: [out_path],
            depends_on_pipelines: unit_pipeline.depends_on.dup,
            meta: {"output_path" => out_path, "rel_path" => rel_path}
          )
        end
      rescue ex : Luster::Error
        raise ProviderError.new("luster.sky discover failed for '#{pipeline.name}': #{ex.message}")
      end

      def fingerprint(unit : Core::WorkUnit, ctx : Core::BuildContext) : String
        "luster.sky|#{Helpers.canonical_yaml_signature(unit.pipeline.options)}"
      end

      def cook(unit : Core::WorkUnit, ctx : Core::BuildContext) : Core::CookOutcome
        started = Time.instant
        input_path = unit.inputs.first
        out_path = unit.meta["output_path"]
        p = unit.pipeline

        Helpers.ensure_dir(File.dirname(out_path))

        to_mode = (p.option_string("to") || "cubemap").strip.downcase
        face_size = p.option_int("face_size")
        out_width = p.option_int("width")
        out_height = p.option_int("height")
        mips = p.option_bool("mips") == true
        seam_aware = p.option_bool("seam_aware") != false
        fmt = Luster::Format.parse(p.option_string("format") || "ktx2")
        quality = p.option_int("quality") || 90
        explicit_bit_depth = p.option_int("bit_depth")
        lossless = p.option_bool("lossless")
        png_comp = p.option_string("png_compression").try { |str| Luster::PngCompression.parse(str) } || Luster::PngCompression::Default
        pixel_fmt = p.option_string("pixel_format").try { |str| Luster::GPUPixelFormat.parse(str) }
        supercomp = Luster::Codec::KTX2::Supercompression.parse(p.option_string("supercompression") || "none")
        ktx2_mode = p.option_string("ktx2_mode").try { |str| Luster::Ktx2Mode.parse(str) }
        rdo = p.option_bool("no_rdo") != true
        requested_cs = p.option_string("color_space").try { |cs_str| Luster::ColorSpace.parse(cs_str) }
        png_cicp = p.option_string("cicp").try { |str| Luster::Cicp.parse(str) }
        max_cll = p.option_float("max_cll")
        max_fall = p.option_float("max_fall")
        bit_depth = explicit_bit_depth || (fmt.png? && png_cicp.try(&.hdr?) ? 16 : 8)
        luster_target = LusterHelpers.luster_target(ctx)

        info = ctx.inspect_image(input_path)
        cube_in : Luster::Cubemap? = nil
        img_in : Luster::Image? = nil

        if info.format.gpu_container? && info.face_count == 6
          container = Luster.read_container(input_path)
          c = Luster::Cubemap.new(container.mip_levels[0])
          if cs = requested_cs
            c.color_space = cs
          end
          cube_in = c
        else
          loaded = requested_cs ? Luster.read(input_path, color_space: requested_cs) : Luster.read(input_path)
          if to_mode == "equirect" && Luster::Transforms::Sky.detect_cross_layout?(loaded.width, loaded.height)
            cube_in = Luster::Transforms::Sky.cross_to_cubemap(loaded, layout: Luster::Transforms::Sky::CrossLayout::Auto)
          else
            img_in = loaded
          end
        end

        if exposure = p.option_float("exposure")
          exp_f = exposure.to_f32
          if c = cube_in
            cube_in = Luster::Cubemap.new(c.faces.map { |face| Luster::Transforms::Sky.adjust_exposure(face, exp_f) })
          elsif i = img_in
            img_in = Luster::Transforms::Sky.adjust_exposure(i, exp_f)
          end
        end

        if tm = p.option_string("tonemap")
          mode = Luster::Transforms::Sky::ToneMap.parse(tm)
          if c = cube_in
            cube_in = Luster::Cubemap.new(c.faces.map { |face| Luster::Transforms::Sky.tonemap(face, mode) })
          elsif i = img_in
            img_in = Luster::Transforms::Sky.tonemap(i, mode)
          end
        end

        case to_mode
        when "cubemap"
          unless fmt.gpu_container?
            raise ProviderError.new("luster.sky cubemap output requires ktx2 or dds format (got '#{fmt.label}')")
          end
          cube = if existing_cube = cube_in
                   if (fs = face_size) && existing_cube.face_size != fs
                     Luster::Cubemap.new(existing_cube.faces.map { |face| Luster::Transforms::Resize.call(face, width: fs, height: fs) })
                   else
                     existing_cube
                   end
                 elsif base_img = img_in
                   if Luster::Transforms::Sky.detect_cross_layout?(base_img.width, base_img.height)
                     Luster::Transforms::Sky.cross_to_cubemap(base_img, layout: Luster::Transforms::Sky::CrossLayout::Auto)
                   else
                     Luster::Transforms::Sky.equirect_to_cubemap(base_img, face_size: face_size)
                   end
                 else
                   raise ProviderError.new("Missing skybox image input for '#{unit.id}'")
                 end
          levels = mips ? Luster::Transforms::Mips.generate_cubemap(cube, seam_aware: seam_aware) : [cube.faces]
          if fmt.ktx2? && (km = ktx2_mode)
            unless km.hdr?
              raise ProviderError.new("luster.sky cubemap BasisU KTX2 encoding requires uastc_hdr_4x4 or uastc_hdr_6x6i (got '#{km.label}')")
            end
            Luster.atomic_write(out_path) do |io|
              Luster::Codec::BasisU.encode_ktx2_hdr(levels, io, mode: km, quality: quality, gen_mips: mips)
            end
          else
            Luster.write_gpu_container(out_path, levels, format: fmt, pixel_format: pixel_fmt, supercompression: supercomp, quality: quality, target: luster_target)
          end
        when "cross", "hcross", "horizontal", "vcross", "vertical", "strip"
          cube = if existing_cube = cube_in
                   if (fs = face_size) && existing_cube.face_size != fs
                     Luster::Cubemap.new(existing_cube.faces.map { |face| Luster::Transforms::Resize.call(face, width: fs, height: fs) })
                   else
                     existing_cube
                   end
                 elsif base_img = img_in
                   Luster::Transforms::Sky.equirect_to_cubemap(base_img, face_size: face_size)
                 else
                   raise ProviderError.new("Missing skybox image input for '#{unit.id}'")
                 end
          layout = Luster::Transforms::Sky::CrossLayout.parse(to_mode)
          cross_img = Luster::Transforms::Sky.cubemap_to_cross(cube, layout: layout)
          write_sky_2d(out_path, cross_img, fmt, mips, quality, bit_depth, lossless, pixel_fmt, supercomp, ktx2_mode, rdo, png_cicp, max_cll, max_fall, png_comp, target: luster_target)
        when "equirect"
          eq_img = if c = cube_in
                     Luster::Transforms::Sky.cubemap_to_equirect(c, width: out_width, height: out_height)
                   elsif base = img_in
                     if out_width || out_height
                       Luster::Transforms::Resize.call(base, width: out_width, height: out_height)
                     else
                       base
                     end
                   else
                     raise ProviderError.new("Missing skybox image input for '#{unit.id}'")
                   end
          write_sky_2d(out_path, eq_img, fmt, mips, quality, bit_depth, lossless, pixel_fmt, supercomp, ktx2_mode, rdo, png_cicp, max_cll, max_fall, png_comp, target: luster_target)
        else
          raise ProviderError.new("Unsupported luster.sky target layout '#{to_mode}' (expected cubemap, cross, vcross, strip, or equirect)")
        end

        artifact = Helpers.build_artifact(out_path, name, unit.pipeline.name, ctx, kind: "skybox")
        elapsed = (Time.instant - started).total_milliseconds
        Core::CookOutcome.new(unit_id: unit.id, artifacts: [artifact], duration_ms: elapsed)
      rescue ex : Luster::Error
        raise ProviderError.new("luster.sky cook failed for '#{unit.id}': #{ex.message}")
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
        raise ProviderError.new("luster.sky check failed for '#{unit.id}': #{ex.message}")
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
        meta = {"face_count" => info.face_count.to_s}
        if cicp = info.cicp
          meta["cicp"] = cicp.label
        end
        if clli = info.clli
          meta["max_cll"] = clli.max_cll.round(1).to_s
        end
        [
          Core::AssetRecord.new(
            path: out_path,
            logical_path: ctx.logical_path(out_path),
            provider: name,
            pipeline: unit.pipeline.name,
            category: "skybox",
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
        raise ProviderError.new("luster.sky inspect failed for '#{unit.id}': #{ex.message}")
      end

      private def build_png_color_metadata(
        img : Luster::Image,
        fmt : Luster::Format,
        cicp : Luster::Cicp?,
        max_cll : Float64?,
        max_fall : Float64?,
      ) : Luster::PngColorMetadata?
        return unless fmt.png?
        return if cicp.nil? && max_cll.nil? && max_fall.nil?

        mdcv = if cicp && cicp.hdr? && cicp.colour_primaries == 9_u8
                 Luster::Mdcv.bt2020_1000
               elsif cicp && cicp.hdr? && cicp.colour_primaries == 12_u8
                 Luster::Mdcv.display_p3_1000
               end

        clli = if max_cll || max_fall
                 auto = Luster::Clli.from_image(img)
                 Luster::Clli.new(max_cll: max_cll || auto.max_cll, max_fall: max_fall || auto.max_fall)
               elsif cicp && cicp.hdr?
                 Luster::Clli.from_image(img)
               end

        Luster::PngColorMetadata.new(cicp: cicp, mdcv: mdcv, clli: clli)
      end

      private def write_sky_2d(
        out_path : String,
        img : Luster::Image,
        fmt : Luster::Format,
        mips : Bool,
        quality : Int32,
        bit_depth : Int32,
        lossless : Bool?,
        pixel_fmt : Luster::GPUPixelFormat?,
        supercomp : Luster::Codec::KTX2::Supercompression,
        ktx2_mode : Luster::Ktx2Mode?,
        rdo : Bool,
        png_cicp : Luster::Cicp? = nil,
        max_cll : Float64? = nil,
        max_fall : Float64? = nil,
        png_comp : Luster::PngCompression = Luster::PngCompression::Default,
        target : Luster::Target? = nil,
      ) : Nil
        if fmt.ktx2? && (km = ktx2_mode)
          if km.hdr?
            levels = mips ? Luster::Transforms::Mips.generate(img).map { |lvl| [lvl] } : [[img]]
            Luster.atomic_write(out_path) do |io|
              Luster::Codec::BasisU.encode_ktx2_hdr(levels, io, mode: km, quality: quality, gen_mips: mips)
            end
          else
            Luster.write_basisu_ktx2(
              out_path,
              img,
              mode: km,
              is_data: img.color_space.linear?,
              quality: quality,
              gen_mips: mips,
              atomic: true,
              rdo: rdo
            )
          end
        elsif fmt.gpu_container?
          levels = mips ? Luster::Transforms::Mips.generate(img).map { |lvl| [lvl] } : [[img]]
          Luster.write_gpu_container(out_path, levels, format: fmt, pixel_format: pixel_fmt, supercompression: supercomp, quality: quality, target: target)
        else
          png_meta = build_png_color_metadata(img, fmt, png_cicp, max_cll, max_fall)
          Luster.write(out_path, img, format: fmt, quality: quality, bit_depth: bit_depth, lossless: lossless, png_compression: png_comp, png_color_metadata: png_meta)
        end
      end
    end
  end
end
