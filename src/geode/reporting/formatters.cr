module Geode
  module Reporting
    # Human-readable terminal formatters for `inspect`, `check`, `diff`, and `imports`.
    module Formatters
      def self.format_bytes(bytes : Int64) : String
        abs = bytes.abs
        if abs >= 1024_i64 * 1024 * 1024
          "#{(bytes.to_f64 / (1024.0 * 1024.0 * 1024.0)).round(2)} GB"
        elsif abs >= 1024_i64 * 1024
          "#{(bytes.to_f64 / (1024.0 * 1024.0)).round(2)} MB"
        elsif abs >= 1024_i64
          "#{(bytes.to_f64 / 1024.0).round(2)} KB"
        else
          "#{bytes} B"
        end
      end

      def self.format_signed_bytes(delta : Int64) : String
        prefix = delta > 0 ? "+" : ""
        "#{prefix}#{format_bytes(delta)}"
      end

      def self.inspect_text(io : IO, snapshot : InventorySnapshot) : Nil
        io.puts "Geode inspect (#{snapshot.target}, profile=#{snapshot.profile || "default"})"
        io.puts "  assets:     #{snapshot.total_assets}"
        io.puts "  disk:       #{format_bytes(snapshot.total_disk_bytes)}"
        io.puts "  vram (#{snapshot.vram_format}): #{format_bytes(snapshot.total_vram_bytes)}"
        io.puts "  triangles:  #{snapshot.total_triangles}"
        io.puts "  draw calls: #{snapshot.total_draw_calls}"
        if snapshot.total_audio_ram_bytes > 0 || snapshot.total_audio_duration_sec > 0.0
          io.puts "  audio ram:  #{format_bytes(snapshot.total_audio_ram_bytes)} (#{snapshot.total_audio_duration_sec.round(2)}s)"
        end

        unless snapshot.by_pipeline.empty?
          io.puts "  pipelines:"
          snapshot.by_pipeline.each do |summary|
            io.puts "    - #{summary.pipeline} [#{summary.provider}]: #{summary.asset_count} asset(s), disk #{format_bytes(summary.disk_bytes)}, vram #{format_bytes(summary.vram_bytes)}, tris #{summary.triangles}, dc #{summary.draw_calls}"
          end
        end
      end

      def self.check_text(io : IO, report : CheckReport) : Nil
        status = report.passed? ? "PASSED" : "FAILED"
        io.puts "Geode check #{status} (#{report.target}, profile=#{report.profile || "default"})"
        io.puts "  units:      #{report.units_checked} | assets: #{report.assets_inspected}"
        audio_part = report.total_audio_ram_bytes > 0 ? " | audio ram: #{format_bytes(report.total_audio_ram_bytes)}" : ""
        io.puts "  disk:       #{format_bytes(report.total_disk_bytes)} | vram (#{report.vram_format}): #{format_bytes(report.total_vram_bytes)}#{audio_part}"
        io.puts "  issues:     #{report.error_count} error(s), #{report.warning_count} warning(s)"
        io.puts "  duration:   #{report.duration_ms.round(1)} ms"

        unless report.diagnostics.empty?
          report.diagnostics.each do |diag|
            io.puts "  [#{diag.severity}] #{diag.rule} (#{diag.path}): #{diag.message}"
          end
        end
      end

      def self.diff_text(io : IO, report : DiffReport) : Nil
        io.puts "Geode diff vs #{report.baseline_label}"
        io.puts "  assets:     #{report.total_assets_before} -> #{report.total_assets_after} (+#{report.added_count} / -#{report.removed_count} / ~#{report.changed_count})"
        io.puts "  disk:       #{format_bytes(report.disk_bytes_before)} -> #{format_bytes(report.disk_bytes_after)} (#{format_signed_bytes(report.disk_delta)})"
        io.puts "  vram:       #{format_bytes(report.vram_bytes_before)} -> #{format_bytes(report.vram_bytes_after)} (#{format_signed_bytes(report.vram_delta)})"
        io.puts "  triangles:  #{report.triangles_before} -> #{report.triangles_after} (#{report.triangles_delta >= 0 ? "+" : ""}#{report.triangles_delta})"
        io.puts "  draw calls: #{report.draw_calls_before} -> #{report.draw_calls_after} (#{report.draw_calls_delta >= 0 ? "+" : ""}#{report.draw_calls_delta})"
        if report.audio_ram_bytes_before > 0 || report.audio_ram_bytes_after > 0
          dur_sign = report.audio_duration_delta >= 0 ? "+" : ""
          io.puts "  audio ram:  #{format_bytes(report.audio_ram_bytes_before)} -> #{format_bytes(report.audio_ram_bytes_after)} (#{format_signed_bytes(report.audio_ram_delta)}, #{dur_sign}#{report.audio_duration_delta.round(2)}s)"
        end

        unless report.violations.empty?
          io.puts "  violations (#{report.violations.size}):"
          report.violations.each do |diag|
            io.puts "    [#{diag.severity}] #{diag.rule}: #{diag.message}"
          end
        end

        unless report.deltas.empty?
          io.puts "  changes:"
          report.deltas.each do |delta|
            io.puts "    [#{delta.status}] #{delta.logical_path}: disk #{format_signed_bytes(delta.disk_delta)}, vram #{format_signed_bytes(delta.vram_delta)}"
          end
        end
      end

      def self.imports_text(io : IO, outcome : Targets::GodotImportsOutcome, dry_run : Bool) : Nil
        mode = dry_run ? " (dry-run)" : ""
        status = outcome.passed? ? "PASSED" : "FAILED"
        io.puts "Geode imports #{status}#{mode}"
        io.puts "  files:     #{outcome.total_files} total (#{outcome.compliant_files} compliant, #{outcome.modified_files} modified, #{outcome.unknown_files} unknown)"
        io.puts "  orphans:   #{outcome.orphans_found} found, #{outcome.orphans_removed} removed (#{format_bytes(outcome.orphan_bytes_freed)})"
        if outcome.glb_textures_stale > 0 || outcome.glb_textures_synced > 0 || outcome.glb_texture_leftovers > 0
          io.puts "  glb tex:   #{outcome.glb_textures_stale} stale, #{outcome.glb_textures_synced} synced, #{outcome.glb_texture_leftovers} leftover(s)"
        end

        unless outcome.diagnostics.empty?
          outcome.diagnostics.each do |diag|
            io.puts "  [#{diag.severity}] #{diag.rule} (#{diag.path}): #{diag.message}"
          end
        end
      end
    end
  end
end
