require "digest/sha256"
require "file_utils"
require "json"
require "wait_group"

module Geode
  module Engine
    # Failure detail recorded for a unit when `BuildContext#keep_going?` is enabled.
    struct UnitFailure
      include JSON::Serializable

      getter unit_id : String
      getter pipeline : String
      getter provider : String
      getter message : String

      def initialize(
        @unit_id : String,
        @pipeline : String,
        @provider : String,
        @message : String,
      )
      end
    end

    # Summary returned by `Executor.run`.
    struct BuildReport
      include JSON::Serializable

      getter profile : String?
      getter target : String
      getter total_units : Int32
      getter cooked_units : Int32
      getter cached_units : Int32
      getter failed_units : Int32 = 0
      getter failures : Array(UnitFailure) = [] of UnitFailure
      getter artifacts : Array(Core::Artifact)
      getter warnings : Array(Core::Diagnostic)
      getter target_report : Targets::TargetBuildReport
      getter duration_ms : Float64
      getter? passed : Bool = true
      @[JSON::Field(emit_null: false)]
      getter output_root : String? = nil
      getter? cow_staged : Bool = false
      @[JSON::Field(emit_null: false)]
      getter cache_pruned_bytes : Int64? = nil
      @[JSON::Field(emit_null: false)]
      getter godot_sync : Targets::GodotSyncReport? = nil
      @[JSON::Field(emit_null: false)]
      getter ue5_sync : Targets::Unreal5SyncReport? = nil

      def initialize(
        @profile : String?,
        @target : String,
        @total_units : Int32,
        @cooked_units : Int32,
        @cached_units : Int32,
        @artifacts : Array(Core::Artifact),
        @warnings : Array(Core::Diagnostic),
        @target_report : Targets::TargetBuildReport,
        @duration_ms : Float64,
        @failed_units : Int32 = 0,
        @failures : Array(UnitFailure) = [] of UnitFailure,
        @output_root : String? = nil,
        @cow_staged : Bool = false,
        @passed : Bool = true,
        @cache_pruned_bytes : Int64? = nil,
        @godot_sync : Targets::GodotSyncReport? = nil,
        @ue5_sync : Targets::Unreal5SyncReport? = nil,
      )
      end

      def with_godot_sync(sync : Targets::GodotSyncReport) : BuildReport
        BuildReport.new(
          profile: @profile,
          target: @target,
          total_units: @total_units,
          cooked_units: @cooked_units,
          cached_units: @cached_units,
          artifacts: @artifacts,
          warnings: @warnings,
          target_report: @target_report,
          duration_ms: @duration_ms,
          failed_units: @failed_units,
          failures: @failures,
          output_root: @output_root,
          cow_staged: @cow_staged,
          passed: @passed && sync.passed?,
          cache_pruned_bytes: @cache_pruned_bytes,
          godot_sync: sync,
          ue5_sync: @ue5_sync
        )
      end

      def with_ue5_sync(sync : Targets::Unreal5SyncReport) : BuildReport
        BuildReport.new(
          profile: @profile,
          target: @target,
          total_units: @total_units,
          cooked_units: @cooked_units,
          cached_units: @cached_units,
          artifacts: @artifacts,
          warnings: @warnings,
          target_report: @target_report,
          duration_ms: @duration_ms,
          failed_units: @failed_units,
          failures: @failures,
          output_root: @output_root,
          cow_staged: @cow_staged,
          passed: @passed && sync.passed?,
          cache_pruned_bytes: @cache_pruned_bytes,
          godot_sync: @godot_sync,
          ue5_sync: sync
        )
      end
    end

    # Executes a `BuildPlan` wave-by-wave using content-addressed caching and bounded worker parallelism.
    module Executor
      private alias UnitSlotResult = {Core::CookOutcome?, Exception?}

      def self.run(
        plan : BuildPlan,
        ctx : Core::BuildContext,
        registry : Providers::Registry,
        target : Target,
        cache : CacheStore,
        progress_io : IO? = nil,
      ) : BuildReport
        ctx.with_decode_limits do
          run_inner(plan, ctx, registry, target, cache, progress_io)
        end
      end

      private def self.run_inner(
        plan : BuildPlan,
        ctx : Core::BuildContext,
        registry : Providers::Registry,
        target : Target,
        cache : CacheStore,
        progress_io : IO? = nil,
      ) : BuildReport
        started = Time.instant
        warnings = Manifest::Loader.audit(ctx.manifest, registry, ctx.manifest_path)
        warnings.concat(target.validate_project(ctx))
        all_artifacts = [] of Core::Artifact
        all_failures = [] of UnitFailure
        failed_pipelines = Set(String).new
        unit_outputs = {} of String => Array(String)
        unit_keys = {} of String => String
        pipeline_hashes = cache.load_ledger.pipeline_hashes.dup
        total_units_executed = 0
        cooked_count = 0
        cached_count = 0
        log_mutex = Sync::Mutex.new
        verbose = ctx.verbosity.verbose? && !progress_io.nil?

        plan.waves.each do |wave|
          pre_by_pipeline = Hash(String, Array(Core::WorkUnit)).new { |hash, key| hash[key] = [] of Core::WorkUnit }
          wave.units.each { |unit| pre_by_pipeline[unit.pipeline.name] << unit }

          wave_units = [] of Core::WorkUnit
          wave.pipelines.each do |pipeline|
            if !pipeline.depends_on.empty?
              failed_dep = pipeline.depends_on.find { |dep| failed_pipelines.includes?(dep) }
              if failed_dep && ctx.keep_going?
                reason = "Skipped because upstream pipeline '#{failed_dep}' failed"
                all_failures << UnitFailure.new(
                  unit_id: "#{pipeline.name}:*",
                  pipeline: pipeline.name,
                  provider: pipeline.provider,
                  message: reason
                )
                failed_pipelines << pipeline.name
                log_progress(progress_io, log_mutex, "  [skipped] #{pipeline.name}: #{reason}") if verbose
                next
              end
              wave_units.concat(Planner.discover_pipeline_units(pipeline, ctx, registry))
            else
              wave_units.concat(pre_by_pipeline[pipeline.name])
            end
          end

          by_pipeline = Hash(String, Array(Core::Artifact)).new { |hash, key| hash[key] = [] of Core::Artifact }

          unless wave_units.empty?
            total_units_executed += wave_units.size

            log_progress(progress_io, log_mutex, "[wave #{wave.wave_index}/#{plan.waves.size}] #{wave_units.size} unit(s)") if verbose

            runnable = [] of Core::WorkUnit
            wave_units.each do |unit|
              if ctx.keep_going?
                failed_dep = unit.depends_on_pipelines.find { |dep| failed_pipelines.includes?(dep) }
                if failed_dep
                  reason = "Skipped because upstream pipeline '#{failed_dep}' failed"
                  all_failures << UnitFailure.new(
                    unit_id: unit.id,
                    pipeline: unit.pipeline.name,
                    provider: unit.provider_name,
                    message: reason
                  )
                  failed_pipelines << unit.pipeline.name
                  log_progress(progress_io, log_mutex, "  [skipped] #{unit.id}: #{reason}") if verbose
                  next
                end
              end
              runnable << unit
            end

            unless runnable.empty?
              upstream_snapshot = pipeline_hashes.dup
              results = run_wave(runnable, ctx, registry, cache, upstream_snapshot, progress_io, log_mutex, verbose)

              runnable.each_with_index do |unit, idx|
                outcome, err = results[idx]
                if err
                  all_failures << UnitFailure.new(
                    unit_id: unit.id,
                    pipeline: unit.pipeline.name,
                    provider: unit.provider_name,
                    message: err.message || err.class.name
                  )
                  failed_pipelines << unit.pipeline.name
                  next
                end

                next unless outcome
                if outcome.cached?
                  cached_count += 1
                else
                  cooked_count += 1
                end

                warnings.concat(outcome.warnings)
                all_artifacts.concat(outcome.artifacts)
                unit_outputs[unit.id] = outcome.artifacts.map(&.path)
                if ck = outcome.cache_key
                  unit_keys[unit.id] = ck
                end
                by_pipeline[unit.pipeline.name].concat(outcome.artifacts)
              end
            end
          end

          wave.pipelines.each do |pipeline|
            arts = by_pipeline[pipeline.name]? || [] of Core::Artifact
            next if failed_pipelines.includes?(pipeline.name)
            unless ctx.path_scoped?
              if pipeline.output.starts_with?("cache://") && !ctx.staged_output?
                staging_dir = File.expand_path(ctx.resolve_output(pipeline.output))
                shared_dir = shared_staging_dir?(pipeline, staging_dir, ctx)
                active_set = arts.map { |art| File.expand_path(art.path) }.to_set
                cache.prune_pipeline_staging(pipeline.name, staging_dir, active_set, shared_dir: shared_dir)
              end
              pipeline_hashes[pipeline.name] = hash_pipeline_artifacts(arts)
            end
          end
        end

        unless ctx.staged_output?
          recorded_hashes = ctx.path_scoped? ? nil : pipeline_hashes
          cache.record_outputs(unit_outputs, recorded_hashes, unit_keys: unit_keys)
        end
        cache.flush_stat_cache

        cache_pruned_bytes : Int64? = nil
        if !ctx.staged_output? && !ctx.dry_run?
          if max_cache = ctx.manifest.max_cache_size
            limit = Core::Units.parse_bytes(max_cache)
            if pruned = cache.prune_to_max_size(limit)
              cache_pruned_bytes = pruned.bytes_freed if pruned.bytes_freed > 0
            end
          end
        end

        target_report = target.post_build(ctx, all_artifacts)
        warnings.concat(target_report.diagnostics)

        elapsed = (Time.instant - started).total_milliseconds
        bake_error = target_report.diagnostics.any? { |diag| diag.rule.starts_with?("godot4.bake_shaders.") && diag.error? }
        strict_diag_fail = ctx.strict? && warnings.any? { |diag| diag.error? || diag.warning? }
        passed = all_failures.empty? && !bake_error && !strict_diag_fail
        BuildReport.new(
          profile: ctx.profile,
          target: target.name,
          total_units: total_units_executed,
          cooked_units: cooked_count,
          cached_units: cached_count,
          failed_units: all_failures.size,
          failures: all_failures,
          artifacts: all_artifacts,
          warnings: warnings,
          target_report: target_report,
          duration_ms: elapsed,
          output_root: ctx.staged_output? ? ctx.res_root : nil,
          cow_staged: ctx.cow_staged?,
          passed: passed,
          cache_pruned_bytes: cache_pruned_bytes
        )
      end

      private def self.run_wave(
        units : Array(Core::WorkUnit),
        ctx : Core::BuildContext,
        registry : Providers::Registry,
        cache : CacheStore,
        upstream_hashes : Hash(String, String),
        progress_io : IO?,
        log_mutex : Sync::Mutex,
        verbose : Bool,
      ) : Array(UnitSlotResult)
        results = Array(UnitSlotResult?).new(units.size, nil)

        if units.none?(&.pipeline.max_jobs)
          indexed = units.map_with_index { |unit, idx| {idx, unit} }
          run_indexed_batch(indexed, ctx.jobs, results, ctx, registry, cache, upstream_hashes, progress_io, log_mutex, verbose)
          return results.map(&.as(UnitSlotResult))
        end

        constrained = Hash(String, Array({Int32, Core::WorkUnit})).new { |hash, key| hash[key] = [] of {Int32, Core::WorkUnit} }
        pipeline_limits = {} of String => Int32
        unconstrained = [] of {Int32, Core::WorkUnit}

        units.each_with_index do |unit, idx|
          if mj = unit.pipeline.max_jobs
            constrained[unit.pipeline.name] << {idx, unit}
            pipeline_limits[unit.pipeline.name] = mj
          else
            unconstrained << {idx, unit}
          end
        end

        constrained.each do |pipeline_name, batch|
          limit = Math.min(ctx.jobs, pipeline_limits[pipeline_name])
          run_indexed_batch(batch, limit, results, ctx, registry, cache, upstream_hashes, progress_io, log_mutex, verbose)
        end

        unless unconstrained.empty?
          run_indexed_batch(unconstrained, ctx.jobs, results, ctx, registry, cache, upstream_hashes, progress_io, log_mutex, verbose)
        end

        results.map(&.as(UnitSlotResult))
      end

      private def self.run_indexed_batch(
        batch : Array({Int32, Core::WorkUnit}),
        max_workers : Int32,
        results : Array(UnitSlotResult?),
        ctx : Core::BuildContext,
        registry : Providers::Registry,
        cache : CacheStore,
        upstream_hashes : Hash(String, String),
        progress_io : IO?,
        log_mutex : Sync::Mutex,
        verbose : Bool,
      ) : Nil
        worker_count = Math.max(1, Math.min(max_workers, batch.size))
        inner_jobs = Math.max(1, max_workers // worker_count)
        batch.each { |(_, unit)| ctx.set_unit_jobs(unit.id, inner_jobs) }

        {% unless flag?(:without_mt) %}
          if worker_count > 1
            batch.map { |(_, unit)| unit.output_dir }.uniq.each { |dir| Providers::Helpers.ensure_dir(dir) }
            pool = Parallel.acquire_pool(worker_count)
            next_idx = Atomic(Int32).new(0)
            wg = WaitGroup.new(worker_count)

            worker_count.times do
              pool.spawn do
                begin
                  loop do
                    pos = next_idx.add(1)
                    break if pos >= batch.size
                    orig_idx, unit = batch[pos]
                    results[orig_idx] = execute_unit_slot(unit, ctx, registry, cache, upstream_hashes, progress_io, log_mutex, verbose)
                  end
                ensure
                  wg.done
                end
              end
            end

            wg.wait
            unless ctx.keep_going?
              results.each do |slot|
                if slot && (err = slot[1])
                  raise err
                end
              end
            end
            return
          end
        {% end %}

        batch.each do |orig_idx, unit|
          slot = execute_unit_slot(unit, ctx, registry, cache, upstream_hashes, progress_io, log_mutex, verbose)
          if !ctx.keep_going? && (err = slot[1])
            raise err
          end
          results[orig_idx] = slot
        end
      end

      private def self.execute_unit_slot(
        unit : Core::WorkUnit,
        ctx : Core::BuildContext,
        registry : Providers::Registry,
        cache : CacheStore,
        upstream_hashes : Hash(String, String),
        progress_io : IO?,
        log_mutex : Sync::Mutex,
        verbose : Bool,
      ) : UnitSlotResult
        outcome = execute_unit(unit, ctx, registry, cache, upstream_hashes)
        if verbose
          status_line = if outcome.cached?
                          "  [cached] #{unit.id}"
                        else
                          "  [cooked] #{unit.id} (#{outcome.duration_ms.round(1)} ms)"
                        end
          log_progress(progress_io, log_mutex, status_line)
        end
        {outcome, nil}
      rescue ex : Exception
        log_progress(progress_io, log_mutex, "  [failed] #{unit.id}: #{ex.message || ex.class.name}") if verbose
        {nil, ex}
      end

      private def self.execute_unit(
        unit : Core::WorkUnit,
        ctx : Core::BuildContext,
        registry : Providers::Registry,
        cache : CacheStore,
        upstream_hashes : Hash(String, String),
      ) : Core::CookOutcome
        provider = registry.fetch(unit.provider_name)
        key = cache.compute_key(unit, provider, ctx, upstream_hashes)

        unless ctx.force?
          restored = if unit.provider_name == "luster.pbr"
                       ctx.shared_normal_mutex.synchronize do
                         res = cache.restore_if_valid(key, ctx)
                         if res
                           res.each do |art|
                             if File.basename(art.path, File.extname(art.path)) == "normal"
                               ctx.cooked_shared_normals << art.path
                             end
                           end
                         end
                         res
                       end
                     else
                       cache.restore_if_valid(key, ctx)
                     end
          if restored
            return Core::CookOutcome.new(unit_id: unit.id, artifacts: restored, cached: true, cache_key: key)
          end
        end

        vars = Providers::Helpers.hook_vars(unit, ctx)
        unless unit.pipeline.pre_hooks.empty?
          Providers::Helpers.ensure_dir(unit.output_dir)
          Providers::Helpers.run_shell_hooks(unit.pipeline.pre_hooks, vars, "pre_hook(#{unit.id})")
        end

        outcome = Luster::Parallel.with_max_workers(ctx.unit_jobs(unit)) do
          provider.cook(unit, ctx)
        end

        unless unit.pipeline.post_hooks.empty?
          Providers::Helpers.run_shell_hooks(unit.pipeline.post_hooks, vars, "post_hook(#{unit.id})")
          refreshed_artifacts = outcome.artifacts.map do |art|
            if File.file?(art.path)
              Core::Artifact.new(
                path: art.path,
                logical_path: art.logical_path,
                provider: art.provider,
                pipeline: art.pipeline,
                sha256: CacheStore.hash_file(art.path),
                byte_size: File.size(art.path).to_i64,
                kind: art.kind
              )
            else
              art
            end
          end
          outcome = Core::CookOutcome.new(
            unit_id: outcome.unit_id,
            artifacts: refreshed_artifacts,
            warnings: outcome.warnings,
            cached: outcome.cached?,
            duration_ms: outcome.duration_ms
          )
        end

        cache.store(key, unit.id, outcome.artifacts)
        active_key = key
        input_set = unit.inputs.map { |inp| File.expand_path(inp) }.to_set
        if outcome.artifacts.any? { |art| input_set.includes?(File.expand_path(art.path)) }
          post_key = cache.compute_key(unit, provider, ctx, upstream_hashes)
          if post_key != key
            cache.store(post_key, unit.id, outcome.artifacts)
            active_key = post_key
          end
        end
        Core::CookOutcome.new(
          unit_id: outcome.unit_id,
          artifacts: outcome.artifacts,
          warnings: outcome.warnings,
          cached: outcome.cached?,
          duration_ms: outcome.duration_ms,
          cache_key: active_key
        )
      end

      private def self.shared_staging_dir?(
        target_pipeline : Manifest::PipelineEntry,
        staging_dir : String,
        ctx : Core::BuildContext,
      ) : Bool
        prefix = staging_dir + File::SEPARATOR
        ctx.manifest.pipelines.any? do |other|
          next false if other.name == target_pipeline.name
          next false unless other.output.starts_with?("cache://")
          other_dir = File.expand_path(ctx.resolve_output(other.output))
          other_dir == staging_dir ||
            other_dir.starts_with?(prefix) ||
            staging_dir.starts_with?(other_dir + File::SEPARATOR)
        end
      end

      private def self.log_progress(io : IO?, mutex : Sync::Mutex, message : String) : Nil
        return unless out_io = io
        mutex.synchronize do
          out_io.puts(message)
          out_io.flush
        end
      end

      private def self.hash_pipeline_artifacts(artifacts : Array(Core::Artifact)) : String
        digest = Digest::SHA256.new
        artifacts.sort_by(&.logical_path).each do |artifact|
          digest.update("#{artifact.logical_path}=#{artifact.sha256}|")
        end
        digest.final.hexstring
      end
    end
  end
end
