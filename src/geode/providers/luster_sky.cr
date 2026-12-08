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
        source_path = ctx.resolve_source(pipeline.source)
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

        img = Luster.read(input_path)
        if exposure = p.option_float("exposure")
          img = Luster::Transforms::Sky.adjust_exposure(img, exposure.to_f32)
        end
        if tm = p.option_string("tonemap")
          img = Luster::Transforms::Sky.tonemap(img, Luster::Transforms::Sky::ToneMap.parse(tm))
        end

        to_mode = (p.option_string("to") || "cubemap").strip.downcase
        face_size = p.option_int("face_size")
        mips = p.option_bool("mips") == true
        fmt = Luster::Format.parse(p.option_string("format") || "ktx2")
        quality = p.option_int("quality") || 90
        pixel_fmt = p.option_string("pixel_format").try { |str| Luster::GPUPixelFormat.parse(str) }
        supercomp = Luster::Codec::KTX2::Supercompression.parse(p.option_string("supercompression") || "none")

        case to_mode
        when "cubemap"
          unless fmt.gpu_container?
            raise ProviderError.new("luster.sky cubemap output requires ktx2 or dds format (got '#{fmt.label}')")
          end
          cube = Luster::Transforms::Sky.equirect_to_cubemap(img, face_size: face_size)
          levels = mips ? Luster::Transforms::Mips.generate_cubemap(cube) : [cube.faces]
          encode_gpu_container(out_path, levels, fmt, pixel_fmt, supercomp)
        when "cross", "hcross", "horizontal", "vcross", "vertical", "strip"
          cube = Luster::Transforms::Sky.equirect_to_cubemap(img, face_size: face_size)
          layout = Luster::Transforms::Sky::CrossLayout.parse(to_mode)
          cross_img = Luster::Transforms::Sky.cubemap_to_cross(cube, layout: layout)
          Luster.write(out_path, cross_img, format: fmt, quality: quality)
        when "equirect"
          if fmt.gpu_container?
            levels = mips ? Luster::Transforms::Mips.generate(img).map { |lvl| [lvl] } : [[img]]
            encode_gpu_container(out_path, levels, fmt, pixel_fmt, supercomp)
          else
            Luster.write(out_path, img, format: fmt, quality: quality)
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
        vram = Luster::VramEstimate.from_dimensions(info.width, info.height, info.has_alpha?, info.face_count)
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

      private def encode_gpu_container(
        out_path : String,
        levels : Array(Array(Luster::Image)),
        fmt : Luster::Format,
        pixel_fmt : Luster::GPUPixelFormat?,
        supercomp : Luster::Codec::KTX2::Supercompression,
      ) : Nil
        File.open(out_path, "wb") do |file_io|
          if fmt.ktx2?
            Luster::Codec::KTX2.encode(levels, file_io, pixel_format: pixel_fmt, supercompression: supercomp)
          else
            Luster::Codec::DDS.encode(levels, file_io, pixel_format: pixel_fmt)
          end
        end
      end
    end
  end
end
