require "json"

module Geode
  module Reporting
    # Per-asset delta between a baseline `InventorySnapshot` and current cooked state.
    struct AssetDelta
      include JSON::Serializable

      getter logical_path : String
      getter status : String
      getter disk_bytes_before : Int64
      getter disk_bytes_after : Int64
      getter disk_delta : Int64
      getter vram_bytes_before : Int64
      getter vram_bytes_after : Int64
      getter vram_delta : Int64
      getter triangles_before : Int64?
      getter triangles_after : Int64?
      getter triangles_delta : Int64?
      getter draw_calls_before : Int32?
      getter draw_calls_after : Int32?
      getter draw_calls_delta : Int32?

      def initialize(
        @logical_path : String,
        @status : String,
        @disk_bytes_before : Int64,
        @disk_bytes_after : Int64,
        @disk_delta : Int64,
        @vram_bytes_before : Int64,
        @vram_bytes_after : Int64,
        @vram_delta : Int64,
        @triangles_before : Int64? = nil,
        @triangles_after : Int64? = nil,
        @triangles_delta : Int64? = nil,
        @draw_calls_before : Int32? = nil,
        @draw_calls_after : Int32? = nil,
        @draw_calls_delta : Int32? = nil,
      )
      end
    end

    # Aggregate regression diff between two `InventorySnapshot`s.
    struct DiffReport
      include JSON::Serializable

      getter baseline_label : String
      getter total_assets_before : Int32
      getter total_assets_after : Int32
      getter added_count : Int32
      getter removed_count : Int32
      getter changed_count : Int32
      getter unchanged_count : Int32
      getter disk_bytes_before : Int64
      getter disk_bytes_after : Int64
      getter disk_delta : Int64
      getter vram_bytes_before : Int64
      getter vram_bytes_after : Int64
      getter vram_delta : Int64
      getter triangles_before : Int64
      getter triangles_after : Int64
      getter triangles_delta : Int64
      getter draw_calls_before : Int32
      getter draw_calls_after : Int32
      getter draw_calls_delta : Int32
      getter deltas : Array(AssetDelta)

      def initialize(
        @baseline_label : String,
        @total_assets_before : Int32,
        @total_assets_after : Int32,
        @added_count : Int32,
        @removed_count : Int32,
        @changed_count : Int32,
        @unchanged_count : Int32,
        @disk_bytes_before : Int64,
        @disk_bytes_after : Int64,
        @disk_delta : Int64,
        @vram_bytes_before : Int64,
        @vram_bytes_after : Int64,
        @vram_delta : Int64,
        @triangles_before : Int64,
        @triangles_after : Int64,
        @triangles_delta : Int64,
        @draw_calls_before : Int32,
        @draw_calls_after : Int32,
        @draw_calls_delta : Int32,
        @deltas : Array(AssetDelta),
      )
      end
    end

    # Computes per-asset and aggregate deltas between two inventory snapshots.
    module Diff
      def self.compare(
        baseline : InventorySnapshot,
        current : InventorySnapshot,
        baseline_label : String = "baseline",
      ) : DiffReport
        before_map = {} of String => Core::AssetRecord
        baseline.assets.each { |rec| before_map[rec.logical_path] = rec }

        after_map = {} of String => Core::AssetRecord
        current.assets.each { |rec| after_map[rec.logical_path] = rec }

        all_paths = (before_map.keys + after_map.keys).uniq!.sort!

        added = 0
        removed = 0
        changed = 0
        unchanged = 0
        deltas = [] of AssetDelta

        all_paths.each do |lpath|
          b = before_map[lpath]?
          a = after_map[lpath]?

          if b.nil? && a
            added += 1
            deltas << AssetDelta.new(
              logical_path: lpath,
              status: "added",
              disk_bytes_before: 0_i64,
              disk_bytes_after: a.disk_bytes,
              disk_delta: a.disk_bytes,
              vram_bytes_before: 0_i64,
              vram_bytes_after: a.vram_bytes,
              vram_delta: a.vram_bytes,
              triangles_before: nil,
              triangles_after: a.triangles,
              triangles_delta: a.triangles,
              draw_calls_before: nil,
              draw_calls_after: a.draw_calls,
              draw_calls_delta: a.draw_calls
            )
          elsif b && a.nil?
            removed += 1
            deltas << AssetDelta.new(
              logical_path: lpath,
              status: "removed",
              disk_bytes_before: b.disk_bytes,
              disk_bytes_after: 0_i64,
              disk_delta: -b.disk_bytes,
              vram_bytes_before: b.vram_bytes,
              vram_bytes_after: 0_i64,
              vram_delta: -b.vram_bytes,
              triangles_before: b.triangles,
              triangles_after: nil,
              triangles_delta: b.triangles.try { |tris| -tris },
              draw_calls_before: b.draw_calls,
              draw_calls_after: nil,
              draw_calls_delta: b.draw_calls.try { |calls| -calls }
            )
          elsif b && a
            d_delta = a.disk_bytes - b.disk_bytes
            v_delta = a.vram_bytes - b.vram_bytes
            t_delta = opt_diff_i64(b.triangles, a.triangles)
            dc_delta = opt_diff_i32(b.draw_calls, a.draw_calls)

            is_changed = d_delta != 0 || v_delta != 0 || (t_delta && t_delta != 0) || (dc_delta && dc_delta != 0)
            if is_changed
              changed += 1
              deltas << AssetDelta.new(
                logical_path: lpath,
                status: "changed",
                disk_bytes_before: b.disk_bytes,
                disk_bytes_after: a.disk_bytes,
                disk_delta: d_delta,
                vram_bytes_before: b.vram_bytes,
                vram_bytes_after: a.vram_bytes,
                vram_delta: v_delta,
                triangles_before: b.triangles,
                triangles_after: a.triangles,
                triangles_delta: t_delta,
                draw_calls_before: b.draw_calls,
                draw_calls_after: a.draw_calls,
                draw_calls_delta: dc_delta
              )
            else
              unchanged += 1
            end
          end
        end

        DiffReport.new(
          baseline_label: baseline_label,
          total_assets_before: baseline.total_assets,
          total_assets_after: current.total_assets,
          added_count: added,
          removed_count: removed,
          changed_count: changed,
          unchanged_count: unchanged,
          disk_bytes_before: baseline.total_disk_bytes,
          disk_bytes_after: current.total_disk_bytes,
          disk_delta: current.total_disk_bytes - baseline.total_disk_bytes,
          vram_bytes_before: baseline.total_vram_bytes,
          vram_bytes_after: current.total_vram_bytes,
          vram_delta: current.total_vram_bytes - baseline.total_vram_bytes,
          triangles_before: baseline.total_triangles,
          triangles_after: current.total_triangles,
          triangles_delta: current.total_triangles - baseline.total_triangles,
          draw_calls_before: baseline.total_draw_calls,
          draw_calls_after: current.total_draw_calls,
          draw_calls_delta: current.total_draw_calls - baseline.total_draw_calls,
          deltas: deltas
        )
      end

      private def self.opt_diff_i64(before : Int64?, after : Int64?) : Int64?
        return unless before || after
        (after || 0_i64) - (before || 0_i64)
      end

      private def self.opt_diff_i32(before : Int32?, after : Int32?) : Int32?
        return unless before || after
        (after || 0) - (before || 0)
      end
    end
  end
end
