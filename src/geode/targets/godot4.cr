require "chime"
require "facet"
require "json"
require "luster"
require "prism"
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
      getter glb_cache_hits : Int32 = 0
      getter glb_cache_misses : Int32 = 0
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
        @glb_cache_hits : Int32 = 0,
        @glb_cache_misses : Int32 = 0,
      )
      end
    end

    # Godot 4 target coordinating `.import` enforcement, orphan pruning, and semantic auditing.
    class Godot4 < Target
      SKIP_DIRS = Set{".git", ".godot", ".geode-cache", ".cache", "builds", "node_modules", ".shards"}

      private struct ScopedTargets
        getter glb_sync_paths : Array(String)
        getter facet_import_targets : Array(String)
        getter audio_import_paths : Array(String)
        getter images : Array(String)
        getter audio_files : Array(String)

        def initialize(
          @glb_sync_paths : Array(String),
          @facet_import_targets : Array(String),
          @audio_import_paths : Array(String),
          @images : Array(String),
          @audio_files : Array(String),
        )
        end
      end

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
        do_seed = godot_cfg.try(&.seed_imports) == true
        explicit_sync = godot_cfg.try(&.sync_glb_textures)
        do_sync = explicit_sync.nil? ? do_imports : (explicit_sync == true)
        scoped = if ctx.path_scoped?
                   cooked_res_paths(cooked, ctx)
                 else
                   scoped_paths_for_selected_pipelines(ctx)
                 end

        imports_seeded = 0
        imports_modified = 0
        orphans_removed = 0
        orphan_bytes_freed = 0_i64
        glb_textures_synced = 0
        diagnostics = [] of Core::Diagnostic

        if do_seed
          imports_seeded = seed_initial_imports(
            ctx,
            cooked: cooked,
            dry_run: ctx.dry_run?,
            scoped_paths: scoped
          )
        end

        if do_imports
          outcome = enforce_imports(
            ctx,
            check_only: false,
            dry_run: ctx.dry_run?,
            sync_glb_textures: do_sync,
            scoped_paths: scoped
          )
          imports_modified = outcome.modified_files
          orphans_removed = outcome.orphans_removed
          orphan_bytes_freed = outcome.orphan_bytes_freed
          glb_textures_synced = outcome.glb_textures_synced
          diagnostics.concat(outcome.diagnostics)
        elsif do_sync && Dir.exists?(ctx.res_root) && !(scoped && scoped.empty?)
          strict = ctx.strict? || godot_cfg.try(&.strict_imports) == true
          sync_report = run_glb_texture_sync(
            ctx.res_root,
            check_only: false,
            dry_run: ctx.dry_run?,
            strict: strict,
            diagnostics: diagnostics,
            paths: scoped,
            jobs: ctx.jobs,
            cache_dir: ctx.cache_dir
          )
          glb_textures_synced = sync_report.synced
        end

        shaders_baked, shader_bake_preset = run_bake_shaders(ctx, godot_cfg.try(&.bake_shaders), diagnostics)

        TargetBuildReport.new(
          imports_modified: imports_modified,
          orphans_removed: orphans_removed,
          orphan_bytes_freed: orphan_bytes_freed,
          glb_textures_synced: glb_textures_synced,
          diagnostics: diagnostics,
          shaders_baked: shaders_baked,
          shader_bake_preset: shader_bake_preset,
          imports_seeded: imports_seeded
        )
      end

      private def run_bake_shaders(
        ctx : Core::BuildContext,
        bake_cfg : Manifest::GodotBakeShadersConfig?,
        diagnostics : Array(Core::Diagnostic),
      ) : {Bool, String?}
        return {false, nil} if bake_cfg.nil? || bake_cfg.enabled != true || ctx.dry_run?

        strict_bake = ctx.strict? || (bake_cfg.strict == true)
        sev = strict_bake ? Core::Severity::Error : Core::Severity::Warning

        preset = bake_cfg.export_preset.try(&.strip)
        if preset.nil? || preset.empty?
          diagnostics << Core::Diagnostic.new(
            severity: sev,
            provider: "target.godot4",
            pipeline: "*",
            path: ctx.res_root,
            rule: "godot4.bake_shaders.missing_preset",
            message: "godot.bake_shaders is enabled without an export_preset name"
          )
          return {false, nil}
        end

        project_file = File.join(ctx.res_root, "project.godot")
        presets_file = File.join(ctx.res_root, "export_presets.cfg")
        unless File.file?(project_file) && File.file?(presets_file)
          diagnostics << Core::Diagnostic.new(
            severity: sev,
            provider: "target.godot4",
            pipeline: "*",
            path: presets_file,
            rule: "godot4.bake_shaders.missing_export_presets",
            message: "godot.bake_shaders requires both project.godot and export_presets.cfg in '#{ctx.res_root}'"
          )
          return {false, nil}
        end

        mode = (bake_cfg.mode || "pack").strip.downcase
        export_flag = case mode
                      when "pack"    then "--export-pack"
                      when "release" then "--export-release"
                      when "debug"   then "--export-debug"
                      else
                        raise ConfigError.new("Unsupported godot.bake_shaders.mode '#{mode}' (expected pack, release, or debug)")
                      end

        godot_bin = begin
          Prism::Shader::GodotValidator.resolve_godot_bin(bake_cfg.godot_bin)
        rescue ex : Prism::ValidationError
          diagnostics << Core::Diagnostic.new(
            severity: sev,
            provider: "target.godot4",
            pipeline: "*",
            path: ctx.res_root,
            rule: "godot4.bake_shaders.missing_godot",
            message: ex.message || "Godot binary not found"
          )
          return {false, nil}
        end

        unless godot_bin
          diagnostics << Core::Diagnostic.new(
            severity: sev,
            provider: "target.godot4",
            pipeline: "*",
            path: ctx.res_root,
            rule: "godot4.bake_shaders.missing_godot",
            message: "Godot executable not found for godot.bake_shaders (set godot.bake_shaders.godot_bin or GODOT_BIN)"
          )
          return {false, nil}
        end

        out_path = if raw_out = bake_cfg.output_path
                     File.expand_path(raw_out, ctx.res_root)
                   else
                     safe_preset = preset.gsub(/[^A-Za-z0-9._-]/, "_")
                     File.join(ctx.cache_dir, "shader_bake", "#{safe_preset}.pck")
                   end
        Providers::Helpers.ensure_dir(File.dirname(out_path))

        # Godot 4.5+ Shader Baker requires a rendering backend and is skipped under --headless.
        cmd_exe, cmd_args = if bake_cfg.use_xvfb == true
                              {"xvfb-run", ["--auto-servernum", godot_bin, "--path", ctx.res_root, export_flag, preset, out_path]}
                            else
                              {godot_bin, ["--path", ctx.res_root, export_flag, preset, out_path]}
                            end

        out_io = IO::Memory.new
        err_io = IO::Memory.new
        status = Process.run(cmd_exe, cmd_args, output: out_io, error: err_io)
        unless status.success?
          detail = (err_io.to_s + "\n" + out_io.to_s).strip
          detail = detail[0, 300] + "..." if detail.size > 300
          diagnostics << Core::Diagnostic.new(
            severity: sev,
            provider: "target.godot4",
            pipeline: "*",
            path: out_path,
            rule: "godot4.bake_shaders.failed",
            message: "Godot shader bake export failed (exit #{status.exit_code}): #{detail}"
          )
          return {false, nil}
        end

        {true, preset}
      end

      def audit(ctx : Core::BuildContext, strict : Bool) : Array(Core::Diagnostic)
        diags = validate_project(ctx)
        scoped = scoped_paths_for_selected_pipelines(ctx)
        outcome = enforce_imports(ctx, check_only: true, dry_run: true, strict: strict, scoped_paths: scoped)
        diags.concat(outcome.diagnostics)
        diags
      end

      def audit_for_plan(plan : Engine::BuildPlan, ctx : Core::BuildContext, strict : Bool) : Array(Core::Diagnostic)
        diags = validate_project(ctx)
        scoped = scoped_paths_for_plan(plan, ctx)
        outcome = enforce_imports(ctx, check_only: true, dry_run: true, strict: strict, scoped_paths: scoped)
        diags.concat(outcome.diagnostics)
        diags
      end

      # Resolves the Godot 4 executable path from CLI override, manifest config, `GODOT_BIN`, or `PATH`.
      def self.resolve_godot_bin(ctx : Core::BuildContext, override_bin : String? = nil) : String
        explicit = override_bin.try(&.strip)
        explicit = nil if explicit && explicit.empty?
        explicit ||= ctx.manifest.godot.try(&.godot_bin).try(&.strip)
        explicit = nil if explicit && explicit.empty?
        explicit ||= ctx.manifest.godot.try(&.bake_shaders).try(&.godot_bin).try(&.strip)
        explicit = nil if explicit && explicit.empty?

        if exp = explicit
          if found = Process.find_executable(exp)
            return found
          end
          expanded = File.expand_path(exp, ctx.base_dir)
          return expanded if File.file?(expanded)
          raise ConfigError.new("Godot binary not found at '#{exp}'")
        end

        if env_bin = ENV["GODOT_BIN"]?.try(&.strip)
          unless env_bin.empty?
            if found = Process.find_executable(env_bin)
              return found
            end
            return env_bin if File.file?(env_bin)
            raise ConfigError.new("GODOT_BIN points to missing executable: '#{env_bin}'")
          end
        end

        if found = Process.find_executable("godot") || Process.find_executable("godot4")
          return found
        end

        raise ConfigError.new("Godot executable not found on PATH (pass --godot-bin PATH, set godot.godot_bin in geode.yml, or set GODOT_BIN)")
      end

      # Generates initial valid `.import` sidecars for newly cooked images and audio files missing `.import`.
      def seed_initial_imports(
        ctx : Core::BuildContext,
        cooked : Array(Core::Artifact)? = nil,
        dry_run : Bool = false,
        scoped_paths : Array(String)? = nil,
      ) : Int32
        return 0 unless Dir.exists?(ctx.res_root)
        return 0 if scoped_paths && scoped_paths.empty?

        cfg_path, in_memory_cfg = resolve_import_config(ctx)
        effective_cfg = in_memory_cfg || cfg_path.try { |path| Facet::GodotImports.load_config(path) }

        allowed_img_exts = if exts = effective_cfg.try(&.extensions)
                             exts.map(&.downcase.rchop(".import")).to_set
                           else
                             Set{".png", ".webp", ".jpg", ".jpeg", ".tga"}
                           end

        candidate_files = collect_seed_candidates(ctx, cooked, scoped_paths)
        return 0 if candidate_files.empty?

        res_prefix = File.expand_path(ctx.res_root).rstrip('/') + "/"
        image_imports = [] of String
        audio_imports = [] of String
        seeded_count = 0

        candidate_files.each do |asset_path|
          expanded = File.expand_path(asset_path)
          next unless expanded.starts_with?(res_prefix)
          next unless File.file?(expanded)
          imp_path = "#{expanded}.import"
          next if File.file?(imp_path)

          rel_res = Providers::Helpers.relative_posix(expanded, ctx.res_root)
          next if rel_res.empty? || rel_res.starts_with?("..")
          next if resolve_image_rule_kind(expanded, ctx, effective_cfg).in?("excluded", "ignore")

          ext = File.extname(expanded).downcase
          if allowed_img_exts.includes?(ext)
            seeded_count += 1
            unless dry_run
              skeleton = <<-IMP
                [remap]

                importer="texture"
                type="CompressedTexture2D"

                [deps]

                source_file="res://#{rel_res}"

                [params]

                compress/mode=2
                compress/normal_map=0
                mipmaps/generate=true
                process/size_limit=0
                IMP
              Chime.write_atomic_text(imp_path, skeleton)
              image_imports << imp_path
            end
          elsif ext.in?(".ogg", ".oga", ".mp3", ".wav", ".wave")
            seeded_count += 1
            unless dry_run
              importer, stream_type = case ext
                                      when ".ogg", ".oga" then {"oggvorbisstr", "AudioStreamOggVorbis"}
                                      when ".mp3"         then {"mp3", "AudioStreamMP3"}
                                      else                     {"wav", "AudioStreamWAV"}
                                      end
              skeleton = <<-IMP
                [remap]

                importer="#{importer}"
                type="#{stream_type}"

                [deps]

                source_file="res://#{rel_res}"

                [params]

                IMP
              Chime.write_atomic_text(imp_path, skeleton)
              audio_imports << imp_path
            end
          end
        end

        unless dry_run
          unless image_imports.empty?
            opts = Facet::GodotImports::GodotImportOptions.new(
              config_path: cfg_path,
              dry_run: false,
              check: false,
              fail_unknown: false,
              prune_orphans: false,
              project_root: ctx.res_root,
              jobs: ctx.jobs,
              config: in_memory_cfg
            )
            Facet.godot_imports(image_imports, opts)
          end

          unless audio_imports.empty?
            audio_opts = build_audio_enforcer_options(ctx, dry_run: false, check_only: false)
            _rep, modified_set = run_audio_import_enforcer(audio_imports, ctx, audio_opts, dry_run: false, check_only: false)
            enforce_audio_loop_globs(audio_imports, ctx, check_only: false, dry_run: false, already_modified: modified_set)
          end
        end

        seeded_count
      rescue ex : Facet::Error | Luster::Error | Chime::Error | Strata::Error
        raise ConfigError.new("Godot 4 initial .import seeding failed: #{ex.message}")
      end

      # One-shot Godot import sync: seed initial `.import`s -> Godot import -> `geode imports` -> conditional Godot reimport.
      def sync_godot(
        ctx : Core::BuildContext,
        cooked : Array(Core::Artifact)? = nil,
        godot_bin_override : String? = nil,
        seed_imports : Bool? = nil,
        prune_orphans : Bool? = nil,
        strict : Bool? = nil,
        fail_unknown : Bool? = nil,
        sync_glb_textures : Bool? = nil,
        scoped_paths : Array(String)? = nil,
        dry_run : Bool = false,
      ) : GodotSyncReport
        started = Time.instant
        project_file = File.join(ctx.res_root, "project.godot")
        unless File.file?(project_file)
          raise ConfigError.new("Godot project file not found at '#{project_file}' (geode sync requires a valid Godot 4 project root)")
        end

        godot_bin = self.class.resolve_godot_bin(ctx, override_bin: godot_bin_override)
        godot_cfg = ctx.manifest.godot
        effective_seed = seed_imports.nil? ? (godot_cfg.try(&.seed_imports) != false) : seed_imports
        effective_strict = strict.nil? ? (ctx.strict? || godot_cfg.try(&.strict_imports) == true) : strict
        diagnostics = [] of Core::Diagnostic

        imports_seeded = if effective_seed
                           seed_initial_imports(ctx, cooked: cooked, dry_run: dry_run, scoped_paths: scoped_paths)
                         else
                           0
                         end

        godot_passes = 0
        unless dry_run
          godot_passes += 1
          ok, err_detail = run_godot_headless_import(godot_bin, ctx.res_root)
          unless ok
            diagnostics << Core::Diagnostic.new(
              severity: Core::Severity::Error,
              provider: "target.godot4",
              pipeline: "*",
              path: ctx.res_root,
              rule: "godot4.sync.godot_failed",
              message: "Godot headless import pass 1 failed: #{err_detail}"
            )
            elapsed = (Time.instant - started).total_milliseconds
            return GodotSyncReport.new(
              godot_bin: godot_bin,
              godot_passes: godot_passes,
              imports_seeded: imports_seeded,
              duration_ms: elapsed,
              diagnostics: diagnostics,
              passed: false
            )
          end
        end

        imports_outcome = enforce_imports(
          ctx,
          check_only: false,
          dry_run: dry_run,
          prune_orphans: prune_orphans,
          strict: effective_strict,
          fail_unknown: fail_unknown,
          sync_glb_textures: sync_glb_textures,
          scoped_paths: scoped_paths
        )
        diagnostics.concat(imports_outcome.diagnostics)

        needs_reimport = !dry_run && (imports_outcome.modified_files > 0 || imports_outcome.glb_textures_synced > 0)
        if needs_reimport
          godot_passes += 1
          ok, err_detail = run_godot_headless_import(godot_bin, ctx.res_root)
          unless ok
            diagnostics << Core::Diagnostic.new(
              severity: Core::Severity::Error,
              provider: "target.godot4",
              pipeline: "*",
              path: ctx.res_root,
              rule: "godot4.sync.godot_failed",
              message: "Godot headless reimport pass 2 failed: #{err_detail}"
            )
          end
        end

        passed = diagnostics.none?(&.error?) && (!effective_strict || diagnostics.none?(&.warning?))
        elapsed = (Time.instant - started).total_milliseconds

        GodotSyncReport.new(
          godot_bin: godot_bin,
          godot_passes: godot_passes,
          imports_seeded: imports_seeded,
          imports_modified: imports_outcome.modified_files,
          glb_textures_synced: imports_outcome.glb_textures_synced,
          orphans_removed: imports_outcome.orphans_removed,
          orphan_bytes_freed: imports_outcome.orphan_bytes_freed,
          duration_ms: elapsed,
          diagnostics: diagnostics,
          passed: passed
        )
      end

      def scoped_paths_for_plan(plan : Engine::BuildPlan, ctx : Core::BuildContext) : Array(String)?
        return scoped_paths_for_selected_pipelines(ctx) unless ctx.path_scoped?
        res_prefix = File.expand_path(ctx.res_root).rstrip('/') + "/"
        raw_paths = [] of String
        plan.all_units.each do |unit|
          next if unit.pipeline.staging?
          unit.expected_outputs.each do |outp|
            exp = File.expand_path(outp)
            raw_paths << exp if exp.starts_with?(res_prefix) && File.exists?(exp)
          end
          if out_meta = unit.meta["output_path"]?
            exp = File.expand_path(out_meta)
            raw_paths << exp if exp.starts_with?(res_prefix) && File.exists?(exp)
          end
        end
        prune_nested_paths(raw_paths)
      end

      # Returns output directory paths for pipelines selected by `ctx.only` (or `nil` when unscoped).
      def scoped_paths_for_selected_pipelines(ctx : Core::BuildContext) : Array(String)?
        only = ctx.only
        return unless only

        raw_dirs = [] of String
        ctx.manifest.pipelines.each do |pipeline|
          next unless only.includes?(pipeline.name)
          next if pipeline.staging?
          out_abs = File.expand_path(ctx.resolve_output(pipeline.output))
          raw_dirs << out_abs if File.exists?(out_abs)
        end

        prune_nested_paths(raw_dirs)
      end

      # Enforces or audits Godot 4 `.import` files and `.godot/imported/` orphans under `ctx.res_root`
      # or restricted to `scoped_paths` when provided.
      def enforce_imports(
        ctx : Core::BuildContext,
        check_only : Bool = false,
        dry_run : Bool = false,
        prune_orphans : Bool? = nil,
        strict : Bool? = nil,
        fail_unknown : Bool? = nil,
        sync_glb_textures : Bool? = nil,
        scoped_paths : Array(String)? = nil,
      ) : GodotImportsOutcome
        godot_cfg = ctx.manifest.godot
        effective_strict = strict.nil? ? (ctx.strict? || godot_cfg.try(&.strict_imports) == true) : strict
        effective_fail_unknown = fail_unknown.nil? ? (godot_cfg.try(&.fail_unknown_imports) == true) : fail_unknown
        effective_sync = sync_glb_textures.nil? ? (godot_cfg.try(&.sync_glb_textures) != false) : sync_glb_textures
        forbid_orphans = ctx.manifest.budgets.try(&.forbid_orphan_imports) == true
        is_scoped = !scoped_paths.nil?
        effective_prune = if prune_orphans.nil?
                            is_scoped ? false : ((godot_cfg.try(&.prune_orphans) == true) || (check_only && forbid_orphans))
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

        if scoped_paths && scoped_paths.empty?
          return GodotImportsOutcome.new(passed: true)
        end

        cfg_path, in_memory_cfg = resolve_import_config(ctx)
        effective_cfg = in_memory_cfg || cfg_path.try { |path| Facet::GodotImports.load_config(path) }

        scoped_targets = scoped_paths.try { |paths| expand_scoped_targets(paths, ctx, effective_cfg) }

        sync_report = if effective_sync
                        glb_paths = scoped_targets.try(&.glb_sync_paths)
                        if glb_paths && glb_paths.empty?
                          GlbTextureSyncReport.new
                        else
                          run_glb_texture_sync(
                            ctx.res_root,
                            check_only: check_only,
                            dry_run: dry_run,
                            strict: effective_strict,
                            diagnostics: diagnostics,
                            prune_leftovers: effective_prune,
                            paths: glb_paths,
                            jobs: ctx.jobs,
                            cache_dir: ctx.cache_dir
                          )
                        end
                      else
                        GlbTextureSyncReport.new
                      end

        raw_facet_targets = scoped_targets ? scoped_targets.facet_import_targets : [ctx.res_root]
        facet_targets = scoped_targets ? raw_facet_targets.select { |target_path| File.exists?(target_path) } : raw_facet_targets
        report = if facet_targets.empty? && !effective_prune
                   empty_facet_report
                 else
                   run_targets = facet_targets.empty? ? [ctx.res_root] : facet_targets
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
                   Facet.godot_imports(run_targets, opts)
                 end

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

        audio_import_paths = if scoped_targets
                               scoped_targets.audio_import_paths
                             else
                               collect_audio_import_files(ctx.res_root, ctx, effective_cfg)
                             end
        audio_opts = build_audio_enforcer_options(ctx, dry_run: dry_run, check_only: check_only)
        audio_target_paths = if audio_opts.create_missing?
                               missing_audio = if scoped_targets
                                                 scoped_targets.audio_files.reject { |audio_path| File.file?("#{audio_path}.import") }
                                               else
                                                 collect_missing_audio_files(ctx.res_root, ctx, effective_cfg)
                                               end
                               (audio_import_paths + missing_audio).uniq.sort!
                             else
                               audio_import_paths
                             end
        audio_report, audio_modified_set = run_audio_import_enforcer(audio_target_paths, ctx, audio_opts, dry_run: dry_run, check_only: check_only)

        loop_glob_paths = if audio_opts.create_missing?
                            (audio_import_paths + audio_report.created_paths).select { |imp| File.file?(imp) }.uniq!.sort!
                          else
                            audio_import_paths
                          end
        loop_glob_modified, loop_glob_compliant_delta = enforce_audio_loop_globs(
          loop_glob_paths,
          ctx,
          check_only: check_only,
          dry_run: dry_run,
          already_modified: audio_modified_set
        )

        if check_only && !audio_modified_set.empty?
          audio_modified_set.to_a.sort!.each do |imp_path|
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

        run_semantic_import_audit(
          ctx,
          effective_strict,
          diagnostics,
          effective_cfg,
          scoped_targets: scoped_targets
        )

        passed = diagnostics.none?(&.error?) && (!effective_strict || diagnostics.none?(&.warning?))
        total_audio_mod = audio_report.modified_files + loop_glob_modified
        total_audio_comp = Math.max(0, audio_report.compliant_files - loop_glob_compliant_delta)

        GodotImportsOutcome.new(
          total_files: report.total_files + audio_report.total_files,
          modified_files: report.modified_files + total_audio_mod,
          compliant_files: report.compliant_files + total_audio_comp,
          unknown_files: report.unknown_files,
          unknown_paths: report.unknown_paths,
          orphans_found: report.orphans_found,
          orphans_removed: report.orphans_removed,
          orphan_bytes_freed: report.orphan_bytes_freed,
          glb_textures_stale: sync_report.stale,
          glb_textures_synced: sync_report.synced,
          glb_texture_leftovers: sync_report.cross_ext_leftovers.size,
          glb_cache_hits: sync_report.cache_hits,
          glb_cache_misses: sync_report.cache_misses,
          diagnostics: diagnostics,
          passed: passed
        )
      rescue ex : Facet::Error | Luster::Error | Chime::Error | Strata::Error
        raise ConfigError.new("Godot 4 import processing failed: #{ex.message}")
      end

      private def empty_facet_report : Facet::GodotImports::GodotImportsReport
        Facet::GodotImports::GodotImportsReport.new(
          total_files: 0,
          modified_files: 0,
          compliant_files: 0,
          unknown_files: 0,
          unknown_paths: [] of String,
          by_kind: {} of String => Int32,
          size_limits: {} of String => Int32,
          changed_caps: {} of String => Int32,
          orphans_found: 0,
          orphans_removed: 0,
          orphan_bytes_freed: 0_i64,
          duration_ms: 0.0
        )
      end

      private def run_glb_texture_sync(
        res_root : String,
        check_only : Bool,
        dry_run : Bool,
        strict : Bool,
        diagnostics : Array(Core::Diagnostic),
        prune_leftovers : Bool = false,
        paths : Array(String)? = nil,
        jobs : Int32 = 4,
        cache_dir : String? = nil,
      ) : GlbTextureSyncReport
        sync_report = Godot4GlbSync.sync(
          res_root,
          fix: !check_only,
          dry_run: dry_run,
          prune_leftovers: prune_leftovers,
          paths: paths,
          jobs: jobs,
          cache_dir: cache_dir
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

      private def expand_scoped_targets(
        scoped_paths : Array(String),
        ctx : Core::BuildContext,
        import_cfg : Facet::GodotImports::GodotImportConfigFile?,
      ) : ScopedTargets
        glb_sync_paths = Set(String).new
        facet_import_targets = Set(String).new
        audio_imports = Set(String).new
        images = Set(String).new
        audio_files = Set(String).new

        scoped_paths.each do |raw_path|
          expanded = File.expand_path(raw_path)
          raise ConfigError.new("Scoped imports path not found: #{expanded}") unless File.exists?(expanded)

          if File.directory?(expanded)
            glb_sync_paths << expanded
            facet_import_targets << expanded
            walk_audio_imports(expanded, audio_imports)
            walk_res_media(expanded, images, audio_files)
          elsif File.file?(expanded)
            lower = expanded.downcase
            if lower.ends_with?(".glb")
              glb_sync_paths << expanded
              Godot4GlbSync.discover_extracted_siblings(expanded, ctx.res_root).each do |sib|
                images << sib
                imp = "#{sib}.import"
                facet_import_targets << imp if File.file?(imp)
              end
            elsif lower.ends_with?(".import")
              asset_path = expanded.rchop(".import")
              if Chime::Godot::ImportEnforcer::IMPORT_SUFFIXES.any? { |sfx| lower.ends_with?(sfx) }
                audio_imports << expanded
                audio_files << asset_path if File.file?(asset_path)
              else
                facet_import_targets << expanded
                images << asset_path if File.file?(asset_path) && Luster::Format.from_extension?(asset_path)
              end
            elsif Luster::Format.from_extension?(expanded)
              images << expanded
              imp = "#{expanded}.import"
              facet_import_targets << imp if File.file?(imp)
            elsif Chime::Format.from_extension?(expanded)
              audio_files << expanded
              imp = "#{expanded}.import"
              audio_imports << imp if File.file?(imp)
            end
          end
        end

        filtered_audio_imports = audio_imports.reject do |imp_path|
          asset_path = imp_path.rchop(".import")
          resolve_image_rule_kind(asset_path, ctx, import_cfg).in?("excluded", "ignore")
        end

        ScopedTargets.new(
          glb_sync_paths: glb_sync_paths.to_a.sort!,
          facet_import_targets: facet_import_targets.to_a.sort!,
          audio_import_paths: filtered_audio_imports.sort!,
          images: images.to_a.sort!,
          audio_files: audio_files.to_a.sort!
        )
      end

      private def prune_nested_paths(paths : Array(String)) : Array(String)
        unique = paths.uniq.sort_by!(&.size)
        kept = [] of String
        unique.each do |cand|
          if File.directory?(cand)
            next if kept.any? { |parent| cand == parent || (File.directory?(parent) && cand.starts_with?(parent + File::SEPARATOR)) }
          end
          kept << cand
        end
        kept.sort!
      end

      private def build_audio_enforcer_options(
        ctx : Core::BuildContext,
        dry_run : Bool,
        check_only : Bool,
      ) : Chime::Godot::ImportEnforcer::Options
        rules = ctx.manifest.godot.try(&.audio_import_rules)
        thresh = if raw_thresh = rules.try(&.large_wav_ram_threshold)
                   Core::Units.parse_bytes(raw_thresh)
                 else
                   Chime::Godot::ImportAuditor::LARGE_WAV_RAM_THRESHOLD
                 end

        Chime::Godot::ImportEnforcer::Options.new(
          dry_run: dry_run,
          check: check_only,
          create_missing: rules.try(&.create_missing) == true,
          res_root: ctx.res_root,
          large_wav_ram_threshold: thresh,
          large_wav_compress_mode: rules.try(&.large_wav_compress_mode) || 2,
          small_wav_compress_mode: rules.try(&.small_wav_compress_mode) || 0,
          enforce_non_loop_off: rules.try(&.enforce_non_loop_off) != false,
          disable_godot_dsp: rules.try(&.disable_godot_dsp) != false,
          sync_wav_loop_markers: rules.try(&.sync_wav_loop_markers) != false,
          sync_beat_metadata: rules.try(&.sync_beat_metadata) != false,
          loop_globs: rules.try(&.loop_globs),
          non_loop_globs: rules.try(&.non_loop_globs),
          base_dir: ctx.res_root,
          jobs: ctx.jobs
        )
      end

      private def resolve_audio_loop_override(audio_path : String, ctx : Core::BuildContext) : Bool?
        rel_res = Providers::Helpers.relative_posix(audio_path, ctx.res_root)
        global_rules = ctx.manifest.godot.try(&.audio_import_rules)

        forced_loop : Bool? = nil
        if gr = global_rules
          if !rel_res.starts_with?("..")
            if (lgs = gr.loop_globs) && lgs.any? { |pat| Core::Units.glob_match?(pat, rel_res) }
              forced_loop = true
            end
            if (nlgs = gr.non_loop_globs) && nlgs.any? { |pat| Core::Units.glob_match?(pat, rel_res) }
              forced_loop = false
            end
          end
        end

        expanded = File.expand_path(audio_path)
        ctx.manifest.pipelines.each do |pipeline|
          next unless pipeline.provider == "chime.audio"
          out_dir = File.expand_path(ctx.resolve_output(pipeline.output))
          next unless expanded == out_dir || expanded.starts_with?(out_dir + File::SEPARATOR)

          rel_pipe = Providers::Helpers.relative_posix(expanded, out_dir)
          eff_pipe = pipeline.resolve_overrides_for(rel_pipe)
          if lgs = eff_pipe.budget_string_array("loop_globs")
            if lgs.any? { |pat| Core::Units.glob_match?(pat, rel_pipe) || (!rel_res.starts_with?("..") && Core::Units.glob_match?(pat, rel_res)) }
              forced_loop = true
            end
          end
          if nlgs = eff_pipe.budget_string_array("non_loop_globs")
            if nlgs.any? { |pat| Core::Units.glob_match?(pat, rel_pipe) || (!rel_res.starts_with?("..") && Core::Units.glob_match?(pat, rel_res)) }
              forced_loop = false
            end
          end
        end

        forced_loop
      end

      private def enforce_audio_loop_globs(
        audio_import_paths : Array(String),
        ctx : Core::BuildContext,
        check_only : Bool,
        dry_run : Bool,
        already_modified : Set(String),
      ) : {Int32, Int32}
        return {0, 0} if audio_import_paths.empty?
        has_any_globs = !(ctx.manifest.godot.try(&.audio_import_rules).try { |rule| rule.loop_globs || rule.non_loop_globs }.nil?) ||
                        ctx.manifest.pipelines.any? { |pipeline| pipeline.provider == "chime.audio" && (pipeline.budgets.has_key?("loop_globs") || pipeline.budgets.has_key?("non_loop_globs")) }
        return {0, 0} unless has_any_globs

        extra_modified = 0
        compliant_delta = 0

        audio_import_paths.each do |imp_path|
          asset_path = imp_path.rchop(".import")
          next unless File.file?(asset_path)
          forced = resolve_audio_loop_override(asset_path, ctx)
          next if forced.nil?

          ext = File.extname(asset_path).downcase
          targets = case ext
                    when ".ogg", ".oga", ".mp3"
                      {"loop" => (forced ? "true" : "false")}
                    when ".wav", ".wave"
                      mode = forced ? "2" : (ctx.inspect_audio(asset_path).loop_region.nil? ? "0" : "1")
                      {"edit/loop_mode" => mode}
                    else
                      next
                    end

          orig = File.read(imp_path)
          updated, changed = update_ini_params_section(orig, targets)
          next unless changed

          if !check_only && !dry_run
            Chime.write_atomic_text(imp_path, updated)
          end

          expanded_imp = File.expand_path(imp_path)
          unless already_modified.includes?(expanded_imp)
            already_modified << expanded_imp
            extra_modified += 1
            compliant_delta += 1
          end
        end

        {extra_modified, compliant_delta}
      end

      private def run_audio_import_enforcer(
        audio_import_paths : Array(String),
        ctx : Core::BuildContext,
        base_opts : Chime::Godot::ImportEnforcer::Options,
        dry_run : Bool,
        check_only : Bool,
      ) : {Chime::Godot::ImportEnforcer::Report, Set(String)}
        if audio_import_paths.empty?
          empty = Chime::Godot::ImportEnforcer::Report.new(
            total_files: 0,
            modified_files: 0,
            compliant_files: 0,
            missing_asset_files: 0,
            modified_paths: [] of String,
            missing_asset_paths: [] of String,
            duration_ms: 0.0,
            passed: true
          )
          return {empty, Set(String).new}
        end

        pipe_groups = Hash(Manifest::PipelineEntry, Array(String)).new { |hash, key| hash[key] = [] of String }
        global_paths = [] of String

        audio_import_paths.each do |imp_path|
          asset_path = File.expand_path(imp_path.rchop(".import"))
          owner = nil
          ctx.manifest.pipelines.each do |pipeline|
            next unless pipeline.provider == "chime.audio"
            next unless pipeline.budgets.has_key?("loop_globs") || pipeline.budgets.has_key?("non_loop_globs")
            out_dir = File.expand_path(ctx.resolve_output(pipeline.output))
            if asset_path == out_dir || asset_path.starts_with?(out_dir + File::SEPARATOR)
              owner = pipeline
            end
          end

          if matched_pipe = owner
            pipe_groups[matched_pipe] << imp_path
          else
            global_paths << imp_path
          end
        end

        if pipe_groups.empty?
          rep = Chime::Godot::ImportEnforcer.run(global_paths, base_opts)
          return {rep, rep.modified_paths.map { |path| File.expand_path(path) }.to_set}
        end

        sub_reports = [] of Chime::Godot::ImportEnforcer::Report
        unless global_paths.empty?
          sub_reports << Chime::Godot::ImportEnforcer.run(global_paths, base_opts)
        end

        global_rules = ctx.manifest.godot.try(&.audio_import_rules)
        pipe_groups.each do |pipeline, paths|
          out_dir = File.expand_path(ctx.resolve_output(pipeline.output))
          rel_out = Providers::Helpers.relative_posix(out_dir, ctx.res_root)
          pipe_loops = pipeline.budget_string_array("loop_globs") || global_rules.try(&.loop_globs)
          pipe_non_loops = pipeline.budget_string_array("non_loop_globs") || global_rules.try(&.non_loop_globs)

          pipe_opts = Chime::Godot::ImportEnforcer::Options.new(
            dry_run: dry_run,
            check: check_only,
            create_missing: base_opts.create_missing?,
            res_root: base_opts.res_root,
            large_wav_ram_threshold: base_opts.large_wav_ram_threshold,
            large_wav_compress_mode: base_opts.large_wav_compress_mode,
            small_wav_compress_mode: base_opts.small_wav_compress_mode,
            enforce_non_loop_off: base_opts.enforce_non_loop_off?,
            disable_godot_dsp: base_opts.disable_godot_dsp?,
            sync_wav_loop_markers: base_opts.sync_wav_loop_markers?,
            sync_beat_metadata: base_opts.sync_beat_metadata?,
            loop_globs: expand_pipeline_audio_globs(pipe_loops, rel_out),
            non_loop_globs: expand_pipeline_audio_globs(pipe_non_loops, rel_out),
            base_dir: out_dir,
            jobs: ctx.jobs
          )
          sub_reports << Chime::Godot::ImportEnforcer.run(paths, pipe_opts)
        end

        mod_paths = [] of String
        created_paths = [] of String
        miss_paths = [] of String
        total = 0
        modified = 0
        created = 0
        compliant = 0
        missing = 0
        duration = 0.0
        passed = true
        sub_reports.each do |rep|
          total += rep.total_files
          modified += rep.modified_files
          created += rep.created_files
          compliant += rep.compliant_files
          missing += rep.missing_asset_files
          duration += rep.duration_ms
          passed = false unless rep.passed?
          mod_paths.concat(rep.modified_paths)
          created_paths.concat(rep.created_paths)
          miss_paths.concat(rep.missing_asset_paths)
        end

        merged = Chime::Godot::ImportEnforcer::Report.new(
          total_files: total,
          modified_files: modified,
          compliant_files: compliant,
          missing_asset_files: missing,
          modified_paths: mod_paths,
          missing_asset_paths: miss_paths,
          duration_ms: duration,
          passed: passed,
          created_files: created,
          created_paths: created_paths
        )
        changed_set = (mod_paths + created_paths).map { |path| File.expand_path(path) }.to_set
        {merged, changed_set}
      end

      private def expand_pipeline_audio_globs(globs : Array(String)?, rel_out : String) : Array(String)?
        return unless globs
        prefix = (rel_out.empty? || rel_out == "." || rel_out.starts_with?("..")) ? nil : "#{rel_out.strip('/')}/"
        expanded = [] of String
        globs.each do |pat|
          expanded << pat
          if pref = prefix
            stripped = pat.lchop('/')
            expanded << stripped.lchop(pref) if stripped.starts_with?(pref)
          end
        end
        expanded.uniq!
        expanded
      end

      private def update_ini_params_section(content : String, targets : Hash(String, String)) : {String, Bool}
        lines = content.split('\n', remove_empty: false)
        has_trailing_nl = content.ends_with?('\n')
        lines.pop if has_trailing_nl && !lines.empty? && lines.last.empty?

        out_lines = [] of String
        in_params = false
        found_params = false
        seen = Set(String).new
        changed = false

        lines.each do |raw_line|
          stripped = raw_line.strip
          if stripped.starts_with?('[') && stripped.ends_with?(']')
            if in_params
              targets.keys.reject { |k| seen.includes?(k) }.sort!.each do |k|
                out_lines << "#{k}=#{targets[k]}"
                changed = true
              end
            end
            in_params = (stripped[1...-1].strip == "params")
            found_params = true if in_params
            out_lines << raw_line
            next
          end

          if in_params && !stripped.empty? && !stripped.starts_with?('#') && !stripped.starts_with?(';')
            if eq_idx = raw_line.index('=')
              key = raw_line[0...eq_idx].strip
              if desired = targets[key]?
                seen << key
                new_line = "#{key}=#{desired}"
                if raw_line.strip != new_line
                  changed = true
                  out_lines << new_line
                else
                  out_lines << raw_line
                end
                next
              end
            end
          end

          out_lines << raw_line
        end

        if in_params
          targets.keys.reject { |k| seen.includes?(k) }.sort!.each do |k|
            out_lines << "#{k}=#{targets[k]}"
            changed = true
          end
        elsif !found_params
          out_lines << "" unless out_lines.empty? || out_lines.last.empty?
          out_lines << "[params]"
          targets.keys.sort!.each do |k|
            out_lines << "#{k}=#{targets[k]}"
            changed = true
          end
        end

        rendered = String.build do |io|
          out_lines.each_with_index do |line, idx|
            io << line
            io << '\n' if idx + 1 < out_lines.size || has_trailing_nl || changed
          end
        end

        {rendered, changed || rendered != content}
      end

      private def resolve_import_config(ctx : Core::BuildContext) : {String?, Facet::GodotImports::GodotImportConfigFile?}
        auto_rules = build_auto_2d_import_rules(ctx) + build_auto_prism_import_rules(ctx)

        if cfg_path = ctx.manifest.godot.try(&.import_config)
          expanded = File.expand_path(cfg_path, ctx.base_dir)
          raise ConfigError.new("Godot import_config not found: #{expanded}") unless File.file?(expanded)
          return {expanded, nil} if auto_rules.empty?

          loaded = Facet::GodotImports.load_config(expanded)
          merged_rules = merge_auto_2d_rules(loaded.rules, loaded.exclude, auto_rules)
          merged_cfg = Facet::GodotImports::GodotImportConfigFile.new(
            defaults: loaded.defaults,
            rules: merged_rules,
            exclude: loaded.exclude,
            extensions: loaded.extensions
          )
          return {nil, merged_cfg}
        end

        facet_cfg = if rules_cfg = ctx.manifest.godot.try(&.import_rules)
                      build_facet_import_config(rules_cfg, auto_rules)
                    else
                      Facet::GodotImports::GodotImportConfigFile.new(
                        defaults: Facet::GodotImports::GodotImportRule.new(
                          kind: "3d_auto",
                          compress_mode: 2,
                          mipmaps: true,
                          max_size: 2048
                        ),
                        rules: auto_rules.empty? ? nil : auto_rules
                      )
                    end

        {nil, facet_cfg}
      end

      private def build_auto_2d_import_rules(ctx : Core::BuildContext) : Array(Facet::GodotImports::GodotImportRule)
        by_pattern = {} of String => Bool
        pattern_order = [] of String

        ctx.manifest.pipelines.each do |pipeline|
          next unless pipeline.provider.in?("strata.sprite", "strata.atlas", "strata.tileset", "strata.svg")
          next if pipeline.staging?
          out_abs = File.expand_path(ctx.resolve_output(pipeline.output))
          rel = Providers::Helpers.relative_posix(out_abs, ctx.res_root)
          next if rel.empty? || rel == "." || rel.starts_with?("..")

          pattern = "/#{rel.strip('/')}/**/*.import"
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
            extra_params["process/premult_alpha"] = "false"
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

      private def build_auto_prism_import_rules(ctx : Core::BuildContext) : Array(Facet::GodotImports::GodotImportRule)
        seen = Set(String).new
        patterns = [] of String

        ctx.manifest.pipelines.each do |pipeline|
          next unless pipeline.provider.in?("prism.bake", "prism.atmo", "prism.vol", "prism.lut", "prism.ibl")
          next if pipeline.staging?
          out_abs = File.expand_path(ctx.resolve_output(pipeline.output))
          rel = Providers::Helpers.relative_posix(out_abs, ctx.res_root)
          next if rel.empty? || rel == "." || rel.starts_with?("..")

          pattern = "/#{rel.strip('/')}/**/*.import"
          unless seen.includes?(pattern)
            seen << pattern
            patterns << pattern
          end
        end

        patterns.map do |pattern|
          Facet::GodotImports::GodotImportRule.new(
            match: pattern,
            kind: "ignore"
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
          filtered_auto + user_rules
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
        scoped_targets : ScopedTargets? = nil,
      ) : Nil
        strata_outputs = ctx.manifest.pipelines.compact_map do |pipeline|
          next unless pipeline.provider.in?("strata.sprite", "strata.atlas", "strata.tileset", "strata.svg")
          next if pipeline.staging?
          {
            File.expand_path(ctx.resolve_output(pipeline.output)),
            pipeline.budget_bool("require_lossless") == true,
            pipeline.provider.in?("strata.atlas", "strata.tileset"),
            pipeline.option_bool("premultiply_alpha") == true,
          }
        end

        prism_atmo_outputs = ctx.manifest.pipelines.compact_map do |pipeline|
          next unless pipeline.provider == "prism.atmo"
          next if pipeline.staging?
          File.expand_path(ctx.resolve_output(pipeline.output))
        end

        prism_bake_outputs = ctx.manifest.pipelines.compact_map do |pipeline|
          next unless pipeline.provider == "prism.bake"
          next if pipeline.staging?
          File.expand_path(ctx.resolve_output(pipeline.output))
        end

        prism_vol_outputs = ctx.manifest.pipelines.compact_map do |pipeline|
          next unless pipeline.provider == "prism.vol"
          next if pipeline.staging?
          File.expand_path(ctx.resolve_output(pipeline.output))
        end

        prism_lut_outputs = ctx.manifest.pipelines.compact_map do |pipeline|
          next unless pipeline.provider == "prism.lut"
          next if pipeline.staging?
          File.expand_path(ctx.resolve_output(pipeline.output))
        end

        prism_ibl_outputs = ctx.manifest.pipelines.compact_map do |pipeline|
          next unless pipeline.provider == "prism.ibl"
          next if pipeline.staging?
          File.expand_path(ctx.resolve_output(pipeline.output))
        end

        images, audio_files = if st = scoped_targets
                                {st.images.select { |img| File.file?(img) }, st.audio_files.select { |aud| File.file?(aud) }}
                              else
                                collect_res_media(ctx.res_root)
                              end

        per_image_diags = Engine::Parallel.map(images, ctx.jobs) do |img_path|
          audit_single_image(img_path, ctx, strict, import_cfg, strata_outputs, prism_atmo_outputs, prism_bake_outputs, prism_vol_outputs, prism_lut_outputs, prism_ibl_outputs)
        end
        per_image_diags.each { |list| diagnostics.concat(list) }

        per_audio_diags = Engine::Parallel.map(audio_files, ctx.jobs) do |audio_path|
          audit_single_audio(audio_path, ctx, strict, import_cfg)
        end
        per_audio_diags.each { |list| diagnostics.concat(list) }
      end

      private def audit_single_image(
        img_path : String,
        ctx : Core::BuildContext,
        strict : Bool,
        import_cfg : Facet::GodotImports::GodotImportConfigFile?,
        strata_outputs : Array({String, Bool, Bool, Bool}),
        prism_atmo_outputs : Array(String) = [] of String,
        prism_bake_outputs : Array(String) = [] of String,
        prism_vol_outputs : Array(String) = [] of String,
        prism_lut_outputs : Array(String) = [] of String,
        prism_ibl_outputs : Array(String) = [] of String,
      ) : Array(Core::Diagnostic)
        out_diags = [] of Core::Diagnostic
        import_path = "#{img_path}.import"
        return out_diags unless File.file?(import_path)

        rule_kind = resolve_image_rule_kind(img_path, ctx, import_cfg)
        return out_diags if rule_kind == "excluded"

        if audit_prism_image(
             img_path,
             import_path,
             ctx,
             strict,
             out_diags,
             prism_atmo_outputs,
             prism_bake_outputs,
             prism_vol_outputs,
             prism_lut_outputs,
             prism_ibl_outputs
           )
          return out_diags
        end

        return out_diags if rule_kind == "ignore"

        matched_strata = strata_outputs.select do |(out_dir, _, _, _)|
          img_path == out_dir || img_path.starts_with?(out_dir + File::SEPARATOR)
        end

        info = ctx.inspect_image(img_path)

        if !matched_strata.empty? || rule_kind == "2d_ui"
          req_lossless = matched_strata.any?(&.[1])
          is_atlas = matched_strata.any?(&.[2])
          expect_premult = matched_strata.any?(&.[3]) ? false : nil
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
            append_audit_issue(out_diags, issue.path, issue.rule, issue.severity.label, issue.message, strict)
          end
        else
          Luster::Godot::ImportAuditor.audit(img_path, info).each do |issue|
            append_audit_issue(out_diags, issue.path, issue.rule, issue.severity.label, issue.message, strict)
          end
        end

        out_diags
      end

      private def audit_prism_image(
        img_path : String,
        import_path : String,
        ctx : Core::BuildContext,
        strict : Bool,
        out_diags : Array(Core::Diagnostic),
        prism_atmo_outputs : Array(String),
        prism_bake_outputs : Array(String),
        prism_vol_outputs : Array(String),
        prism_lut_outputs : Array(String),
        prism_ibl_outputs : Array(String),
      ) : Bool
        if in_output_dirs?(img_path, prism_atmo_outputs)
          audit_lossless_lut_import(import_path, "godot4.hdr_lut_compressed", "godot4.hdr_lut_mipmaps", "Atmosphere LUT", true, strict, out_diags)
          return true
        end

        if in_output_dirs?(img_path, prism_bake_outputs)
          imp_content = File.read(import_path)
          return true if imp_content.includes?("importer=\"3d_texture\"")
          info = ctx.inspect_image(img_path)
          Luster::Godot::ImportAuditor.audit(img_path, info).each do |issue|
            append_audit_issue(out_diags, issue.path, issue.rule, issue.severity.label, issue.message, strict)
          end
          return true
        end

        if in_output_dirs?(img_path, prism_vol_outputs)
          imp_content = File.read(import_path)
          return true if imp_content.includes?("importer=\"3d_texture\"")
          audit_lossless_lut_import(import_path, "godot4.vol_lut_compressed", "godot4.vol_lut_mipmaps", "Volume scatter LUT", true, strict, out_diags)
          return true
        end

        if in_output_dirs?(img_path, prism_lut_outputs)
          audit_lossless_lut_import(import_path, "godot4.lut_compressed", "godot4.lut_mipmaps", "Color grading LUT", true, strict, out_diags)
          return true
        end

        if in_output_dirs?(img_path, prism_ibl_outputs)
          lower_path = img_path.downcase
          check_no_mips = !(lower_path.ends_with?("_radiance.hdr") || lower_path.ends_with?("_radiance.ktx2") || lower_path.ends_with?("_sky.ktx2"))
          audit_lossless_lut_import(import_path, "godot4.ibl_compressed", "godot4.ibl_lut_mipmaps", "IBL map", check_no_mips, strict, out_diags)
          return true
        end

        false
      end

      private def audit_lossless_lut_import(
        import_path : String,
        comp_rule : String,
        mip_rule : String,
        label : String,
        check_no_mips : Bool,
        strict : Bool,
        out_diags : Array(Core::Diagnostic),
      ) : Nil
        imp_content = File.read(import_path)
        if imp_content =~ /^compress\/mode=(\S+)/m && $1 != "0"
          append_audit_issue(out_diags, import_path, comp_rule, "warning", "#{label} should use compress/mode=0 (lossless) in #{import_path}", strict)
        end
        if check_no_mips && imp_content =~ /^mipmaps\/generate=(\S+)/m && $1 != "false"
          append_audit_issue(out_diags, import_path, mip_rule, "warning", "#{label} should disable mipmaps/generate=false in #{import_path}", strict)
        end
      end

      private def in_output_dirs?(img_path : String, dirs : Array(String)) : Bool
        dirs.any? { |out_dir| img_path == out_dir || img_path.starts_with?(out_dir + File::SEPARATOR) }
      end

      private def audit_single_audio(
        audio_path : String,
        ctx : Core::BuildContext,
        strict : Bool,
        import_cfg : Facet::GodotImports::GodotImportConfigFile?,
      ) : Array(Core::Diagnostic)
        out_diags = [] of Core::Diagnostic
        import_path = "#{audio_path}.import"
        return out_diags unless File.file?(import_path)
        return out_diags if resolve_image_rule_kind(audio_path, ctx, import_cfg).in?("excluded", "ignore")

        info = ctx.inspect_audio(audio_path)
        rules = ctx.manifest.godot.try(&.audio_import_rules)
        large_thresh = rules.try(&.large_wav_ram_threshold).try { |raw| Core::Units.parse_bytes(raw) } ||
                       Chime::Godot::ImportAuditor::LARGE_WAV_RAM_THRESHOLD
        forced = resolve_audio_loop_override(audio_path, ctx)
        eff_loop_globs, eff_non_loop_globs = case forced
                                             when true
                                               {["*"], nil}
                                             when false
                                               {nil, ["*"]}
                                             else
                                               {rules.try(&.loop_globs), rules.try(&.non_loop_globs)}
                                             end

        Chime::Godot::ImportAuditor.audit(
          audio_path,
          info,
          loop_globs: eff_loop_globs,
          base_dir: ctx.res_root,
          non_loop_globs: eff_non_loop_globs,
          large_wav_ram_threshold: large_thresh
        ).each do |issue|
          append_audit_issue(out_diags, issue.path, issue.rule, issue.severity.label, issue.message, strict)
        end

        out_diags
      end

      private def collect_audio_import_files(
        root : String,
        ctx : Core::BuildContext,
        import_cfg : Facet::GodotImports::GodotImportConfigFile?,
      ) : Array(String)
        collected = Set(String).new
        walk_audio_imports(root, collected)
        collected.reject! do |imp_path|
          asset_path = imp_path.rchop(".import")
          resolve_image_rule_kind(asset_path, ctx, import_cfg).in?("excluded", "ignore")
        end
        collected.to_a.sort!
      end

      private def collect_missing_audio_files(
        root : String,
        ctx : Core::BuildContext,
        import_cfg : Facet::GodotImports::GodotImportConfigFile?,
      ) : Array(String)
        collected = Set(String).new
        walk_missing_audio_files(root, collected)
        collected.reject! do |asset_path|
          resolve_image_rule_kind(asset_path, ctx, import_cfg).in?("excluded", "ignore")
        end
        collected.to_a.sort!
      end

      private def walk_missing_audio_files(dir : String, out_audio : Set(String)) : Nil
        Dir.children(dir).sort!.each do |entry|
          next if entry.starts_with?('.') || SKIP_DIRS.includes?(entry)
          full = File.join(dir, entry)
          next if File.symlink?(full)
          if File.directory?(full)
            walk_missing_audio_files(full, out_audio)
          elsif File.file?(full)
            le = entry.downcase
            if Chime::Godot::ImportEnforcer::AUDIO_SUFFIXES.any? { |sfx| le.ends_with?(sfx) } && !File.file?("#{full}.import")
              out_audio << full
            end
          end
        end
      end

      private def walk_audio_imports(dir : String, out_imports : Set(String)) : Nil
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
        images = Set(String).new
        audio_files = Set(String).new
        walk_res_media(root, images, audio_files)
        {images.to_a.sort!, audio_files.to_a.sort!}
      end

      private def cooked_res_paths(cooked : Array(Core::Artifact), ctx : Core::BuildContext) : Array(String)
        res_prefix = File.expand_path(ctx.res_root).rstrip('/') + "/"
        paths = cooked.compact_map do |art|
          next if art.logical_path.starts_with?("cache://")
          exp = File.expand_path(art.path)
          exp.starts_with?(res_prefix) && File.exists?(exp) ? exp : nil
        end
        prune_nested_paths(paths)
      end

      private def collect_seed_candidates(
        ctx : Core::BuildContext,
        cooked : Array(Core::Artifact)?,
        scoped_paths : Array(String)?,
      ) : Array(String)
        res_prefix = File.expand_path(ctx.res_root).rstrip('/') + "/"
        found = Set(String).new

        if arts = cooked
          arts.each do |art|
            next if art.logical_path.starts_with?("cache://")
            exp = File.expand_path(art.path)
            found << exp if exp.starts_with?(res_prefix) && File.file?(exp)
          end
        end

        if sp = scoped_paths
          sp.each do |raw|
            exp = File.expand_path(raw)
            if File.file?(exp)
              found << exp if exp.starts_with?(res_prefix)
            elsif Dir.exists?(exp)
              images, audio_files = collect_res_media(exp)
              images.each { |path| found << path if path.starts_with?(res_prefix) }
              audio_files.each { |path| found << path if path.starts_with?(res_prefix) }
            end
          end
        elsif cooked.nil?
          images, audio_files = collect_res_media(ctx.res_root)
          images.each { |path| found << path }
          audio_files.each { |path| found << path }
        end

        found.to_a.sort!
      end

      private def run_godot_headless_import(godot_bin : String, res_root : String) : {Bool, String}
        out_io = IO::Memory.new
        err_io = IO::Memory.new
        status = Process.run(
          godot_bin,
          ["--headless", "--path", res_root, "--import", "--quit"],
          output: out_io,
          error: err_io
        )
        return {true, ""} if status.success?
        detail = (err_io.to_s + "\n" + out_io.to_s).strip
        detail = "exit code #{status.exit_code}" if detail.empty?
        detail = detail[0, 300] + "..." if detail.size > 300
        {false, detail}
      end

      private def walk_res_media(dir : String, out_images : Set(String), out_audio : Set(String)) : Nil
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
