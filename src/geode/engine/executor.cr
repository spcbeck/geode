require "digest/sha256"
require "file_utils"
require "json"

module Geode
  module Engine
    # Summary returned by `Executor.run`.
    struct BuildReport
      include JSON::Serializable

      getter profile : String?
      getter target : String
      getter total_units : Int32
      getter cooked_units : Int32
      getter cached_units : Int32
      getter artifacts : Array(Core::Artifact)
      getter warnings : Array(Core::Diagnostic)
      getter target_report : Targets::TargetBuildReport
      getter duration_ms : Float64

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
      )
      end
    end

    # Executes a `BuildPlan` wave-by-wave using content-addressed caching and bounded worker parallelism.
    module Executor
      def self.run(
        plan : BuildPlan,
        ctx : Core::BuildContext,
        registry : Providers::Registry,
        target : Target,
        cache : CacheStore,
      ) : BuildReport
        started = Time.instant
        warnings = target.validate_project(ctx)
        all_artifacts = [] of Core::Artifact
        unit_outputs = {} of String => Array(String)
        pipeline_hashes = {} of String => String
        cooked_count = 0
        cached_count = 0

        plan.waves.each do |wave|
          next if wave.units.empty?

          upstream_snapshot = pipeline_hashes.dup
          outcomes = run_wave(wave.units, ctx, registry, cache, upstream_snapshot)

          by_pipeline = Hash(String, Array(Core::Artifact)).new { |hash, key| hash[key] = [] of Core::Artifact }

          wave.units.each_with_index do |unit, idx|
            outcome = outcomes[idx]
            if outcome.cached?
              cached_count += 1
            else
              cooked_count += 1
            end

            warnings.concat(outcome.warnings)
            all_artifacts.concat(outcome.artifacts)
            unit_outputs[unit.id] = outcome.artifacts.map(&.path)
            by_pipeline[unit.pipeline.name].concat(outcome.artifacts)
          end

          wave.pipelines.each do |pipeline|
            arts = by_pipeline[pipeline.name]? || [] of Core::Artifact
            pipeline_hashes[pipeline.name] = hash_pipeline_artifacts(arts)
          end
        end

        cache.record_outputs(unit_outputs)
        target_report = target.post_build(ctx, all_artifacts)
        warnings.concat(target_report.diagnostics)

        elapsed = (Time.instant - started).total_milliseconds
        BuildReport.new(
          profile: ctx.profile,
          target: target.name,
          total_units: plan.total_units,
          cooked_units: cooked_count,
          cached_units: cached_count,
          artifacts: all_artifacts,
          warnings: warnings,
          target_report: target_report,
          duration_ms: elapsed
        )
      end

      private def self.run_wave(
        units : Array(Core::WorkUnit),
        ctx : Core::BuildContext,
        registry : Providers::Registry,
        cache : CacheStore,
        upstream_hashes : Hash(String, String),
      ) : Array(Core::CookOutcome)
        outcomes = Array(Core::CookOutcome?).new(units.size, nil)

        if units.none?(&.pipeline.max_jobs)
          indexed = units.map_with_index { |unit, idx| {idx, unit} }
          run_indexed_batch(indexed, ctx.jobs, outcomes, ctx, registry, cache, upstream_hashes)
          return outcomes.compact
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
          run_indexed_batch(batch, limit, outcomes, ctx, registry, cache, upstream_hashes)
        end

        unless unconstrained.empty?
          run_indexed_batch(unconstrained, ctx.jobs, outcomes, ctx, registry, cache, upstream_hashes)
        end

        outcomes.compact
      end

      private def self.run_indexed_batch(
        batch : Array({Int32, Core::WorkUnit}),
        max_workers : Int32,
        outcomes : Array(Core::CookOutcome?),
        ctx : Core::BuildContext,
        registry : Providers::Registry,
        cache : CacheStore,
        upstream_hashes : Hash(String, String),
      ) : Nil
        worker_count = Math.max(1, Math.min(max_workers, batch.size))

        {% if flag?(:execution_context) %}
          if worker_count > 1
            batch.map { |(_, unit)| unit.output_dir }.uniq.each { |dir| Providers::Helpers.ensure_dir(dir) }
            pool = Fiber::ExecutionContext::Parallel.new("geode-workers", maximum: worker_count)
            errors = Array(Exception?).new(batch.size, nil)
            next_idx = Atomic(Int32).new(0)
            done = Channel(Nil).new(worker_count)

            worker_count.times do
              pool.spawn do
                begin
                  loop do
                    pos = next_idx.add(1)
                    break if pos >= batch.size
                    orig_idx, unit = batch[pos]
                    begin
                      outcomes[orig_idx] = execute_unit(unit, ctx, registry, cache, upstream_hashes)
                    rescue ex : Exception
                      errors[pos] = ex
                    end
                  end
                ensure
                  done.send(nil)
                end
              end
            end

            worker_count.times { done.receive }
            errors.each { |err| raise err if err }
            return
          end
        {% end %}

        batch.each do |orig_idx, unit|
          outcomes[orig_idx] = execute_unit(unit, ctx, registry, cache, upstream_hashes)
        end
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
          if restored = cache.restore_if_valid(key)
            return Core::CookOutcome.new(unit_id: unit.id, artifacts: restored, cached: true)
          end
        end

        vars = Providers::Helpers.hook_vars(unit, ctx)
        unless unit.pipeline.pre_hooks.empty?
          Providers::Helpers.ensure_dir(unit.output_dir)
          Providers::Helpers.run_shell_hooks(unit.pipeline.pre_hooks, vars, "pre_hook(#{unit.id})")
        end

        outcome = provider.cook(unit, ctx)

        unless unit.pipeline.post_hooks.empty?
          Providers::Helpers.run_shell_hooks(unit.pipeline.post_hooks, vars, "post_hook(#{unit.id})")
        end

        cache.store(key, unit.id, outcome.artifacts)
        outcome
      end

      private def self.hash_pipeline_artifacts(artifacts : Array(Core::Artifact)) : String
        digest = Digest::SHA256.new
        artifacts.sort_by(&.path).each do |artifact|
          digest.update("#{artifact.path}=#{artifact.sha256}|")
        end
        digest.final.hexstring
      end
    end
  end
end
