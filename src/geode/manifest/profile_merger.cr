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

        unless profile.pipelines.empty? && profile.providers.empty? && profile.tags.empty?
          merged.pipelines.each do |pipeline|
            matching_overrides(profile, pipeline).each do |(override, is_wildcard)|
              pipeline.max_jobs = override.max_jobs if override.max_jobs
              deep_merge_yaml_hash!(pipeline.options, override.options, pipeline.wildcard_option_keys, is_wildcard)
              deep_merge_yaml_hash!(pipeline.budgets, override.budgets, pipeline.wildcard_budget_keys, is_wildcard)
              if pre = override.pre_hooks
                pipeline.pre_hooks = pre.dup
              end
              if post = override.post_hooks
                pipeline.post_hooks = post.dup
              end
              if ov_rules = override.overrides
                ov_rules.each { |entry| pipeline.overrides << entry.clone }
              end
            end
          end
        end

        if ov_budgets = profile.budgets
          target_budgets = merged.budgets || ProjectBudgets.new
          merge_project_budgets!(target_budgets, ov_budgets)
          merged.budgets = target_budgets
        end

        if ov_dl = profile.decode_limits
          target_dl = merged.decode_limits || DecodeLimitsConfig.new
          merge_decode_limits!(target_dl, ov_dl)
          merged.decode_limits = target_dl
        end

        if ov_godot = profile.godot
          target_godot = merged.godot || GodotConfig.new
          merge_godot_config!(target_godot, ov_godot)
          merged.godot = target_godot
        end

        if ov_web = profile.web
          target_web = merged.web || WebConfig.new
          merge_web_config!(target_web, ov_web)
          merged.web = target_web
        end

        if ov_ue5 = profile.ue5
          target_ue5 = merged.ue5 || Unreal5Config.new
          merge_ue5_config!(target_ue5, ov_ue5)
          merged.ue5 = target_ue5
        end

        merged
      end

      private def self.matching_overrides(
        profile : ProfileOverride,
        pipeline : PipelineEntry,
      ) : Array({PipelineOverride, Bool})
        result = [] of {PipelineOverride, Bool}
        overrides = profile.pipelines

        # 1. Global wildcard "*" first
        if global_ov = overrides["*"]?
          result << {global_ov, true}
        end

        # 2. Provider-level overrides (profile.providers[provider] or profile.pipelines["provider:<name>"])
        if prov_ov = profile.providers[pipeline.provider]?
          result << {prov_ov, false}
        end
        if prov_pipe_ov = overrides["provider:#{pipeline.provider}"]?
          result << {prov_pipe_ov, false}
        end

        # 3. Tag-level overrides (profile.tags[tag] or profile.pipelines["tag:<name>"])
        pipeline.all_tags.each do |tag|
          if tag_ov = profile.tags[tag]?
            result << {tag_ov, true}
          end
          if tag_pipe_ov = overrides["tag:#{tag}"]?
            result << {tag_pipe_ov, true}
          end
        end

        # 4. More specific name globs (excluding "*", "provider:*", "tag:*")
        glob_matches = [] of {String, PipelineOverride}
        overrides.each do |pattern, override|
          next if pattern == "*" || pattern.starts_with?("provider:") || pattern.starts_with?("tag:")
          next if pattern == pipeline.name
          if (pattern.includes?('*') || pattern.includes?('?')) && Core::Units.glob_match?(pattern, pipeline.name)
            glob_matches << {pattern, override}
          end
        end
        glob_matches.sort_by! { |(pat, _)| {-wildcard_count(pat), pat.size, pat} }
        glob_matches.each { |(_, override)| result << {override, true} }

        # 5. Exact pipeline name last
        if exact = overrides[pipeline.name]?
          result << {exact, false}
        end

        result
      end

      private def self.wildcard_count(pattern : String) : Int32
        pattern.count('*') + pattern.count('?')
      end

      def self.deep_merge_yaml_hashes!(
        target : Hash(String, YAML::Any),
        override : Hash(String, YAML::Any),
      ) : Nil
        override.each do |key, val|
          if val.raw.nil?
            target.delete(key)
            next
          end

          existing = target[key]?
          if existing && existing.raw.is_a?(Hash) && val.raw.is_a?(Hash)
            target[key] = merge_yaml_any_hashes(existing, val)
          else
            target[key] = val
          end
        end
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
        target.max_pck_estimate = ov.max_pck_estimate unless ov.max_pck_estimate.nil?
        target.max_bundle_bytes = ov.max_bundle_bytes unless ov.max_bundle_bytes.nil?
        target.max_total_audio_ram = ov.max_total_audio_ram unless ov.max_total_audio_ram.nil?
        target.max_total_audio_duration = ov.max_total_audio_duration unless ov.max_total_audio_duration.nil?
        target.max_asset_vram = ov.max_asset_vram unless ov.max_asset_vram.nil?
        target.max_asset_disk = ov.max_asset_disk unless ov.max_asset_disk.nil?
        target.max_asset_audio_ram = ov.max_asset_audio_ram unless ov.max_asset_audio_ram.nil?
        target.max_asset_pck = ov.max_asset_pck unless ov.max_asset_pck.nil?
        target.forbid_duplicates = ov.forbid_duplicates unless ov.forbid_duplicates.nil?
        target.duplicate_mode = ov.duplicate_mode unless ov.duplicate_mode.nil?
        target.forbid_orphan_imports = ov.forbid_orphan_imports unless ov.forbid_orphan_imports.nil?
        target.forbid_unused_assets = ov.forbid_unused_assets unless ov.forbid_unused_assets.nil?
        if ov_tags = ov.by_tag
          dst_tags = target.by_tag ||= {} of String => TagBudget
          merge_tag_budget_map!(dst_tags, ov_tags)
        end
        if ov_groups = ov.groups
          dst_groups = target.groups ||= {} of String => TagBudget
          merge_tag_budget_map!(dst_groups, ov_groups)
        end
      end

      private def self.merge_tag_budget_map!(
        dst_map : Hash(String, TagBudget),
        ov_map : Hash(String, TagBudget),
      ) : Nil
        ov_map.each do |key, ov_tb|
          if dst_tb = dst_map[key]?
            dst_tb.max_total_vram = ov_tb.max_total_vram unless ov_tb.max_total_vram.nil?
            dst_tb.max_total_disk = ov_tb.max_total_disk unless ov_tb.max_total_disk.nil?
            dst_tb.max_pck_estimate = ov_tb.max_pck_estimate unless ov_tb.max_pck_estimate.nil?
            dst_tb.max_bundle_bytes = ov_tb.max_bundle_bytes unless ov_tb.max_bundle_bytes.nil?
            dst_tb.max_total_audio_ram = ov_tb.max_total_audio_ram unless ov_tb.max_total_audio_ram.nil?
            dst_tb.max_total_audio_duration = ov_tb.max_total_audio_duration unless ov_tb.max_total_audio_duration.nil?
            dst_tb.max_asset_vram = ov_tb.max_asset_vram unless ov_tb.max_asset_vram.nil?
            dst_tb.max_asset_disk = ov_tb.max_asset_disk unless ov_tb.max_asset_disk.nil?
            dst_tb.max_asset_audio_ram = ov_tb.max_asset_audio_ram unless ov_tb.max_asset_audio_ram.nil?
            dst_tb.max_asset_pck = ov_tb.max_asset_pck unless ov_tb.max_asset_pck.nil?
            dst_tb.match = ov_tb.match.try(&.dup) unless ov_tb.match.nil?
            dst_tb.tags = ov_tb.tags.try(&.dup) unless ov_tb.tags.nil?
            dst_tb.pipelines = ov_tb.pipelines.try(&.dup) unless ov_tb.pipelines.nil?
          else
            dst_map[key] = ov_tb.clone
          end
        end
      end

      private def self.merge_godot_config!(target : GodotConfig, ov : GodotConfig) : Nil
        target.enforce_imports_on_build = ov.enforce_imports_on_build unless ov.enforce_imports_on_build.nil?
        target.prune_orphans = ov.prune_orphans unless ov.prune_orphans.nil?
        target.strict_imports = ov.strict_imports unless ov.strict_imports.nil?
        target.fail_unknown_imports = ov.fail_unknown_imports unless ov.fail_unknown_imports.nil?
        target.sync_glb_textures = ov.sync_glb_textures unless ov.sync_glb_textures.nil?
        target.seed_imports = ov.seed_imports unless ov.seed_imports.nil?
        target.godot_bin = ov.godot_bin unless ov.godot_bin.nil?
        target.import_config = ov.import_config unless ov.import_config.nil?
        if ov_rules = ov.import_rules
          if cur_rules = target.import_rules
            merge_godot_import_rules!(cur_rules, ov_rules)
          else
            target.import_rules = ov_rules.clone
          end
        end
        if ov_audio = ov.audio_import_rules
          if cur_audio = target.audio_import_rules
            merge_godot_audio_rules!(cur_audio, ov_audio)
          else
            target.audio_import_rules = ov_audio.clone
          end
        end
        if ov_bake = ov.bake_shaders
          if cur_bake = target.bake_shaders
            merge_godot_bake_shaders!(cur_bake, ov_bake)
          else
            target.bake_shaders = ov_bake.clone
          end
        end
      end

      private def self.merge_godot_bake_shaders!(target : GodotBakeShadersConfig, ov : GodotBakeShadersConfig) : Nil
        target.enabled = ov.enabled unless ov.enabled.nil?
        target.export_preset = ov.export_preset unless ov.export_preset.nil?
        target.output_path = ov.output_path unless ov.output_path.nil?
        target.mode = ov.mode unless ov.mode.nil?
        target.godot_bin = ov.godot_bin unless ov.godot_bin.nil?
        target.use_xvfb = ov.use_xvfb unless ov.use_xvfb.nil?
        target.strict = ov.strict unless ov.strict.nil?
      end

      private def self.merge_godot_import_rules!(target : GodotImportRulesConfig, ov : GodotImportRulesConfig) : Nil
        if ov_def = ov.defaults
          if cur_def = target.defaults
            cur_def.match = ov_def.match unless ov_def.match.nil?
            cur_def.kind = ov_def.kind unless ov_def.kind.nil?
            cur_def.compress_mode = ov_def.compress_mode unless ov_def.compress_mode.nil?
            cur_def.mipmaps = ov_def.mipmaps unless ov_def.mipmaps.nil?
            cur_def.normal_map = ov_def.normal_map unless ov_def.normal_map.nil?
            cur_def.max_size = ov_def.max_size unless ov_def.max_size.nil?
            cur_def.orm_max_size = ov_def.orm_max_size unless ov_def.orm_max_size.nil?
            if ov_extra = ov_def.extra_params
              dst_extra = cur_def.extra_params ||= {} of String => String
              ov_extra.each { |k, v| dst_extra[k] = v }
            end
          else
            target.defaults = ov_def.clone
          end
        end
        if ov_list = ov.rules
          cur_list = target.rules ||= [] of GodotImportRuleEntry
          ov_list.each { |rule| cur_list << rule.clone }
        end
        if ov_ex = ov.exclude
          target.exclude = ov_ex.dup
        end
        if ov_ext = ov.extensions
          target.extensions = ov_ext.dup
        end
      end

      private def self.merge_godot_audio_rules!(target : GodotAudioImportRulesConfig, ov : GodotAudioImportRulesConfig) : Nil
        target.loop_globs = ov.loop_globs.try(&.dup) unless ov.loop_globs.nil?
        target.non_loop_globs = ov.non_loop_globs.try(&.dup) unless ov.non_loop_globs.nil?
        target.large_wav_ram_threshold = ov.large_wav_ram_threshold unless ov.large_wav_ram_threshold.nil?
        target.large_wav_compress_mode = ov.large_wav_compress_mode unless ov.large_wav_compress_mode.nil?
        target.small_wav_compress_mode = ov.small_wav_compress_mode unless ov.small_wav_compress_mode.nil?
        target.enforce_non_loop_off = ov.enforce_non_loop_off unless ov.enforce_non_loop_off.nil?
        target.disable_godot_dsp = ov.disable_godot_dsp unless ov.disable_godot_dsp.nil?
        target.sync_wav_loop_markers = ov.sync_wav_loop_markers unless ov.sync_wav_loop_markers.nil?
        target.sync_beat_metadata = ov.sync_beat_metadata unless ov.sync_beat_metadata.nil?
        target.create_missing = ov.create_missing unless ov.create_missing.nil?
      end

      private def self.merge_decode_limits!(target : DecodeLimitsConfig, ov : DecodeLimitsConfig) : Nil
        target.max_pixels = ov.max_pixels unless ov.max_pixels.nil?
        target.max_decoded_mb = ov.max_decoded_mb unless ov.max_decoded_mb.nil?
      end

      private def self.merge_web_config!(target : WebConfig, ov : WebConfig) : Nil
        target.emit_manifest = ov.emit_manifest unless ov.emit_manifest.nil?
        target.content_hash_filenames = ov.content_hash_filenames unless ov.content_hash_filenames.nil?
        target.warn_ogg_without_fallback = ov.warn_ogg_without_fallback unless ov.warn_ogg_without_fallback.nil?
        target.max_wav_duration_sec = ov.max_wav_duration_sec unless ov.max_wav_duration_sec.nil?
        target.max_wav_bytes = ov.max_wav_bytes unless ov.max_wav_bytes.nil?
        target.check_stale_files = ov.check_stale_files unless ov.check_stale_files.nil?
      end

      private def self.merge_ue5_config!(target : Unreal5Config, ov : Unreal5Config) : Nil
        target.uproject = ov.uproject unless ov.uproject.nil?
        target.content_root = ov.content_root unless ov.content_root.nil?
        target.game_mount_prefix = ov.game_mount_prefix unless ov.game_mount_prefix.nil?
        target.editor_cmd = ov.editor_cmd unless ov.editor_cmd.nil?
        target.emit_import_manifest = ov.emit_import_manifest unless ov.emit_import_manifest.nil?
        target.emit_sync_script = ov.emit_sync_script unless ov.emit_sync_script.nil?
        target.enforce_naming = ov.enforce_naming unless ov.enforce_naming.nil?
        target.max_path_length = ov.max_path_length unless ov.max_path_length.nil?
        target.master_material = ov.master_material unless ov.master_material.nil?
        target.check_stale_files = ov.check_stale_files unless ov.check_stale_files.nil?
        target.strict_import = ov.strict_import unless ov.strict_import.nil?
      end
    end
  end
end
