require "luster"

module Geode
  module Reporting
    # Collects and aggregates `Core::AssetRecord` telemetry across all cooked pipeline outputs.
    module Inspector
      IMPORTED_REF_REGEX = /"res:\/\/(\.godot\/imported\/[^"]+)"/

      def self.run(
        plan : Engine::BuildPlan,
        ctx : Core::BuildContext,
        registry : Providers::Registry,
        unit_pipelines_out : Hash(String, Manifest::PipelineEntry)? = nil,
      ) : InventorySnapshot
        ctx.with_decode_limits do
          run_inner(plan, ctx, registry, unit_pipelines_out)
        end
      end

      private def self.run_inner(
        plan : Engine::BuildPlan,
        ctx : Core::BuildContext,
        registry : Providers::Registry,
        unit_pipelines_out : Hash(String, Manifest::PipelineEntry)? = nil,
      ) : InventorySnapshot
        by_path = {} of String => Core::AssetRecord
        pipe_by_path = {} of String => Manifest::PipelineEntry

        is_web = ctx.manifest.target == "web"
        is_godot4 = ctx.manifest.target == "godot4"
        vram_fmt_str = ctx.manifest.budgets.try(&.vram_format) || "bc7"
        vram_fmt = Luster::VramFormat.parse(vram_fmt_str)

        shippable_units = plan.all_units.reject(&.pipeline.staging?)
        per_unit_records = Engine::Parallel.map(shippable_units, ctx.jobs) do |unit|
          provider = registry.fetch(unit.provider_name)
          unit_recs = provider.inspect(unit, ctx)
          if is_web
            unit_recs = unit_recs.map do |rec|
              File.file?(rec.path) ? rec.with_gzip_bytes(Providers::Helpers.gzip_file_size(rec.path)) : rec
            end
          end
          {unit.pipeline, unit_recs}
        end

        per_unit_records.each do |(unit_pipe, unit_records)|
          unit_records.each do |record|
            unless by_path.has_key?(record.path)
              by_path[record.path] = record
              pipe_by_path[File.expand_path(record.path)] = unit_pipe
            end
          end
        end

        if out_map = unit_pipelines_out
          pipe_by_path.each { |k, v| out_map[k] = v }
        end

        raw_records = by_path.values.sort_by!(&.logical_path)
        glbs_with_extracted = Set(String).new
        raw_records.each do |rec|
          if rec.category == "glb_extracted_texture"
            if parent = rec.meta["parent_glb"]?
              glbs_with_extracted << parent
            end
          end
        end

        records = raw_records.map do |rec|
          pck_bytes = estimate_pck_bytes(rec, ctx, vram_fmt, is_godot4, glbs_with_extracted)
          rec.with_pck_estimate_bytes(pck_bytes)
        end

        pipeline_groups = Hash(String, Array(Core::AssetRecord)).new { |hash, key| hash[key] = [] of Core::AssetRecord }
        records.each do |rec|
          pipeline_groups[rec.pipeline] << rec
        end

        by_pipeline = pipeline_groups.keys.sort!.map do |pipeline_name|
          group = pipeline_groups[pipeline_name]
          pipe_gzip = is_web ? group.sum { |rec| rec.gzip_bytes || 0_i64 } : nil
          ext_disk = group.sum { |rec| rec.category == "glb_extracted_texture" ? rec.disk_bytes : 0_i64 }
          ext_vram = group.sum { |rec| extracted_vram_bytes(rec) }
          pipe_pck = group.sum { |rec| rec.pck_estimate_bytes || rec.disk_bytes }

          PipelineSummary.new(
            pipeline: pipeline_name,
            provider: group[0].provider,
            asset_count: group.size,
            disk_bytes: group.sum(&.disk_bytes),
            vram_bytes: group.sum(&.vram_bytes),
            triangles: group.sum { |rec| rec.triangles || 0_i64 },
            draw_calls: group.sum { |rec| rec.draw_calls || 0 },
            audio_ram_bytes: group.sum { |rec| rec.audio_ram_bytes || 0_i64 },
            audio_duration_sec: group.sum { |rec| rec.duration_sec || 0.0 }.round(4),
            gzip_bytes: pipe_gzip,
            extracted_texture_disk_bytes: ext_disk,
            extracted_texture_vram_bytes: ext_vram,
            estimated_pck_bytes: pipe_pck
          )
        end

        total_gzip = is_web ? records.sum { |rec| rec.gzip_bytes || 0_i64 } : nil
        total_ext_disk = records.sum { |rec| rec.category == "glb_extracted_texture" ? rec.disk_bytes : 0_i64 }
        total_ext_vram = records.sum { |rec| extracted_vram_bytes(rec) }
        total_pck = records.sum { |rec| rec.pck_estimate_bytes || rec.disk_bytes }

        InventorySnapshot.new(
          profile: ctx.profile,
          target: ctx.manifest.target,
          vram_format: vram_fmt_str,
          generated_at: Time.utc.to_rfc3339,
          total_assets: records.size,
          total_disk_bytes: records.sum(&.disk_bytes),
          total_vram_bytes: records.sum(&.vram_bytes),
          total_triangles: records.sum { |rec| rec.triangles || 0_i64 },
          total_draw_calls: records.sum { |rec| rec.draw_calls || 0 },
          total_audio_ram_bytes: records.sum { |rec| rec.audio_ram_bytes || 0_i64 },
          total_audio_duration_sec: records.sum { |rec| rec.duration_sec || 0.0 }.round(4),
          total_gzip_bytes: total_gzip,
          extracted_texture_disk_bytes: total_ext_disk,
          extracted_texture_vram_bytes: total_ext_vram,
          estimated_pck_bytes: total_pck,
          by_pipeline: by_pipeline,
          assets: records
        )
      end

      private def self.extracted_vram_bytes(rec : Core::AssetRecord) : Int64
        return 0_i64 unless rec.category == "glb_extracted_texture"
        rec.meta["extracted_vram_bytes"]?.try(&.to_i64?) || 0_i64
      end

      private def self.estimate_pck_bytes(
        rec : Core::AssetRecord,
        ctx : Core::BuildContext,
        vram_fmt : Luster::VramFormat,
        is_godot4 : Bool,
        glbs_with_extracted : Set(String),
      ) : Int64
        return rec.disk_bytes unless is_godot4

        import_path = "#{rec.path}.import"
        parsed : Luster::Godot::ImportAuditor::ParsedImport? = nil
        if File.file?(import_path)
          content = File.read(import_path)
          imported_sum = sum_existing_godot_imported_files(content, ctx.res_root)
          return imported_sum if imported_sum
          parsed = Luster::Godot::ImportAuditor.parse(content)
        end

        case rec.category
        when "glb_extracted_texture", "texture", "skybox", "sprite", "atlas", "tileset"
          compress_mode = parsed.try(&.param("compress/mode"))
          default_compressed = rec.category.in?("glb_extracted_texture", "texture", "skybox")
          is_vram_compressed = compress_mode == "2" || (compress_mode.nil? && default_compressed)
          return rec.disk_bytes unless is_vram_compressed

          w = rec.width
          h = rec.height
          return rec.disk_bytes unless w && h && w > 0 && h > 0

          if limit = parsed.try(&.param("process/size_limit")).try(&.to_i?)
            if limit > 0 && Math.max(w, h) > limit
              if w >= h
                h = Math.max(1, ((h.to_f64 * limit.to_f64) / w.to_f64).round.to_i32)
                w = limit
              else
                w = Math.max(1, ((w.to_f64 * limit.to_f64) / h.to_f64).round.to_i32)
                h = limit
              end
            end
          end

          faces = rec.meta["face_count"]?.try(&.to_i?) || 1
          mips = parsed.try(&.param("mipmaps/generate")) != "false" ? nil : 1
          Luster::VramEstimate.from_dimensions(w, h, true, faces, mip_levels: mips).bytes_for(vram_fmt)
        when "audio"
          if File.extname(rec.path).downcase.in?(".wav", ".wave") && parsed.try(&.param("compress/mode")) == "2"
            Math.max(1_i64, (rec.audio_ram_bytes || rec.disk_bytes) // 4)
          else
            rec.disk_bytes
          end
        when "3d"
          if glbs_with_extracted.includes?(rec.logical_path)
            emb = rec.meta["embedded_image_bytes"]?.try(&.to_i64?) || 0_i64
            Math.max(0_i64, rec.disk_bytes - emb)
          else
            rec.disk_bytes
          end
        else
          rec.disk_bytes
        end
      rescue File::Error
        rec.disk_bytes
      end

      private def self.sum_existing_godot_imported_files(import_content : String, res_root : String) : Int64?
        refs = Set(String).new
        import_content.scan(IMPORTED_REF_REGEX) do |match|
          rel = match[1]
          next if rel.downcase.ends_with?(".md5")
          refs << rel
        end
        return if refs.empty?

        total = 0_i64
        found_any = false
        refs.each do |rel|
          full = File.expand_path(rel, res_root)
          if File.file?(full)
            total += File.size(full).to_i64
            found_any = true
          end
        end
        found_any ? total : nil
      end
    end
  end
end
