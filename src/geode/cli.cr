require "json"
require "option_parser"

module Geode
  # Command-line interface and command router for `geode`.
  module CLI
    COMMANDS = %w[init build sync check inspect diff watch imports audit-unused clean doctor completions]

    # Unified JSON report emitted by `geode sync --json` for Godot 4 targets.
    struct SyncCommandReport
      include JSON::Serializable

      getter? passed : Bool
      @[JSON::Field(emit_null: false)]
      getter build : Engine::BuildReport? = nil
      getter sync : Targets::GodotSyncReport
      @[JSON::Field(emit_null: false)]
      getter check : Reporting::CheckReport? = nil
      getter duration_ms : Float64

      def initialize(
        @passed : Bool,
        @sync : Targets::GodotSyncReport,
        @duration_ms : Float64,
        @build : Engine::BuildReport? = nil,
        @check : Reporting::CheckReport? = nil,
      )
      end
    end

    # Unified JSON report emitted by `geode sync --json` for UE5 targets.
    struct Ue5SyncCommandReport
      include JSON::Serializable

      getter? passed : Bool
      @[JSON::Field(emit_null: false)]
      getter build : Engine::BuildReport? = nil
      getter sync : Targets::Unreal5SyncReport
      @[JSON::Field(emit_null: false)]
      getter check : Reporting::CheckReport? = nil
      getter duration_ms : Float64

      def initialize(
        @passed : Bool,
        @sync : Targets::Unreal5SyncReport,
        @duration_ms : Float64,
        @build : Engine::BuildReport? = nil,
        @check : Reporting::CheckReport? = nil,
      )
      end
    end

    # Structured JSON error response emitted when `--json` is passed on a failing invocation.
    struct ErrorEnvelope
      include JSON::Serializable

      getter? passed : Bool = false
      getter error : String
      getter kind : String
      getter exit_code : Int32
      @[JSON::Field(emit_null: false)]
      getter command : String? = nil

      def initialize(
        @error : String,
        @kind : String,
        @exit_code : Int32,
        @command : String? = nil,
        @passed : Bool = false,
      )
      end
    end

    def self.run(args : Array(String), stdout : IO = STDOUT, stderr : IO = STDERR) : Int32
      manifest_path = "geode.yml"
      manifest_explicit = false
      remaining = [] of String
      i = 0

      # Extract global flags placed before or around the subcommand.
      while i < args.size
        arg = args[i]
        case arg
        when "-v", "--version"
          if remaining.empty?
            stdout.puts "geode #{Geode::VERSION}"
            return 0
          end
          remaining << arg
        when "-h", "--help"
          if remaining.empty?
            print_root_help(stdout)
            return 0
          end
          remaining << arg
        when "-m", "--manifest"
          i += 1
          raise OptionParser::MissingOption.new(arg) if i >= args.size
          manifest_path = args[i]
          manifest_explicit = true
        else
          if arg.starts_with?("--manifest=")
            manifest_path = arg.split("=", 2)[1]
            manifest_explicit = true
          else
            remaining << arg
          end
        end
        i += 1
      end

      if remaining.empty?
        print_root_help(stdout)
        return 0
      end

      cmd = remaining[0]
      cmd_args = remaining[1..]
      json_requested = args.includes?("--json")

      case cmd
      when "init"         then handle_init(cmd_args, manifest_path, stdout, stderr)
      when "build"        then handle_build(cmd_args, manifest_path, stdout, stderr)
      when "sync"         then handle_sync(cmd_args, manifest_path, stdout, stderr)
      when "check"        then handle_check(cmd_args, manifest_path, stdout, stderr)
      when "inspect"      then handle_inspect(cmd_args, manifest_path, stdout, stderr)
      when "diff"         then handle_diff(cmd_args, manifest_path, stdout, stderr)
      when "watch"        then handle_watch(cmd_args, manifest_path, stdout, stderr)
      when "imports"      then handle_imports(cmd_args, manifest_path, stdout, stderr)
      when "audit-unused" then handle_audit_unused(cmd_args, manifest_path, stdout, stderr)
      when "clean"        then handle_clean(cmd_args, manifest_path, stdout, stderr)
      when "doctor"       then handle_doctor(cmd_args, manifest_path, manifest_explicit, stdout, stderr)
      when "completions"  then handle_completions(cmd_args, stdout, stderr)
      else
        emit_error(
          stdout,
          stderr,
          json_requested,
          "Unknown command '#{cmd}'. Run 'geode --help' for usage.",
          "unknown_command",
          1,
          cmd,
          prefix: ""
        )
      end
    rescue ex : CheckFailedError
      emit_error(stdout, stderr, args.includes?("--json"), ex.message || "Check failed", "check_failed", 2, cmd, prefix: "Check failed: ")
    rescue ex : OptionParser::Exception
      emit_error(stdout, stderr, args.includes?("--json"), ex.message || "Invalid CLI arguments", "cli_usage", 1, cmd)
    rescue ex : ConfigError
      emit_error(stdout, stderr, args.includes?("--json"), ex.message || "Configuration error", "config_error", 1, cmd)
    rescue ex : PlanError
      emit_error(stdout, stderr, args.includes?("--json"), ex.message || "Planning error", "plan_error", 1, cmd)
    rescue ex : ProviderError
      emit_error(stdout, stderr, args.includes?("--json"), ex.message || "Provider error", "provider_error", 1, cmd)
    rescue ex : File::Error
      emit_error(stdout, stderr, args.includes?("--json"), ex.message || "I/O error", "io_error", 1, cmd)
    end

    private def self.emit_error(
      stdout : IO,
      stderr : IO,
      json_requested : Bool,
      message : String,
      kind : String,
      exit_code : Int32,
      command : String?,
      prefix : String = "Error: ",
    ) : Int32
      if json_requested
        stdout.puts ErrorEnvelope.new(
          error: message,
          kind: kind,
          exit_code: exit_code,
          command: command
        ).to_pretty_json
      else
        stderr.puts prefix.empty? ? message : "#{prefix}#{message}"
      end
      exit_code
    end

    private def self.print_root_help(io : IO) : Nil
      io.puts <<-HELP
        geode #{Geode::VERSION} — unified asset pipeline orchestrator

        Usage:
          geode [global-options] <command> [options]

        Global Options:
          -m, --manifest PATH   Path to geode.yml (default: geode.yml)
          -v, --version         Print version and exit
          -h, --help            Show this help message

        Commands:
          init          Scaffold a starter geode.yml
          build         Plan and cook pipelines (incremental via .geode-cache/)
          sync          One-shot Godot build + headless import + .import enforcement + check
          check         Validate per-asset, aggregate VRAM/disk, duplicate, and target budgets
          inspect       Summarize cooked asset metrics across all pipelines
          diff          Compare current cooked state against a saved snapshot or git ref
          watch         Watch source_root and geode.yml for incremental re-cooking
          imports       Enforce, check, or prune Godot 4 .import and .godot/imported/ files
          audit-unused  Detect or prune unreferenced extracted GLB textures in Godot 4 projects
          clean         Clear or garbage-collect .geode-cache/, staging dirs, and stale outputs
          doctor        Verify runtime, companion shards, external tools, and manifest health
          completions   Generate bash, zsh, or fish shell completions

        Run 'geode <command> --help' for command-specific options.
        HELP
    end

    private def self.handle_init(args : Array(String), manifest_path : String, stdout : IO, stderr : IO) : Int32
      source_root = "./assets_src"
      res_root : String? = nil
      target : String? = nil
      force = false
      json_output = false
      help_requested = false

      parser = OptionParser.new do |opts|
        opts.banner = "Usage: geode init [options]"
        opts.on("--source-root PATH", "Raw source assets directory") { |v| source_root = v }
        opts.on("--res-root PATH", "Target root directory (Godot 4 res:// or output dist)") { |v| res_root = v }
        opts.on("--target NAME", "Target engine/runtime (godot4, ue5, web, generic; default: godot4)") { |v| target = v }
        opts.on("--force", "Overwrite existing geode.yml") { force = true }
        opts.on("--json", "Emit machine-readable JSON output") { json_output = true }
        opts.on("-h", "--help", "Show this help") { help_requested = true; stdout.puts opts }
      end
      parser.parse(args)
      return 0 if help_requested

      report = Manifest::Initializer.run(
        Manifest::InitOptions.new(
          manifest_path: manifest_path,
          source_root: source_root,
          res_root: res_root,
          target: target,
          force: force
        )
      )

      if json_output
        stdout.puts report.to_pretty_json
      else
        stdout.puts "Initialized #{report.manifest_path}"
        stdout.puts "  target:      #{report.target} (project.godot detected: #{report.detected_godot?})"
        stdout.puts "  source_root: #{report.source_root}"
        stdout.puts "  res_root:    #{report.res_root}"
        unless report.detected_pipelines.empty?
          stdout.puts "  pipelines:   #{report.detected_pipelines.join(", ")}"
        end
        unless report.detected_imports.empty?
          stdout.puts "  imports:     #{report.detected_imports.join(", ")}"
        end
      end
      0
    end

    private def self.handle_build(args : Array(String), manifest_path : String, stdout : IO, stderr : IO) : Int32
      profile : String? = nil
      only_raw = [] of String
      tags_raw = [] of String
      filters_raw = [] of String
      include_deps = false
      output_root : String? = nil
      cow = false
      force = false
      dry_run = false
      keep_going = false
      strict = false
      verbose = false
      quiet = false
      sync_godot = false
      sync_ue5 = false
      godot_bin : String? = nil
      ue5_editor_cmd : String? = nil
      emit_script_only = false
      no_seed_imports = false
      jobs = Geode.default_jobs
      json_output = false
      help_requested = false

      parser = OptionParser.new do |opts|
        opts.banner = "Usage: geode build [paths...] [options]"
        opts.on("--profile NAME", "Build profile defined in geode.yml") { |v| profile = v }
        opts.on("--only NAMES", "Comma-separated pipeline names to run") { |v| only_raw.concat(v.split(',').map(&.strip).reject(&.empty?)) }
        opts.on("--tag NAMES", "Comma-separated pipeline tags to run") { |v| tags_raw.concat(v.split(',').map(&.strip).reject(&.empty?)) }
        opts.on("--group NAMES", "Alias for --tag") { |v| tags_raw.concat(v.split(',').map(&.strip).reject(&.empty?)) }
        opts.on("--include-deps", "Also include transitive depends_on pipelines for --only/--tag") { include_deps = true }
        opts.on("-f PATTERN", "--filter PATTERN", "Filter assets by path or glob pattern (repeatable)") { |v| filters_raw << v }
        opts.on("--output-root PATH", "Stage cooked outputs into an alternate target root directory") { |v| output_root = v }
        opts.on("--cow", "CoW-clone res_root into --output-root before cooking (macOS APFS / Linux reflink)") { cow = true }
        opts.on("--force", "Bypass cache and re-cook all matching assets") { force = true }
        opts.on("--dry-run", "Resolve manifest and print DAG plan without executing") { dry_run = true }
        opts.on("--keep-going", "Continue cooking independent units after a failure") { keep_going = true }
        opts.on("--strict", "Fail build (exit 2) when diagnostics include warnings or errors") { strict = true }
        opts.on("--sync-godot", "Run Godot headless import + geode imports + conditional reimport after build") { sync_godot = true }
        opts.on("--godot-bin PATH", "Path to Godot 4 executable for --sync-godot") { |v| godot_bin = v }
        opts.on("--sync-ue5", "Run UE 5.5+ Interchange sync after build") { sync_ue5 = true }
        opts.on("--ue5-editor-cmd PATH", "Path to UnrealEditor-Cmd executable for --sync-ue5") { |v| ue5_editor_cmd = v }
        opts.on("--emit-script-only", "Emit ue5_sync.py without invoking UnrealEditor-Cmd") { emit_script_only = true }
        opts.on("--no-seed-imports", "Skip generating initial .import sidecars when --sync-godot runs") { no_seed_imports = true }
        opts.on("--verbose", "Print per-wave and per-unit build progress") { verbose = true }
        opts.on("-q", "--quiet", "Suppress normal build output") { quiet = true }
        opts.on("-j N", "--jobs N", "Parallel worker count (default: CPU count)") { |v| jobs = parse_jobs(v) }
        opts.on("--json", "Emit machine-readable JSON output") { json_output = true }
        opts.on("-h", "--help", "Show this help") { help_requested = true; stdout.puts opts }
      end
      parser.parse(args)
      return 0 if help_requested
      raise ConfigError.new("Cannot specify both --verbose and --quiet") if verbose && quiet
      raise ConfigError.new("--cow requires --output-root PATH") if cow && output_root.nil?

      verbosity = if verbose
                    Core::Verbosity::Verbose
                  elsif quiet
                    Core::Verbosity::Quiet
                  else
                    Core::Verbosity::Normal
                  end

      config = Geode.load_manifest(manifest_path, profile: profile)
      registry = Geode.default_registry
      Manifest::Loader.validate_providers!(config, registry)
      only_set = resolve_pipeline_selection(config, only_raw, tags_raw, include_deps: include_deps)

      if sync_godot && config.target != "godot4"
        raise ConfigError.new("geode build --sync-godot requires target 'godot4' (got '#{config.target}')")
      end

      if sync_ue5 && config.target != "ue5"
        raise ConfigError.new("geode build --sync-ue5 requires target 'ue5' (got '#{config.target}')")
      end

      if cow && !dry_run
        if out_root = output_root
          base_dir = File.dirname(File.expand_path(manifest_path))
          origin_res = File.expand_path(config.res_root, base_dir)
          Engine::Stager.stage_cow(origin_res, out_root)
        end
      end

      path_filters = filters_raw + args
      ctx = Core::BuildContext.new(
        manifest: config,
        manifest_path: manifest_path,
        profile: profile,
        only: only_set,
        jobs: jobs,
        force: force,
        dry_run: dry_run,
        strict: strict,
        keep_going: keep_going,
        verbosity: verbosity,
        output_root: output_root,
        cow_staged: cow,
        path_filters: path_filters
      )
      ctx.path_filter.try(&.validate_literal_paths!)

      if dry_run
        waves = Manifest::Loader.topological_order(config.pipelines)
        filtered_waves = waves.compact_map do |wave|
          selected = only_set ? wave.select { |pipeline| only_set.includes?(pipeline.name) } : wave
          if pf = ctx.path_filter
            selected = selected.select { |pipeline| pf.pipeline_might_match?(pipeline, ctx) }
          end
          selected.empty? ? nil : selected
        end

        if json_output
          emit_dry_run_json(stdout, ctx, filtered_waves)
        elsif !quiet
          emit_dry_run_text(stdout, ctx, filtered_waves)
        end
        return 0
      end

      target = Targets.resolve(config.target)
      cache = Engine::CacheStore.new(ctx.cache_dir)
      plan = Engine::Planner.plan(ctx, registry, defer_dependent_waves: true)
      progress_io = (verbose && !json_output) ? stdout : nil
      report = Engine::Executor.run(plan, ctx, registry, target, cache, progress_io: progress_io)

      sync_process_failed = false
      if sync_godot && report.failed_units == 0 && target.is_a?(Targets::Godot4)
        scoped = ctx.path_scoped? ? target.scoped_paths_for_plan(plan, ctx) : target.scoped_paths_for_selected_pipelines(ctx)
        sync_report = target.sync_godot(
          ctx,
          cooked: report.artifacts,
          godot_bin_override: godot_bin,
          seed_imports: no_seed_imports ? false : nil,
          scoped_paths: scoped,
          dry_run: false
        )
        sync_process_failed = sync_report.diagnostics.any? { |diag| diag.rule == "godot4.sync.godot_failed" }
        report = report.with_godot_sync(sync_report)
      elsif sync_ue5 && report.failed_units == 0 && target.is_a?(Targets::Unreal5)
        ue5_report = target.sync_ue5(
          ctx,
          editor_cmd_override: ue5_editor_cmd,
          emit_script_only: emit_script_only,
          dry_run: false,
          force: force
        )
        sync_process_failed = !ue5_report.passed?
        report = report.with_ue5_sync(ue5_report)
      end

      if json_output
        stdout.puts report.to_pretty_json
      elsif !quiet
        emit_build_text(stdout, report)
      elsif report.failed_units > 0
        report.failures.each do |fail|
          stderr.puts "[failed] #{fail.unit_id}: #{fail.message}"
        end
      end
      return 1 if report.failed_units > 0 || sync_process_failed
      return 2 unless report.passed?
      0
    end

    private def self.handle_sync(args : Array(String), manifest_path : String, stdout : IO, stderr : IO) : Int32
      profile : String? = nil
      only_raw = [] of String
      tags_raw = [] of String
      filters_raw = [] of String
      include_deps = false
      output_root : String? = nil
      force = false
      keep_going = false
      strict = false
      verbose = false
      quiet = false
      no_build = false
      no_check = false
      no_seed_imports = false
      prune_orphans : Bool? = nil
      dry_run = false
      godot_bin : String? = nil
      ue5_editor_cmd : String? = nil
      emit_script_only = false
      jobs = Geode.default_jobs
      json_output = false
      help_requested = false

      parser = OptionParser.new do |opts|
        opts.banner = "Usage: geode sync [paths...] [options]"
        opts.on("--profile NAME", "Build profile defined in geode.yml") { |v| profile = v }
        opts.on("--only NAMES", "Comma-separated pipeline names to sync") { |v| only_raw.concat(v.split(',').map(&.strip).reject(&.empty?)) }
        opts.on("--tag NAMES", "Comma-separated pipeline tags to sync") { |v| tags_raw.concat(v.split(',').map(&.strip).reject(&.empty?)) }
        opts.on("--group NAMES", "Alias for --tag") { |v| tags_raw.concat(v.split(',').map(&.strip).reject(&.empty?)) }
        opts.on("--include-deps", "Also include transitive depends_on pipelines for --only/--tag") { include_deps = true }
        opts.on("-f PATTERN", "--filter PATTERN", "Filter assets by path or glob pattern (repeatable)") { |v| filters_raw << v }
        opts.on("--output-root PATH", "Sync cooked outputs under an alternate target root directory") { |v| output_root = v }
        opts.on("--godot-bin PATH", "Path to Godot 4 executable") { |v| godot_bin = v }
        opts.on("--ue5-editor-cmd PATH", "Path to UnrealEditor-Cmd executable") { |v| ue5_editor_cmd = v }
        opts.on("--emit-script-only", "Emit ue5_sync.py without invoking UnrealEditor-Cmd") { emit_script_only = true }
        opts.on("--no-build", "Skip the geode build step and sync existing cooked outputs") { no_build = true }
        opts.on("--no-check", "Skip the trailing geode check step") { no_check = true }
        opts.on("--no-seed-imports", "Skip generating initial .import sidecars before Godot import") { no_seed_imports = true }
        opts.on("--prune-orphans", "Remove unreferenced .godot/imported/ files") { prune_orphans = true }
        opts.on("--force", "Bypass cache and re-cook all matching assets") { force = true }
        opts.on("--keep-going", "Continue cooking independent units after a failure") { keep_going = true }
        opts.on("--strict", "Treat warnings as errors (exit 2)") { strict = true }
        opts.on("--dry-run", "Preview sync operations without modifying files or invoking Godot") { dry_run = true }
        opts.on("--verbose", "Print per-wave and per-unit build progress") { verbose = true }
        opts.on("-q", "--quiet", "Suppress normal output") { quiet = true }
        opts.on("-j N", "--jobs N", "Parallel worker count (default: CPU count)") { |v| jobs = parse_jobs(v) }
        opts.on("--json", "Emit machine-readable JSON output") { json_output = true }
        opts.on("-h", "--help", "Show this help") { help_requested = true; stdout.puts opts }
      end
      parser.parse(args)
      return 0 if help_requested
      raise ConfigError.new("Cannot specify both --verbose and --quiet") if verbose && quiet

      verbosity = if verbose
                    Core::Verbosity::Verbose
                  elsif quiet
                    Core::Verbosity::Quiet
                  else
                    Core::Verbosity::Normal
                  end

      started = Time.instant
      config = Geode.load_manifest(manifest_path, profile: profile)
      registry = Geode.default_registry
      Manifest::Loader.validate_providers!(config, registry)
      target = Targets.resolve(config.target)
      unless target.is_a?(Targets::Godot4) || target.is_a?(Targets::Unreal5)
        raise ConfigError.new("geode sync requires target 'godot4' or 'ue5' (got '#{config.target}')")
      end

      only_set = resolve_pipeline_selection(config, only_raw, tags_raw, include_deps: include_deps)
      path_filters = filters_raw + args
      ctx = Core::BuildContext.new(
        manifest: config,
        manifest_path: manifest_path,
        profile: profile,
        only: only_set,
        jobs: jobs,
        force: force,
        dry_run: dry_run,
        strict: strict,
        keep_going: keep_going,
        verbosity: verbosity,
        output_root: output_root,
        path_filters: path_filters
      )
      ctx.path_filter.try(&.validate_literal_paths!)

      if target.is_a?(Targets::Unreal5)
        return handle_ue5_sync(
          target: target,
          ctx: ctx,
          registry: registry,
          started: started,
          no_build: no_build,
          no_check: no_check,
          dry_run: dry_run,
          force: force,
          verbose: verbose,
          quiet: quiet,
          json_output: json_output,
          ue5_editor_cmd: ue5_editor_cmd,
          emit_script_only: emit_script_only,
          stdout: stdout
        )
      end

      build_report : Engine::BuildReport? = nil
      plan = Engine::Planner.plan(ctx, registry, defer_dependent_waves: true)
      if !no_build && !dry_run
        cache = Engine::CacheStore.new(ctx.cache_dir)
        progress_io = (verbose && !json_output) ? stdout : nil
        br = Engine::Executor.run(plan, ctx, registry, target, cache, progress_io: progress_io)
        build_report = br
        if br.failed_units > 0
          sync_stub = Targets::GodotSyncReport.new(
            godot_bin: godot_bin || (config.godot.try(&.godot_bin)) || "godot",
            passed: false
          )
          elapsed = (Time.instant - started).total_milliseconds
          if json_output
            stdout.puts SyncCommandReport.new(passed: false, build: br, sync: sync_stub, duration_ms: elapsed).to_pretty_json
          elsif !quiet
            emit_build_text(stdout, br)
          end
          return 1
        end
      end

      full_plan = (no_build || dry_run) ? Engine::Planner.plan(ctx, registry) : plan
      scoped = if ctx.path_scoped?
                 target.scoped_paths_for_plan(full_plan, ctx)
               else
                 target.scoped_paths_for_selected_pipelines(ctx)
               end

      sync_report = target.sync_godot(
        ctx,
        cooked: build_report.try(&.artifacts),
        godot_bin_override: godot_bin,
        seed_imports: no_seed_imports ? false : nil,
        prune_orphans: prune_orphans,
        strict: strict ? true : nil,
        scoped_paths: scoped,
        dry_run: dry_run
      )

      godot_failed = sync_report.diagnostics.any? { |diag| diag.rule == "godot4.sync.godot_failed" }
      check_report : Reporting::CheckReport? = nil
      if !no_check && !dry_run && sync_report.passed? && !godot_failed
        check_plan = Engine::Planner.plan(ctx, registry)
        check_report = Reporting::Checker.run(check_plan, ctx, registry, target)
      end

      passed = (build_report.nil? || build_report.passed?) &&
               sync_report.passed? &&
               (check_report.nil? || check_report.passed?)
      elapsed = (Time.instant - started).total_milliseconds
      cmd_report = SyncCommandReport.new(
        passed: passed,
        build: build_report,
        sync: sync_report,
        check: check_report,
        duration_ms: elapsed
      )

      if json_output
        stdout.puts cmd_report.to_pretty_json
      elsif !quiet
        Reporting::Formatters.sync_text(stdout, passed, build_report, sync_report, check_report, elapsed)
      end

      return 1 if godot_failed
      passed ? 0 : 2
    end

    private def self.handle_ue5_sync(
      target : Targets::Unreal5,
      ctx : Core::BuildContext,
      registry : Providers::Registry,
      started : Time::Instant,
      no_build : Bool,
      no_check : Bool,
      dry_run : Bool,
      force : Bool,
      verbose : Bool,
      quiet : Bool,
      json_output : Bool,
      ue5_editor_cmd : String?,
      emit_script_only : Bool,
      stdout : IO,
    ) : Int32
      build_report : Engine::BuildReport? = nil
      if !no_build && !dry_run
        plan = Engine::Planner.plan(ctx, registry, defer_dependent_waves: true)
        cache = Engine::CacheStore.new(ctx.cache_dir)
        progress_io = (verbose && !json_output) ? stdout : nil
        br = Engine::Executor.run(plan, ctx, registry, target, cache, progress_io: progress_io)
        build_report = br
        if br.failed_units > 0
          manifest_abs = File.expand_path(Targets::Unreal5.manifest_filename(ctx), ctx.res_root)
          script_abs = File.expand_path(Targets::Unreal5.sync_script_filename(ctx) || Targets::Unreal5::DEFAULT_SYNC_SCRIPT, ctx.res_root)
          sync_stub = Targets::Unreal5SyncReport.new(
            editor_cmd: Targets::Unreal5Sync.resolve_editor_cmd(ctx, ue5_editor_cmd),
            manifest_path: manifest_abs,
            script_path: script_abs,
            passed: false
          )
          elapsed = (Time.instant - started).total_milliseconds
          if json_output
            stdout.puts Ue5SyncCommandReport.new(passed: false, build: br, sync: sync_stub, duration_ms: elapsed).to_pretty_json
          elsif !quiet
            emit_build_text(stdout, br)
          end
          return 1
        end
      end

      sync_report = target.sync_ue5(
        ctx,
        editor_cmd_override: ue5_editor_cmd,
        emit_script_only: emit_script_only,
        dry_run: dry_run,
        force: force
      )

      check_report : Reporting::CheckReport? = nil
      if !no_check && !dry_run && sync_report.passed?
        check_plan = Engine::Planner.plan(ctx, registry)
        check_report = Reporting::Checker.run(check_plan, ctx, registry, target)
      end

      passed = (build_report.nil? || build_report.passed?) &&
               sync_report.passed? &&
               (check_report.nil? || check_report.passed?)
      elapsed = (Time.instant - started).total_milliseconds
      cmd_report = Ue5SyncCommandReport.new(
        passed: passed,
        build: build_report,
        sync: sync_report,
        check: check_report,
        duration_ms: elapsed
      )

      if json_output
        stdout.puts cmd_report.to_pretty_json
      elsif !quiet
        Reporting::Formatters.ue5_sync_text(stdout, passed, build_report, sync_report, check_report, elapsed)
      end

      return 1 unless sync_report.passed?
      passed ? 0 : 2
    end

    private def self.handle_check(args : Array(String), manifest_path : String, stdout : IO, stderr : IO) : Int32
      profile : String? = nil
      only_raw = [] of String
      tags_raw = [] of String
      filters_raw = [] of String
      include_deps = false
      output_root : String? = nil
      strict = false
      jobs = Geode.default_jobs
      json_output = false
      help_requested = false

      parser = OptionParser.new do |opts|
        opts.banner = "Usage: geode check [paths...] [options]"
        opts.on("--profile NAME", "Build profile defined in geode.yml") { |v| profile = v }
        opts.on("--only NAMES", "Comma-separated pipeline names to check") { |v| only_raw.concat(v.split(',').map(&.strip).reject(&.empty?)) }
        opts.on("--tag NAMES", "Comma-separated pipeline tags to check") { |v| tags_raw.concat(v.split(',').map(&.strip).reject(&.empty?)) }
        opts.on("--group NAMES", "Alias for --tag") { |v| tags_raw.concat(v.split(',').map(&.strip).reject(&.empty?)) }
        opts.on("--include-deps", "Also include transitive depends_on pipelines for --only/--tag") { include_deps = true }
        opts.on("-f PATTERN", "--filter PATTERN", "Filter assets by path or glob pattern (repeatable)") { |v| filters_raw << v }
        opts.on("--output-root PATH", "Check cooked outputs under an alternate target root directory") { |v| output_root = v }
        opts.on("--strict", "Treat warnings as errors") { strict = true }
        opts.on("-j N", "--jobs N", "Parallel worker count (default: CPU count)") { |v| jobs = parse_jobs(v) }
        opts.on("--json", "Emit machine-readable JSON output") { json_output = true }
        opts.on("-h", "--help", "Show this help") { help_requested = true; stdout.puts opts }
      end
      parser.parse(args)
      return 0 if help_requested

      config = Geode.load_manifest(manifest_path, profile: profile)
      only_set = resolve_pipeline_selection(config, only_raw, tags_raw, include_deps: include_deps)
      path_filters = filters_raw + args
      ctx = Core::BuildContext.new(
        manifest: config,
        manifest_path: manifest_path,
        profile: profile,
        only: only_set,
        jobs: jobs,
        strict: strict,
        output_root: output_root,
        path_filters: path_filters
      )
      ctx.path_filter.try(&.validate_literal_paths!)

      registry = Geode.default_registry
      target = Targets.resolve(config.target)
      plan = Engine::Planner.plan(ctx, registry)
      report = Reporting::Checker.run(plan, ctx, registry, target)

      if json_output
        stdout.puts report.to_pretty_json
      else
        Reporting::Formatters.check_text(stdout, report)
      end

      report.passed? ? 0 : 2
    end

    private def self.handle_inspect(args : Array(String), manifest_path : String, stdout : IO, stderr : IO) : Int32
      profile : String? = nil
      only_raw = [] of String
      tags_raw = [] of String
      filters_raw = [] of String
      include_deps = false
      output_root : String? = nil
      snapshot_out : String? = nil
      jobs = Geode.default_jobs
      json_output = false
      help_requested = false

      parser = OptionParser.new do |opts|
        opts.banner = "Usage: geode inspect [paths...] [options]"
        opts.on("--profile NAME", "Build profile defined in geode.yml") { |v| profile = v }
        opts.on("--only NAMES", "Comma-separated pipeline names to inspect") { |v| only_raw.concat(v.split(',').map(&.strip).reject(&.empty?)) }
        opts.on("--tag NAMES", "Comma-separated pipeline tags to inspect") { |v| tags_raw.concat(v.split(',').map(&.strip).reject(&.empty?)) }
        opts.on("--group NAMES", "Alias for --tag") { |v| tags_raw.concat(v.split(',').map(&.strip).reject(&.empty?)) }
        opts.on("--include-deps", "Also include transitive depends_on pipelines for --only/--tag") { include_deps = true }
        opts.on("-f PATTERN", "--filter PATTERN", "Filter assets by path or glob pattern (repeatable)") { |v| filters_raw << v }
        opts.on("--output-root PATH", "Inspect cooked outputs under an alternate target root directory") { |v| output_root = v }
        opts.on("--snapshot PATH", "Write JSON snapshot to PATH") { |v| snapshot_out = v }
        opts.on("-j N", "--jobs N", "Parallel worker count (default: CPU count)") { |v| jobs = parse_jobs(v) }
        opts.on("--json", "Emit machine-readable JSON output") { json_output = true }
        opts.on("-h", "--help", "Show this help") { help_requested = true; stdout.puts opts }
      end
      parser.parse(args)
      return 0 if help_requested

      config = Geode.load_manifest(manifest_path, profile: profile)
      only_set = resolve_pipeline_selection(config, only_raw, tags_raw, include_deps: include_deps)
      path_filters = filters_raw + args
      ctx = Core::BuildContext.new(
        manifest: config,
        manifest_path: manifest_path,
        profile: profile,
        only: only_set,
        jobs: jobs,
        output_root: output_root,
        path_filters: path_filters
      )
      ctx.path_filter.try(&.validate_literal_paths!)

      registry = Geode.default_registry
      plan = Engine::Planner.plan(ctx, registry)
      snapshot = Reporting::Inspector.run(plan, ctx, registry)

      if snap_path = snapshot_out
        Reporting::Snapshot.save(snapshot, snap_path)
      end

      if json_output
        stdout.puts snapshot.to_pretty_json
      else
        Reporting::Formatters.inspect_text(stdout, snapshot)
      end
      0
    end

    private def self.handle_diff(args : Array(String), manifest_path : String, stdout : IO, stderr : IO) : Int32
      profile : String? = nil
      only_raw = [] of String
      tags_raw = [] of String
      filters_raw = [] of String
      include_deps = false
      output_root : String? = nil
      git_ref : String? = nil
      snapshot_path : String? = nil
      max_vram_delta : Int64? = nil
      max_disk_delta : Int64? = nil
      max_triangles_delta : Int64? = nil
      max_draw_calls_delta : Int32? = nil
      max_audio_ram_delta : Int64? = nil
      fail_on_added = false
      visual = false
      baseline_dir : String? = nil
      heatmap_dir : String? = nil
      montage_path : String? = nil
      min_ssim : Float64? = nil
      min_fg_ssim : Float64? = nil
      max_changed_percent : Float64? = nil
      max_fg_changed_percent : Float64? = nil
      max_mae : Float64? = nil
      pixel_threshold : UInt8 = 8_u8
      gain : Float64 = 4.0
      jobs = Geode.default_jobs
      json_output = false
      help_requested = false

      parser = OptionParser.new do |opts|
        opts.banner = "Usage: geode diff [baseline.json] [paths...] [options]"
        opts.on("--profile NAME", "Build profile defined in geode.yml") { |v| profile = v }
        opts.on("--only NAMES", "Comma-separated pipeline names to inspect") { |v| only_raw.concat(v.split(',').map(&.strip).reject(&.empty?)) }
        opts.on("--tag NAMES", "Comma-separated pipeline tags to inspect") { |v| tags_raw.concat(v.split(',').map(&.strip).reject(&.empty?)) }
        opts.on("--group NAMES", "Alias for --tag") { |v| tags_raw.concat(v.split(',').map(&.strip).reject(&.empty?)) }
        opts.on("--include-deps", "Also include transitive depends_on pipelines for --only/--tag") { include_deps = true }
        opts.on("-f PATTERN", "--filter PATTERN", "Filter assets by path or glob pattern (repeatable)") { |v| filters_raw << v }
        opts.on("--output-root PATH", "Inspect cooked outputs under an alternate target root directory") { |v| output_root = v }
        opts.on("--git-ref REF", "Compare against snapshot tracked at git REF") { |v| git_ref = v }
        opts.on("--snapshot-path PATH", "Snapshot path relative to manifest when using --git-ref") { |v| snapshot_path = v }
        opts.on("--max-vram-delta SIZE", "Fail (exit 2) if VRAM growth exceeds SIZE (e.g. 10MB)") { |v| max_vram_delta = Core::Units.parse_bytes(v) }
        opts.on("--max-disk-delta SIZE", "Fail (exit 2) if disk growth exceeds SIZE (e.g. 5MB)") { |v| max_disk_delta = Core::Units.parse_bytes(v) }
        opts.on("--max-triangles-delta COUNT", "Fail (exit 2) if triangle growth exceeds COUNT (e.g. 50k)") { |v| max_triangles_delta = Core::Units.parse_count(v) }
        opts.on("--max-draw-calls-delta N", "Fail (exit 2) if draw call growth exceeds N") { |v| max_draw_calls_delta = parse_non_negative_int(v, "--max-draw-calls-delta") }
        opts.on("--max-audio-ram-delta SIZE", "Fail (exit 2) if audio RAM growth exceeds SIZE") { |v| max_audio_ram_delta = Core::Units.parse_bytes(v) }
        opts.on("--fail-on-added", "Fail (exit 2) if any new assets were added") { fail_on_added = true }
        opts.on("--visual", "Enable perceptual SSIM/PSNR/MAE visual regression diffing") { visual = true }
        opts.on("--baseline-dir PATH", "Baseline cooked output directory for visual diffing") { |v| baseline_dir = v }
        opts.on("--heatmap-dir DIR", "Write amplified diff heatmap PNGs into DIR (implies --visual)") { |v| heatmap_dir = v }
        opts.on("--montage PATH", "Write Before | After | Heatmap visual diff contact sheet PNG (implies --visual)") { |v| montage_path = v }
        opts.on("--min-ssim SCORE", "Fail (exit 2) if any asset SSIM < SCORE (0.0..1.0, implies --visual)") { |v| min_ssim = parse_unit_float(v, "--min-ssim") }
        opts.on("--min-fg-ssim SCORE", "Fail (exit 2) if any asset foreground SSIM < SCORE (0.0..1.0, implies --visual)") { |v| min_fg_ssim = parse_unit_float(v, "--min-fg-ssim") }
        opts.on("--max-changed-percent PCT", "Fail (exit 2) if changed pixels exceed PCT (0.0..100.0, implies --visual)") { |v| max_changed_percent = parse_percent_float(v, "--max-changed-percent") }
        opts.on("--max-fg-changed-percent PCT", "Fail (exit 2) if foreground changed pixels exceed PCT (0.0..100.0, implies --visual)") { |v| max_fg_changed_percent = parse_percent_float(v, "--max-fg-changed-percent") }
        opts.on("--max-mae VAL", "Fail (exit 2) if mean absolute pixel error exceeds VAL (>= 0.0, implies --visual)") { |v| max_mae = parse_non_negative_float(v, "--max-mae") }
        opts.on("--pixel-threshold N", "Per-channel pixel delta threshold (0..255, default: 8)") { |v| pixel_threshold = parse_u8(v, "--pixel-threshold") }
        opts.on("--gain FACTOR", "Heatmap amplification factor (> 0.0, default: 4.0)") { |v| gain = parse_positive_float(v, "--gain") }
        opts.on("-j N", "--jobs N", "Parallel worker count (default: CPU count)") { |v| jobs = parse_jobs(v) }
        opts.on("--json", "Emit machine-readable JSON output") { json_output = true }
        opts.on("-h", "--help", "Show this help") { help_requested = true; stdout.puts opts }
      end
      parser.parse(args)
      return 0 if help_requested

      visual_enabled = visual ||
                       !heatmap_dir.nil? ||
                       !montage_path.nil? ||
                       !min_ssim.nil? ||
                       !min_fg_ssim.nil? ||
                       !max_changed_percent.nil? ||
                       !max_fg_changed_percent.nil? ||
                       !max_mae.nil?

      if visual_enabled && baseline_dir.nil? && git_ref.nil?
        raise ConfigError.new("geode diff --visual requires --baseline-dir PATH or --git-ref REF to read baseline pixels")
      end

      config = Geode.load_manifest(manifest_path, profile: profile)
      only_set = resolve_pipeline_selection(config, only_raw, tags_raw, include_deps: include_deps)

      positional_baseline : String? = nil
      positional_filters = [] of String
      if !baseline_dir.nil? || !snapshot_path.nil?
        positional_filters = args
      elsif args.size >= 1
        first = args[0]
        treat_as_baseline = if git_ref
                              first.ends_with?(".json") || config.snapshot_path.nil?
                            else
                              first.ends_with?(".json") || (config.snapshot_path.nil? && File.file?(first))
                            end
        if treat_as_baseline
          positional_baseline = first
          positional_filters = args[1..]
        else
          positional_filters = args
        end
      end

      path_filters = filters_raw + positional_filters
      ctx = Core::BuildContext.new(
        manifest: config,
        manifest_path: manifest_path,
        profile: profile,
        only: only_set,
        jobs: jobs,
        output_root: output_root,
        path_filters: path_filters
      )

      registry = Geode.default_registry
      baseline, baseline_label = if ref = git_ref
                                   snap_ref_path = positional_baseline || snapshot_path || config.snapshot_path
                                   unless snap_ref_path
                                     raise ConfigError.new("geode diff --git-ref requires a baseline snapshot path (positional, --snapshot-path, or manifest snapshot_path)")
                                   end
                                   {
                                     Reporting::Snapshot.load_from_git(ref, snap_ref_path, ctx.base_dir),
                                     "#{ref}:#{snap_ref_path}",
                                   }
                                 elsif base_file = positional_baseline || snapshot_path
                                   {
                                     Reporting::Snapshot.load(base_file),
                                     base_file,
                                   }
                                 elsif bdir = baseline_dir
                                   expanded_bdir = File.expand_path(bdir)
                                   unless Dir.exists?(expanded_bdir)
                                     raise ConfigError.new("Baseline directory not found: #{expanded_bdir}")
                                   end
                                   base_ctx = Core::BuildContext.new(
                                     manifest: config,
                                     manifest_path: manifest_path,
                                     profile: profile,
                                     only: only_set,
                                     jobs: jobs,
                                     output_root: expanded_bdir,
                                     path_filters: path_filters
                                   )
                                   base_plan = Engine::Planner.plan(base_ctx, registry)
                                   {
                                     Reporting::Inspector.run(base_plan, base_ctx, registry),
                                     expanded_bdir,
                                   }
                                 elsif snap_cfg = config.snapshot_path
                                   resolved_snap = File.expand_path(snap_cfg, ctx.base_dir)
                                   {
                                     Reporting::Snapshot.load(resolved_snap),
                                     resolved_snap,
                                   }
                                 else
                                   raise ConfigError.new("geode diff requires a baseline snapshot file, --baseline-dir, or --git-ref")
                                 end

      plan = Engine::Planner.plan(ctx, registry)
      current = Reporting::Inspector.run(plan, ctx, registry)

      if pf = ctx.path_filter
        matched_logical = current.assets.map(&.logical_path).to_set
        plan.all_units.each do |unit|
          unit.expected_outputs.each { |outp| matched_logical << ctx.logical_path(outp) }
          if out_meta = unit.meta["output_path"]?
            matched_logical << ctx.logical_path(out_meta)
          end
        end
        baseline = baseline.filter_assets do |rec|
          matched_logical.includes?(rec.logical_path) || pf.matches_asset_record?(rec, ctx)
        end
      end
      thresholds = Reporting::DiffThresholds.new(
        max_vram_delta: max_vram_delta,
        max_disk_delta: max_disk_delta,
        max_triangles_delta: max_triangles_delta,
        max_draw_calls_delta: max_draw_calls_delta,
        max_audio_ram_delta: max_audio_ram_delta,
        fail_on_added: fail_on_added
      )
      diff_report = Reporting::Diff.compare(baseline, current, baseline_label: baseline_label, thresholds: thresholds)

      if visual_enabled
        visual_baseline = if bdir = baseline_dir
                            Reporting::VisualBaseline.from_dir(bdir)
                          elsif ref = git_ref
                            Reporting::VisualBaseline.from_git(ref, ctx.res_root, ctx.base_dir)
                          else
                            raise ConfigError.new("geode diff --visual requires --baseline-dir PATH or --git-ref REF to read baseline pixels")
                          end
        visual_opts = Reporting::VisualDiffOptions.new(
          pixel_threshold: pixel_threshold,
          gain: gain,
          heatmap_dir: heatmap_dir,
          montage_path: montage_path,
          min_ssim: min_ssim,
          min_fg_ssim: min_fg_ssim,
          max_changed_percent: max_changed_percent,
          max_fg_changed_percent: max_fg_changed_percent,
          max_mae: max_mae
        )
        visual_summary = Reporting::VisualDiff.run(plan, current, ctx, visual_baseline, visual_opts)
        diff_report = diff_report.with_visual(visual_summary)
      end

      if json_output
        stdout.puts diff_report.to_pretty_json
      else
        Reporting::Formatters.diff_text(stdout, diff_report)
      end
      diff_report.passed? ? 0 : 2
    end

    private def self.handle_watch(args : Array(String), manifest_path : String, stdout : IO, stderr : IO) : Int32
      profile : String? = nil
      only_raw = [] of String
      tags_raw = [] of String
      include_deps = false
      debounce_ms = 250
      settle_ms = 0
      max_cycles : Int32? = nil
      initial_build = true
      keep_going = false
      clean_stale = false
      verbose = false
      quiet = false
      jobs = Geode.default_jobs
      json_output = false
      help_requested = false

      parser = OptionParser.new do |opts|
        opts.banner = "Usage: geode watch [options]"
        opts.on("--profile NAME", "Build profile defined in geode.yml") { |v| profile = v }
        opts.on("--only NAMES", "Comma-separated pipeline names to watch") { |v| only_raw.concat(v.split(',').map(&.strip).reject(&.empty?)) }
        opts.on("--tag NAMES", "Comma-separated pipeline tags to watch") { |v| tags_raw.concat(v.split(',').map(&.strip).reject(&.empty?)) }
        opts.on("--group NAMES", "Alias for --tag") { |v| tags_raw.concat(v.split(',').map(&.strip).reject(&.empty?)) }
        opts.on("--include-deps", "Also include transitive depends_on pipelines for --only/--tag") { include_deps = true }
        opts.on("--debounce-ms MS", "Debounce interval in milliseconds") { |v| debounce_ms = parse_positive_int(v, "--debounce-ms") }
        opts.on("--settle-ms MS", "Additional settle window to coalesce burst saves") { |v| settle_ms = parse_non_negative_int(v, "--settle-ms") }
        opts.on("--max-cycles N", "Stop after N poll cycles") { |v| max_cycles = parse_positive_int(v, "--max-cycles") }
        opts.on("--no-initial-build", "Skip the initial build before watching") { initial_build = false }
        opts.on("--keep-going", "Continue cooking independent units after a failure") { keep_going = true }
        opts.on("--clean-stale", "Prune stale cooked outputs when source files are deleted") { clean_stale = true }
        opts.on("--verbose", "Print per-wave and per-unit build progress") { verbose = true }
        opts.on("-q", "--quiet", "Suppress normal watch output") { quiet = true }
        opts.on("-j N", "--jobs N", "Parallel worker count (default: CPU count)") { |v| jobs = parse_jobs(v) }
        opts.on("--json", "Emit machine-readable JSON summary on exit") { json_output = true }
        opts.on("-h", "--help", "Show this help") { help_requested = true; stdout.puts opts }
      end
      parser.parse(args)
      return 0 if help_requested
      raise ConfigError.new("Cannot specify both --verbose and --quiet") if verbose && quiet

      verbosity = if verbose
                    Core::Verbosity::Verbose
                  elsif quiet
                    Core::Verbosity::Quiet
                  else
                    Core::Verbosity::Normal
                  end

      config = Geode.load_manifest(manifest_path, profile: profile)
      only_set = resolve_pipeline_selection(config, only_raw, tags_raw, include_deps: include_deps)

      watch_out = json_output ? IO::Memory.new : stdout
      report = Engine::Watcher.run(
        manifest_path: manifest_path,
        profile: profile,
        only: only_set,
        jobs: jobs,
        options: Engine::WatchOptions.new(
          debounce_ms: debounce_ms,
          max_cycles: max_cycles,
          initial_build: initial_build,
          settle_ms: settle_ms,
          keep_going: keep_going,
          clean_stale: clean_stale,
          verbosity: verbosity
        ),
        registry: Geode.default_registry,
        stdout: watch_out,
        stderr: stderr
      )

      stdout.puts report.to_pretty_json if json_output
      report.failures > 0 ? 1 : 0
    end

    private def self.handle_imports(args : Array(String), manifest_path : String, stdout : IO, stderr : IO) : Int32
      profile : String? = nil
      only_raw = [] of String
      tags_raw = [] of String
      include_deps = false
      output_root : String? = nil
      check_only = false
      dry_run = false
      prune_orphans : Bool? = nil
      strict : Bool? = nil
      fail_unknown : Bool? = nil
      sync_glb_textures : Bool? = nil
      jobs = Geode.default_jobs
      json_output = false
      help_requested = false

      parser = OptionParser.new do |opts|
        opts.banner = "Usage: geode imports [paths...] [options]"
        opts.on("--profile NAME", "Build profile defined in geode.yml") { |v| profile = v }
        opts.on("--only NAMES", "Comma-separated pipeline names to scope imports") { |v| only_raw.concat(v.split(',').map(&.strip).reject(&.empty?)) }
        opts.on("--tag NAMES", "Comma-separated pipeline tags to scope imports") { |v| tags_raw.concat(v.split(',').map(&.strip).reject(&.empty?)) }
        opts.on("--group NAMES", "Alias for --tag") { |v| tags_raw.concat(v.split(',').map(&.strip).reject(&.empty?)) }
        opts.on("--include-deps", "Also include transitive depends_on pipelines for --only/--tag") { include_deps = true }
        opts.on("--output-root PATH", "Audit or enforce imports under an alternate target root directory") { |v| output_root = v }
        opts.on("--check", "Audit .import files without modifying them") { check_only = true }
        opts.on("--dry-run", "Show planned .import changes without writing") { dry_run = true }
        opts.on("--prune-orphans", "Remove unreferenced .godot/imported/ files") { prune_orphans = true }
        opts.on("--strict", "Treat import audit warnings as errors") { strict = true }
        opts.on("--fail-unknown", "Fail on .import files matching no rule") { fail_unknown = true }
        opts.on("--sync-glb-textures", "Sync stale GLB extracted textures from embedded GLB payloads") { sync_glb_textures = true }
        opts.on("--no-sync-glb-textures", "Skip GLB extracted-texture syncing") { sync_glb_textures = false }
        opts.on("-j N", "--jobs N", "Parallel worker count (default: CPU count)") { |v| jobs = parse_jobs(v) }
        opts.on("--json", "Emit machine-readable JSON output") { json_output = true }
        opts.on("-h", "--help", "Show this help") { help_requested = true; stdout.puts opts }
      end
      parser.parse(args)
      return 0 if help_requested

      config = Geode.load_manifest(manifest_path, profile: profile)
      target = Targets.resolve(config.target)
      unless target.is_a?(Targets::Godot4)
        raise ConfigError.new("geode imports requires target 'godot4' (got '#{config.target}')")
      end

      only_set = resolve_pipeline_selection(config, only_raw, tags_raw, include_deps: include_deps)
      ctx = Core::BuildContext.new(
        manifest: config,
        manifest_path: manifest_path,
        profile: profile,
        only: only_set,
        jobs: jobs,
        dry_run: dry_run,
        strict: strict == true,
        output_root: output_root
      )

      scoped_paths = resolve_scoped_cli_paths(args, target.scoped_paths_for_selected_pipelines(ctx), ctx)

      outcome = target.enforce_imports(
        ctx,
        check_only: check_only,
        dry_run: dry_run,
        prune_orphans: prune_orphans,
        strict: strict,
        fail_unknown: fail_unknown,
        sync_glb_textures: sync_glb_textures,
        scoped_paths: scoped_paths
      )

      if json_output
        stdout.puts outcome.to_pretty_json
      else
        Reporting::Formatters.imports_text(stdout, outcome, dry_run: dry_run)
      end

      outcome.passed? ? 0 : 2
    end

    private def self.handle_audit_unused(args : Array(String), manifest_path : String, stdout : IO, stderr : IO) : Int32
      profile : String? = nil
      only_raw = [] of String
      tags_raw = [] of String
      include_deps = false
      output_root : String? = nil
      prune = false
      dry_run = false
      strict = false
      jobs = Geode.default_jobs
      json_output = false
      help_requested = false

      parser = OptionParser.new do |opts|
        opts.banner = "Usage: geode audit-unused [paths...] [options]"
        opts.on("--profile NAME", "Build profile defined in geode.yml") { |v| profile = v }
        opts.on("--only NAMES", "Comma-separated pipeline names to scope audit") { |v| only_raw.concat(v.split(',').map(&.strip).reject(&.empty?)) }
        opts.on("--tag NAMES", "Comma-separated pipeline tags to scope audit") { |v| tags_raw.concat(v.split(',').map(&.strip).reject(&.empty?)) }
        opts.on("--group NAMES", "Alias for --tag") { |v| tags_raw.concat(v.split(',').map(&.strip).reject(&.empty?)) }
        opts.on("--include-deps", "Also include transitive depends_on pipelines for --only/--tag") { include_deps = true }
        opts.on("--output-root PATH", "Audit unused assets under an alternate target root directory") { |v| output_root = v }
        opts.on("--prune", "Remove unreferenced extracted textures, their .import files, and orphan .godot/imported/ blobs") { prune = true }
        opts.on("--dry-run", "Preview files that would be pruned without deleting") { dry_run = true }
        opts.on("--strict", "Treat all unused findings as errors") { strict = true }
        opts.on("-j N", "--jobs N", "Parallel worker count (default: CPU count)") { |v| jobs = parse_jobs(v) }
        opts.on("--json", "Emit machine-readable JSON output") { json_output = true }
        opts.on("-h", "--help", "Show this help") { help_requested = true; stdout.puts opts }
      end
      parser.parse(args)
      return 0 if help_requested

      config = Geode.load_manifest(manifest_path, profile: profile)
      target = Targets.resolve(config.target)
      unless target.is_a?(Targets::Godot4)
        raise ConfigError.new("geode audit-unused requires target 'godot4' (got '#{config.target}')")
      end

      only_set = resolve_pipeline_selection(config, only_raw, tags_raw, include_deps: include_deps)
      ctx = Core::BuildContext.new(
        manifest: config,
        manifest_path: manifest_path,
        profile: profile,
        only: only_set,
        jobs: jobs,
        dry_run: dry_run,
        strict: strict,
        output_root: output_root
      )

      scoped_paths = resolve_scoped_cli_paths(args, target.scoped_paths_for_selected_pipelines(ctx), ctx)
      report = Reporting::UnusedAuditor.run(
        ctx,
        scoped_paths: scoped_paths,
        prune: prune,
        dry_run: dry_run,
        strict: strict
      )

      if json_output
        stdout.puts report.to_pretty_json
      else
        Reporting::Formatters.unused_audit_text(stdout, report, dry_run: dry_run)
      end

      report.passed? ? 0 : 2
    end

    private def self.handle_clean(args : Array(String), manifest_path : String, stdout : IO, stderr : IO) : Int32
      profile : String? = nil
      clean_cache = false
      clean_gc = false
      max_age_span : Time::Span? = nil
      max_size_bytes : Int64? = nil
      clean_stale = false
      clean_staging = false
      clean_all = false
      output_root : String? = nil
      dry_run = false
      json_output = false
      help_requested = false

      parser = OptionParser.new do |opts|
        opts.banner = "Usage: geode clean [options]"
        opts.on("--profile NAME", "Build profile defined in geode.yml") { |v| profile = v }
        opts.on("--cache", "Remove all .geode-cache/ entries and blobs") { clean_cache = true }
        opts.on("--gc", "Garbage-collect unreferenced .geode-cache/ entries and orphaned blobs") { clean_gc = true }
        opts.on("--max-age DURATION", "Remove cache entries older than DURATION (e.g. 7d, 24h, 30m)") { |v| max_age_span = Core::Units.parse_duration(v) }
        opts.on("--max-size SIZE", "Prune cache via LRU to fit within SIZE (e.g. 2GB, 500MB)") { |v| max_size_bytes = Core::Units.parse_bytes(v) }
        opts.on("--stale", "Remove orphaned cooked outputs tracked by the ledger") { clean_stale = true }
        opts.on("--staging", "Remove cache:// staging directories under cache_dir") { clean_staging = true }
        opts.on("--all", "Remove cache, staging directories, and stale cooked outputs") { clean_all = true }
        opts.on("--output-root PATH", "Clean a staged --output-root directory (or prune its stale files with --stale)") { |v| output_root = v }
        opts.on("--dry-run", "Preview files that would be removed") { dry_run = true }
        opts.on("--json", "Emit machine-readable JSON output") { json_output = true }
        opts.on("-h", "--help", "Show this help") { help_requested = true; stdout.puts opts }
      end
      parser.parse(args)
      return 0 if help_requested

      run_gc = clean_gc || !max_age_span.nil? || !max_size_bytes.nil?
      if clean_cache && run_gc
        raise ConfigError.new("Cannot combine --cache with --gc, --max-age, or --max-size")
      end

      explicit_staged_root = false
      if clean_all
        clean_cache = true unless run_gc
        clean_stale = true
        clean_staging = true
        explicit_staged_root = !output_root.nil?
      elsif output_root && !clean_cache && !clean_stale && !clean_staging && !run_gc
        clean_staging = true
        explicit_staged_root = true
      elsif !clean_cache && !clean_stale && !clean_staging && !run_gc
        clean_cache = true
      end

      config = Geode.load_manifest(manifest_path, profile: profile)
      ctx = Core::BuildContext.new(
        manifest: config,
        manifest_path: manifest_path,
        profile: profile,
        dry_run: dry_run,
        output_root: output_root
      )

      if explicit_staged_root
        assert_safe_staged_output_root!(ctx)
      end

      cache = Engine::CacheStore.new(ctx.cache_dir)
      remap_origin = output_root ? ctx.origin_res_root : nil
      remap_output = output_root ? ctx.res_root : nil

      active_outputs = Set(String).new
      if clean_stale
        registry = Geode.default_registry
        plan = Engine::Planner.plan(ctx, registry, defer_dependent_waves: true)
        ledger = cache.load_ledger

        units = [] of Core::WorkUnit
        plan.waves.each do |wave|
          units.concat(wave.units)
          wave.pipelines.each do |pipeline|
            next if pipeline.depends_on.empty?
            begin
              units.concat(registry.fetch(pipeline.provider).discover(pipeline, ctx))
            rescue ProviderError
              # Preserve recorded outputs when upstream staging directory is absent.
              prefix = "#{pipeline.name}:"
              ledger.units.each do |uid, rec_paths|
                next unless uid.starts_with?(prefix)
                rec_paths.each do |rec_path|
                  active_outputs << Engine::CacheStore.remap_path(rec_path, remap_origin, remap_output)
                end
              end
            end
          end
        end

        units.each do |unit|
          unit.expected_outputs.each { |path| active_outputs << File.expand_path(path) }
          if recorded = ledger.units[unit.id]?
            recorded.each do |path|
              active_outputs << Engine::CacheStore.remap_path(path, remap_origin, remap_output)
            end
          end
        end
      end

      staging_dirs = [] of String
      if clean_staging
        if explicit_staged_root
          staging_dirs << ctx.res_root
        end
        if !output_root || clean_all
          config.pipelines.each do |pipeline|
            if pipeline.output.starts_with?("cache://")
              staging_dirs << ctx.resolve_output(pipeline.output)
            end
          end
          default_staging = File.join(ctx.cache_dir, "staging")
          staging_dirs << default_staging if Dir.exists?(default_staging)
        end
      end

      report = cache.clean(
        clean_cache: clean_cache,
        clean_stale: clean_stale,
        active_outputs: active_outputs,
        dry_run: dry_run,
        remove_godot_imports: config.target == "godot4",
        clean_staging: clean_staging,
        staging_dirs: staging_dirs,
        remap_origin_root: remap_origin,
        remap_output_root: remap_output
      )

      if run_gc
        gc_report = cache.gc(
          gc_unreferenced: clean_gc,
          max_age: max_age_span,
          max_size: max_size_bytes,
          dry_run: dry_run
        )
        report = Engine::CleanReport.new(
          cache_entries_removed: report.cache_entries_removed + gc_report.cache_entries_removed,
          blobs_removed: report.blobs_removed + gc_report.blobs_removed,
          stale_files_removed: report.stale_files_removed,
          staging_files_removed: report.staging_files_removed,
          bytes_freed: report.bytes_freed + gc_report.bytes_freed,
          dry_run: dry_run
        )
      end
      if json_output
        stdout.puts report.to_pretty_json
      else
        emit_clean_text(stdout, report)
      end
      0
    end

    private def self.assert_safe_staged_output_root!(ctx : Core::BuildContext) : Nil
      expanded_out = File.expand_path(ctx.res_root)
      raise ConfigError.new("Refusing to clean filesystem root '/' as staged --output-root") if expanded_out == "/"

      out_prefix = "#{expanded_out.rstrip('/')}/"
      protected_paths = [
        {"res_root", File.expand_path(ctx.origin_res_root)},
        {"source_root", File.expand_path(ctx.source_root)},
        {"manifest directory", File.expand_path(ctx.base_dir)},
        {"cache_dir", File.expand_path(ctx.cache_dir)},
      ]
      protected_paths.each do |(label, target_path)|
        if expanded_out == target_path || target_path.starts_with?(out_prefix)
          raise ConfigError.new("Refusing to clean protected #{label} path '#{target_path}' via --output-root '#{expanded_out}'")
        end
      end
    end

    private def self.handle_doctor(
      args : Array(String),
      manifest_path : String,
      manifest_explicit : Bool,
      stdout : IO,
      stderr : IO,
    ) : Int32
      profile : String? = nil
      strict = false
      json_output = false
      help_requested = false

      parser = OptionParser.new do |opts|
        opts.banner = "Usage: geode doctor [options]"
        opts.on("--profile NAME", "Build profile defined in geode.yml") { |v| profile = v }
        opts.on("--strict", "Treat warnings as errors (exit 2)") { strict = true }
        opts.on("--json", "Emit machine-readable JSON output") { json_output = true }
        opts.on("-h", "--help", "Show this help") { help_requested = true; stdout.puts opts }
      end
      parser.parse(args)
      return 0 if help_requested

      report = Reporting::Doctor.run(
        manifest_path: manifest_path,
        manifest_explicit: manifest_explicit,
        profile: profile,
        strict: strict
      )
      if json_output
        stdout.puts report.to_pretty_json
      else
        Reporting::Formatters.doctor_text(stdout, report)
      end
      report.passed? ? 0 : 2
    end

    private def self.handle_completions(args : Array(String), stdout : IO, stderr : IO) : Int32
      help_requested = false

      parser = OptionParser.new do |opts|
        opts.banner = "Usage: geode completions <bash|zsh|fish>"
        opts.on("--json", "Emit JSON error envelope on invalid arguments") { }
        opts.on("-h", "--help", "Show this help") { help_requested = true; stdout.puts opts }
      end
      parser.parse(args)
      return 0 if help_requested

      if args.size != 1
        raise ConfigError.new("geode completions requires one shell argument: bash, zsh, or fish")
      end

      stdout.print Completions.generate(args[0])
      0
    end

    private def self.parse_jobs(raw : String) : Int32
      parse_positive_int(raw, "--jobs")
    end

    private def self.parse_positive_int(raw : String, flag : String) : Int32
      val = raw.to_i?
      raise ConfigError.new("Invalid value '#{raw}' for #{flag} (expected positive integer)") unless val && val > 0
      val
    end

    private def self.parse_non_negative_int(raw : String, flag : String) : Int32
      val = raw.to_i?
      raise ConfigError.new("Invalid value '#{raw}' for #{flag} (expected non-negative integer)") unless val && val >= 0
      val
    end

    private def self.parse_u8(raw : String, flag : String) : UInt8
      val = raw.to_i?
      raise ConfigError.new("Invalid value '#{raw}' for #{flag} (expected 0..255)") unless val && val >= 0 && val <= 255
      val.to_u8
    end

    private def self.parse_unit_float(raw : String, flag : String) : Float64
      parse_bounded_float(raw, flag, 0.0, 1.0, "expected 0.0..1.0")
    end

    private def self.parse_percent_float(raw : String, flag : String) : Float64
      parse_bounded_float(raw, flag, 0.0, 100.0, "expected 0.0..100.0")
    end

    private def self.parse_non_negative_float(raw : String, flag : String) : Float64
      parse_bounded_float(raw, flag, 0.0, nil, "expected >= 0.0")
    end

    private def self.parse_positive_float(raw : String, flag : String) : Float64
      val = raw.to_f64?
      if val.nil? || val.nan? || val <= 0.0
        raise ConfigError.new("Invalid value '#{raw}' for #{flag} (expected > 0.0)")
      end
      val
    end

    private def self.parse_bounded_float(raw : String, flag : String, min : Float64, max : Float64?, label : String) : Float64
      val = raw.to_f64?
      if val.nil? || val.nan? || val < min || (max && val > max)
        raise ConfigError.new("Invalid value '#{raw}' for #{flag} (#{label})")
      end
      val
    end

    private def self.resolve_pipeline_selection(
      config : Manifest::Config,
      names : Array(String),
      tags : Array(String) = [] of String,
      include_deps : Bool = false,
    ) : Set(String)?
      return if names.empty? && tags.empty?

      by_name = {} of String => Manifest::PipelineEntry
      by_tag = Hash(String, Array(String)).new { |hash, key| hash[key] = [] of String }
      config.pipelines.each do |pipeline|
        by_name[pipeline.name] = pipeline
        pipeline.all_tags.each do |tag|
          by_tag[tag] << pipeline.name
        end
      end

      names.each do |name|
        unless by_name.has_key?(name)
          raise ConfigError.new("Unknown pipeline '#{name}' in --only (defined: #{by_name.keys.sort!.join(", ")})")
        end
      end

      tags.each do |tag|
        unless by_tag.has_key?(tag)
          available = by_tag.keys.sort!
          hint = available.empty? ? "none defined" : available.join(", ")
          raise ConfigError.new("Unknown tag '#{tag}' in --tag/--group (defined: #{hint})")
        end
      end

      selected = Set(String).new(names)
      tags.each do |tag|
        by_tag[tag].each { |pipe_name| selected << pipe_name }
      end

      if include_deps
        queue = selected.to_a
        until queue.empty?
          cur = queue.shift
          next unless pipeline = by_name[cur]?
          pipeline.depends_on.each do |dep|
            unless selected.includes?(dep)
              selected << dep
              queue << dep
            end
          end
        end
      end

      selected
    end

    private def self.resolve_scoped_cli_paths(
      positional_args : Array(String),
      pipeline_paths : Array(String)?,
      ctx : Core::BuildContext,
    ) : Array(String)?
      return pipeline_paths if positional_args.empty?

      resolved_args = positional_args.map do |raw|
        if raw.starts_with?("res://")
          cand = File.expand_path(raw.lchop("res://"), ctx.res_root)
          raise ConfigError.new("Scoped path not found: #{raw} (#{cand})") unless File.exists?(cand)
          cand
        else
          cwd_cand = File.expand_path(raw)
          if File.exists?(cwd_cand)
            cwd_cand
          else
            res_cand = File.expand_path(raw, ctx.res_root)
            raise ConfigError.new("Scoped path not found: #{raw}") unless File.exists?(res_cand)
            res_cand
          end
        end
      end

      combined = Set(String).new(resolved_args)
      pipeline_paths.try(&.each { |path| combined << path })
      combined.to_a.sort!
    end

    private def self.emit_dry_run_text(
      io : IO,
      ctx : Core::BuildContext,
      waves : Array(Array(Manifest::PipelineEntry)),
    ) : Nil
      io.puts "Geode dry-run plan"
      io.puts "  manifest:    #{ctx.manifest_path}"
      io.puts "  target:      #{ctx.manifest.target}"
      io.puts "  profile:     #{ctx.profile || "(default)"}"
      io.puts "  source_root: #{ctx.source_root}"
      io.puts "  res_root:    #{ctx.res_root}"
      io.puts "  cache_dir:   #{ctx.cache_dir}"
      io.puts "  waves:       #{waves.size}"

      waves.each_with_index do |wave, idx|
        io.puts "  Wave #{idx + 1}:"
        wave.each do |pipeline|
          deps = pipeline.depends_on.empty? ? "" : " (depends_on: #{pipeline.depends_on.join(", ")})"
          mj = pipeline.max_jobs ? " [max_jobs=#{pipeline.max_jobs}]" : ""
          io.puts "    - #{pipeline.name} [#{pipeline.provider}]#{mj} #{pipeline.source} -> #{pipeline.output}#{deps}"
        end
      end
    end

    private def self.emit_dry_run_json(
      io : IO,
      ctx : Core::BuildContext,
      waves : Array(Array(Manifest::PipelineEntry)),
    ) : Nil
      JSON.build(io) do |json|
        json.object do
          json.field "manifest", ctx.manifest_path
          json.field "target", ctx.manifest.target
          json.field "profile", ctx.profile
          json.field "source_root", ctx.source_root
          json.field "res_root", ctx.res_root
          json.field "cache_dir", ctx.cache_dir
          json.field "waves" do
            json.array do
              waves.each_with_index do |wave, idx|
                json.object do
                  json.field "wave", idx + 1
                  json.field "pipelines" do
                    json.array do
                      wave.each do |pipeline|
                        json.object do
                          json.field "name", pipeline.name
                          json.field "provider", pipeline.provider
                          if mj = pipeline.max_jobs
                            json.field "max_jobs", mj
                          end
                          json.field "source", ctx.resolve_source(pipeline.source)
                          json.field "output", ctx.resolve_output(pipeline.output)
                          json.field "depends_on", pipeline.depends_on
                        end
                      end
                    end
                  end
                end
              end
            end
          end
        end
      end
      io.puts
    end

    private def self.emit_build_text(io : IO, report : Engine::BuildReport) : Nil
      status = if report.failed_units > 0
                 "complete with failures"
               elsif !report.passed?
                 "failed strict checks"
               else
                 "complete"
               end
      io.puts "Geode build #{status} (#{report.target}, profile=#{report.profile || "default"})"
      failed_str = report.failed_units > 0 ? ", #{report.failed_units} failed" : ""
      io.puts "  units:     #{report.total_units} total (#{report.cooked_units} cooked, #{report.cached_units} cached#{failed_str})"
      io.puts "  artifacts: #{report.artifacts.size}"
      io.puts "  duration:  #{report.duration_ms.round(1)} ms"
      if pruned = report.cache_pruned_bytes
        io.puts "  cache gc:  #{Reporting::Formatters.format_bytes(pruned)} freed (max_cache_size)"
      end
      if mp = report.target_report.manifest_path
        io.puts "  manifest:  #{mp}"
      end
      if sp = report.target_report.sync_script_path
        io.puts "  sync script: #{sp}"
      end
      if gsync = report.godot_sync
        io.puts "  godot:     #{gsync.godot_passes} pass(es), #{gsync.imports_seeded} seeded, #{gsync.imports_modified} modified, #{gsync.glb_textures_synced} glb tex synced"
        gsync.diagnostics.each do |diag|
          io.puts "    [#{diag.severity}] #{diag.rule} (#{diag.path}): #{diag.message}"
        end
      end
      if usync = report.ue5_sync
        io.puts "  ue5 sync:  #{usync.assets_total} total (#{usync.assets_imported} imported, #{usync.assets_skipped} skipped)"
        usync.diagnostics.each do |diag|
          io.puts "    [#{diag.severity}] #{diag.rule} (#{diag.path}): #{diag.message}"
        end
      end

      unless report.failures.empty?
        io.puts "  failures (#{report.failures.size}):"
        report.failures.each do |fail|
          io.puts "    [#{fail.provider}] #{fail.unit_id}: #{fail.message}"
        end
      end

      unless report.warnings.empty?
        io.puts "  warnings (#{report.warnings.size}):"
        report.warnings.each do |diag|
          io.puts "    [#{diag.severity}] #{diag.rule} (#{diag.path}): #{diag.message}"
        end
      end
    end

    private def self.emit_clean_text(io : IO, report : Engine::CleanReport) : Nil
      prefix = report.dry_run? ? "Geode clean (dry-run)" : "Geode clean complete"
      io.puts prefix
      io.puts "  cache entries: #{report.cache_entries_removed}"
      io.puts "  blobs:         #{report.blobs_removed}"
      io.puts "  stale files:   #{report.stale_files_removed.size}"
      unless report.staging_files_removed.empty?
        io.puts "  staging files: #{report.staging_files_removed.size}"
      end
      io.puts "  bytes freed:   #{report.bytes_freed}"
    end
  end
end
