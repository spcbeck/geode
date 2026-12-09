require "levenshtein"
require "luster"

module Geode
  module Manifest
    # Loads, composes, validates, and topologically sorts `geode.yml` manifests.
    module Loader
      SUPPORTED_TARGETS = Set{"godot4", "generic", "web"}

      # Loads `geode.yml`, applies legacy imports and optional profile overrides, and validates it.
      def self.load(path : String, profile : String? = nil) : Config
        raise ConfigError.new("Manifest file not found: #{path}") unless File.file?(path)

        raw = TemplateResolver.parse_and_resolve(File.read(path))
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
          raise ConfigError.new("Unsupported target '#{config.target}' (expected godot4, generic, or web)")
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
          if pck_est = budgets.max_pck_estimate
            Core::Units.parse_bytes(pck_est)
          end
          if bundle_bytes = budgets.max_bundle_bytes
            Core::Units.parse_bytes(bundle_bytes)
          end
          if dup_mode = budgets.duplicate_mode
            unless dup_mode.strip.downcase.in?("bytes", "pixels")
              raise ConfigError.new("Unsupported budgets.duplicate_mode '#{dup_mode}' (expected bytes or pixels)")
            end
          end
          if audio_ram = budgets.max_total_audio_ram
            Core::Units.parse_bytes(audio_ram)
          end
          if audio_dur = budgets.max_total_audio_duration
            if audio_dur.to_f64 < 0.0
              raise ConfigError.new("Audio duration budget cannot be negative: #{audio_dur}")
            end
          end
          if by_tag = budgets.by_tag
            by_tag.each do |tag, tag_budget|
              if tv = tag_budget.max_total_vram
                Core::Units.parse_bytes(tv)
              end
              if td = tag_budget.max_total_disk
                Core::Units.parse_bytes(td)
              end
              if tp = tag_budget.max_pck_estimate
                Core::Units.parse_bytes(tp)
              end
              if tbb = tag_budget.max_bundle_bytes
                Core::Units.parse_bytes(tbb)
              end
              if tar = tag_budget.max_total_audio_ram
                Core::Units.parse_bytes(tar)
              end
              if tad = tag_budget.max_total_audio_duration
                if tad.to_f64 < 0.0
                  raise ConfigError.new("Tag '#{tag}' audio duration budget cannot be negative: #{tad}")
                end
              end
            end
          end
        end

        if audio_rules = config.godot.try(&.audio_import_rules)
          if thresh = audio_rules.large_wav_ram_threshold
            Core::Units.parse_bytes(thresh)
          end
        end

        if web = config.web
          if max_wav_bytes = web.max_wav_bytes
            Core::Units.parse_bytes(max_wav_bytes)
          end
          if max_wav_dur = web.max_wav_duration_sec
            if max_wav_dur.to_f64 < 0.0
              raise ConfigError.new("Web max_wav_duration_sec cannot be negative: #{max_wav_dur}")
            end
          end
        end
      end

      # Raises `ConfigError` if any pipeline specifies an unregistered provider name.
      def self.validate_providers!(config : Config, registry : Providers::Registry) : Nil
        config.pipelines.each do |pipeline|
          unless registry.registered?(pipeline.provider)
            raise ConfigError.new(
              "Pipeline '#{pipeline.name}' uses unknown provider '#{pipeline.provider}' (registered: #{registry.names.join(", ")})"
            )
          end
        end
      end

      # Audits manifest pipelines for unknown providers and unrecognized `options:` / `budgets:` keys.
      def self.audit(
        config : Config,
        registry : Providers::Registry,
        manifest_path : String = "geode.yml",
      ) : Array(Core::Diagnostic)
        diagnostics = [] of Core::Diagnostic
        all_known_options = Set(String).new
        all_known_budgets = Set(String).new

        registry.all.each do |prov|
          if opts = prov.known_option_keys
            all_known_options.concat(opts)
          end
          if bdgs = prov.known_budget_keys
            all_known_budgets.concat(bdgs)
          end
        end

        config.pipelines.each do |pipeline|
          provider = registry.fetch?(pipeline.provider)
          unless provider
            diagnostics << Core::Diagnostic.new(
              severity: Core::Severity::Error,
              provider: "geode.manifest",
              pipeline: pipeline.name,
              path: manifest_path,
              rule: "manifest.unknown_provider",
              message: "Pipeline '#{pipeline.name}' references unknown provider '#{pipeline.provider}'"
            )
            next
          end

          if known_opts = provider.known_option_keys
            pipeline.options.keys.sort!.each do |key|
              next if known_opts.includes?(key)
              next if pipeline.wildcard_option_keys.includes?(key) && all_known_options.includes?(key)

              hint = suggest_key(key, known_opts)
              suffix = hint ? " (Did you mean '#{hint}'?)" : ""
              diagnostics << Core::Diagnostic.new(
                severity: Core::Severity::Warning,
                provider: "geode.manifest",
                pipeline: pipeline.name,
                path: manifest_path,
                rule: "manifest.unknown_option",
                message: "Pipeline '#{pipeline.name}' (#{pipeline.provider}) has unknown option '#{key}'#{suffix}"
              )
            end
          end

          if known_budgets = provider.known_budget_keys
            pipeline.budgets.keys.sort!.each do |key|
              next if known_budgets.includes?(key)
              next if pipeline.wildcard_budget_keys.includes?(key) && all_known_budgets.includes?(key)

              hint = suggest_key(key, known_budgets)
              suffix = hint ? " (Did you mean '#{hint}'?)" : ""
              diagnostics << Core::Diagnostic.new(
                severity: Core::Severity::Warning,
                provider: "geode.manifest",
                pipeline: pipeline.name,
                path: manifest_path,
                rule: "manifest.unknown_budget",
                message: "Pipeline '#{pipeline.name}' (#{pipeline.provider}) has unknown budget '#{key}'#{suffix}"
              )
            end
          end

          if config.target == "godot4" && pipeline.provider == "facet.3d" && pipeline.option_bool("compress") == true
            diagnostics << Core::Diagnostic.new(
              severity: Core::Severity::Warning,
              provider: "geode.manifest",
              pipeline: pipeline.name,
              path: manifest_path,
              rule: "manifest.godot4_unsupported_extension",
              message: "Pipeline '#{pipeline.name}' enables compress (EXT_meshopt_compression), which Godot 4's built-in GLTF importer does not support; use format: webp or compress: false for godot4 targets"
            )
          end
        end

        diagnostics
      end

      private def self.suggest_key(key : String, candidates : Set(String)) : String?
        best : String? = nil
        best_dist = 3

        candidates.each do |cand|
          dist = Levenshtein.distance(key, cand)
          if dist < best_dist || (dist == best_dist && best.try { |cur| cand < cur })
            best_dist = dist
            best = cand
          end
        end

        best_dist <= 2 ? best : nil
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
