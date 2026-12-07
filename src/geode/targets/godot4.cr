require "facet"
require "json"
require "luster"

module Geode
  module Targets
    # Summary returned by `Targets::Godot4#enforce_imports`.
    struct GodotImportsOutcome
      include JSON::Serializable

      getter total_files : Int32
      getter modified_files : Int32
      getter compliant_files : Int32
      getter unknown_files : Int32
      getter unknown_paths : Array(String)
      getter orphans_found : Int32
      getter orphans_removed : Int32
      getter orphan_bytes_freed : Int64
      getter glb_textures_stale : Int32
      getter glb_textures_synced : Int32
      getter glb_texture_leftovers : Int32
      getter diagnostics : Array(Core::Diagnostic)
      getter? passed : Bool

      def initialize(
        @total_files : Int32 = 0,
        @modified_files : Int32 = 0,
        @compliant_files : Int32 = 0,
        @unknown_files : Int32 = 0,
        @unknown_paths : Array(String) = [] of String,
        @orphans_found : Int32 = 0,
        @orphans_removed : Int32 = 0,
        @orphan_bytes_freed : Int64 = 0_i64,
        @glb_textures_stale : Int32 = 0,
        @glb_textures_synced : Int32 = 0,
        @glb_texture_leftovers : Int32 = 0,
        @diagnostics : Array(Core::Diagnostic) = [] of Core::Diagnostic,
        @passed : Bool = true,
      )
      end
    end

    # Godot 4 target coordinating `.import` enforcement, orphan pruning, and semantic auditing.
    class Godot4 < Target
      SKIP_DIRS = Set{".git", ".godot", ".geode-cache", ".cache", "builds", "node_modules", ".shards"}

      def name : String
        "godot4"
      end

      def validate_project(ctx : Core::BuildContext) : Array(Core::Diagnostic)
        project_file = File.join(ctx.res_root, "project.godot")
        if File.file?(project_file)
          [] of Core::Diagnostic
        else
          [
            Core::Diagnostic.new(
              severity: Core::Severity::Warning,
              provider: "target.godot4",
              pipeline: "*",
              path: ctx.res_root,
              rule: "godot4.missing_project_file",
              message: "Godot project file not found at '#{project_file}'"
            ),
          ]
        end
      end

      def post_build(ctx : Core::BuildContext, cooked : Array(Core::Artifact)) : TargetBuildReport
        godot_cfg = ctx.manifest.godot
        do_imports = godot_cfg.try(&.enforce_imports_on_build) == true
        explicit_sync = godot_cfg.try(&.sync_glb_textures)
        do_sync = explicit_sync.nil? ? do_imports : (explicit_sync == true)

        if do_imports
          outcome = enforce_imports(
            ctx,
            check_only: false,
            dry_run: ctx.dry_run?,
            sync_glb_textures: do_sync
          )
          TargetBuildReport.new(
            imports_modified: outcome.modified_files,
            orphans_removed: outcome.orphans_removed,
            orphan_bytes_freed: outcome.orphan_bytes_freed,
            glb_textures_synced: outcome.glb_textures_synced,
            diagnostics: outcome.diagnostics
          )
        elsif do_sync
          return TargetBuildReport.new unless Dir.exists?(ctx.res_root)
          diagnostics = [] of Core::Diagnostic
          strict = ctx.strict? || godot_cfg.try(&.strict_imports) == true
          sync_report = run_glb_texture_sync(
            ctx.res_root,
            check_only: false,
            dry_run: ctx.dry_run?,
            strict: strict,
            diagnostics: diagnostics
          )
          TargetBuildReport.new(
            glb_textures_synced: sync_report.synced,
            diagnostics: diagnostics
          )
        else
          TargetBuildReport.new
        end
      end

      def audit(ctx : Core::BuildContext, strict : Bool) : Array(Core::Diagnostic)
        diags = validate_project(ctx)
        outcome = enforce_imports(ctx, check_only: true, dry_run: true, strict: strict)
        diags.concat(outcome.diagnostics)
        diags
      end

      # Enforces or audits Godot 4 `.import` files and `.godot/imported/` orphans under `ctx.res_root`.
      def enforce_imports(
        ctx : Core::BuildContext,
        check_only : Bool = false,
        dry_run : Bool = false,
        prune_orphans : Bool? = nil,
        strict : Bool? = nil,
        fail_unknown : Bool? = nil,
        sync_glb_textures : Bool? = nil,
      ) : GodotImportsOutcome
        godot_cfg = ctx.manifest.godot
        effective_strict = strict.nil? ? (ctx.strict? || godot_cfg.try(&.strict_imports) == true) : strict
        effective_fail_unknown = fail_unknown.nil? ? (godot_cfg.try(&.fail_unknown_imports) == true) : fail_unknown
        effective_sync = sync_glb_textures.nil? ? (godot_cfg.try(&.sync_glb_textures) != false) : sync_glb_textures
        forbid_orphans = ctx.manifest.budgets.try(&.forbid_orphan_imports) == true
        effective_prune = if prune_orphans.nil?
                            (godot_cfg.try(&.prune_orphans) == true) || (check_only && forbid_orphans)
                          else
                            prune_orphans
                          end

        diagnostics = [] of Core::Diagnostic

        unless Dir.exists?(ctx.res_root)
          diagnostics << Core::Diagnostic.new(
            severity: Core::Severity::Warning,
            provider: "target.godot4",
            pipeline: "*",
            path: ctx.res_root,
            rule: "godot4.missing_res_root",
            message: "Target res_root directory does not exist: #{ctx.res_root}"
          )
          passed = diagnostics.none?(&.error?) && (!effective_strict || diagnostics.none?(&.warning?))
          return GodotImportsOutcome.new(diagnostics: diagnostics, passed: passed)
        end

        sync_report = if effective_sync
                        run_glb_texture_sync(
                          ctx.res_root,
                          check_only: check_only,
                          dry_run: dry_run,
                          strict: effective_strict,
                          diagnostics: diagnostics
                        )
                      else
                        GlbTextureSyncReport.new
                      end

        cfg_path = resolve_import_config_path(ctx)
        opts = Facet::GodotImports::GodotImportOptions.new(
          config_path: cfg_path,
          dry_run: dry_run,
          check: check_only,
          fail_unknown: effective_fail_unknown,
          prune_orphans: effective_prune,
          project_root: ctx.res_root,
          jobs: ctx.jobs
        )

        report = Facet.godot_imports([ctx.res_root], opts)

        if check_only && report.modified_files > 0
          diagnostics << Core::Diagnostic.new(
            severity: Core::Severity::Error,
            provider: "target.godot4",
            pipeline: "*",
            path: ctx.res_root,
            rule: "godot4.import_noncompliant",
            message: "#{report.modified_files} Godot .import file(s) do not match configured import rules"
          )
        end

        if effective_fail_unknown && report.unknown_files > 0
          report.unknown_paths.each do |rel_path|
            diagnostics << Core::Diagnostic.new(
              severity: Core::Severity::Error,
              provider: "target.godot4",
              pipeline: "*",
              path: File.join(ctx.res_root, rel_path),
              rule: "godot4.import_unknown",
              message: "Godot .import file matches no rule: #{rel_path}"
            )
          end
        end

        if (check_only || dry_run) && (forbid_orphans || effective_prune) && report.orphans_found > 0
          diagnostics << Core::Diagnostic.new(
            severity: Core::Severity::Error,
            provider: "target.godot4",
            pipeline: "*",
            path: File.join(ctx.res_root, ".godot", "imported"),
            rule: "godot4.orphan_imported_files",
            message: "Found #{report.orphans_found} orphaned file(s) in .godot/imported/ (#{report.orphan_bytes_freed} bytes)"
          )
        end

        run_semantic_import_audit(ctx.res_root, effective_strict, diagnostics)

        passed = diagnostics.none?(&.error?) && (!effective_strict || diagnostics.none?(&.warning?))
        GodotImportsOutcome.new(
          total_files: report.total_files,
          modified_files: report.modified_files,
          compliant_files: report.compliant_files,
          unknown_files: report.unknown_files,
          unknown_paths: report.unknown_paths,
          orphans_found: report.orphans_found,
          orphans_removed: report.orphans_removed,
          orphan_bytes_freed: report.orphan_bytes_freed,
          glb_textures_stale: sync_report.stale,
          glb_textures_synced: sync_report.synced,
          glb_texture_leftovers: sync_report.cross_ext_leftovers.size,
          diagnostics: diagnostics,
          passed: passed
        )
      rescue ex : Facet::Error | Luster::Error
        raise ConfigError.new("Godot 4 import processing failed: #{ex.message}")
      end

      private def run_glb_texture_sync(
        res_root : String,
        check_only : Bool,
        dry_run : Bool,
        strict : Bool,
        diagnostics : Array(Core::Diagnostic),
      ) : GlbTextureSyncReport
        sync_report = Godot4GlbSync.sync(res_root, fix: !check_only, dry_run: dry_run)

        if check_only || dry_run
          sync_report.stale_paths.each do |stale_path|
            diagnostics << Core::Diagnostic.new(
              severity: Core::Severity::Error,
              provider: "target.godot4",
              pipeline: "*",
              path: stale_path,
              rule: "godot4.stale_glb_extracted_texture",
              message: "Extracted GLB texture does not match embedded GLB payload: #{stale_path}"
            )
          end
        end

        leftover_sev = strict ? Core::Severity::Error : Core::Severity::Warning
        sync_report.cross_ext_leftovers.each do |leftover_path|
          diagnostics << Core::Diagnostic.new(
            severity: leftover_sev,
            provider: "target.godot4",
            pipeline: "*",
            path: leftover_path,
            rule: "godot4.glb_extracted_leftover",
            message: "Older cross-extension extracted GLB texture leftover: #{leftover_path}"
          )
        end

        sync_report
      end

      private def resolve_import_config_path(ctx : Core::BuildContext) : String
        if cfg_path = ctx.manifest.godot.try(&.import_config)
          expanded = File.expand_path(cfg_path, ctx.base_dir)
          raise ConfigError.new("Godot import_config not found: #{expanded}") unless File.file?(expanded)
          return expanded
        end

        facet_cfg = if rules_cfg = ctx.manifest.godot.try(&.import_rules)
                      build_facet_import_config(rules_cfg)
                    else
                      Facet::GodotImports::GodotImportConfigFile.new(
                        defaults: Facet::GodotImports::GodotImportRule.new(
                          kind: "3d_auto",
                          compress_mode: 2,
                          mipmaps: true,
                          max_size: 2048
                        )
                      )
                    end

        generated_path = File.join(ctx.cache_dir, "godot_imports.generated.json")
        Providers::Helpers.ensure_dir(File.dirname(generated_path))
        File.write(generated_path, facet_cfg.to_pretty_json)
        generated_path
      end

      private def build_facet_import_config(
        rules_cfg : Manifest::GodotImportRulesConfig,
      ) : Facet::GodotImports::GodotImportConfigFile
        defaults = rules_cfg.defaults.try { |rule| map_import_rule(rule, default_kind: "3d_auto") }
        rules = rules_cfg.rules.try(&.map { |rule| map_import_rule(rule, default_kind: nil) })
        Facet::GodotImports::GodotImportConfigFile.new(
          defaults: defaults,
          rules: rules,
          exclude: rules_cfg.exclude,
          extensions: rules_cfg.extensions
        )
      end

      private def map_import_rule(
        entry : Manifest::GodotImportRuleEntry,
        default_kind : String?,
      ) : Facet::GodotImports::GodotImportRule
        mapped_kind = normalize_kind(entry.kind) || default_kind
        Facet::GodotImports::GodotImportRule.new(
          match: entry.match,
          kind: mapped_kind,
          compress_mode: entry.compress_mode,
          mipmaps: entry.mipmaps,
          normal_map: entry.normal_map,
          max_size: entry.max_size,
          orm_max_size: entry.orm_max_size,
          extra_params: entry.extra_params
        )
      end

      private def normalize_kind(kind : String?) : String?
        return unless kind
        case kind.strip.downcase
        when "normal", "3d_normal" then "3d_normal"
        when "orm", "color", "3d_color"
          "3d_color"
        when "ui", "2d", "2d_ui" then "2d_ui"
        when "auto", "3d_auto"   then "3d_auto"
        else                          kind
        end
      end

      private def run_semantic_import_audit(
        res_root : String,
        strict : Bool,
        diagnostics : Array(Core::Diagnostic),
      ) : Nil
        collect_res_images(res_root).each do |img_path|
          import_path = "#{img_path}.import"
          next unless File.file?(import_path)

          info = Luster.inspect_file(img_path)
          Luster::Godot::ImportAuditor.audit(img_path, info).each do |issue|
            sev = if strict && issue.severity.downcase == "warning"
                    Core::Severity::Error
                  else
                    Core::Severity.parse(issue.severity)
                  end
            diagnostics << Core::Diagnostic.new(
              severity: sev,
              provider: "target.godot4",
              pipeline: "*",
              path: issue.path,
              rule: issue.rule,
              message: issue.message
            )
          end
        end
      end

      private def collect_res_images(root : String) : Array(String)
        files = [] of String
        walk_res_images(root, files)
        files.sort!
        files
      end

      private def walk_res_images(dir : String, out_files : Array(String)) : Nil
        Dir.children(dir).sort!.each do |entry|
          next if entry.starts_with?('.') || SKIP_DIRS.includes?(entry)
          full = File.join(dir, entry)
          next if File.symlink?(full)
          if File.directory?(full)
            walk_res_images(full, out_files)
          elsif File.file?(full) && Luster::Format.from_extension?(full)
            out_files << full
          end
        end
      end
    end
  end
end
