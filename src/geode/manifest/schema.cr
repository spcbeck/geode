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

    # Single asset-centric pipeline entry in `geode.yml`.
    class PipelineEntry
      include YAML::Serializable

      property name : String
      property provider : String
      property source : String
      property output : String
      property match : Array(String)? = nil
      property exclude : Array(String)? = nil
      property depends_on : Array(String) = [] of String
      property max_jobs : Int32? = nil
      property pre_hooks : Array(String) = [] of String
      property post_hooks : Array(String) = [] of String
      property options : Hash(String, YAML::Any) = {} of String => YAML::Any
      property budgets : Hash(String, YAML::Any) = {} of String => YAML::Any

      @[YAML::Field(ignore: true)]
      property wildcard_option_keys : Set(String) = Set(String).new

      @[YAML::Field(ignore: true)]
      property wildcard_budget_keys : Set(String) = Set(String).new

      def initialize(
        @name : String,
        @provider : String,
        @source : String,
        @output : String,
        @match : Array(String)? = nil,
        @exclude : Array(String)? = nil,
        @depends_on : Array(String) = [] of String,
        @max_jobs : Int32? = nil,
        @pre_hooks : Array(String) = [] of String,
        @post_hooks : Array(String) = [] of String,
        @options : Hash(String, YAML::Any) = {} of String => YAML::Any,
        @budgets : Hash(String, YAML::Any) = {} of String => YAML::Any,
      )
      end

      def clone : PipelineEntry
        copy = PipelineEntry.new(
          name: @name,
          provider: @provider,
          source: @source,
          output: @output,
          match: @match.try(&.dup),
          exclude: @exclude.try(&.dup),
          depends_on: @depends_on.dup,
          max_jobs: @max_jobs,
          pre_hooks: @pre_hooks.dup,
          post_hooks: @post_hooks.dup,
          options: @options.dup,
          budgets: @budgets.dup
        )
        copy.wildcard_option_keys = @wildcard_option_keys.dup
        copy.wildcard_budget_keys = @wildcard_budget_keys.dup
        copy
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
      )
      end
    end

    # Project-wide budget thresholds and cross-asset hygiene rules.
    class ProjectBudgets
      include YAML::Serializable

      property vram_format : String? = nil
      property max_total_vram : String | Int64? = nil
      property max_total_disk : String | Int64? = nil
      property max_total_audio_ram : String | Int64? = nil
      property max_total_audio_duration : Float64 | Int64? = nil
      property forbid_duplicates : Bool? = nil
      property forbid_orphan_imports : Bool? = nil

      def initialize(
        @vram_format : String? = nil,
        @max_total_vram : String | Int64? = nil,
        @max_total_disk : String | Int64? = nil,
        @max_total_audio_ram : String | Int64? = nil,
        @max_total_audio_duration : Float64 | Int64? = nil,
        @forbid_duplicates : Bool? = nil,
        @forbid_orphan_imports : Bool? = nil,
      )
      end

      def clone : ProjectBudgets
        ProjectBudgets.new(
          vram_format: @vram_format,
          max_total_vram: @max_total_vram,
          max_total_disk: @max_total_disk,
          max_total_audio_ram: @max_total_audio_ram,
          max_total_audio_duration: @max_total_audio_duration,
          forbid_duplicates: @forbid_duplicates,
          forbid_orphan_imports: @forbid_orphan_imports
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

    # Godot 4 target policy settings in `geode.yml`.
    class GodotConfig
      include YAML::Serializable

      property enforce_imports_on_build : Bool? = nil
      property prune_orphans : Bool? = nil
      property strict_imports : Bool? = nil
      property fail_unknown_imports : Bool? = nil
      property sync_glb_textures : Bool? = nil
      property import_config : String? = nil
      property import_rules : GodotImportRulesConfig? = nil

      def initialize(
        @enforce_imports_on_build : Bool? = nil,
        @prune_orphans : Bool? = nil,
        @strict_imports : Bool? = nil,
        @fail_unknown_imports : Bool? = nil,
        @sync_glb_textures : Bool? = nil,
        @import_config : String? = nil,
        @import_rules : GodotImportRulesConfig? = nil,
      )
      end

      def clone : GodotConfig
        GodotConfig.new(
          enforce_imports_on_build: @enforce_imports_on_build,
          prune_orphans: @prune_orphans,
          strict_imports: @strict_imports,
          fail_unknown_imports: @fail_unknown_imports,
          sync_glb_textures: @sync_glb_textures,
          import_config: @import_config,
          import_rules: @import_rules.try(&.clone)
        )
      end
    end

    # Named build profile (`dev`, `release`, etc.) overriding pipelines, budgets, and Godot config.
    class ProfileOverride
      include YAML::Serializable

      property pipelines : Hash(String, PipelineOverride) = {} of String => PipelineOverride
      property budgets : ProjectBudgets? = nil
      property godot : GodotConfig? = nil

      def initialize(
        @pipelines : Hash(String, PipelineOverride) = {} of String => PipelineOverride,
        @budgets : ProjectBudgets? = nil,
        @godot : GodotConfig? = nil,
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
      property snapshot_path : String? = nil
      property imports : LegacyImportsConfig? = nil
      property profiles : Hash(String, ProfileOverride) = {} of String => ProfileOverride
      property pipelines : Array(PipelineEntry) = [] of PipelineEntry
      property budgets : ProjectBudgets? = nil
      property godot : GodotConfig? = nil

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
        @snapshot_path : String? = nil,
        @imports : LegacyImportsConfig? = nil,
        @profiles : Hash(String, ProfileOverride) = {} of String => ProfileOverride,
        @pipelines : Array(PipelineEntry) = [] of PipelineEntry,
        @budgets : ProjectBudgets? = nil,
        @godot : GodotConfig? = nil,
      )
      end

      def clone : Config
        copy = Config.new(
          version: @version,
          target: @target,
          source_root: @source_root,
          res_root: @res_root,
          cache_dir: @cache_dir,
          snapshot_path: @snapshot_path,
          imports: @imports.try(&.clone),
          profiles: @profiles.dup,
          pipelines: @pipelines.map(&.clone),
          budgets: @budgets.try(&.clone),
          godot: @godot.try(&.clone)
        )
        copy.imported_facet_pipelines = @imported_facet_pipelines.dup
        copy.imported_facet_budgets = @imported_facet_budgets.dup
        copy
      end
    end
  end
end
