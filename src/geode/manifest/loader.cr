require "luster"

module Geode
  module Manifest
    # Loads, composes, validates, and topologically sorts `geode.yml` manifests.
    module Loader
      SUPPORTED_TARGETS = Set{"godot4", "generic"}

      # Loads `geode.yml`, applies legacy imports and optional profile overrides, and validates it.
      def self.load(path : String, profile : String? = nil) : Config
        raise ConfigError.new("Manifest file not found: #{path}") unless File.file?(path)

        raw = Config.from_yaml(File.read(path))
        unless raw.version == 1
          raise ConfigError.new("Unsupported geode.yml version #{raw.version} (expected 1)")
        end

        base_dir = File.dirname(File.expand_path(path))
        config = LegacyImports.apply(raw, base_dir)
        config = ProfileMerger.apply(config, profile) if profile

        validate!(config)
        config
      rescue ex : YAML::ParseException
        raise ConfigError.new("Invalid YAML in '#{path}': #{ex.message}")
      end

      # Validates target, pipeline names, dependency references, cycles, and project budgets.
      def self.validate!(config : Config) : Nil
        unless SUPPORTED_TARGETS.includes?(config.target)
          raise ConfigError.new("Unsupported target '#{config.target}' (expected godot4 or generic)")
        end

        seen = Set(String).new
        config.pipelines.each do |pipeline|
          if pipeline.name.strip.empty?
            raise PlanError.new("Pipeline name cannot be empty")
          end
          if seen.includes?(pipeline.name)
            raise PlanError.new("Duplicate pipeline name '#{pipeline.name}'")
          end
          if (mj = pipeline.max_jobs) && mj < 1
            raise ConfigError.new("Pipeline '#{pipeline.name}' max_jobs must be >= 1 (got #{mj})")
          end
          seen << pipeline.name
        end

        config.pipelines.each do |pipeline|
          pipeline.depends_on.each do |dep|
            unless seen.includes?(dep)
              raise PlanError.new("Pipeline '#{pipeline.name}' depends on unknown pipeline '#{dep}'")
            end
            if dep == pipeline.name
              raise PlanError.new("Pipeline '#{pipeline.name}' cannot depend on itself")
            end
          end
        end

        topological_order(config.pipelines)

        if budgets = config.budgets
          if vf = budgets.vram_format
            begin
              Luster::VramFormat.parse(vf)
            rescue ex : Luster::ValidationError
              raise ConfigError.new(ex.message)
            end
          end
          if vram = budgets.max_total_vram
            Core::Units.parse_bytes(vram)
          end
          if disk = budgets.max_total_disk
            Core::Units.parse_bytes(disk)
          end
        end
      end

      # Computes parallel execution waves using Kahn's algorithm and raises `PlanError` on cycles.
      def self.topological_order(pipelines : Array(PipelineEntry)) : Array(Array(PipelineEntry))
        return [] of Array(PipelineEntry) if pipelines.empty?

        by_name = {} of String => PipelineEntry
        in_degree = {} of String => Int32
        dependents = Hash(String, Array(String)).new { |hash, key| hash[key] = [] of String }

        pipelines.each do |pipeline|
          by_name[pipeline.name] = pipeline
          in_degree[pipeline.name] = 0
        end

        pipelines.each do |pipeline|
          unique_deps = pipeline.depends_on.uniq
          in_degree[pipeline.name] = unique_deps.size
          unique_deps.each do |dep|
            unless by_name.has_key?(dep)
              raise PlanError.new("Pipeline '#{pipeline.name}' depends on unknown pipeline '#{dep}'")
            end
            dependents[dep] << pipeline.name
          end
        end

        waves = [] of Array(PipelineEntry)
        ready = pipelines.select { |pipeline| in_degree[pipeline.name] == 0 }.map(&.name)
        visited = 0

        until ready.empty?
          wave = ready.map { |name| by_name[name] }
          waves << wave
          visited += wave.size

          next_ready = [] of String
          ready.each do |name|
            dependents[name].each do |child|
              in_degree[child] -= 1
              next_ready << child if in_degree[child] == 0
            end
          end
          ready = next_ready
        end

        if visited < pipelines.size
          cyclic = pipelines.reject { |pipeline| in_degree[pipeline.name] == 0 }.map(&.name)
          raise PlanError.new("Dependency cycle detected involving pipelines: #{cyclic.join(", ")}")
        end

        waves
      end
    end
  end
end
