require "chime"
require "facet"
require "json"

module Geode
  module Reporting
    # Unified budget, duplicate, and target hygiene report returned by `Checker.run`.
    struct CheckReport
      include JSON::Serializable

      getter? passed : Bool
      getter profile : String?
      getter target : String
      getter vram_format : String
      getter units_checked : Int32
      getter assets_inspected : Int32
      getter total_disk_bytes : Int64
      getter total_vram_bytes : Int64
      getter total_audio_ram_bytes : Int64 = 0_i64
      getter total_audio_duration_sec : Float64 = 0.0
      getter duplicate_image_groups : Int32
      getter duplicate_mesh_groups : Int32
      getter duplicate_audio_groups : Int32
      getter error_count : Int32
      getter warning_count : Int32
      getter diagnostics : Array(Core::Diagnostic)
      getter duration_ms : Float64

      def initialize(
        @passed : Bool,
        @profile : String?,
        @target : String,
        @vram_format : String,
        @units_checked : Int32,
        @assets_inspected : Int32,
        @total_disk_bytes : Int64,
        @total_vram_bytes : Int64,
        @duplicate_image_groups : Int32,
        @duplicate_mesh_groups : Int32,
        @error_count : Int32,
        @warning_count : Int32,
        @diagnostics : Array(Core::Diagnostic),
        @duration_ms : Float64,
        @duplicate_audio_groups : Int32 = 0,
        @total_audio_ram_bytes : Int64 = 0_i64,
        @total_audio_duration_sec : Float64 = 0.0,
      )
      end
    end

    # Runs per-unit provider checks, aggregate VRAM/disk budgets, duplicate detection, and target audits.
    module Checker
      def self.run(
        plan : Engine::BuildPlan,
        ctx : Core::BuildContext,
        registry : Providers::Registry,
        target : Target,
        min_dup_bytes : Int64 = 1024_i64,
      ) : CheckReport
        started = Time.instant
        diagnostics = Manifest::Loader.audit(ctx.manifest, registry, ctx.manifest_path)

        units = plan.all_units
        per_unit_diags = Engine::Parallel.map(units, ctx.jobs) do |unit|
          provider = registry.fetch(unit.provider_name)
          provider.check(unit, ctx)
        end
        per_unit_diags.each { |unit_diags| diagnostics.concat(unit_diags) }

        snapshot = Inspector.run(plan, ctx, registry)
        dup_img_groups = 0
        dup_mesh_groups = 0
        dup_audio_groups = 0

        if budgets = ctx.manifest.budgets
          if max_vram_spec = budgets.max_total_vram
            limit = Core::Units.parse_bytes(max_vram_spec)
            if snapshot.total_vram_bytes > limit
              diagnostics << Core::Diagnostic.new(
                severity: Core::Severity::Error,
                provider: "geode.budget",
                pipeline: "*",
                path: ctx.res_root,
                rule: "budget.max_total_vram",
                message: "Total estimated #{snapshot.vram_format.upcase} VRAM (#{Formatters.format_bytes(snapshot.total_vram_bytes)}) exceeds budget #{Formatters.format_bytes(limit)}"
              )
            end
          end

          if max_disk_spec = budgets.max_total_disk
            limit = Core::Units.parse_bytes(max_disk_spec)
            if snapshot.total_disk_bytes > limit
              diagnostics << Core::Diagnostic.new(
                severity: Core::Severity::Error,
                provider: "geode.budget",
                pipeline: "*",
                path: ctx.res_root,
                rule: "budget.max_total_disk",
                message: "Total cooked disk size (#{Formatters.format_bytes(snapshot.total_disk_bytes)}) exceeds budget #{Formatters.format_bytes(limit)}"
              )
            end
          end

          if max_audio_ram_spec = budgets.max_total_audio_ram
            limit = Core::Units.parse_bytes(max_audio_ram_spec)
            if snapshot.total_audio_ram_bytes > limit
              diagnostics << Core::Diagnostic.new(
                severity: Core::Severity::Error,
                provider: "geode.budget",
                pipeline: "*",
                path: ctx.res_root,
                rule: "budget.max_total_audio_ram",
                message: "Total decoded audio PCM RAM (#{Formatters.format_bytes(snapshot.total_audio_ram_bytes)}) exceeds budget #{Formatters.format_bytes(limit)}"
              )
            end
          end

          if max_audio_dur_spec = budgets.max_total_audio_duration
            limit = max_audio_dur_spec.to_f64
            if snapshot.total_audio_duration_sec > limit
              diagnostics << Core::Diagnostic.new(
                severity: Core::Severity::Error,
                provider: "geode.budget",
                pipeline: "*",
                path: ctx.res_root,
                rule: "budget.max_total_audio_duration",
                message: "Total audio duration (#{snapshot.total_audio_duration_sec.round(2)}s) exceeds budget #{limit.round(2)}s"
              )
            end
          end

          if budgets.forbid_duplicates == true
            dup_img_groups, dup_mesh_groups, dup_audio_groups = check_duplicates(plan, snapshot, ctx, min_dup_bytes, diagnostics)
          end
        end

        diagnostics.concat(target.audit(ctx, ctx.strict?))
        diagnostics = deduplicate_diagnostics(diagnostics)

        error_count = diagnostics.count(&.error?)
        warning_count = diagnostics.count(&.warning?)
        passed = error_count == 0 && (!ctx.strict? || warning_count == 0)
        elapsed = (Time.instant - started).total_milliseconds

        CheckReport.new(
          passed: passed,
          profile: ctx.profile,
          target: target.name,
          vram_format: snapshot.vram_format,
          units_checked: units.size,
          assets_inspected: snapshot.total_assets,
          total_disk_bytes: snapshot.total_disk_bytes,
          total_vram_bytes: snapshot.total_vram_bytes,
          total_audio_ram_bytes: snapshot.total_audio_ram_bytes,
          total_audio_duration_sec: snapshot.total_audio_duration_sec,
          duplicate_image_groups: dup_img_groups,
          duplicate_mesh_groups: dup_mesh_groups,
          duplicate_audio_groups: dup_audio_groups,
          error_count: error_count,
          warning_count: warning_count,
          diagnostics: diagnostics,
          duration_ms: elapsed
        )
      end

      private def self.deduplicate_diagnostics(diagnostics : Array(Core::Diagnostic)) : Array(Core::Diagnostic)
        deduped = [] of Core::Diagnostic
        index_by_key = {} of {String, String, String} => Int32

        diagnostics.each do |diag|
          key = {diag.rule, File.expand_path(diag.path), diag.message}
          if existing_idx = index_by_key[key]?
            existing = deduped[existing_idx]
            if diag.error? && existing.warning?
              deduped[existing_idx] = Core::Diagnostic.new(
                severity: Core::Severity::Error,
                provider: existing.provider,
                pipeline: existing.pipeline,
                path: existing.path,
                rule: existing.rule,
                message: existing.message
              )
            end
          else
            index_by_key[key] = deduped.size
            deduped << diag
          end
        end

        deduped
      end

      private def self.check_duplicates(
        plan : Engine::BuildPlan,
        snapshot : InventorySnapshot,
        ctx : Core::BuildContext,
        min_dup_bytes : Int64,
        diagnostics : Array(Core::Diagnostic),
      ) : {Int32, Int32, Int32}
        glb_paths = snapshot.assets
          .select { |rec| rec.category == "3d" && File.file?(rec.path) }
          .map(&.path)
          .uniq!

        tex_dirs = plan.all_units
          .select do |unit|
            (unit.provider_name.in?("luster.pbr", "luster.sky", "strata.sprite", "strata.atlas") ||
              (unit.provider_name == "exec" && unit.pipeline.option_string("category").in?("texture", "sprite"))) &&
              Dir.exists?(unit.output_dir)
          end
          .map(&.output_dir)
          .uniq!

        dup_img_groups = 0
        dup_mesh_groups = 0

        unless glb_paths.empty? && tex_dirs.empty?
          report = Facet.audit_dups(
            paths: glb_paths,
            min_bytes: min_dup_bytes,
            external_dirs: tex_dirs,
            jobs: ctx.jobs
          )

          report.image_groups.each do |grp|
            next if lod_sibling_only_group?(grp.occurrences.map(&.file))
            dup_img_groups += 1
            locs = grp.occurrences.map { |occ| ctx.logical_path(occ.file) }.uniq!.join(", ")
            diagnostics << Core::Diagnostic.new(
              severity: Core::Severity::Error,
              provider: "geode.budget",
              pipeline: "*",
              path: grp.occurrences.first.file,
              rule: "budget.duplicate_image",
              message: "Duplicate image (#{Formatters.format_bytes(grp.byte_size)}, #{grp.occurrences.size} copies, #{Formatters.format_bytes(grp.wasted_bytes)} wasted) across: #{locs}"
            )
          end

          report.mesh_groups.each do |grp|
            next if lod_sibling_only_group?(grp.occurrences.map(&.file))
            dup_mesh_groups += 1
            locs = grp.occurrences.map { |occ| ctx.logical_path(occ.file) }.uniq!.join(", ")
            diagnostics << Core::Diagnostic.new(
              severity: Core::Severity::Error,
              provider: "geode.budget",
              pipeline: "*",
              path: grp.occurrences.first.file,
              rule: "budget.duplicate_mesh",
              message: "Duplicate mesh primitive (#{Formatters.format_bytes(grp.byte_size)}, #{grp.occurrences.size} copies, #{Formatters.format_bytes(grp.wasted_bytes)} wasted) across: #{locs}"
            )
          end
        end

        dup_audio_groups = check_duplicate_audio(snapshot, ctx, min_dup_bytes, diagnostics)
        {dup_img_groups, dup_mesh_groups, dup_audio_groups}
      rescue ex : Facet::Error
        raise ProviderError.new("Duplicate audit failed: #{ex.message}")
      end

      private def self.lod_sibling_only_group?(files : Array(String)) : Bool
        canonical_keys = files.map { |file| canonical_dup_asset_key(file) }.uniq!
        canonical_keys.size <= 1
      end

      private def self.canonical_dup_asset_key(path : String) : String
        expanded = File.expand_path(path)
        ext = File.extname(expanded)
        return expanded unless ext.downcase.in?(".glb", ".gltf")
        dir = File.dirname(expanded)
        stem = File.basename(expanded, ext).sub(/_lod\d+\z/, "")
        File.join(dir, "#{stem}#{ext}")
      end

      private def self.check_duplicate_audio(
        snapshot : InventorySnapshot,
        ctx : Core::BuildContext,
        min_dup_bytes : Int64,
        diagnostics : Array(Core::Diagnostic),
      ) : Int32
        audio_paths = snapshot.assets
          .select do |rec|
            rec.category == "audio" &&
              File.file?(rec.path) &&
              rec.disk_bytes >= min_dup_bytes &&
              (File.extname(rec.path).downcase != ".mp3" || Chime::Codec::MP3.decode_supported?)
          end
          .map(&.path)
          .uniq!
        return 0 if audio_paths.size < 2

        dup_report = Chime::Deduplicator.run(
          audio_paths,
          mode: Chime::Deduplicator::Mode::Acoustic,
          min_bytes: min_dup_bytes,
          jobs: ctx.jobs
        )

        dup_report.groups.each do |grp|
          locs = grp.occurrences.map { |occ| ctx.logical_path(occ.path) }.sort!.join(", ")
          diagnostics << Core::Diagnostic.new(
            severity: Core::Severity::Error,
            provider: "geode.budget",
            pipeline: "*",
            path: grp.occurrences.first.path,
            rule: "budget.duplicate_audio",
            message: "Duplicate audio (#{grp.occurrences.size} copies, #{Formatters.format_bytes(grp.wasted_disk_bytes)} wasted) across: #{locs}"
          )
        end

        dup_report.duplicate_groups
      rescue ex : Chime::Error
        raise ProviderError.new("Duplicate audio audit failed: #{ex.message}")
      end
    end
  end
end
