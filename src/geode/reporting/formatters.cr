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
        if snapshot.extracted_texture_disk_bytes > 0 || snapshot.extracted_texture_vram_bytes > 0
          io.puts "  extracted:  #{format_bytes(snapshot.extracted_texture_disk_bytes)} disk, #{format_bytes(snapshot.extracted_texture_vram_bytes)} vram (#{snapshot.vram_format})"
        end
        if snapshot.estimated_pck_bytes > 0
          io.puts "  pck est:    #{format_bytes(snapshot.estimated_pck_bytes)}"
        end
        if total_gz = snapshot.total_gzip_bytes
          io.puts "  gzip:       #{format_bytes(total_gz)}"
        end
        io.puts "  vram (#{snapshot.vram_format}): #{format_bytes(snapshot.total_vram_bytes)}"
        io.puts "  triangles:  #{snapshot.total_triangles}"
        io.puts "  draw calls: #{snapshot.total_draw_calls}"
        if snapshot.total_audio_ram_bytes > 0 || snapshot.total_audio_duration_sec > 0.0
          io.puts "  audio ram:  #{format_bytes(snapshot.total_audio_ram_bytes)} (#{snapshot.total_audio_duration_sec.round(2)}s)"
        end

        unless snapshot.by_pipeline.empty?
          io.puts "  pipelines:"
          snapshot.by_pipeline.each do |summary|
            gz_part = if p_gzip = summary.gzip_bytes
                        ", gzip #{format_bytes(p_gzip)}"
                      else
                        ""
                      end
            io.puts "    - #{summary.pipeline} [#{summary.provider}]: #{summary.asset_count} asset(s), disk #{format_bytes(summary.disk_bytes)}#{gz_part}, vram #{format_bytes(summary.vram_bytes)}, tris #{summary.triangles}, dc #{summary.draw_calls}"
          end
        end
      end

      def self.check_text(io : IO, report : CheckReport) : Nil
        status = report.passed? ? "PASSED" : "FAILED"
        io.puts "Geode check #{status} (#{report.target}, profile=#{report.profile || "default"})"
        io.puts "  units:      #{report.units_checked} | assets: #{report.assets_inspected}"
        audio_part = report.total_audio_ram_bytes > 0 ? " | audio ram: #{format_bytes(report.total_audio_ram_bytes)}" : ""
        pck_part = report.estimated_pck_bytes > 0 ? " | pck est: #{format_bytes(report.estimated_pck_bytes)}" : ""
        io.puts "  disk:       #{format_bytes(report.total_disk_bytes)} | vram (#{report.vram_format}): #{format_bytes(report.total_vram_bytes)}#{pck_part}#{audio_part}"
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
        if report.extracted_texture_disk_before > 0 || report.extracted_texture_disk_after > 0
          io.puts "  extracted:  #{format_bytes(report.extracted_texture_disk_before)} -> #{format_bytes(report.extracted_texture_disk_after)} (#{format_signed_bytes(report.extracted_texture_disk_delta)})"
        end
        if report.estimated_pck_before > 0 || report.estimated_pck_after > 0
          io.puts "  pck est:    #{format_bytes(report.estimated_pck_before)} -> #{format_bytes(report.estimated_pck_after)} (#{format_signed_bytes(report.estimated_pck_delta)})"
        end
        if report.gzip_bytes_before || report.gzip_bytes_after
          gz_before = report.gzip_bytes_before || 0_i64
          gz_after = report.gzip_bytes_after || 0_i64
          gz_delta = report.gzip_delta || (gz_after - gz_before)
          io.puts "  gzip:       #{format_bytes(gz_before)} -> #{format_bytes(gz_after)} (#{format_signed_bytes(gz_delta)})"
        end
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

        if vis = report.visual
          io.puts "  visual:     #{vis.compared_count} compared (#{vis.identical_count} identical, #{vis.changed_count} changed, #{vis.failed_count} failed, #{vis.skipped_count} skipped)"
          if vis.atlas_sprites_compared > 0 || vis.atlas_sprites_added > 0 || vis.atlas_sprites_removed > 0
            io.puts "  atlas diff: #{vis.atlas_sprites_compared} sprite(s) compared (+#{vis.atlas_sprites_added} / -#{vis.atlas_sprites_removed})"
          end
          if vis.compared_count > 0
            io.puts "  quality:    min SSIM #{"%.4f" % vis.min_ssim}, min FG-SSIM #{"%.4f" % vis.min_fg_ssim}, min PSNR #{"%.2f" % vis.min_psnr_db} dB, max changed #{"%.2f" % vis.max_changed_percent}%"
          end
          if montage_path = vis.montage
            io.puts "  montage:    #{montage_path}"
          end
          unless vis.items.empty?
            io.puts "  visual changes:"
            vis.items.each do |item|
              badge = item.passed? ? "PASS" : "FAIL"
              heat_suffix = item.heatmap ? ", heatmap: #{item.heatmap}" : ""
              fail_suffix = item.failures.empty? ? "" : " (#{item.failures.join("; ")})"
              io.puts "    [#{badge}] #{item.name} (#{item.width}x#{item.height}): SSIM #{"%.4f" % item.ssim}, FG-SSIM #{"%.4f" % item.fg_ssim}, PSNR #{"%.2f" % item.psnr_db} dB, changed #{"%.2f" % item.changed_percent}%#{heat_suffix}#{fail_suffix}"
            end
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

      def self.unused_audit_text(io : IO, report : UnusedAuditReport, dry_run : Bool) : Nil
        mode = dry_run ? " (dry-run)" : ""
        status = report.passed? ? "PASSED" : "FAILED"
        io.puts "Geode audit-unused #{status}#{mode}"
        io.puts "  glbs scanned:    #{report.glbs_scanned}"
        io.puts "  files scanned:   #{report.reference_files_scanned}"
        io.puts "  unused assets:   #{report.unused_assets.size} (#{format_bytes(report.reclaimable_bytes)} reclaimable)"
        if report.pruned_files > 0
          io.puts "  pruned files:    #{report.pruned_files} (#{format_bytes(report.bytes_freed)} freed)"
        end

        report.unused_assets.each do |item|
          io.puts "  [unused] #{item.logical_path} (#{format_bytes(item.disk_bytes + item.imported_bytes)}, parent: #{item.parent_glb})"
        end
      end

      def self.doctor_text(io : IO, report : DoctorReport) : Nil
        status = report.passed? ? "PASSED" : "FAILED"
        io.puts "Geode doctor #{status} (geode #{report.geode_version}, crystal #{report.crystal_version})"
        io.puts "  execution_context: #{report.execution_context?} (default -j: #{report.default_jobs})"
        if mpath = report.manifest_path
          io.puts "  manifest:          #{mpath}"
        end
        shard_list = report.shards.keys.sort!.map { |name| "#{name}=#{report.shards[name]}" }.join(", ")
        io.puts "  shards:            #{shard_list}"
        io.puts "  checks:"
        report.checks.each do |chk|
          io.puts "    [#{chk.status.upcase}] #{chk.name}: #{chk.detail}"
          if hint = chk.hint
            io.puts "      hint: #{hint}"
          end
        end
      end

      def self.sync_text(
        io : IO,
        passed : Bool,
        build : Engine::BuildReport?,
        sync : Targets::GodotSyncReport,
        check : CheckReport?,
        duration_ms : Float64,
      ) : Nil
        status = passed ? "PASSED" : "FAILED"
        io.puts "Geode sync #{status} (#{duration_ms.round(1)} ms)"
        if br = build
          io.puts "  build:     #{br.cooked_units} cooked, #{br.cached_units} cached, #{br.failed_units} failed"
        end
        io.puts "  godot:     #{sync.godot_passes} pass(es) (#{sync.godot_bin})"
        io.puts "  imports:   #{sync.imports_seeded} seeded, #{sync.imports_modified} modified, #{sync.glb_textures_synced} glb tex synced"
        if sync.orphans_removed > 0
          io.puts "  orphans:   #{sync.orphans_removed} removed (#{format_bytes(sync.orphan_bytes_freed)})"
        end
        sync.diagnostics.each do |diag|
          io.puts "  [#{diag.severity}] #{diag.rule} (#{diag.path}): #{diag.message}"
        end
        if cr = check
          io.puts "  check:     #{cr.passed? ? "PASSED" : "FAILED"} (#{cr.error_count} error(s), #{cr.warning_count} warning(s))"
          cr.diagnostics.each do |diag|
            io.puts "  [#{diag.severity}] #{diag.rule} (#{diag.path}): #{diag.message}"
          end
        end
      end

      def self.ue5_sync_text(
        io : IO,
        passed : Bool,
        build : Engine::BuildReport?,
        sync : Targets::Unreal5SyncReport,
        check : CheckReport?,
        duration_ms : Float64,
      ) : Nil
        status = passed ? "PASSED" : "FAILED"
        mode = sync.emitted_script_only? ? " (script-only)" : ""
        io.puts "Geode UE5 sync #{status}#{mode} (#{duration_ms.round(1)} ms)"
        if br = build
          io.puts "  build:     #{br.cooked_units} cooked, #{br.cached_units} cached, #{br.failed_units} failed"
        end
        io.puts "  manifest:  #{sync.manifest_path}"
        io.puts "  script:    #{sync.script_path}"
        io.puts "  assets:    #{sync.assets_total} total (#{sync.assets_imported} imported, #{sync.assets_skipped} skipped)"
        sync.diagnostics.each do |diag|
          io.puts "  [#{diag.severity}] #{diag.rule} (#{diag.path}): #{diag.message}"
        end
        if cr = check
          io.puts "  check:     #{cr.passed? ? "PASSED" : "FAILED"} (#{cr.error_count} error(s), #{cr.warning_count} warning(s))"
          cr.diagnostics.each do |diag|
            io.puts "  [#{diag.severity}] #{diag.rule} (#{diag.path}): #{diag.message}"
          end
        end
      end
    end
  end
end
