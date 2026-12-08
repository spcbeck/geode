module Geode
  module Manifest
    # Applies named build profile overrides onto a cloned `Manifest::Config`.
    module ProfileMerger
      # Returns a new `Config` with `profile_name` overrides applied.
      def self.apply(config : Config, profile_name : String) : Config
        profile = config.profiles[profile_name]?
        unless profile
          available = config.profiles.keys.sort!
          hint = available.empty? ? "none defined" : available.join(", ")
          raise ConfigError.new("Unknown profile '#{profile_name}' (available: #{hint})")
        end

        merged = config.clone

        unless profile.pipelines.empty?
          merged.pipelines.each do |pipeline|
            matching_overrides(profile.pipelines, pipeline.name).each do |(pattern, override)|
              is_wildcard = pattern.includes?('*') || pattern.includes?('?')
              pipeline.max_jobs = override.max_jobs if override.max_jobs
              deep_merge_yaml_hash!(pipeline.options, override.options, pipeline.wildcard_option_keys, is_wildcard)
              deep_merge_yaml_hash!(pipeline.budgets, override.budgets, pipeline.wildcard_budget_keys, is_wildcard)
              if pre = override.pre_hooks
                pipeline.pre_hooks = pre.dup
              end
              if post = override.post_hooks
                pipeline.post_hooks = post.dup
              end
            end
          end
        end

        if ov_budgets = profile.budgets
          target_budgets = merged.budgets || ProjectBudgets.new
          merge_project_budgets!(target_budgets, ov_budgets)
          merged.budgets = target_budgets
        end

        if ov_godot = profile.godot
          target_godot = merged.godot || GodotConfig.new
          merge_godot_config!(target_godot, ov_godot)
          merged.godot = target_godot
        end

        merged
      end

      private def self.matching_overrides(
        overrides : Hash(String, PipelineOverride),
        pipeline_name : String,
      ) : Array({String, PipelineOverride})
        glob_matches = [] of {String, PipelineOverride}
        exact : {String, PipelineOverride}? = nil

        overrides.each do |pattern, override|
          if pattern == pipeline_name
            exact = {pattern, override}
          elsif Core::Units.glob_match?(pattern, pipeline_name)
            glob_matches << {pattern, override}
          end
        end

        # Apply broader globs first (more wildcards / shorter pattern), exact pipeline name last.
        glob_matches.sort_by! { |(pat, _)| {-wildcard_count(pat), pat.size, pat} }

        result = glob_matches
        result << exact if exact
        result
      end

      private def self.wildcard_count(pattern : String) : Int32
        pattern.count('*') + pattern.count('?')
      end

      private def self.deep_merge_yaml_hash!(
        target : Hash(String, YAML::Any),
        override : Hash(String, YAML::Any),
        wildcard_keys : Set(String),
        is_wildcard : Bool,
      ) : Nil
        override.each do |key, val|
          if val.raw.nil?
            target.delete(key)
            wildcard_keys.delete(key)
            next
          end

          if is_wildcard
            wildcard_keys << key unless target.has_key?(key)
          else
            wildcard_keys.delete(key)
          end

          existing = target[key]?
          if existing && existing.raw.is_a?(Hash) && val.raw.is_a?(Hash)
            target[key] = merge_yaml_any_hashes(existing, val)
          else
            target[key] = val
          end
        end
      end

      private def self.merge_yaml_any_hashes(base : YAML::Any, override : YAML::Any) : YAML::Any
        base_hash = base.as_h
        ov_hash = override.as_h
        merged = {} of YAML::Any => YAML::Any
        base_hash.each { |k, v| merged[k] = v }

        ov_hash.each do |k, v|
          if v.raw.nil?
            merged.delete(k)
          elsif (existing = merged[k]?) && existing.raw.is_a?(Hash) && v.raw.is_a?(Hash)
            merged[k] = merge_yaml_any_hashes(existing, v)
          else
            merged[k] = v
          end
        end

        YAML::Any.new(merged)
      end

      private def self.merge_project_budgets!(target : ProjectBudgets, ov : ProjectBudgets) : Nil
        target.vram_format = ov.vram_format unless ov.vram_format.nil?
        target.max_total_vram = ov.max_total_vram unless ov.max_total_vram.nil?
        target.max_total_disk = ov.max_total_disk unless ov.max_total_disk.nil?
        target.max_total_audio_ram = ov.max_total_audio_ram unless ov.max_total_audio_ram.nil?
        target.max_total_audio_duration = ov.max_total_audio_duration unless ov.max_total_audio_duration.nil?
        target.forbid_duplicates = ov.forbid_duplicates unless ov.forbid_duplicates.nil?
        target.forbid_orphan_imports = ov.forbid_orphan_imports unless ov.forbid_orphan_imports.nil?
      end

      private def self.merge_godot_config!(target : GodotConfig, ov : GodotConfig) : Nil
        target.enforce_imports_on_build = ov.enforce_imports_on_build unless ov.enforce_imports_on_build.nil?
        target.prune_orphans = ov.prune_orphans unless ov.prune_orphans.nil?
        target.strict_imports = ov.strict_imports unless ov.strict_imports.nil?
        target.fail_unknown_imports = ov.fail_unknown_imports unless ov.fail_unknown_imports.nil?
        target.sync_glb_textures = ov.sync_glb_textures unless ov.sync_glb_textures.nil?
        target.import_config = ov.import_config unless ov.import_config.nil?
        target.import_rules = ov.import_rules.try(&.clone) unless ov.import_rules.nil?
      end
    end
  end
end
