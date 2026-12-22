require "luster"

module Geode
  module Providers
    # Built-in PBR texture set cooker backed in-process by the `luster` shard.
    class LusterPBR < Provider
      IMAGE_EXTS = Set{".png", ".jpg", ".jpeg", ".webp", ".tga", ".hdr", ".ktx2", ".dds"}

      KNOWN_OPTIONS = Set{
        "recursive",
        "format",
        "filter",
        "normal_convention",
        "max_size",
        "color_max_size",
        "normal_max_size",
        "orm_max_size",
        "emissive_max_size",
        "data_max_size",
        "quality",
        "bleed",
        "bleed_radius",
        "emit_material",
        "strict",
        "mips",
        "pixel_format",
        "supercompression",
        "ktx2_mode",
        "ktx2_rdo",
        "bit_depth",
        "lossless",
        "png_compression",
        "include_unmatched",
        "height_to_normal",
        "height_filter",
        "height_strength",
        "height_wrap",
        "toksvig",
        "toksvig_strength",
        "sky_max_size",
        "sky_exposure",
        "sky_tonemap",
        "sky_format",
        "sky_layout",
        "sky_face_size",
      }

      KNOWN_BUDGETS = LusterHelpers::LUSTER_BUDGETS

      def known_option_keys : Set(String)?
        KNOWN_OPTIONS
      end

      def known_budget_keys : Set(String)?
        KNOWN_BUDGETS
      end

      def name : String
        "luster.pbr"
      end

      def version : String
        Luster::VERSION
      end

      def discover(pipeline : Manifest::PipelineEntry, ctx : Core::BuildContext) : Array(Core::WorkUnit)
        source_dir = ctx.resolve_pipeline_source(pipeline)
        unless Dir.exists?(source_dir)
          raise ProviderError.new("Source directory does not exist for pipeline '#{pipeline.name}': #{source_dir}")
        end

        recursive = pipeline.option_bool("recursive") == true
        include_unmatched = pipeline.option_bool("include_unmatched") == true
        sets = Luster::PBR::Detector.discover_sets(source_dir, recursive: recursive, include_unmatched: include_unmatched)
        out_dir = File.expand_path(ctx.resolve_output(pipeline.output))

        sets.compact_map do |set|
          if match_globs = pipeline.match
            next unless match_globs.any? { |pat| Core::Units.glob_match?(pat, set.name) }
          end
          if exclude_globs = pipeline.exclude
            next if exclude_globs.any? { |pat| Core::Units.glob_match?(pat, set.name) }
          end

          slot_rels = set.slots.values.map { |slot_path| Helpers.relative_posix(slot_path, source_dir) }
          unit_pipeline = pipeline.resolve_overrides_for([set.name] + slot_rels)

          meta = {
            "set_name"          => set.name,
            "preserve_filename" => set.preserve_filename?.to_s,
          }
          unless set.shared_slots.empty?
            meta["shared_slots"] = set.shared_slots.map(&.to_s).sort!.join(",")
          end
          set.slots.each do |slot, path|
            meta["slot:#{slot}"] = path
          end

          Core::WorkUnit.new(
            id: "#{pipeline.name}:#{set.name}",
            pipeline: unit_pipeline,
            provider_name: name,
            inputs: set.slots.values.sort!,
            output_dir: out_dir,
            depends_on_pipelines: unit_pipeline.depends_on.dup,
            meta: meta
          )
        end
      rescue ex : Luster::Error
        raise ProviderError.new("luster.pbr discover failed for '#{pipeline.name}': #{ex.message}")
      end

      def fingerprint(unit : Core::WorkUnit, ctx : Core::BuildContext) : String
        rel_out = Helpers.relative_posix(unit.output_dir, ctx.res_root)
        "luster.pbr|#{Helpers.canonical_yaml_signature(unit.pipeline.options)}|target=#{ctx.manifest.target}|rel_out=#{rel_out}"
      end

      def cook(unit : Core::WorkUnit, ctx : Core::BuildContext) : Core::CookOutcome
        started = Time.instant
        set = reconstruct_set(unit)
        opts = build_cook_options(unit, ctx)
        uses_shared_normal = set.shared_slot?(Luster::PBR::Slot::NormalGL) || set.shared_slot?(Luster::PBR::Slot::NormalDX)
        result = if uses_shared_normal
                   ctx.shared_normal_mutex.synchronize do
                     res = Luster::PBR::Cooker.cook_set(set, opts, already_cooked_shared: ctx.cooked_shared_normals)
                     ext = opts.format.extension
                     set_out_dir = File.dirname(File.join(unit.output_dir, "#{set.name}.tmp"))
                     shared_out = File.expand_path("normal#{ext}", set_out_dir)
                     res.outputs.each do |out_path|
                       ctx.cooked_shared_normals << out_path if File.expand_path(out_path) == shared_out
                     end
                     res
                   end
                 else
                   Luster::PBR::Cooker.cook_set(set, opts)
                 end

        artifacts = result.outputs.map do |path|
          kind = path.ends_with?(".tres") ? "material" : "texture"
          Helpers.build_artifact(path, name, unit.pipeline.name, ctx, kind: kind)
        end

        warnings = result.warnings.map do |msg|
          Core::Diagnostic.new(
            severity: Core::Severity::Warning,
            provider: name,
            pipeline: unit.pipeline.name,
            path: unit.output_dir,
            rule: "luster.pbr.warning",
            message: msg
          )
        end

        elapsed = (Time.instant - started).total_milliseconds
        Core::CookOutcome.new(unit_id: unit.id, artifacts: artifacts, warnings: warnings, duration_ms: elapsed)
      rescue ex : Luster::Error
        raise ProviderError.new("luster.pbr cook failed for '#{unit.id}': #{ex.message}")
      end

      def check(unit : Core::WorkUnit, ctx : Core::BuildContext) : Array(Core::Diagnostic)
        images = cooked_image_outputs(unit)
        return [] of Core::Diagnostic if images.empty?

        cfg = LusterHelpers.build_checker_config(unit.pipeline, ctx)
        report = Luster::Checker.run(images, cfg)
        diagnostics = report.issues.map do |issue|
          sev = Core::Severity.parse(issue.severity.label)
          Core::Diagnostic.new(
            severity: sev,
            provider: name,
            pipeline: unit.pipeline.name,
            path: issue.path,
            rule: issue.rule,
            message: issue.message
          )
        end

        diagnostics.concat(LusterHelpers.check_extra_budgets(images, unit.pipeline, name, ctx))
        diagnostics
      rescue ex : Luster::Error
        raise ProviderError.new("luster.pbr check failed for '#{unit.id}': #{ex.message}")
      end

      def inspect(unit : Core::WorkUnit, ctx : Core::BuildContext) : Array(Core::AssetRecord)
        vram_fmt = project_vram_format(ctx)
        records = [] of Core::AssetRecord

        cooked_image_outputs(unit).each do |path|
          info = ctx.inspect_image(path)
          vram = Luster::VramEstimate.from_image_info(info)
          meta = {} of String => String
          if cicp = info.cicp
            meta["cicp"] = cicp.label
          end
          records << Core::AssetRecord.new(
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
            format: info.format.label,
            meta: meta
          )
        end

        set_name = unit.meta["set_name"]
        tres_path = File.join(unit.output_dir, "#{set_name}.tres")
        if File.file?(tres_path)
          records << Core::AssetRecord.new(
            path: tres_path,
            logical_path: ctx.logical_path(tres_path),
            provider: name,
            pipeline: unit.pipeline.name,
            category: "material",
            disk_bytes: File.size(tres_path).to_i64,
            format: "tres"
          )
        end

        records
      rescue ex : Luster::Error
        raise ProviderError.new("luster.pbr inspect failed for '#{unit.id}': #{ex.message}")
      end

      private def reconstruct_set(unit : Core::WorkUnit) : Luster::PBR::Set
        set_name = unit.meta["set_name"]
        slots = {} of Luster::PBR::Slot => String
        unit.meta.each do |key, path|
          next unless key.starts_with?("slot:")
          slot_name = key.lchop("slot:")
          slots[Luster::PBR::Slot.parse(slot_name)] = path
        end

        shared_slots = ::Set(Luster::PBR::Slot).new
        if raw_shared = unit.meta["shared_slots"]?
          raw_shared.split(',', remove_empty: true).each do |slot_name|
            shared_slots << Luster::PBR::Slot.parse(slot_name)
          end
        end

        preserve_filename = unit.meta["preserve_filename"]? == "true"
        Luster::PBR::Set.new(
          name: set_name,
          slots: slots,
          shared_slots: shared_slots,
          preserve_filename: preserve_filename
        )
      end

      private def build_cook_options(unit : Core::WorkUnit, ctx : Core::BuildContext) : Luster::PBR::CookOptions
        p = unit.pipeline
        fmt = if str = p.option_string("format")
                Luster::Format.parse(str)
              else
                Luster::Format::PNG
              end
        filter = if str = p.option_string("filter")
                   Luster::Transforms::Resize::Filter.parse(str)
                 else
                   Luster::Transforms::Resize::Filter::Lanczos
                 end
        norm_conv = if str = p.option_string("normal_convention")
                      Luster::PBR::NormalConvention.parse(str)
                    else
                      Luster::PBR::NormalConvention::Auto
                    end
        pixel_fmt = p.option_string("pixel_format").try { |pf_str| Luster::GPUPixelFormat.parse(pf_str) }
        supercomp = if sc_str = p.option_string("supercompression")
                      Luster::Codec::KTX2::Supercompression.parse(sc_str)
                    else
                      Luster::Codec::KTX2::Supercompression::None
                    end
        ktx2_mode = p.option_string("ktx2_mode").try { |mode_str| Luster::Ktx2Mode.parse(mode_str) }
        png_comp = p.option_string("png_compression").try { |pc_str| Luster::PngCompression.parse(pc_str) } || Luster::PngCompression::Default
        height_filter = p.option_string("height_filter").try { |hf_str| Luster::Transforms::Normal::HeightFilter.parse(hf_str) } || Luster::Transforms::Normal::HeightFilter::Sobel
        sky_tonemap = p.option_string("sky_tonemap").try { |tm_str| Luster::Transforms::Sky::ToneMap.parse(tm_str) } || Luster::Transforms::Sky::ToneMap::None
        sky_format = p.option_string("sky_format").try { |sf_str| Luster::Format.parse(sf_str) }
        sky_layout = p.option_string("sky_layout").try { |sl_str| Luster::PBR::SkyLayout.parse(sl_str) }
        h2n_opt = p.option_bool("height_to_normal")

        Luster::PBR::CookOptions.new(
          output_dir: unit.output_dir,
          target: ctx.manifest.target == "godot4" ? Luster::Target::Godot4 : nil,
          res_root: ctx.res_root,
          max_size: p.option_int("max_size"),
          color_max_size: p.option_int("color_max_size"),
          normal_max_size: p.option_int("normal_max_size"),
          orm_max_size: p.option_int("orm_max_size"),
          emissive_max_size: p.option_int("emissive_max_size"),
          data_max_size: p.option_int("data_max_size"),
          sky_max_size: p.option_int("sky_max_size"),
          sky_exposure: p.option_float("sky_exposure").try(&.to_f32),
          sky_tonemap: sky_tonemap,
          sky_format: sky_format,
          sky_layout: sky_layout,
          sky_face_size: p.option_int("sky_face_size"),
          format: fmt,
          quality: p.option_int("quality") || 90,
          filter: filter,
          normal_convention: norm_conv,
          bleed: p.option_bool("bleed") == true,
          bleed_radius: p.option_int("bleed_radius") || 8,
          emit_material: p.option_bool("emit_material").nil? ? true : (p.option_bool("emit_material") == true),
          strict: ctx.strict? || (p.option_bool("strict") == true),
          force: true,
          jobs: 1,
          mips: p.option_bool("mips") == true,
          pixel_format: pixel_fmt,
          supercompression: supercomp,
          ktx2_mode: ktx2_mode,
          ktx2_rdo: p.option_bool("ktx2_rdo") != false,
          bit_depth: p.option_int("bit_depth") || 8,
          lossless: p.option_bool("lossless"),
          png_compression: png_comp,
          include_unmatched: p.option_bool("include_unmatched") == true,
          height_to_normal: h2n_opt.nil? ? true : h2n_opt,
          height_filter: height_filter,
          height_strength: (p.option_float("height_strength") || 1.0).to_f32,
          height_wrap: p.option_bool("height_wrap") == true,
          toksvig: p.option_bool("toksvig") == true,
          toksvig_strength: (p.option_float("toksvig_strength") || 1.0).to_f32
        )
      end

      private def cooked_image_outputs(unit : Core::WorkUnit) : Array(String)
        set_name = unit.meta["set_name"]
        set_dir = File.dirname(File.join(unit.output_dir, "#{set_name}_probe"))
        return [] of String unless Dir.exists?(set_dir)

        fmt = if str = unit.pipeline.option_string("format")
                Luster::Format.parse(str)
              else
                Luster::Format::PNG
              end
        ext = fmt.extension
        exts = [ext]
        if sky_str = unit.pipeline.option_string("sky_format")
          sky_ext = Luster::Format.parse(sky_str).extension
          exts << sky_ext unless exts.includes?(sky_ext)
        end
        base = File.basename(set_name)
        found = Set(String).new

        exts.each do |cur_ext|
          {"_albedo", "_orm", "_normal", "_emissive", "_data", "_sky", ""}.each do |suffix|
            full = File.join(set_dir, "#{base}#{suffix}#{cur_ext}")
            found << File.expand_path(full) if File.file?(full)
          end
        end

        if raw_shared = unit.meta["shared_slots"]?
          if raw_shared.includes?("Normal")
            shared_norm = File.join(set_dir, "normal#{ext}")
            found << File.expand_path(shared_norm) if File.file?(shared_norm)
          end
        end

        unit.meta.each do |key, src_path|
          next unless key.starts_with?("slot:")
          src_base = File.basename(src_path)
          src_stem = File.basename(src_path, File.extname(src_path))
          [
            File.join(set_dir, src_base),
            File.join(set_dir, "#{src_stem}#{ext}"),
          ].each do |cand|
            found << File.expand_path(cand) if File.file?(cand)
          end
        end

        found.to_a.sort!
      end

      private def project_vram_format(ctx : Core::BuildContext) : Luster::VramFormat
        if vf = ctx.manifest.budgets.try(&.vram_format)
          Luster::VramFormat.parse(vf)
        else
          Luster::VramFormat::BC7
        end
      end
    end
  end
end
