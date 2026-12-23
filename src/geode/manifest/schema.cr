require "yaml"
require "facet"

module Geode
  module Manifest
    # Optional references to existing tool-native manifests imported into `geode.yml`.
    class LegacyImportsConfig
      include YAML::Serializable

      property luster_manifests : Array(String) = [] of String
      property chime_manifests : Array(String) = [] of String
      property facet_pipelines : Array(String) = [] of String
      property facet_budgets : Array(String) = [] of String

      def initialize(
        @luster_manifests : Array(String) = [] of String,
        @chime_manifests : Array(String) = [] of String,
        @facet_pipelines : Array(String) = [] of String,
        @facet_budgets : Array(String) = [] of String,
      )
      end

      def clone : LegacyImportsConfig
        LegacyImportsConfig.new(
          luster_manifests: @luster_manifests.dup,
          chime_manifests: @chime_manifests.dup,
          facet_pipelines: @facet_pipelines.dup,
          facet_budgets: @facet_budgets.dup
        )
      end
    end

    # Per-asset / glob override entry inside a pipeline (`overrides:` list in `geode.yml`).
    class AssetOverride
      include YAML::Serializable

      property match : String | Array(String)
      property exclude : Array(String)? = nil
      property options : Hash(String, YAML::Any) = {} of String => YAML::Any
      property budgets : Hash(String, YAML::Any) = {} of String => YAML::Any

      def initialize(
        @match : String | Array(String),
        @exclude : Array(String)? = nil,
        @options : Hash(String, YAML::Any) = {} of String => YAML::Any,
        @budgets : Hash(String, YAML::Any) = {} of String => YAML::Any,
      )
      end

      def match_patterns : Array(String)
        case m = @match
        when String then [m]
        else             m
        end
      end

      def matches_any?(rel_paths : Array(String)) : Bool
        pats = match_patterns
        return false if pats.empty? || rel_paths.empty?

        if ex = @exclude
          return false if ex.any? { |pat| rel_paths.any? { |cand| Core::Units.glob_match?(pat, cand) } }
        end

        pats.any? { |pat| rel_paths.any? { |cand| Core::Units.glob_match?(pat, cand) } }
      end

      def clone : AssetOverride
        m_copy = case m = @match
                 when Array(String) then m.dup
                 else                    m
                 end
        AssetOverride.new(
          match: m_copy,
          exclude: @exclude.try(&.dup),
          options: @options.dup,
          budgets: @budgets.dup
        )
      end
    end

    # Reusable pipeline template in `geode.yml` referenced via `extends:`.
    class PipelineTemplate
      include YAML::Serializable

      property extends : String? = nil
      property provider : String? = nil
      property source : String? = nil
      property output : String? = nil
      property command : String? = nil
      property inputs : Array(String)? = nil
      property outputs : Array(String)? = nil
      property tags : Array(String)? = nil
      property groups : Array(String)? = nil
      property match : Array(String)? = nil
      property exclude : Array(String)? = nil
      property depends_on : Array(String)? = nil
      property staging : Bool? = nil
      property max_jobs : Int32? = nil
      property pre_hooks : Array(String)? = nil
      property post_hooks : Array(String)? = nil
      property vars : Hash(String, String)? = nil
      property options : Hash(String, YAML::Any) = {} of String => YAML::Any
      property budgets : Hash(String, YAML::Any) = {} of String => YAML::Any
      property overrides : Array(AssetOverride)? = nil

      def initialize(
        @extends : String? = nil,
        @provider : String? = nil,
        @source : String? = nil,
        @output : String? = nil,
        @command : String? = nil,
        @inputs : Array(String)? = nil,
        @outputs : Array(String)? = nil,
        @tags : Array(String)? = nil,
        @groups : Array(String)? = nil,
        @match : Array(String)? = nil,
        @exclude : Array(String)? = nil,
        @depends_on : Array(String)? = nil,
        @staging : Bool? = nil,
        @max_jobs : Int32? = nil,
        @pre_hooks : Array(String)? = nil,
        @post_hooks : Array(String)? = nil,
        @vars : Hash(String, String)? = nil,
        @options : Hash(String, YAML::Any) = {} of String => YAML::Any,
        @budgets : Hash(String, YAML::Any) = {} of String => YAML::Any,
        @overrides : Array(AssetOverride)? = nil,
      )
      end

      def clone : PipelineTemplate
        PipelineTemplate.new(
          extends: @extends,
          provider: @provider,
          source: @source,
          output: @output,
          command: @command,
          inputs: @inputs.try(&.dup),
          outputs: @outputs.try(&.dup),
          tags: @tags.try(&.dup),
          groups: @groups.try(&.dup),
          match: @match.try(&.dup),
          exclude: @exclude.try(&.dup),
          depends_on: @depends_on.try(&.dup),
          staging: @staging,
          max_jobs: @max_jobs,
          pre_hooks: @pre_hooks.try(&.dup),
          post_hooks: @post_hooks.try(&.dup),
          vars: @vars.try(&.dup),
          options: @options.dup,
          budgets: @budgets.dup,
          overrides: @overrides.try(&.map(&.clone))
        )
      end
    end

    # Single asset-centric pipeline entry in `geode.yml`.
    class PipelineEntry
      include YAML::Serializable

      property name : String
      property provider : String
      property source : String = "."
      property output : String = "."
      property command : String? = nil
      property inputs : Array(String)? = nil
      property outputs : Array(String)? = nil
      property tags : Array(String) = [] of String
      property groups : Array(String) = [] of String
      property extends : String? = nil
      property vars : Hash(String, String)? = nil
      property match : Array(String)? = nil
      property exclude : Array(String)? = nil
      property depends_on : Array(String) = [] of String
      property staging : Bool? = nil
      property max_jobs : Int32? = nil
      property pre_hooks : Array(String) = [] of String
      property post_hooks : Array(String) = [] of String
      property options : Hash(String, YAML::Any) = {} of String => YAML::Any
      property budgets : Hash(String, YAML::Any) = {} of String => YAML::Any
      property overrides : Array(AssetOverride) = [] of AssetOverride

      @[YAML::Field(ignore: true)]
      property wildcard_option_keys : Set(String) = Set(String).new

      @[YAML::Field(ignore: true)]
      property wildcard_budget_keys : Set(String) = Set(String).new

      def initialize(
        @name : String,
        @provider : String,
        @source : String = ".",
        @output : String = ".",
        @command : String? = nil,
        @inputs : Array(String)? = nil,
        @outputs : Array(String)? = nil,
        @tags : Array(String) = [] of String,
        @groups : Array(String) = [] of String,
        @extends : String? = nil,
        @vars : Hash(String, String)? = nil,
        @match : Array(String)? = nil,
        @exclude : Array(String)? = nil,
        @depends_on : Array(String) = [] of String,
        @staging : Bool? = nil,
        @max_jobs : Int32? = nil,
        @pre_hooks : Array(String) = [] of String,
        @post_hooks : Array(String) = [] of String,
        @options : Hash(String, YAML::Any) = {} of String => YAML::Any,
        @budgets : Hash(String, YAML::Any) = {} of String => YAML::Any,
        @overrides : Array(AssetOverride) = [] of AssetOverride,
      )
      end

      def all_tags : Array(String)
        (@tags + @groups).uniq!
      end

      def clone : PipelineEntry
        copy = PipelineEntry.new(
          name: @name,
          provider: @provider,
          source: @source,
          output: @output,
          command: @command,
          inputs: @inputs.try(&.dup),
          outputs: @outputs.try(&.dup),
          tags: @tags.dup,
          groups: @groups.dup,
          extends: @extends,
          vars: @vars.try(&.dup),
          match: @match.try(&.dup),
          exclude: @exclude.try(&.dup),
          depends_on: @depends_on.dup,
          staging: @staging,
          max_jobs: @max_jobs,
          pre_hooks: @pre_hooks.dup,
          post_hooks: @post_hooks.dup,
          options: @options.dup,
          budgets: @budgets.dup,
          overrides: @overrides.map(&.clone)
        )
        copy.wildcard_option_keys = @wildcard_option_keys.dup
        copy.wildcard_budget_keys = @wildcard_budget_keys.dup
        copy
      end

      # Returns a pipeline copy with any matching `overrides:` entries merged into `options` and `budgets`.
      def resolve_overrides_for(rel_path : String) : PipelineEntry
        return self if @overrides.empty?
        resolve_overrides_for([rel_path])
      end

      def resolve_overrides_for(rel_paths : Array(String)) : PipelineEntry
        return self if @overrides.empty? || rel_paths.empty?

        normalized = rel_paths.map(&.gsub('\\', '/').lchop("./")).reject(&.empty?).uniq!
        return self if normalized.empty?

        matched = @overrides.select(&.matches_any?(normalized))
        return self if matched.empty?

        copy = clone
        matched.each do |override|
          ProfileMerger.deep_merge_yaml_hashes!(copy.options, override.options)
          ProfileMerger.deep_merge_yaml_hashes!(copy.budgets, override.budgets)
        end
        copy.overrides.clear
        copy
      end

      def staging? : Bool
        return @staging == true unless @staging.nil?
        @output.starts_with?("cache://")
      end

      def option_string(key : String) : String?
        return unless val = @options[key]?
        raw = val.raw
        raw.nil? ? nil : raw.to_s
      end

      def option_int(key : String) : Int32?
        return unless val = @options[key]?
        case raw = val.raw
        when Int64   then raw.to_i
        when Float64 then raw.to_i
        end
      end

      def option_int64(key : String) : Int64?
        return unless val = @options[key]?
        case raw = val.raw
        when Int64   then raw
        when Float64 then raw.to_i64
        end
      end

      def option_float(key : String) : Float64?
        return unless val = @options[key]?
        case raw = val.raw
        when Float64 then raw
        when Int64   then raw.to_f64
        end
      end

      def option_bool(key : String) : Bool?
        return unless val = @options[key]?
        raw = val.raw
        raw.is_a?(Bool) ? raw : nil
      end

      def option_string_array(key : String) : Array(String)?
        return unless val = @options[key]?
        raw = val.raw
        return unless raw.is_a?(Array)
        raw.compact_map { |item| item.raw.nil? ? nil : item.raw.to_s }
      end

      def budget_string(key : String) : String?
        return unless val = @budgets[key]?
        raw = val.raw
        raw.nil? ? nil : raw.to_s
      end

      def budget_int(key : String) : Int32?
        return unless val = @budgets[key]?
        case raw = val.raw
        when Int64   then raw.to_i
        when Float64 then raw.to_i
        end
      end

      def budget_bool(key : String) : Bool?
        return unless val = @budgets[key]?
        raw = val.raw
        raw.is_a?(Bool) ? raw : nil
      end

      def budget_float(key : String) : Float64?
        return unless val = @budgets[key]?
        case raw = val.raw
        when Float64 then raw
        when Int64   then raw.to_f64
        end
      end

      def budget_string_array(key : String) : Array(String)?
        return unless val = @budgets[key]?
        raw = val.raw
        return unless raw.is_a?(Array)
        raw.compact_map { |item| item.raw.nil? ? nil : item.raw.to_s }
      end

      def budget_int_hash(key : String) : Hash(String, Int32)?
        return unless val = @budgets[key]?
        raw = val.raw
        return unless raw.is_a?(Hash)
        result = {} of String => Int32
        raw.each do |k, v|
          key_str = k.raw.nil? ? next : k.raw.to_s
          case v_raw = v.raw
          when Int64   then result[key_str] = v_raw.to_i
          when Float64 then result[key_str] = v_raw.to_i
          end
        end
        result
      end
    end

    # Profile-level overrides for a single pipeline (or glob pattern like `"*"`).
    class PipelineOverride
      include YAML::Serializable

      property max_jobs : Int32? = nil
      property options : Hash(String, YAML::Any) = {} of String => YAML::Any
      property budgets : Hash(String, YAML::Any) = {} of String => YAML::Any
      property overrides : Array(AssetOverride)? = nil

      @[YAML::Field(ignore: true)]
      property wildcard_option_keys : Set(String) = Set(String).new

      @[YAML::Field(ignore: true)]
      property wildcard_budget_keys : Set(String) = Set(String).new
      property pre_hooks : Array(String)? = nil
      property post_hooks : Array(String)? = nil

      def initialize(
        @max_jobs : Int32? = nil,
        @options : Hash(String, YAML::Any) = {} of String => YAML::Any,
        @budgets : Hash(String, YAML::Any) = {} of String => YAML::Any,
        @pre_hooks : Array(String)? = nil,
        @post_hooks : Array(String)? = nil,
        @overrides : Array(AssetOverride)? = nil,
      )
      end
    end

    # Aggregate and per-asset budget caps scoped to a pack tag, working-set group, or glob selector.
    class TagBudget
      include YAML::Serializable

      property max_total_vram : String | Int64? = nil
      property max_total_disk : String | Int64? = nil
      property max_pck_estimate : String | Int64? = nil
      property max_bundle_bytes : String | Int64? = nil
      property max_total_audio_ram : String | Int64? = nil
      property max_total_audio_duration : Float64 | Int64? = nil
      property max_asset_vram : String | Int64? = nil
      property max_asset_disk : String | Int64? = nil
      property max_asset_audio_ram : String | Int64? = nil
      property max_asset_pck : String | Int64? = nil
      property match : Array(String)? = nil
      property tags : Array(String)? = nil
      property pipelines : Array(String)? = nil

      def initialize(
        @max_total_vram : String | Int64? = nil,
        @max_total_disk : String | Int64? = nil,
        @max_pck_estimate : String | Int64? = nil,
        @max_bundle_bytes : String | Int64? = nil,
        @max_total_audio_ram : String | Int64? = nil,
        @max_total_audio_duration : Float64 | Int64? = nil,
        @max_asset_vram : String | Int64? = nil,
        @max_asset_disk : String | Int64? = nil,
        @max_asset_audio_ram : String | Int64? = nil,
        @max_asset_pck : String | Int64? = nil,
        @match : Array(String)? = nil,
        @tags : Array(String)? = nil,
        @pipelines : Array(String)? = nil,
      )
      end

      def clone : TagBudget
        TagBudget.new(
          max_total_vram: @max_total_vram,
          max_total_disk: @max_total_disk,
          max_pck_estimate: @max_pck_estimate,
          max_bundle_bytes: @max_bundle_bytes,
          max_total_audio_ram: @max_total_audio_ram,
          max_total_audio_duration: @max_total_audio_duration,
          max_asset_vram: @max_asset_vram,
          max_asset_disk: @max_asset_disk,
          max_asset_audio_ram: @max_asset_audio_ram,
          max_asset_pck: @max_asset_pck,
          match: @match.try(&.dup),
          tags: @tags.try(&.dup),
          pipelines: @pipelines.try(&.dup)
        )
      end
    end

    # Project-wide budget thresholds, per-asset caps, working-set groups, and hygiene rules.
    class ProjectBudgets
      include YAML::Serializable

      property vram_format : String? = nil
      property max_total_vram : String | Int64? = nil
      property max_total_disk : String | Int64? = nil
      property max_pck_estimate : String | Int64? = nil
      property max_bundle_bytes : String | Int64? = nil
      property max_total_audio_ram : String | Int64? = nil
      property max_total_audio_duration : Float64 | Int64? = nil
      property max_asset_vram : String | Int64? = nil
      property max_asset_disk : String | Int64? = nil
      property max_asset_audio_ram : String | Int64? = nil
      property max_asset_pck : String | Int64? = nil
      property forbid_duplicates : Bool? = nil
      property duplicate_mode : String? = nil
      property forbid_orphan_imports : Bool? = nil
      property forbid_unused_assets : Bool? = nil
      property by_tag : Hash(String, TagBudget)? = nil
      property groups : Hash(String, TagBudget)? = nil

      def initialize(
        @vram_format : String? = nil,
        @max_total_vram : String | Int64? = nil,
        @max_total_disk : String | Int64? = nil,
        @max_pck_estimate : String | Int64? = nil,
        @max_bundle_bytes : String | Int64? = nil,
        @max_total_audio_ram : String | Int64? = nil,
        @max_total_audio_duration : Float64 | Int64? = nil,
        @max_asset_vram : String | Int64? = nil,
        @max_asset_disk : String | Int64? = nil,
        @max_asset_audio_ram : String | Int64? = nil,
        @max_asset_pck : String | Int64? = nil,
        @forbid_duplicates : Bool? = nil,
        @duplicate_mode : String? = nil,
        @forbid_orphan_imports : Bool? = nil,
        @forbid_unused_assets : Bool? = nil,
        @by_tag : Hash(String, TagBudget)? = nil,
        @groups : Hash(String, TagBudget)? = nil,
      )
      end

      def clone : ProjectBudgets
        cloned_by_tag = @by_tag.try do |map|
          cloned = {} of String => TagBudget
          map.each { |k, v| cloned[k] = v.clone }
          cloned
        end

        cloned_groups = @groups.try do |map|
          cloned = {} of String => TagBudget
          map.each { |k, v| cloned[k] = v.clone }
          cloned
        end

        ProjectBudgets.new(
          vram_format: @vram_format,
          max_total_vram: @max_total_vram,
          max_total_disk: @max_total_disk,
          max_pck_estimate: @max_pck_estimate,
          max_bundle_bytes: @max_bundle_bytes,
          max_total_audio_ram: @max_total_audio_ram,
          max_total_audio_duration: @max_total_audio_duration,
          max_asset_vram: @max_asset_vram,
          max_asset_disk: @max_asset_disk,
          max_asset_audio_ram: @max_asset_audio_ram,
          max_asset_pck: @max_asset_pck,
          forbid_duplicates: @forbid_duplicates,
          duplicate_mode: @duplicate_mode,
          forbid_orphan_imports: @forbid_orphan_imports,
          forbid_unused_assets: @forbid_unused_assets,
          by_tag: cloned_by_tag,
          groups: cloned_groups
        )
      end
    end

    # Individual `.import` enforcement rule in `geode.yml`.
    class GodotImportRuleEntry
      include YAML::Serializable

      property match : String? = nil
      property kind : String? = nil
      property compress_mode : Int32? = nil
      property mipmaps : Bool? = nil
      property normal_map : Int32? = nil
      property max_size : Int32? = nil
      property orm_max_size : Int32? = nil
      property extra_params : Hash(String, String)? = nil

      def initialize(
        @match : String? = nil,
        @kind : String? = nil,
        @compress_mode : Int32? = nil,
        @mipmaps : Bool? = nil,
        @normal_map : Int32? = nil,
        @max_size : Int32? = nil,
        @orm_max_size : Int32? = nil,
        @extra_params : Hash(String, String)? = nil,
      )
      end

      def clone : GodotImportRuleEntry
        GodotImportRuleEntry.new(
          match: @match,
          kind: @kind,
          compress_mode: @compress_mode,
          mipmaps: @mipmaps,
          normal_map: @normal_map,
          max_size: @max_size,
          orm_max_size: @orm_max_size,
          extra_params: @extra_params.try(&.dup)
        )
      end
    end

    # Inline Godot `.import` enforcement configuration matching `Facet::GodotImports::GodotImportConfigFile`.
    class GodotImportRulesConfig
      include YAML::Serializable

      property defaults : GodotImportRuleEntry? = nil
      property rules : Array(GodotImportRuleEntry)? = nil
      property exclude : Array(String)? = nil
      property extensions : Array(String)? = nil

      def initialize(
        @defaults : GodotImportRuleEntry? = nil,
        @rules : Array(GodotImportRuleEntry)? = nil,
        @exclude : Array(String)? = nil,
        @extensions : Array(String)? = nil,
      )
      end

      def clone : GodotImportRulesConfig
        GodotImportRulesConfig.new(
          defaults: @defaults.try(&.clone),
          rules: @rules.try(&.map(&.clone)),
          exclude: @exclude.try(&.dup),
          extensions: @extensions.try(&.dup)
        )
      end
    end

    # Audio `.import` enforcement configuration mapping `Chime::Godot::ImportEnforcer::Options` and loop globs.
    class GodotAudioImportRulesConfig
      include YAML::Serializable

      property loop_globs : Array(String)? = nil
      property non_loop_globs : Array(String)? = nil
      property large_wav_ram_threshold : String | Int64? = nil
      property large_wav_compress_mode : Int32? = nil
      property small_wav_compress_mode : Int32? = nil
      property enforce_non_loop_off : Bool? = nil
      property disable_godot_dsp : Bool? = nil
      property sync_wav_loop_markers : Bool? = nil
      property sync_beat_metadata : Bool? = nil
      property create_missing : Bool? = nil

      def initialize(
        @loop_globs : Array(String)? = nil,
        @non_loop_globs : Array(String)? = nil,
        @large_wav_ram_threshold : String | Int64? = nil,
        @large_wav_compress_mode : Int32? = nil,
        @small_wav_compress_mode : Int32? = nil,
        @enforce_non_loop_off : Bool? = nil,
        @disable_godot_dsp : Bool? = nil,
        @sync_wav_loop_markers : Bool? = nil,
        @sync_beat_metadata : Bool? = nil,
        @create_missing : Bool? = nil,
      )
      end

      def clone : GodotAudioImportRulesConfig
        GodotAudioImportRulesConfig.new(
          loop_globs: @loop_globs.try(&.dup),
          non_loop_globs: @non_loop_globs.try(&.dup),
          large_wav_ram_threshold: @large_wav_ram_threshold,
          large_wav_compress_mode: @large_wav_compress_mode,
          small_wav_compress_mode: @small_wav_compress_mode,
          enforce_non_loop_off: @enforce_non_loop_off,
          disable_godot_dsp: @disable_godot_dsp,
          sync_wav_loop_markers: @sync_wav_loop_markers,
          sync_beat_metadata: @sync_beat_metadata,
          create_missing: @create_missing
        )
      end
    end

    # Optional Godot 4.5+ release shader-baker export hook (`godot.bake_shaders`).
    class GodotBakeShadersConfig
      include YAML::Serializable

      property enabled : Bool? = nil
      property export_preset : String? = nil
      property output_path : String? = nil
      property mode : String? = nil
      property godot_bin : String? = nil
      property use_xvfb : Bool? = nil
      property strict : Bool? = nil

      def initialize(
        @enabled : Bool? = nil,
        @export_preset : String? = nil,
        @output_path : String? = nil,
        @mode : String? = nil,
        @godot_bin : String? = nil,
        @use_xvfb : Bool? = nil,
        @strict : Bool? = nil,
      )
      end

      def clone : GodotBakeShadersConfig
        GodotBakeShadersConfig.new(
          enabled: @enabled,
          export_preset: @export_preset,
          output_path: @output_path,
          mode: @mode,
          godot_bin: @godot_bin,
          use_xvfb: @use_xvfb,
          strict: @strict
        )
      end
    end

    # Godot 4 target policy settings in `geode.yml`.
    class GodotConfig
      include YAML::Serializable

      property enforce_imports_on_build : Bool? = nil
      property prune_orphans : Bool? = nil
      property strict_imports : Bool? = nil
      property fail_unknown_imports : Bool? = nil
      property sync_glb_textures : Bool? = nil
      property seed_imports : Bool? = nil
      property godot_bin : String? = nil
      property import_config : String? = nil
      property import_rules : GodotImportRulesConfig? = nil
      property audio_import_rules : GodotAudioImportRulesConfig? = nil
      property bake_shaders : GodotBakeShadersConfig? = nil

      def initialize(
        @enforce_imports_on_build : Bool? = nil,
        @prune_orphans : Bool? = nil,
        @strict_imports : Bool? = nil,
        @fail_unknown_imports : Bool? = nil,
        @sync_glb_textures : Bool? = nil,
        @seed_imports : Bool? = nil,
        @godot_bin : String? = nil,
        @import_config : String? = nil,
        @import_rules : GodotImportRulesConfig? = nil,
        @audio_import_rules : GodotAudioImportRulesConfig? = nil,
        @bake_shaders : GodotBakeShadersConfig? = nil,
      )
      end

      def clone : GodotConfig
        GodotConfig.new(
          enforce_imports_on_build: @enforce_imports_on_build,
          prune_orphans: @prune_orphans,
          strict_imports: @strict_imports,
          fail_unknown_imports: @fail_unknown_imports,
          sync_glb_textures: @sync_glb_textures,
          seed_imports: @seed_imports,
          godot_bin: @godot_bin,
          import_config: @import_config,
          import_rules: @import_rules.try(&.clone),
          audio_import_rules: @audio_import_rules.try(&.clone),
          bake_shaders: @bake_shaders.try(&.clone)
        )
      end
    end

    # Web target settings in `geode.yml`.
    class WebConfig
      include YAML::Serializable

      property emit_manifest : String? = nil
      property content_hash_filenames : Bool? = nil
      property warn_ogg_without_fallback : Bool? = nil
      property max_wav_duration_sec : Float64 | Int64? = nil
      property max_wav_bytes : String | Int64? = nil
      property check_stale_files : Bool? = nil

      def initialize(
        @emit_manifest : String? = nil,
        @content_hash_filenames : Bool? = nil,
        @warn_ogg_without_fallback : Bool? = nil,
        @max_wav_duration_sec : Float64 | Int64? = nil,
        @max_wav_bytes : String | Int64? = nil,
        @check_stale_files : Bool? = nil,
      )
      end

      def clone : WebConfig
        WebConfig.new(
          emit_manifest: @emit_manifest,
          content_hash_filenames: @content_hash_filenames,
          warn_ogg_without_fallback: @warn_ogg_without_fallback,
          max_wav_duration_sec: @max_wav_duration_sec,
          max_wav_bytes: @max_wav_bytes,
          check_stale_files: @check_stale_files
        )
      end
    end

    # Unreal Engine 5 target settings in `geode.yml`.
    class Unreal5Config
      include YAML::Serializable

      property uproject : String? = nil
      property content_root : String? = nil
      property game_mount_prefix : String? = nil
      property editor_cmd : String? = nil
      property emit_import_manifest : String? = nil
      property emit_sync_script : String? = nil
      property enforce_naming : Bool? = nil
      property max_path_length : Int32? = nil
      property master_material : String? = nil
      property check_stale_files : Bool? = nil
      property strict_import : Bool? = nil

      def initialize(
        @uproject : String? = nil,
        @content_root : String? = nil,
        @game_mount_prefix : String? = nil,
        @editor_cmd : String? = nil,
        @emit_import_manifest : String? = nil,
        @emit_sync_script : String? = nil,
        @enforce_naming : Bool? = nil,
        @max_path_length : Int32? = nil,
        @master_material : String? = nil,
        @check_stale_files : Bool? = nil,
        @strict_import : Bool? = nil,
      )
      end

      def clone : Unreal5Config
        Unreal5Config.new(
          uproject: @uproject,
          content_root: @content_root,
          game_mount_prefix: @game_mount_prefix,
          editor_cmd: @editor_cmd,
          emit_import_manifest: @emit_import_manifest,
          emit_sync_script: @emit_sync_script,
          enforce_naming: @enforce_naming,
          max_path_length: @max_path_length,
          master_material: @master_material,
          check_stale_files: @check_stale_files,
          strict_import: @strict_import
        )
      end
    end

    # Global image decode safety limits passed to `Luster::Codec.decode_limits`.
    class DecodeLimitsConfig
      include YAML::Serializable

      property max_pixels : Int64? = nil
      property max_decoded_mb : Int32? = nil

      def initialize(
        @max_pixels : Int64? = nil,
        @max_decoded_mb : Int32? = nil,
      )
      end

      def clone : DecodeLimitsConfig
        DecodeLimitsConfig.new(
          max_pixels: @max_pixels,
          max_decoded_mb: @max_decoded_mb
        )
      end
    end

    # Named build profile (`dev`, `release`, etc.) overriding pipelines, providers, tags, budgets, and Godot/Web/UE5 config.
    class ProfileOverride
      include YAML::Serializable

      property pipelines : Hash(String, PipelineOverride) = {} of String => PipelineOverride
      property providers : Hash(String, PipelineOverride) = {} of String => PipelineOverride
      property tags : Hash(String, PipelineOverride) = {} of String => PipelineOverride
      property budgets : ProjectBudgets? = nil
      property decode_limits : DecodeLimitsConfig? = nil
      property godot : GodotConfig? = nil
      property web : WebConfig? = nil
      property ue5 : Unreal5Config? = nil

      def initialize(
        @pipelines : Hash(String, PipelineOverride) = {} of String => PipelineOverride,
        @providers : Hash(String, PipelineOverride) = {} of String => PipelineOverride,
        @tags : Hash(String, PipelineOverride) = {} of String => PipelineOverride,
        @budgets : ProjectBudgets? = nil,
        @decode_limits : DecodeLimitsConfig? = nil,
        @godot : GodotConfig? = nil,
        @web : WebConfig? = nil,
        @ue5 : Unreal5Config? = nil,
      )
      end
    end

    # Top-level `geode.yml` manifest configuration.
    class Config
      include YAML::Serializable

      property version : Int32
      property target : String = "godot4"
      property source_root : String = "."
      property res_root : String = "."
      property cache_dir : String = ".geode-cache"
      property max_cache_size : String | Int64? = nil
      property snapshot_path : String? = nil
      property imports : LegacyImportsConfig? = nil
      property templates : Hash(String, PipelineTemplate) = {} of String => PipelineTemplate
      property profiles : Hash(String, ProfileOverride) = {} of String => ProfileOverride
      property pipelines : Array(PipelineEntry) = [] of PipelineEntry
      property budgets : ProjectBudgets? = nil
      property decode_limits : DecodeLimitsConfig? = nil
      property godot : GodotConfig? = nil
      property web : WebConfig? = nil
      property ue5 : Unreal5Config? = nil

      @[YAML::Field(ignore: true)]
      property imported_facet_pipelines : Array(Facet::PipelineConfig::PipelineConfigFile) = [] of Facet::PipelineConfig::PipelineConfigFile

      @[YAML::Field(ignore: true)]
      property imported_facet_budgets : Array(Facet::BudgetConfig::BudgetConfigFile) = [] of Facet::BudgetConfig::BudgetConfigFile

      def initialize(
        @version : Int32 = 1,
        @target : String = "godot4",
        @source_root : String = ".",
        @res_root : String = ".",
        @cache_dir : String = ".geode-cache",
        @max_cache_size : String | Int64? = nil,
        @snapshot_path : String? = nil,
        @imports : LegacyImportsConfig? = nil,
        @templates : Hash(String, PipelineTemplate) = {} of String => PipelineTemplate,
        @profiles : Hash(String, ProfileOverride) = {} of String => ProfileOverride,
        @pipelines : Array(PipelineEntry) = [] of PipelineEntry,
        @budgets : ProjectBudgets? = nil,
        @decode_limits : DecodeLimitsConfig? = nil,
        @godot : GodotConfig? = nil,
        @web : WebConfig? = nil,
        @ue5 : Unreal5Config? = nil,
      )
      end

      def clone : Config
        cloned_templates = {} of String => PipelineTemplate
        @templates.each { |k, v| cloned_templates[k] = v.clone }

        copy = Config.new(
          version: @version,
          target: @target,
          source_root: @source_root,
          res_root: @res_root,
          cache_dir: @cache_dir,
          max_cache_size: @max_cache_size,
          snapshot_path: @snapshot_path,
          imports: @imports.try(&.clone),
          templates: cloned_templates,
          profiles: @profiles.dup,
          pipelines: @pipelines.map(&.clone),
          budgets: @budgets.try(&.clone),
          decode_limits: @decode_limits.try(&.clone),
          godot: @godot.try(&.clone),
          web: @web.try(&.clone),
          ue5: @ue5.try(&.clone)
        )
        copy.imported_facet_pipelines = @imported_facet_pipelines.dup
        copy.imported_facet_budgets = @imported_facet_budgets.dup
        copy
      end
    end
  end
end
