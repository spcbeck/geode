require "levenshtein"
require "luster"

module Geode
  module Manifest
    # Loads, composes, validates, and topologically sorts `geode.yml` manifests.
    module Loader
      SUPPORTED_TARGETS    = Set{"godot4", "generic", "web", "ue5"}
      COMMON_ASSET_BUDGETS = Set{"max_asset_vram", "max_asset_disk", "max_asset_audio_ram", "max_asset_pck"}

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
          raise ConfigError.new("Unsupported target '#{config.target}' (expected godot4, generic, web, or ue5)")
        end

        if max_cache = config.max_cache_size
          Core::Units.parse_bytes(max_cache)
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
          validate_common_asset_budgets!(pipeline.budgets, "pipeline '#{pipeline.name}'")
          pipeline.overrides.each_with_index do |override, ov_idx|
            pats = override.match_patterns.map(&.strip).reject(&.empty?)
            if pats.empty?
              raise ConfigError.new("Pipeline '#{pipeline.name}' override ##{ov_idx + 1} must specify at least one non-empty match pattern")
            end
            validate_common_asset_budgets!(override.budgets, "pipeline '#{pipeline.name}' override ##{ov_idx + 1}")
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
          if mav = budgets.max_asset_vram
            Core::Units.parse_bytes(mav)
          end
          if mad = budgets.max_asset_disk
            Core::Units.parse_bytes(mad)
          end
          if maar = budgets.max_asset_audio_ram
            Core::Units.parse_bytes(maar)
          end
          if map = budgets.max_asset_pck
            Core::Units.parse_bytes(map)
          end
          if by_tag = budgets.by_tag
            validate_tag_budgets!(by_tag, "Tag")
          end
          if groups = budgets.groups
            validate_tag_budgets!(groups, "Budget group")
          end
        end

        if dl = config.decode_limits
          if (mp = dl.max_pixels) && mp <= 0_i64
            raise ConfigError.new("decode_limits.max_pixels must be positive (got #{mp})")
          end
          if (mb = dl.max_decoded_mb) && mb <= 0
            raise ConfigError.new("decode_limits.max_decoded_mb must be positive (got #{mb})")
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
            effective_known_budgets = known_budgets | COMMON_ASSET_BUDGETS
            pipeline.budgets.keys.sort!.each do |key|
              next if effective_known_budgets.includes?(key)
              next if pipeline.wildcard_budget_keys.includes?(key) && all_known_budgets.includes?(key)

              hint = suggest_key(key, effective_known_budgets)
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

          pipeline.overrides.each_with_index do |override, ov_idx|
            if known_opts = provider.known_option_keys
              override.options.keys.sort!.each do |key|
                next if known_opts.includes?(key)
                hint = suggest_key(key, known_opts)
                suffix = hint ? " (Did you mean '#{hint}'?)" : ""
                diagnostics << Core::Diagnostic.new(
                  severity: Core::Severity::Warning,
                  provider: "geode.manifest",
                  pipeline: pipeline.name,
                  path: manifest_path,
                  rule: "manifest.unknown_option",
                  message: "Pipeline '#{pipeline.name}' (#{pipeline.provider}) override ##{ov_idx + 1} has unknown option '#{key}'#{suffix}"
                )
              end
            end

            if known_budgets = provider.known_budget_keys
              effective_known_budgets = known_budgets | COMMON_ASSET_BUDGETS
              override.budgets.keys.sort!.each do |key|
                next if effective_known_budgets.includes?(key)
                hint = suggest_key(key, effective_known_budgets)
                suffix = hint ? " (Did you mean '#{hint}'?)" : ""
                diagnostics << Core::Diagnostic.new(
                  severity: Core::Severity::Warning,
                  provider: "geode.manifest",
                  pipeline: pipeline.name,
                  path: manifest_path,
                  rule: "manifest.unknown_budget",
                  message: "Pipeline '#{pipeline.name}' (#{pipeline.provider}) override ##{ov_idx + 1} has unknown budget '#{key}'#{suffix}"
                )
              end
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

          if config.target == "ue5" && pipeline.provider == "luster.pbr" && pipeline.option_string("format").try(&.strip.downcase) == "ktx2"
            diagnostics << Core::Diagnostic.new(
              severity: Core::Severity::Warning,
              provider: "geode.manifest",
              pipeline: pipeline.name,
              path: manifest_path,
              rule: "manifest.ue5_ktx2_source",
              message: "Pipeline '#{pipeline.name}' outputs format: ktx2, which UE5 does not import natively; use lossless PNG, TGA, or DDS so Unreal runs Oodle compression during cooking"
            )
          end
        end

        diagnostics
      end

      private def self.validate_common_asset_budgets!(budgets : Hash(String, YAML::Any), context_label : String) : Nil
        COMMON_ASSET_BUDGETS.each do |key|
          next unless val = budgets[key]?
          case raw = val.raw
          when String
            Core::Units.parse_bytes(raw)
          when Int64
            Core::Units.parse_bytes(raw)
          when Nil
            # Explicit override unset
          else
            raise ConfigError.new("#{context_label} budget '#{key}' must be a byte size string or integer")
          end
        end
      end

      private def self.validate_tag_budgets!(entries : Hash(String, TagBudget), label : String) : Nil
        entries.each do |name, tag_budget|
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
              raise ConfigError.new("#{label} '#{name}' audio duration budget cannot be negative: #{tad}")
            end
          end
          if mav = tag_budget.max_asset_vram
            Core::Units.parse_bytes(mav)
          end
          if mad = tag_budget.max_asset_disk
            Core::Units.parse_bytes(mad)
          end
          if maar = tag_budget.max_asset_audio_ram
            Core::Units.parse_bytes(maar)
          end
          if map = tag_budget.max_asset_pck
            Core::Units.parse_bytes(map)
          end
        end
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
