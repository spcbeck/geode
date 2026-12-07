require "json"

module Geode
  module Engine
    # Configuration options for `Watcher.run`.
    struct WatchOptions
      getter debounce_ms : Int32
      getter max_cycles : Int32?
      getter? initial_build : Bool

      def initialize(
        @debounce_ms : Int32 = 250,
        @max_cycles : Int32? = nil,
        @initial_build : Bool = true,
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

      def initialize(
        @cycles : Int32 = 0,
        @rebuilds : Int32 = 0,
        @cooked_units : Int32 = 0,
        @cached_units : Int32 = 0,
        @failures : Int32 = 0,
      )
      end
    end

    # Debounced incremental watcher over `source_root` and `geode.yml`.
    module Watcher
      alias FileStamp = {Int64, Int64}

      def self.run(
        manifest_path : String,
        profile : String? = nil,
        only : Set(String)? = nil,
        jobs : Int32 = 4,
        options : WatchOptions = WatchOptions.new,
        registry : Providers::Registry = Geode.default_registry,
        stdout : IO = STDOUT,
        stderr : IO = STDERR,
      ) : WatchReport
        if options.debounce_ms < 10
          raise ConfigError.new("Watch --debounce-ms must be >= 10 (got #{options.debounce_ms})")
        end
        if max_c = options.max_cycles
          raise ConfigError.new("Watch --max-cycles must be >= 1 (got #{max_c})") if max_c < 1
        end

        expanded_manifest = File.expand_path(manifest_path)
        config = Geode.load_manifest(expanded_manifest, profile: profile)
        ctx = Core::BuildContext.new(
          manifest: config,
          manifest_path: expanded_manifest,
          profile: profile,
          only: only,
          jobs: jobs
        )
        target = Targets.resolve(config.target)
        cache = CacheStore.new(ctx.cache_dir)

        cycles = 0
        rebuilds = 0
        cooked_units = 0
        cached_units = 0
        failures = 0

        if options.initial_build?
          begin
            plan = Planner.plan(ctx, registry)
            report = Executor.run(plan, ctx, registry, target, cache)
            cooked_units += report.cooked_units
            cached_units += report.cached_units
            stdout.puts "[watch] Initial build: #{report.cooked_units} cooked, #{report.cached_units} cached (#{report.duration_ms.round(1)} ms)"
          rescue ex : Error
            failures += 1
            stderr.puts "[watch] Initial build error: #{ex.message}"
          end
        end

        prev_snapshot = snapshot_watched_files(expanded_manifest, config, ctx, only)
        stdout.puts "[watch] Monitoring #{expanded_manifest} (#{prev_snapshot.size} file(s), debounce=#{options.debounce_ms}ms)"
        stdout.flush

        loop do
          if max_c = options.max_cycles
            break if cycles >= max_c
          end

          sleep options.debounce_ms.milliseconds
          cycles += 1

          cur_snapshot = snapshot_watched_files(expanded_manifest, config, ctx, only)
          changed = diff_snapshots(prev_snapshot, cur_snapshot)
          prev_snapshot = cur_snapshot
          next if changed.empty?

          begin
            manifest_changed = changed.includes?(expanded_manifest)
            rebuild_only = only

            if manifest_changed
              config = Geode.load_manifest(expanded_manifest, profile: profile)
              ctx = Core::BuildContext.new(
                manifest: config,
                manifest_path: expanded_manifest,
                profile: profile,
                only: only,
                jobs: jobs
              )
              target = Targets.resolve(config.target)
              cache = CacheStore.new(ctx.cache_dir)
            else
              affected = affected_pipelines(config, ctx, changed, only)
              next if affected.empty?
              rebuild_only = affected
            end

            rebuild_ctx = Core::BuildContext.new(
              manifest: config,
              manifest_path: expanded_manifest,
              profile: profile,
              only: rebuild_only,
              jobs: jobs
            )
            plan = Planner.plan(rebuild_ctx, registry)
            report = Executor.run(plan, rebuild_ctx, registry, target, cache)

            rebuilds += 1
            cooked_units += report.cooked_units
            cached_units += report.cached_units
            stdout.puts "[watch] Rebuild ##{rebuilds} (#{changed.size} change(s)): #{report.cooked_units} cooked, #{report.cached_units} cached (#{report.duration_ms.round(1)} ms)"
            stdout.flush
          rescue ex : Error
            failures += 1
            stderr.puts "[watch] Error: #{ex.message}"
            stderr.flush
          end

          prev_snapshot = snapshot_watched_files(expanded_manifest, config, ctx, only)
        end

        WatchReport.new(
          cycles: cycles,
          rebuilds: rebuilds,
          cooked_units: cooked_units,
          cached_units: cached_units,
          failures: failures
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
          src = File.expand_path(ctx.resolve_source(pipeline.source))

          hit = changed_paths.any? do |changed_file|
            expanded = File.expand_path(changed_file)
            expanded == src || expanded.starts_with?(src + File::SEPARATOR)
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

        config.pipelines.each do |pipeline|
          next if only && !only.includes?(pipeline.name)
          src = File.expand_path(ctx.resolve_source(pipeline.source))
          if File.file?(src)
            record_file_stamp(snap, src)
          elsif Dir.exists?(src)
            walk_source_stamps(src, snap)
          end
        end

        snap
      end

      private def self.walk_source_stamps(dir : String, snap : Hash(String, FileStamp)) : Nil
        Dir.children(dir).each do |entry|
          next if Providers::Helpers::SKIP_DIRS.includes?(entry)
          full = File.join(dir, entry)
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
