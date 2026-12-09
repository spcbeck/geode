require "chime"
require "facet"
require "json"
require "luster"
require "strata"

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
                          diagnostics: diagnostics,
                          prune_leftovers: effective_prune
                        )
                      else
                        GlbTextureSyncReport.new
                      end

        cfg_path, in_memory_cfg = resolve_import_config(ctx)
        effective_cfg = in_memory_cfg || cfg_path.try { |path| Facet::GodotImports.load_config(path) }
        opts = Facet::GodotImports::GodotImportOptions.new(
          config_path: cfg_path,
          dry_run: dry_run,
          check: check_only,
          fail_unknown: effective_fail_unknown,
          prune_orphans: effective_prune,
          project_root: ctx.res_root,
          jobs: ctx.jobs,
          config: in_memory_cfg
        )

        report = Facet.godot_imports([ctx.res_root], opts)

        if check_only && report.modified_files > 0
          if report.modified_paths.empty?
            diagnostics << Core::Diagnostic.new(
              severity: Core::Severity::Error,
              provider: "target.godot4",
              pipeline: "*",
              path: ctx.res_root,
              rule: "godot4.import_noncompliant",
              message: "#{report.modified_files} Godot .import file(s) do not match configured import rules"
            )
          else
            report.modified_paths.each do |rel_path|
              diagnostics << Core::Diagnostic.new(
                severity: Core::Severity::Error,
                provider: "target.godot4",
                pipeline: "*",
                path: File.join(ctx.res_root, rel_path),
                rule: "godot4.import_noncompliant",
                message: "Godot .import file does not match configured import rules: #{rel_path}"
              )
            end
          end
        end

        if report.missing_asset_files > 0
          missing_sev = (check_only || effective_strict) ? Core::Severity::Error : Core::Severity::Warning
          report.missing_asset_paths.each do |rel_path|
            diagnostics << Core::Diagnostic.new(
              severity: missing_sev,
              provider: "target.godot4",
              pipeline: "*",
              path: File.join(ctx.res_root, rel_path),
              rule: "godot4.import_missing_asset",
              message: "Dangling Godot .import file has no backing asset: #{rel_path}"
            )
          end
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

        audio_import_paths = collect_audio_import_files(ctx.res_root, ctx, effective_cfg)
        audio_report = if audio_import_paths.empty?
                         Chime::Godot::ImportEnforcer::Report.new(
                           total_files: 0,
                           modified_files: 0,
                           compliant_files: 0,
                           missing_asset_files: 0,
                           modified_paths: [] of String,
                           missing_asset_paths: [] of String,
                           duration_ms: 0.0,
                           passed: true
                         )
                       else
                         Chime::Godot::ImportEnforcer.run(
                           audio_import_paths,
                           Chime::Godot::ImportEnforcer::Options.new(
                             dry_run: dry_run,
                             check: check_only,
                             jobs: ctx.jobs
                           )
                         )
                       end

        if check_only && audio_report.modified_files > 0
          audio_report.modified_paths.each do |imp_path|
            rel_path = Providers::Helpers.relative_posix(imp_path, ctx.res_root)
            diagnostics << Core::Diagnostic.new(
              severity: Core::Severity::Error,
              provider: "target.godot4",
              pipeline: "*",
              path: imp_path,
              rule: "godot4.import_noncompliant",
              message: "Godot audio .import file does not match configured import rules: #{rel_path}"
            )
          end
        end

        if audio_report.missing_asset_files > 0
          audio_missing_sev = (check_only || effective_strict) ? Core::Severity::Error : Core::Severity::Warning
          audio_report.missing_asset_paths.each do |imp_path|
            rel_path = Providers::Helpers.relative_posix(imp_path, ctx.res_root)
            diagnostics << Core::Diagnostic.new(
              severity: audio_missing_sev,
              provider: "target.godot4",
              pipeline: "*",
              path: imp_path,
              rule: "godot4.import_missing_asset",
              message: "Dangling Godot audio .import file has no backing asset: #{rel_path}"
            )
          end
        end

        run_semantic_import_audit(ctx, effective_strict, diagnostics, effective_cfg)

        passed = diagnostics.none?(&.error?) && (!effective_strict || diagnostics.none?(&.warning?))
        GodotImportsOutcome.new(
          total_files: report.total_files + audio_report.total_files,
          modified_files: report.modified_files + audio_report.modified_files,
          compliant_files: report.compliant_files + audio_report.compliant_files,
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
      rescue ex : Facet::Error | Luster::Error | Chime::Error | Strata::Error
        raise ConfigError.new("Godot 4 import processing failed: #{ex.message}")
      end

      private def run_glb_texture_sync(
        res_root : String,
        check_only : Bool,
        dry_run : Bool,
        strict : Bool,
        diagnostics : Array(Core::Diagnostic),
        prune_leftovers : Bool = false,
      ) : GlbTextureSyncReport
        sync_report = Godot4GlbSync.sync(
          res_root,
          fix: !check_only,
          dry_run: dry_run,
          prune_leftovers: prune_leftovers
        )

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

      private def resolve_import_config(ctx : Core::BuildContext) : {String?, Facet::GodotImports::GodotImportConfigFile?}
        auto_2d_rules = build_auto_2d_import_rules(ctx)

        if cfg_path = ctx.manifest.godot.try(&.import_config)
          expanded = File.expand_path(cfg_path, ctx.base_dir)
          raise ConfigError.new("Godot import_config not found: #{expanded}") unless File.file?(expanded)
          return {expanded, nil} if auto_2d_rules.empty?

          loaded = Facet::GodotImports.load_config(expanded)
          merged_rules = merge_auto_2d_rules(loaded.rules, loaded.exclude, auto_2d_rules)
          merged_cfg = Facet::GodotImports::GodotImportConfigFile.new(
            defaults: loaded.defaults,
            rules: merged_rules,
            exclude: loaded.exclude,
            extensions: loaded.extensions
          )
          return {nil, merged_cfg}
        end

        facet_cfg = if rules_cfg = ctx.manifest.godot.try(&.import_rules)
                      build_facet_import_config(rules_cfg, auto_2d_rules)
                    else
                      Facet::GodotImports::GodotImportConfigFile.new(
                        defaults: Facet::GodotImports::GodotImportRule.new(
                          kind: "3d_auto",
                          compress_mode: 2,
                          mipmaps: true,
                          max_size: 2048
                        ),
                        rules: auto_2d_rules.empty? ? nil : auto_2d_rules
                      )
                    end

        {nil, facet_cfg}
      end

      private def build_auto_2d_import_rules(ctx : Core::BuildContext) : Array(Facet::GodotImports::GodotImportRule)
        by_pattern = {} of String => Bool
        pattern_order = [] of String

        ctx.manifest.pipelines.each do |pipeline|
          next unless pipeline.provider.in?("strata.sprite", "strata.atlas", "strata.tileset", "strata.svg")
          next if pipeline.output.starts_with?("cache://")
          out_abs = File.expand_path(ctx.resolve_output(pipeline.output))
          rel = Providers::Helpers.relative_posix(out_abs, ctx.res_root)
          next if rel.starts_with?("..")

          pattern = rel.empty? ? "/**/*.import" : "/#{rel.strip('/')}/**/*.import"
          premult = pipeline.option_bool("premultiply_alpha") == true
          if by_pattern.has_key?(pattern)
            by_pattern[pattern] = by_pattern[pattern] || premult
          else
            by_pattern[pattern] = premult
            pattern_order << pattern
          end
        end

        pattern_order.map do |pattern|
          extra_params = {
            "detect_3d/compress_to"    => "0",
            "process/fix_alpha_border" => "true",
          }
          if by_pattern[pattern]
            extra_params["process/premult_alpha"] = "true"
          end

          Facet::GodotImports::GodotImportRule.new(
            match: pattern,
            kind: "2d_ui",
            compress_mode: 0,
            mipmaps: false,
            normal_map: 0,
            extra_params: extra_params
          )
        end
      end

      private def merge_auto_2d_rules(
        user_rules : Array(Facet::GodotImports::GodotImportRule)?,
        excludes : Array(String)?,
        auto_2d_rules : Array(Facet::GodotImports::GodotImportRule),
      ) : Array(Facet::GodotImports::GodotImportRule)?
        return user_rules if auto_2d_rules.empty?

        ignored_or_excluded_patterns = Set(String).new
        (excludes || [] of String).each { |pat| ignored_or_excluded_patterns << pat }
        (user_rules || [] of Facet::GodotImports::GodotImportRule).each do |rule|
          if normalize_kind(rule.kind) == "ignore"
            if pat = rule.match
              ignored_or_excluded_patterns << pat
            end
          end
        end

        filtered_auto = auto_2d_rules.reject do |auto_rule|
          pat = auto_rule.match || ""
          probe = pat.sub("/**/*.import", "/__probe.png.import")
          ignored_or_excluded_patterns.any? { |ignore_pat| ignore_pat == pat || Facet::Glob.match?(ignore_pat, probe) }
        end

        return user_rules if filtered_auto.empty?
        if user_rules
          user_rules + filtered_auto
        else
          filtered_auto
        end
      end

      private def build_facet_import_config(
        rules_cfg : Manifest::GodotImportRulesConfig,
        auto_2d_rules : Array(Facet::GodotImports::GodotImportRule) = [] of Facet::GodotImports::GodotImportRule,
      ) : Facet::GodotImports::GodotImportConfigFile
        defaults = rules_cfg.defaults.try { |rule| map_import_rule(rule, default_kind: "3d_auto") }
        user_rules = rules_cfg.rules.try(&.map { |rule| map_import_rule(rule, default_kind: nil) })
        combined_rules = merge_auto_2d_rules(user_rules, rules_cfg.exclude, auto_2d_rules)
        Facet::GodotImports::GodotImportConfigFile.new(
          defaults: defaults,
          rules: combined_rules,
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
        when "orm", "3d_orm"       then "3d_orm"
        when "color", "3d_color"   then "3d_color"
        when "ui", "2d", "2d_ui"   then "2d_ui"
        when "auto", "3d_auto"     then "3d_auto"
        when "ignore"              then "ignore"
        else                            kind
        end
      end

      private def run_semantic_import_audit(
        ctx : Core::BuildContext,
        strict : Bool,
        diagnostics : Array(Core::Diagnostic),
        import_cfg : Facet::GodotImports::GodotImportConfigFile? = nil,
      ) : Nil
        strata_outputs = ctx.manifest.pipelines.compact_map do |pipeline|
          next unless pipeline.provider.in?("strata.sprite", "strata.atlas", "strata.tileset", "strata.svg")
          next if pipeline.output.starts_with?("cache://")
          {
            File.expand_path(ctx.resolve_output(pipeline.output)),
            pipeline.budget_bool("require_lossless") == true,
            pipeline.provider.in?("strata.atlas", "strata.tileset"),
            pipeline.option_bool("premultiply_alpha") == true,
          }
        end

        images, audio_files = collect_res_media(ctx.res_root)

        images.each do |img_path|
          import_path = "#{img_path}.import"
          next unless File.file?(import_path)

          matched_strata = strata_outputs.select do |(out_dir, _, _, _)|
            img_path == out_dir || img_path.starts_with?(out_dir + File::SEPARATOR)
          end
          rule_kind = resolve_image_rule_kind(img_path, ctx, import_cfg)
          next if rule_kind.in?("excluded", "ignore")

          info = Luster.inspect_file(img_path)

          if !matched_strata.empty? || rule_kind == "2d_ui"
            req_lossless = matched_strata.any?(&.[1])
            is_atlas = matched_strata.any?(&.[2])
            expect_premult = matched_strata.any?(&.[3]) ? true : nil
            uses_transparency = if info.format.jpeg? || !info.has_alpha?
                                  false
                                else
                                  parsed_imp = Strata::Godot::ImportAuditor.parse(File.read(import_path))
                                  if parsed_imp.param("process/fix_alpha_border") == "false"
                                    img = Luster.read(img_path, color_space: Luster::ColorSpace::SRGB)
                                    Strata::Transforms::Trim.analyze(
                                      img,
                                      file_size: info.file_size,
                                      has_alpha_channel: info.has_alpha?
                                    ).uses_transparency?
                                  else
                                    info.has_alpha?
                                  end
                                end

            Strata::Godot::ImportAuditor.audit(
              img_path,
              uses_transparency,
              require_lossless: req_lossless,
              width: info.width,
              height: info.height,
              is_atlas: is_atlas,
              expect_premultiplied: expect_premult
            ).each do |issue|
              append_audit_issue(diagnostics, issue.path, issue.rule, issue.severity.label, issue.message, strict)
            end
          else
            Luster::Godot::ImportAuditor.audit(img_path, info).each do |issue|
              append_audit_issue(diagnostics, issue.path, issue.rule, issue.severity.label, issue.message, strict)
            end
          end
        end

        audio_files.each do |audio_path|
          import_path = "#{audio_path}.import"
          next unless File.file?(import_path)
          next if resolve_image_rule_kind(audio_path, ctx, import_cfg).in?("excluded", "ignore")

          info = Chime.inspect_file(audio_path)
          Chime::Godot::ImportAuditor.audit(audio_path, info).each do |issue|
            append_audit_issue(diagnostics, issue.path, issue.rule, issue.severity.label, issue.message, strict)
          end
        end
      end

      private def collect_audio_import_files(
        root : String,
        ctx : Core::BuildContext,
        import_cfg : Facet::GodotImports::GodotImportConfigFile?,
      ) : Array(String)
        collected = [] of String
        walk_audio_imports(root, collected)
        collected.reject! do |imp_path|
          asset_path = imp_path.rchop(".import")
          resolve_image_rule_kind(asset_path, ctx, import_cfg).in?("excluded", "ignore")
        end
        collected.sort!
      end

      private def walk_audio_imports(dir : String, out_imports : Array(String)) : Nil
        Dir.children(dir).sort!.each do |entry|
          next if entry.starts_with?('.') || SKIP_DIRS.includes?(entry)
          full = File.join(dir, entry)
          next if File.symlink?(full)
          if File.directory?(full)
            walk_audio_imports(full, out_imports)
          elsif File.file?(full)
            le = entry.downcase
            if Chime::Godot::ImportEnforcer::IMPORT_SUFFIXES.any? { |sfx| le.ends_with?(sfx) }
              out_imports << full
            end
          end
        end
      end

      private def append_audit_issue(
        diagnostics : Array(Core::Diagnostic),
        path : String,
        rule : String,
        severity : String,
        message : String,
        strict : Bool,
      ) : Nil
        sev = if strict && severity.downcase == "warning"
                Core::Severity::Error
              else
                Core::Severity.parse(severity)
              end
        diagnostics << Core::Diagnostic.new(
          severity: sev,
          provider: "target.godot4",
          pipeline: "*",
          path: path,
          rule: rule,
          message: message
        )
      end

      private def resolve_image_rule_kind(
        img_path : String,
        ctx : Core::BuildContext,
        import_cfg : Facet::GodotImports::GodotImportConfigFile?,
      ) : String?
        return unless import_cfg

        rel_no_slash = Providers::Helpers.relative_posix("#{img_path}.import", ctx.res_root)
        return if rel_no_slash.starts_with?("..")
        rel_posix = "/" + rel_no_slash.lstrip('/')

        if excludes = import_cfg.exclude
          return "excluded" if excludes.any? { |pat| Facet::Glob.match?(pat, rel_posix) }
        end

        resolved_kind = normalize_kind(import_cfg.defaults.try(&.kind))
        if rules = import_cfg.rules
          rules.each do |rule|
            if pat = rule.match
              if Facet::Glob.match?(pat, rel_posix)
                if k = normalize_kind(rule.kind)
                  resolved_kind = k
                end
              end
            end
          end
        end

        resolved_kind
      end

      private def collect_res_media(root : String) : {Array(String), Array(String)}
        images = [] of String
        audio_files = [] of String
        walk_res_media(root, images, audio_files)
        images.sort!
        audio_files.sort!
        {images, audio_files}
      end

      private def walk_res_media(dir : String, out_images : Array(String), out_audio : Array(String)) : Nil
        Dir.children(dir).sort!.each do |entry|
          next if entry.starts_with?('.') || SKIP_DIRS.includes?(entry)
          full = File.join(dir, entry)
          next if File.symlink?(full)
          if File.directory?(full)
            walk_res_media(full, out_images, out_audio)
          elsif File.file?(full)
            if Luster::Format.from_extension?(full)
              out_images << full
            elsif Chime::Format.from_extension?(full)
              out_audio << full
            end
          end
        end
      end
    end
  end
end
