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
      getter duplicate_image_groups : Int32
      getter duplicate_mesh_groups : Int32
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
        diagnostics = [] of Core::Diagnostic

        units = plan.all_units
        units.each do |unit|
          provider = registry.fetch(unit.provider_name)
          diagnostics.concat(provider.check(unit, ctx))
        end

        snapshot = Inspector.run(plan, ctx, registry)
        dup_img_groups = 0
        dup_mesh_groups = 0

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

          if budgets.forbid_duplicates == true
            dup_img_groups, dup_mesh_groups = check_duplicates(plan, snapshot, ctx, min_dup_bytes, diagnostics)
          end
        end

        diagnostics.concat(target.audit(ctx, ctx.strict?))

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
          duplicate_image_groups: dup_img_groups,
          duplicate_mesh_groups: dup_mesh_groups,
          error_count: error_count,
          warning_count: warning_count,
          diagnostics: diagnostics,
          duration_ms: elapsed
        )
      end

      private def self.check_duplicates(
        plan : Engine::BuildPlan,
        snapshot : InventorySnapshot,
        ctx : Core::BuildContext,
        min_dup_bytes : Int64,
        diagnostics : Array(Core::Diagnostic),
      ) : {Int32, Int32}
        glb_paths = snapshot.assets
          .select { |rec| rec.category == "3d" && File.file?(rec.path) }
          .map(&.path)
          .uniq!

        tex_dirs = plan.all_units
          .select { |unit| unit.provider_name.in?("luster.pbr", "luster.sky") && Dir.exists?(unit.output_dir) }
          .map(&.output_dir)
          .uniq!

        return {0, 0} if glb_paths.empty? && tex_dirs.empty?

        report = Facet.audit_dups(
          paths: glb_paths,
          min_bytes: min_dup_bytes,
          external_dirs: tex_dirs,
          jobs: ctx.jobs
        )

        report.image_groups.each do |grp|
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

        {report.duplicate_image_groups, report.duplicate_mesh_groups}
      rescue ex : Facet::Error
        raise ProviderError.new("Duplicate audit failed: #{ex.message}")
      end
    end
  end
end
