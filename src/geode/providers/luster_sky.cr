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
        "quality",
        "pixel_format",
        "supercompression",
        "width",
        "height",
        "color_space",
        "bit_depth",
      }

      KNOWN_BUDGETS = Set{
        "vram_format",
        "max_vram",
        "max_size",
        "require_pot",
        "strict",
      }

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
        files = Helpers.collect_matching_files(source_path, DEFAULT_GLOBS, pipeline.match, pipeline.exclude)
        out_base = ctx.resolve_output(pipeline.output)
        out_fmt = Luster::Format.parse(pipeline.option_string("format") || "ktx2")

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
        fmt = Luster::Format.parse(p.option_string("format") || "ktx2")
        quality = p.option_int("quality") || 90
        bit_depth = p.option_int("bit_depth") || 8
        pixel_fmt = p.option_string("pixel_format").try { |str| Luster::GPUPixelFormat.parse(str) }
        supercomp = Luster::Codec::KTX2::Supercompression.parse(p.option_string("supercompression") || "none")
        requested_cs = p.option_string("color_space").try { |cs_str| Luster::ColorSpace.parse(cs_str) }

        info = Luster.inspect_file(input_path)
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
                   existing_cube
                 elsif base_img = img_in
                   if Luster::Transforms::Sky.detect_cross_layout?(base_img.width, base_img.height)
                     Luster::Transforms::Sky.cross_to_cubemap(base_img, layout: Luster::Transforms::Sky::CrossLayout::Auto)
                   else
                     Luster::Transforms::Sky.equirect_to_cubemap(base_img, face_size: face_size)
                   end
                 else
                   raise ProviderError.new("Missing skybox image input for '#{unit.id}'")
                 end
          levels = mips ? Luster::Transforms::Mips.generate_cubemap(cube) : [cube.faces]
          Luster.write_gpu_container(out_path, levels, format: fmt, pixel_format: pixel_fmt, supercompression: supercomp)
        when "cross", "hcross", "horizontal", "vcross", "vertical", "strip"
          cube = if existing_cube = cube_in
                   existing_cube
                 elsif base_img = img_in
                   Luster::Transforms::Sky.equirect_to_cubemap(base_img, face_size: face_size)
                 else
                   raise ProviderError.new("Missing skybox image input for '#{unit.id}'")
                 end
          layout = Luster::Transforms::Sky::CrossLayout.parse(to_mode)
          cross_img = Luster::Transforms::Sky.cubemap_to_cross(cube, layout: layout)
          if fmt.gpu_container?
            levels = mips ? Luster::Transforms::Mips.generate(cross_img).map { |lvl| [lvl] } : [[cross_img]]
            Luster.write_gpu_container(out_path, levels, format: fmt, pixel_format: pixel_fmt, supercompression: supercomp)
          else
            Luster.write(out_path, cross_img, format: fmt, quality: quality, bit_depth: bit_depth)
          end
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
          if fmt.gpu_container?
            levels = mips ? Luster::Transforms::Mips.generate(eq_img).map { |lvl| [lvl] } : [[eq_img]]
            Luster.write_gpu_container(out_path, levels, format: fmt, pixel_format: pixel_fmt, supercompression: supercomp)
          else
            Luster.write(out_path, eq_img, format: fmt, quality: quality, bit_depth: bit_depth)
          end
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

        vram_fmt_str = unit.pipeline.budget_string("vram_format") || ctx.manifest.budgets.try(&.vram_format) || "bc7"
        vram_fmt = Luster::VramFormat.parse(vram_fmt_str)
        max_vram = if val = unit.pipeline.budgets["max_vram"]?
                     case raw = val.raw
                     when Int64  then Core::Units.parse_bytes(raw)
                     when String then Core::Units.parse_bytes(raw)
                     end
                   end

        cfg = Luster::Checker::Config.new(
          max_size: unit.pipeline.budget_int("max_size"),
          require_pot: unit.pipeline.budget_bool("require_pot") == true,
          max_vram_bytes: max_vram,
          vram_format: vram_fmt,
          target: ctx.manifest.target == "godot4" ? Luster::Target::Godot4 : nil,
          strict: ctx.strict? || (unit.pipeline.budget_bool("strict") == true)
        )

        report = Luster::Checker.run([out_path], cfg)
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

        info = Luster.inspect_file(out_path)
        eff_mips = info.format.gpu_container? ? info.mip_levels : nil
        eff_depth = (info.format.hdr? || info.gpu_format.try(&.ends_with?("FLOAT"))) ? info.bit_depth : 8
        vram = Luster::VramEstimate.from_dimensions(
          info.width,
          info.height,
          info.has_alpha?,
          info.face_count,
          mip_levels: eff_mips,
          bit_depth: eff_depth
        )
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
            meta: {"face_count" => info.face_count.to_s}
          ),
        ]
      rescue ex : Luster::Error
        raise ProviderError.new("luster.sky inspect failed for '#{unit.id}': #{ex.message}")
      end
    end
  end
end
