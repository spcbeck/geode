require "json"

module Geode
  module Reporting
    # Optional CI regression thresholds evaluated by `Diff.compare`.
    struct DiffThresholds
      getter max_vram_delta : Int64?
      getter max_disk_delta : Int64?
      getter max_triangles_delta : Int64?
      getter max_draw_calls_delta : Int32?
      getter max_audio_ram_delta : Int64?
      getter? fail_on_added : Bool

      def initialize(
        @max_vram_delta : Int64? = nil,
        @max_disk_delta : Int64? = nil,
        @max_triangles_delta : Int64? = nil,
        @max_draw_calls_delta : Int32? = nil,
        @max_audio_ram_delta : Int64? = nil,
        @fail_on_added : Bool = false,
      )
      end
    end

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
      getter audio_ram_bytes_before : Int64? = nil
      getter audio_ram_bytes_after : Int64? = nil
      getter audio_ram_delta : Int64? = nil
      getter audio_duration_before : Float64? = nil
      getter audio_duration_after : Float64? = nil
      getter audio_duration_delta : Float64? = nil
      @[JSON::Field(emit_null: false)]
      getter gzip_bytes_before : Int64? = nil
      @[JSON::Field(emit_null: false)]
      getter gzip_bytes_after : Int64? = nil
      @[JSON::Field(emit_null: false)]
      getter gzip_delta : Int64? = nil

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
        @audio_ram_bytes_before : Int64? = nil,
        @audio_ram_bytes_after : Int64? = nil,
        @audio_ram_delta : Int64? = nil,
        @audio_duration_before : Float64? = nil,
        @audio_duration_after : Float64? = nil,
        @audio_duration_delta : Float64? = nil,
        @gzip_bytes_before : Int64? = nil,
        @gzip_bytes_after : Int64? = nil,
        @gzip_delta : Int64? = nil,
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
      getter audio_ram_bytes_before : Int64 = 0_i64
      getter audio_ram_bytes_after : Int64 = 0_i64
      getter audio_ram_delta : Int64 = 0_i64
      getter audio_duration_before : Float64 = 0.0
      getter audio_duration_after : Float64 = 0.0
      getter audio_duration_delta : Float64 = 0.0
      @[JSON::Field(emit_null: false)]
      getter gzip_bytes_before : Int64? = nil
      @[JSON::Field(emit_null: false)]
      getter gzip_bytes_after : Int64? = nil
      @[JSON::Field(emit_null: false)]
      getter gzip_delta : Int64? = nil
      getter extracted_texture_disk_before : Int64 = 0_i64
      getter extracted_texture_disk_after : Int64 = 0_i64
      getter extracted_texture_disk_delta : Int64 = 0_i64
      getter estimated_pck_before : Int64 = 0_i64
      getter estimated_pck_after : Int64 = 0_i64
      getter estimated_pck_delta : Int64 = 0_i64
      getter? passed : Bool = true
      getter violations : Array(Core::Diagnostic) = [] of Core::Diagnostic
      getter deltas : Array(AssetDelta)
      @[JSON::Field(emit_null: false)]
      getter visual : VisualDiffSummary? = nil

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
        @audio_ram_bytes_before : Int64 = 0_i64,
        @audio_ram_bytes_after : Int64 = 0_i64,
        @audio_ram_delta : Int64 = 0_i64,
        @audio_duration_before : Float64 = 0.0,
        @audio_duration_after : Float64 = 0.0,
        @audio_duration_delta : Float64 = 0.0,
        @gzip_bytes_before : Int64? = nil,
        @gzip_bytes_after : Int64? = nil,
        @gzip_delta : Int64? = nil,
        @extracted_texture_disk_before : Int64 = 0_i64,
        @extracted_texture_disk_after : Int64 = 0_i64,
        @extracted_texture_disk_delta : Int64 = 0_i64,
        @estimated_pck_before : Int64 = 0_i64,
        @estimated_pck_after : Int64 = 0_i64,
        @estimated_pck_delta : Int64 = 0_i64,
        @passed : Bool = true,
        @violations : Array(Core::Diagnostic) = [] of Core::Diagnostic,
        @visual : VisualDiffSummary? = nil,
      )
      end

      # Returns a copy of this report with perceptual visual diff results and regression violations attached.
      def with_visual(summary : VisualDiffSummary) : DiffReport
        combined = @violations.dup
        summary.items.each do |item|
          next if item.passed?
          combined << Core::Diagnostic.new(
            severity: Core::Severity::Error,
            provider: "geode.diff",
            pipeline: item.pipeline,
            path: item.name,
            rule: "diff.visual_regression",
            message: "#{item.name}: #{item.failures.join(", ")}"
          )
        end

        DiffReport.new(
          baseline_label: @baseline_label,
          total_assets_before: @total_assets_before,
          total_assets_after: @total_assets_after,
          added_count: @added_count,
          removed_count: @removed_count,
          changed_count: @changed_count,
          unchanged_count: @unchanged_count,
          disk_bytes_before: @disk_bytes_before,
          disk_bytes_after: @disk_bytes_after,
          disk_delta: @disk_delta,
          vram_bytes_before: @vram_bytes_before,
          vram_bytes_after: @vram_bytes_after,
          vram_delta: @vram_delta,
          triangles_before: @triangles_before,
          triangles_after: @triangles_after,
          triangles_delta: @triangles_delta,
          draw_calls_before: @draw_calls_before,
          draw_calls_after: @draw_calls_after,
          draw_calls_delta: @draw_calls_delta,
          deltas: @deltas,
          audio_ram_bytes_before: @audio_ram_bytes_before,
          audio_ram_bytes_after: @audio_ram_bytes_after,
          audio_ram_delta: @audio_ram_delta,
          audio_duration_before: @audio_duration_before,
          audio_duration_after: @audio_duration_after,
          audio_duration_delta: @audio_duration_delta,
          gzip_bytes_before: @gzip_bytes_before,
          gzip_bytes_after: @gzip_bytes_after,
          gzip_delta: @gzip_delta,
          extracted_texture_disk_before: @extracted_texture_disk_before,
          extracted_texture_disk_after: @extracted_texture_disk_after,
          extracted_texture_disk_delta: @extracted_texture_disk_delta,
          estimated_pck_before: @estimated_pck_before,
          estimated_pck_after: @estimated_pck_after,
          estimated_pck_delta: @estimated_pck_delta,
          passed: @passed && summary.passed?,
          violations: combined,
          visual: summary
        )
      end
    end

    # Computes per-asset and aggregate deltas between two inventory snapshots.
    module Diff
      def self.compare(
        baseline : InventorySnapshot,
        current : InventorySnapshot,
        baseline_label : String = "baseline",
        thresholds : DiffThresholds? = nil,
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
              draw_calls_delta: a.draw_calls,
              audio_ram_bytes_before: nil,
              audio_ram_bytes_after: a.audio_ram_bytes,
              audio_ram_delta: a.audio_ram_bytes,
              audio_duration_before: nil,
              audio_duration_after: a.duration_sec,
              audio_duration_delta: a.duration_sec,
              gzip_bytes_before: nil,
              gzip_bytes_after: a.gzip_bytes,
              gzip_delta: a.gzip_bytes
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
              draw_calls_delta: b.draw_calls.try { |calls| -calls },
              audio_ram_bytes_before: b.audio_ram_bytes,
              audio_ram_bytes_after: nil,
              audio_ram_delta: b.audio_ram_bytes.try { |bytes| -bytes },
              audio_duration_before: b.duration_sec,
              audio_duration_after: nil,
              audio_duration_delta: b.duration_sec.try { |dur| -dur },
              gzip_bytes_before: b.gzip_bytes,
              gzip_bytes_after: nil,
              gzip_delta: b.gzip_bytes.try { |gzip_sz| -gzip_sz }
            )
          elsif b && a
            d_delta = a.disk_bytes - b.disk_bytes
            v_delta = a.vram_bytes - b.vram_bytes
            t_delta = opt_diff_i64(b.triangles, a.triangles)
            dc_delta = opt_diff_i32(b.draw_calls, a.draw_calls)
            ar_delta = opt_diff_i64(b.audio_ram_bytes, a.audio_ram_bytes)
            ad_delta = opt_diff_f64(b.duration_sec, a.duration_sec)
            gz_delta = opt_diff_i64(b.gzip_bytes, a.gzip_bytes)

            is_changed = d_delta != 0 ||
                         v_delta != 0 ||
                         (t_delta && t_delta != 0) ||
                         (dc_delta && dc_delta != 0) ||
                         (ar_delta && ar_delta != 0) ||
                         (ad_delta && ad_delta.abs > 1e-6) ||
                         (gz_delta && gz_delta != 0)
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
                draw_calls_delta: dc_delta,
                audio_ram_bytes_before: b.audio_ram_bytes,
                audio_ram_bytes_after: a.audio_ram_bytes,
                audio_ram_delta: ar_delta,
                audio_duration_before: b.duration_sec,
                audio_duration_after: a.duration_sec,
                audio_duration_delta: ad_delta,
                gzip_bytes_before: b.gzip_bytes,
                gzip_bytes_after: a.gzip_bytes,
                gzip_delta: gz_delta
              )
            else
              unchanged += 1
            end
          end
        end

        disk_delta = current.total_disk_bytes - baseline.total_disk_bytes
        vram_delta = current.total_vram_bytes - baseline.total_vram_bytes
        tris_delta = current.total_triangles - baseline.total_triangles
        dc_delta = current.total_draw_calls - baseline.total_draw_calls
        audio_ram_delta = current.total_audio_ram_bytes - baseline.total_audio_ram_bytes
        audio_dur_delta = (current.total_audio_duration_sec - baseline.total_audio_duration_sec).round(4)
        gzip_delta = opt_diff_i64(baseline.total_gzip_bytes, current.total_gzip_bytes)
        ext_disk_delta = current.extracted_texture_disk_bytes - baseline.extracted_texture_disk_bytes
        pck_delta = current.estimated_pck_bytes - baseline.estimated_pck_bytes

        violations = evaluate_thresholds(
          thresholds: thresholds,
          baseline_label: baseline_label,
          added: added,
          disk_delta: disk_delta,
          vram_delta: vram_delta,
          tris_delta: tris_delta,
          dc_delta: dc_delta,
          audio_ram_delta: audio_ram_delta
        )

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
          disk_delta: disk_delta,
          vram_bytes_before: baseline.total_vram_bytes,
          vram_bytes_after: current.total_vram_bytes,
          vram_delta: vram_delta,
          triangles_before: baseline.total_triangles,
          triangles_after: current.total_triangles,
          triangles_delta: tris_delta,
          draw_calls_before: baseline.total_draw_calls,
          draw_calls_after: current.total_draw_calls,
          draw_calls_delta: dc_delta,
          audio_ram_bytes_before: baseline.total_audio_ram_bytes,
          audio_ram_bytes_after: current.total_audio_ram_bytes,
          audio_ram_delta: audio_ram_delta,
          audio_duration_before: baseline.total_audio_duration_sec,
          audio_duration_after: current.total_audio_duration_sec,
          audio_duration_delta: audio_dur_delta,
          gzip_bytes_before: baseline.total_gzip_bytes,
          gzip_bytes_after: current.total_gzip_bytes,
          gzip_delta: gzip_delta,
          extracted_texture_disk_before: baseline.extracted_texture_disk_bytes,
          extracted_texture_disk_after: current.extracted_texture_disk_bytes,
          extracted_texture_disk_delta: ext_disk_delta,
          estimated_pck_before: baseline.estimated_pck_bytes,
          estimated_pck_after: current.estimated_pck_bytes,
          estimated_pck_delta: pck_delta,
          passed: violations.empty?,
          violations: violations,
          deltas: deltas
        )
      end

      private def self.evaluate_thresholds(
        thresholds : DiffThresholds?,
        baseline_label : String,
        added : Int32,
        disk_delta : Int64,
        vram_delta : Int64,
        tris_delta : Int64,
        dc_delta : Int32,
        audio_ram_delta : Int64,
      ) : Array(Core::Diagnostic)
        violations = [] of Core::Diagnostic
        return violations unless th = thresholds

        if (max_vram = th.max_vram_delta) && vram_delta > max_vram
          violations << Core::Diagnostic.new(
            severity: Core::Severity::Error,
            provider: "geode.diff",
            pipeline: "*",
            path: baseline_label,
            rule: "diff.max_vram_delta",
            message: "VRAM delta (#{Formatters.format_signed_bytes(vram_delta)}) exceeds limit #{Formatters.format_signed_bytes(max_vram)}"
          )
        end

        if (max_disk = th.max_disk_delta) && disk_delta > max_disk
          violations << Core::Diagnostic.new(
            severity: Core::Severity::Error,
            provider: "geode.diff",
            pipeline: "*",
            path: baseline_label,
            rule: "diff.max_disk_delta",
            message: "Disk delta (#{Formatters.format_signed_bytes(disk_delta)}) exceeds limit #{Formatters.format_signed_bytes(max_disk)}"
          )
        end

        if (max_tris = th.max_triangles_delta) && tris_delta > max_tris
          violations << Core::Diagnostic.new(
            severity: Core::Severity::Error,
            provider: "geode.diff",
            pipeline: "*",
            path: baseline_label,
            rule: "diff.max_triangles_delta",
            message: "Triangle delta (+#{tris_delta}) exceeds limit +#{max_tris}"
          )
        end

        if (max_dc = th.max_draw_calls_delta) && dc_delta > max_dc
          violations << Core::Diagnostic.new(
            severity: Core::Severity::Error,
            provider: "geode.diff",
            pipeline: "*",
            path: baseline_label,
            rule: "diff.max_draw_calls_delta",
            message: "Draw call delta (+#{dc_delta}) exceeds limit +#{max_dc}"
          )
        end

        if (max_audio = th.max_audio_ram_delta) && audio_ram_delta > max_audio
          violations << Core::Diagnostic.new(
            severity: Core::Severity::Error,
            provider: "geode.diff",
            pipeline: "*",
            path: baseline_label,
            rule: "diff.max_audio_ram_delta",
            message: "Audio RAM delta (#{Formatters.format_signed_bytes(audio_ram_delta)}) exceeds limit #{Formatters.format_signed_bytes(max_audio)}"
          )
        end

        if th.fail_on_added? && added > 0
          violations << Core::Diagnostic.new(
            severity: Core::Severity::Error,
            provider: "geode.diff",
            pipeline: "*",
            path: baseline_label,
            rule: "diff.added_assets",
            message: "Added #{added} new asset(s) while --fail-on-added is enabled"
          )
        end

        violations
      end

      private def self.opt_diff_i64(before : Int64?, after : Int64?) : Int64?
        return unless before || after
        (after || 0_i64) - (before || 0_i64)
      end

      private def self.opt_diff_i32(before : Int32?, after : Int32?) : Int32?
        return unless before || after
        (after || 0) - (before || 0)
      end

      private def self.opt_diff_f64(before : Float64?, after : Float64?) : Float64?
        return unless before || after
        ((after || 0.0) - (before || 0.0)).round(4)
      end
    end
  end
end
