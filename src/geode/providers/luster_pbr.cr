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
        "quality",
        "bleed",
        "bleed_radius",
        "emit_material",
        "strict",
        "mips",
        "pixel_format",
        "supercompression",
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
        sets = Luster::PBR::Detector.discover_sets(source_dir, recursive: recursive)
        out_dir = File.expand_path(ctx.resolve_output(pipeline.output))

        sets.compact_map do |set|
          if match_globs = pipeline.match
            next unless match_globs.any? { |pat| Core::Units.glob_match?(pat, set.name) }
          end
          if exclude_globs = pipeline.exclude
            next if exclude_globs.any? { |pat| Core::Units.glob_match?(pat, set.name) }
          end

          meta = {"set_name" => set.name}
          set.slots.each do |slot, path|
            meta["slot:#{slot}"] = path
          end

          Core::WorkUnit.new(
            id: "#{pipeline.name}:#{set.name}",
            pipeline: pipeline,
            provider_name: name,
            inputs: set.slots.values.sort!,
            output_dir: out_dir,
            depends_on_pipelines: pipeline.depends_on.dup,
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
        result = Luster::PBR::Cooker.cook_set(set, opts)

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

        report = Luster::Checker.run(images, cfg)
        report.issues.map do |issue|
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
      rescue ex : Luster::Error
        raise ProviderError.new("luster.pbr check failed for '#{unit.id}': #{ex.message}")
      end

      def inspect(unit : Core::WorkUnit, ctx : Core::BuildContext) : Array(Core::AssetRecord)
        vram_fmt = project_vram_format(ctx)
        records = [] of Core::AssetRecord

        cooked_image_outputs(unit).each do |path|
          info = Luster.inspect_file(path)
          vram = Luster::VramEstimate.from_dimensions(info.width, info.height, info.has_alpha?, info.face_count)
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
            format: info.format.label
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
        Luster::PBR::Set.new(name: set_name, slots: slots)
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

        Luster::PBR::CookOptions.new(
          output_dir: unit.output_dir,
          target: ctx.manifest.target == "godot4" ? Luster::Target::Godot4 : nil,
          res_root: ctx.res_root,
          max_size: p.option_int("max_size"),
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
          bit_depth: p.option_int("bit_depth") || 8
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
        base = File.basename(set_name)
        {"_albedo", "_orm", "_normal", "_emissive"}.compact_map do |suffix|
          full = File.join(set_dir, "#{base}#{suffix}#{ext}")
          File.file?(full) ? full : nil
        end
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
