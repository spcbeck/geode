require "json"

module Geode
  module Engine
    # Configuration options for `Watcher.run`.
    struct WatchOptions
      getter debounce_ms : Int32
      getter max_cycles : Int32?
      getter? initial_build : Bool
      getter? trap_signals : Bool
      getter settle_ms : Int32
      getter? keep_going : Bool
      getter? clean_stale : Bool
      getter verbosity : Core::Verbosity

      def initialize(
        @debounce_ms : Int32 = 250,
        @max_cycles : Int32? = nil,
        @initial_build : Bool = true,
        @trap_signals : Bool = true,
        @settle_ms : Int32 = 0,
        @keep_going : Bool = false,
        @clean_stale : Bool = false,
        @verbosity : Core::Verbosity = Core::Verbosity::Normal,
      )
      end
    end

    # Summary returned by `Watcher.run`.
    struct WatchReport
      include JSON::Serializable

      getter cycles : Int32
      getter rebuilds : Int32
      getter cooked_units : Int32
      getter cached_units : Int32
      getter failures : Int32
      getter? passed : Bool = true
      getter? stopped_by_signal : Bool = false
      getter stale_files_removed : Int32 = 0

      def initialize(
        @cycles : Int32 = 0,
        @rebuilds : Int32 = 0,
        @cooked_units : Int32 = 0,
        @cached_units : Int32 = 0,
        @failures : Int32 = 0,
        @passed : Bool = true,
        @stopped_by_signal : Bool = false,
        @stale_files_removed : Int32 = 0,
      )
      end
    end

    # Thread-safe stop flag used to request graceful `Watcher.run` shutdown.
    class StopSignal
      def initialize(stopped : Bool = false)
        @stopped = Atomic(Bool).new(stopped)
      end

      def stop! : Nil
        @stopped.set(true)
      end

      def stopped? : Bool
        @stopped.get
      end
    end

    # Debounced incremental watcher over `source_root` and `geode.yml`.
    module Watcher
      alias FileStamp = {Int64, Int64}

      def self.run(
        manifest_path : String,
        profile : String? = nil,
        only : Set(String)? = nil,
        jobs : Int32 = Geode.default_jobs,
        options : WatchOptions = WatchOptions.new,
        registry : Providers::Registry = Geode.default_registry,
        stdout : IO = STDOUT,
        stderr : IO = STDERR,
        stop_signal : StopSignal? = nil,
      ) : WatchReport
        if options.debounce_ms < 10
          raise ConfigError.new("Watch --debounce-ms must be >= 10 (got #{options.debounce_ms})")
        end
        if options.settle_ms < 0
          raise ConfigError.new("Watch --settle-ms must be >= 0 (got #{options.settle_ms})")
        end
        if max_c = options.max_cycles
          raise ConfigError.new("Watch --max-cycles must be >= 1 (got #{max_c})") if max_c < 1
        end

        expanded_manifest = File.expand_path(manifest_path)
        config = Geode.load_manifest(expanded_manifest, profile: profile)
        ctx = build_context(config, expanded_manifest, profile, only, jobs, options)
        target = Targets.resolve(config.target)
        cache = CacheStore.new(ctx.cache_dir)

        cycles = 0
        rebuilds = 0
        cooked_units = 0
        cached_units = 0
        failures = 0
        stale_files_removed = 0

        local_stop = StopSignal.new
        signal_triggered = Atomic(Bool).new(false)
        if options.trap_signals?
          # ameba:disable Lint/SignalTrap
          Signal::INT.trap do
            signal_triggered.set(true)
            local_stop.stop!
          end
          # ameba:disable Lint/SignalTrap
          Signal::TERM.trap do
            signal_triggered.set(true)
            local_stop.stop!
          end
        end

        begin
          quiet = options.verbosity.quiet?
          progress_io = options.verbosity.verbose? ? stdout : nil

          if options.initial_build?
            begin
              plan = Planner.plan(ctx, registry, defer_dependent_waves: true)
              report = Executor.run(plan, ctx, registry, target, cache, progress_io: progress_io)
              cooked_units += report.cooked_units
              cached_units += report.cached_units
              failures += report.failed_units
              if !quiet
                stdout.puts "[watch] Initial build: #{report.cooked_units} cooked, #{report.cached_units} cached (#{report.duration_ms.round(1)} ms)"
              end
              if options.keep_going? && report.failed_units > 0
                report.failures.each { |fail| stderr.puts "[watch] Unit failed (#{fail.unit_id}): #{fail.message}" }
              end
            rescue ex : Error | File::Error
              failures += 1
              stderr.puts "[watch] Initial build error: #{ex.message}"
            end
          end

          prev_snapshot = snapshot_watched_files(expanded_manifest, config, ctx, only)
          unless quiet
            stdout.puts "[watch] Monitoring #{expanded_manifest} (#{prev_snapshot.size} file(s), debounce=#{options.debounce_ms}ms)"
            stdout.flush
          end

          loop do
            break if stop_requested?(local_stop, stop_signal)
            if max_c = options.max_cycles
              break if cycles >= max_c
            end

            sleep_interruptible(options.debounce_ms, local_stop, stop_signal)
            break if stop_requested?(local_stop, stop_signal)
            cycles += 1

            cur_snapshot = snapshot_watched_files(expanded_manifest, config, ctx, only)
            changed = diff_snapshots(prev_snapshot, cur_snapshot)
            next if changed.empty?

            if options.settle_ms > 0
              5.times do
                break if stop_requested?(local_stop, stop_signal)
                sleep_interruptible(options.settle_ms, local_stop, stop_signal)
                settled = snapshot_watched_files(expanded_manifest, config, ctx, only)
                extra = diff_snapshots(cur_snapshot, settled)
                cur_snapshot = settled
                break if extra.empty?
                changed = (changed + extra).uniq!.sort!
              end
            end

            removed_paths = prev_snapshot.keys.reject { |path| cur_snapshot.has_key?(path) }
            prev_snapshot = cur_snapshot

            begin
              config_paths = watched_config_paths(expanded_manifest, config, ctx)
              manifest_changed = changed.any? { |path| config_paths.includes?(File.expand_path(path)) }
              rebuild_only = only

              if manifest_changed
                config = Geode.load_manifest(expanded_manifest, profile: profile)
                ctx = build_context(config, expanded_manifest, profile, only, jobs, options)
                target = Targets.resolve(config.target)
                cache = CacheStore.new(ctx.cache_dir)
              else
                affected = affected_pipelines(config, ctx, changed, only)
                next if affected.empty? && removed_paths.empty?
                rebuild_only = affected
              end

              unless rebuild_only.try(&.empty?)
                rebuild_ctx = build_context(config, expanded_manifest, profile, rebuild_only, jobs, options)
                plan = Planner.plan(rebuild_ctx, registry, defer_dependent_waves: true)
                report = Executor.run(plan, rebuild_ctx, registry, target, cache, progress_io: progress_io)

                rebuilds += 1
                cooked_units += report.cooked_units
                cached_units += report.cached_units
                failures += report.failed_units
                unless quiet
                  stdout.puts "[watch] Rebuild ##{rebuilds} (#{changed.size} change(s)): #{report.cooked_units} cooked, #{report.cached_units} cached (#{report.duration_ms.round(1)} ms)"
                  stdout.flush
                end
                if options.keep_going? && report.failed_units > 0
                  report.failures.each { |fail| stderr.puts "[watch] Unit failed (#{fail.unit_id}): #{fail.message}" }
                  stderr.flush
                end
              end

              if options.clean_stale? && !removed_paths.empty?
                cleaned = clean_stale_outputs(config, expanded_manifest, profile, jobs, registry, cache)
                if !cleaned.stale_files_removed.empty?
                  stale_files_removed += cleaned.stale_files_removed.size
                  unless quiet
                    stdout.puts "[watch] Pruned #{cleaned.stale_files_removed.size} stale output(s)"
                    stdout.flush
                  end
                end
              end
            rescue ex : Error | File::Error
              failures += 1
              stderr.puts "[watch] Error: #{ex.message}"
              stderr.flush
            end

            prev_snapshot = snapshot_watched_files(expanded_manifest, config, ctx, only)
          end

          if stop_requested?(local_stop, stop_signal) && !quiet
            stdout.puts "[watch] Stopped after #{cycles} cycle(s), #{rebuilds} rebuild(s) (#{cooked_units} cooked, #{cached_units} cached, #{failures} failure(s))"
            stdout.flush
          end

          WatchReport.new(
            cycles: cycles,
            rebuilds: rebuilds,
            cooked_units: cooked_units,
            cached_units: cached_units,
            failures: failures,
            passed: failures == 0,
            stopped_by_signal: signal_triggered.get,
            stale_files_removed: stale_files_removed
          )
        ensure
          if options.trap_signals?
            Signal::INT.reset
            Signal::TERM.reset
          end
        end
      end

      private def self.build_context(
        config : Manifest::Config,
        manifest_path : String,
        profile : String?,
        only : Set(String)?,
        jobs : Int32,
        options : WatchOptions,
      ) : Core::BuildContext
        Core::BuildContext.new(
          manifest: config,
          manifest_path: manifest_path,
          profile: profile,
          only: only,
          jobs: jobs,
          keep_going: options.keep_going?,
          verbosity: options.verbosity
        )
      end

      private def self.stop_requested?(local_stop : StopSignal, external_stop : StopSignal?) : Bool
        local_stop.stopped? || (external_stop.try(&.stopped?) == true)
      end

      private def self.sleep_interruptible(total_ms : Int32, local_stop : StopSignal, external_stop : StopSignal?) : Nil
        remaining = total_ms
        while remaining > 0
          break if stop_requested?(local_stop, external_stop)
          slice = Math.min(remaining, 20)
          sleep slice.milliseconds
          remaining -= slice
        end
      end

      private def self.clean_stale_outputs(
        config : Manifest::Config,
        manifest_path : String,
        profile : String?,
        jobs : Int32,
        registry : Providers::Registry,
        cache : CacheStore,
      ) : CleanReport
        full_ctx = Core::BuildContext.new(manifest: config, manifest_path: manifest_path, profile: profile, only: nil, jobs: jobs)
        full_plan = Planner.plan(full_ctx, registry, defer_dependent_waves: true)
        ledger = cache.load_ledger
        active_outputs = Set(String).new

        full_plan.all_units.each do |unit|
          unit.expected_outputs.each { |path| active_outputs << File.expand_path(path) }
          if recorded = ledger.units[unit.id]?
            recorded.each { |path| active_outputs << File.expand_path(path) }
          end
        end
        full_plan.waves.each do |wave|
          wave.pipelines.each do |pipeline|
            next if pipeline.depends_on.empty?
            begin
              units = registry.fetch(pipeline.provider).discover(pipeline, full_ctx)
              units.each do |unit|
                unit.expected_outputs.each { |path| active_outputs << File.expand_path(path) }
                if recorded = ledger.units[unit.id]?
                  recorded.each { |path| active_outputs << File.expand_path(path) }
                end
              end
            rescue ProviderError
              prefix = "#{pipeline.name}:"
              ledger.units.each do |uid, paths|
                next unless uid.starts_with?(prefix)
                paths.each { |path| active_outputs << File.expand_path(path) }
              end
            end
          end
        end

        cache.clean(
          clean_cache: false,
          clean_stale: true,
          active_outputs: active_outputs,
          dry_run: false,
          remove_godot_imports: config.target == "godot4"
        )
      end

      # Returns all pipeline names whose source overlaps `changed_paths`, plus transitive `depends_on` dependents.
      def self.affected_pipelines(
        config : Manifest::Config,
        ctx : Core::BuildContext,
        changed_paths : Array(String),
        only : Set(String)? = nil,
      ) : Set(String)
        direct = Set(String).new

        config.pipelines.each do |pipeline|
          next if only && !only.includes?(pipeline.name)
          src = File.expand_path(ctx.resolve_pipeline_source(pipeline))

          hit = changed_paths.any? do |changed_file|
            expanded = File.expand_path(changed_file)
            expanded == src || expanded.starts_with?(src + File::SEPARATOR)
          end
          unless hit
            ["anim_config", "nine_slice_config"].each do |opt_key|
              if rel = pipeline.option_string(opt_key)
                sidecar = File.expand_path(rel, ctx.base_dir)
                if changed_paths.any? { |c| File.expand_path(c) == sidecar }
                  hit = true
                  break
                end
              end
            end
          end
          direct << pipeline.name if hit
        end

        return direct if direct.empty?

        # Propagate transitively to downstream pipelines via `depends_on`.
        affected = direct.dup
        loop do
          added = false
          config.pipelines.each do |pipeline|
            next if affected.includes?(pipeline.name)
            next if only && !only.includes?(pipeline.name)
            if pipeline.depends_on.any? { |dep| affected.includes?(dep) }
              affected << pipeline.name
              added = true
            end
          end
          break unless added
        end

        affected
      end

      private def self.snapshot_watched_files(
        manifest_path : String,
        config : Manifest::Config,
        ctx : Core::BuildContext,
        only : Set(String)?,
      ) : Hash(String, FileStamp)
        snap = {} of String => FileStamp
        record_file_stamp(snap, manifest_path)

        if cfg_path = config.godot.try(&.import_config)
          record_file_stamp(snap, File.expand_path(cfg_path, ctx.base_dir))
        end
        if imports = config.imports
          (imports.luster_manifests + imports.chime_manifests + imports.facet_pipelines + imports.facet_budgets).each do |rel|
            record_file_stamp(snap, File.expand_path(rel, ctx.base_dir))
          end
        end

        config.pipelines.each do |pipeline|
          next if only && !only.includes?(pipeline.name)
          src = File.expand_path(ctx.resolve_pipeline_source(pipeline))
          if File.file?(src)
            record_file_stamp(snap, src)
          elsif Dir.exists?(src)
            walk_source_stamps(src, snap)
          end
          ["anim_config", "nine_slice_config"].each do |opt_key|
            if rel = pipeline.option_string(opt_key)
              record_file_stamp(snap, File.expand_path(rel, ctx.base_dir))
            end
          end
        end

        snap
      end

      private def self.watched_config_paths(
        manifest_path : String,
        config : Manifest::Config,
        ctx : Core::BuildContext,
      ) : Set(String)
        paths = Set(String).new
        paths << File.expand_path(manifest_path)
        if cfg_path = config.godot.try(&.import_config)
          paths << File.expand_path(cfg_path, ctx.base_dir)
        end
        if imports = config.imports
          (imports.luster_manifests + imports.chime_manifests + imports.facet_pipelines + imports.facet_budgets).each do |rel|
            paths << File.expand_path(rel, ctx.base_dir)
          end
        end
        paths
      end

      private def self.walk_source_stamps(dir : String, snap : Hash(String, FileStamp)) : Nil
        Dir.children(dir).each do |entry|
          next if Providers::Helpers::SKIP_DIRS.includes?(entry)
          full = File.join(dir, entry)
          next if File.symlink?(full)
          if File.directory?(full)
            walk_source_stamps(full, snap)
          elsif File.file?(full)
            record_file_stamp(snap, full)
          end
        end
      end

      private def self.record_file_stamp(snap : Hash(String, FileStamp), path : String) : Nil
        info = File.info?(path)
        return unless info && info.file?
        snap[File.expand_path(path)] = {info.modification_time.to_unix_ms, info.size.to_i64}
      end

      private def self.diff_snapshots(
        prev : Hash(String, FileStamp),
        cur : Hash(String, FileStamp),
      ) : Array(String)
        changed = Set(String).new
        cur.each do |path, stamp|
          changed << path if prev[path]? != stamp
        end
        prev.each_key do |path|
          changed << path unless cur.has_key?(path)
        end
        changed.to_a.sort!
      end
    end
  end
end
