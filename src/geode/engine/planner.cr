module Geode
  module Engine
    # Single topological execution wave containing independent `WorkUnit`s.
    struct WavePlan
      getter wave_index : Int32
      getter pipelines : Array(Manifest::PipelineEntry)
      getter units : Array(Core::WorkUnit)

      def initialize(
        @wave_index : Int32,
        @pipelines : Array(Manifest::PipelineEntry),
        @units : Array(Core::WorkUnit),
      )
      end
    end

    # Complete deterministic build plan across all execution waves.
    struct BuildPlan
      getter waves : Array(WavePlan)

      def initialize(@waves : Array(WavePlan))
      end

      def total_units : Int32
        @waves.sum(&.units.size)
      end

      def all_units : Array(Core::WorkUnit)
        @waves.flat_map(&.units)
      end
    end

    # Discovers `WorkUnit`s across topological waves for a `BuildContext`.
    module Planner
      def self.plan(
        ctx : Core::BuildContext,
        registry : Providers::Registry,
        defer_dependent_waves : Bool = false,
      ) : BuildPlan
        raw_waves = Manifest::Loader.topological_order(ctx.manifest.pipelines)
        only = ctx.only

        waves = [] of WavePlan
        wave_num = 1

        raw_waves.each do |wave_pipelines|
          selected = only ? wave_pipelines.select { |pipeline| only.includes?(pipeline.name) } : wave_pipelines
          next if selected.empty?

          units = [] of Core::WorkUnit
          selected.each do |pipeline|
            next if defer_dependent_waves && !pipeline.depends_on.empty?
            units.concat(discover_pipeline_units(pipeline, ctx, registry))
          end

          waves << WavePlan.new(wave_index: wave_num, pipelines: selected, units: units)
          wave_num += 1
        end

        BuildPlan.new(waves)
      end

      def self.discover_pipeline_units(
        pipeline : Manifest::PipelineEntry,
        ctx : Core::BuildContext,
        registry : Providers::Registry,
      ) : Array(Core::WorkUnit)
        if pf = ctx.path_filter
          return [] of Core::WorkUnit unless pf.pipeline_might_match?(pipeline, ctx)
        end

        provider = registry.fetch(pipeline.provider)
        units = provider.discover(pipeline, ctx)

        # Safety-net per-asset override resolution for providers that did not resolve overrides inline.
        units = units.map do |unit|
          next unit if unit.pipeline.overrides.empty?
          candidates = override_candidates_for(unit, ctx)
          resolved = unit.pipeline.resolve_overrides_for(candidates)
          if resolved.same?(unit.pipeline)
            unit
          else
            Core::WorkUnit.new(
              id: unit.id,
              pipeline: resolved,
              provider_name: unit.provider_name,
              inputs: unit.inputs,
              output_dir: unit.output_dir,
              expected_outputs: unit.expected_outputs,
              depends_on_pipelines: unit.depends_on_pipelines,
              meta: unit.meta
            )
          end
        end

        if pf = ctx.path_filter
          units.select! { |unit| pf.matches_unit?(unit, ctx) }
        end

        units
      end

      private def self.override_candidates_for(unit : Core::WorkUnit, ctx : Core::BuildContext) : Array(String)
        cands = [] of String
        if rp = unit.meta["rel_path"]?
          cands << rp
        end
        if sn = unit.meta["set_name"]?
          cands << sn
        end
        src_dir = ctx.resolve_pipeline_source(unit.pipeline)
        unit.inputs.each do |inp|
          rel = Providers::Helpers.relative_posix(inp, src_dir)
          cands << rel unless rel.starts_with?("..") || rel.empty?
        end
        cands << unit.id
        cands.uniq!
        cands
      end
    end
  end
end
