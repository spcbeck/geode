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
            provider = registry.fetch(pipeline.provider)
            units.concat(provider.discover(pipeline, ctx))
          end

          waves << WavePlan.new(wave_index: wave_num, pipelines: selected, units: units)
          wave_num += 1
        end

        BuildPlan.new(waves)
      end
    end
  end
end
