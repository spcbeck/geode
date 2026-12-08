module Geode
  module Reporting
    # Collects and aggregates `Core::AssetRecord` telemetry across all cooked pipeline outputs.
    module Inspector
      def self.run(
        plan : Engine::BuildPlan,
        ctx : Core::BuildContext,
        registry : Providers::Registry,
      ) : InventorySnapshot
        by_path = {} of String => Core::AssetRecord

        per_unit_records = Engine::Parallel.map(plan.all_units, ctx.jobs) do |unit|
          provider = registry.fetch(unit.provider_name)
          provider.inspect(unit, ctx)
        end
        per_unit_records.each do |unit_records|
          unit_records.each do |record|
            by_path[record.path] ||= record
          end
        end

        records = by_path.values.sort_by!(&.logical_path)

        pipeline_groups = Hash(String, Array(Core::AssetRecord)).new { |hash, key| hash[key] = [] of Core::AssetRecord }
        records.each do |rec|
          pipeline_groups[rec.pipeline] << rec
        end

        by_pipeline = pipeline_groups.keys.sort!.map do |pipeline_name|
          group = pipeline_groups[pipeline_name]
          PipelineSummary.new(
            pipeline: pipeline_name,
            provider: group[0].provider,
            asset_count: group.size,
            disk_bytes: group.sum(&.disk_bytes),
            vram_bytes: group.sum(&.vram_bytes),
            triangles: group.sum { |rec| rec.triangles || 0_i64 },
            draw_calls: group.sum { |rec| rec.draw_calls || 0 },
            audio_ram_bytes: group.sum { |rec| rec.audio_ram_bytes || 0_i64 },
            audio_duration_sec: group.sum { |rec| rec.duration_sec || 0.0 }.round(4)
          )
        end

        vram_format = ctx.manifest.budgets.try(&.vram_format) || "bc7"

        InventorySnapshot.new(
          profile: ctx.profile,
          target: ctx.manifest.target,
          vram_format: vram_format,
          generated_at: Time.utc.to_rfc3339,
          total_assets: records.size,
          total_disk_bytes: records.sum(&.disk_bytes),
          total_vram_bytes: records.sum(&.vram_bytes),
          total_triangles: records.sum { |rec| rec.triangles || 0_i64 },
          total_draw_calls: records.sum { |rec| rec.draw_calls || 0 },
          total_audio_ram_bytes: records.sum { |rec| rec.audio_ram_bytes || 0_i64 },
          total_audio_duration_sec: records.sum { |rec| rec.duration_sec || 0.0 }.round(4),
          by_pipeline: by_pipeline,
          assets: records
        )
      end
    end
  end
end
