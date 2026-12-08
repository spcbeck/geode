require "facet"
require "luster"

module Geode
  module Manifest
    # Composes legacy `luster.yml` and `facet` pipeline/budget JSON configs into a `Manifest::Config`.
    module LegacyImports
      def self.apply(config : Config, base_dir : String) : Config
        imports = config.imports
        return config unless imports

        result = config.clone
        existing_names = Set(String).new(result.pipelines.map(&.name))

        imports.luster_manifests.each do |rel_path|
          abs_path = File.expand_path(rel_path, base_dir)
          import_luster_manifest(result, abs_path, existing_names)
        end

        imports.facet_pipelines.each do |rel_path|
          abs_path = File.expand_path(rel_path, base_dir)
          import_facet_pipeline(result, abs_path)
        end

        imports.facet_budgets.each do |rel_path|
          abs_path = File.expand_path(rel_path, base_dir)
          import_facet_budget(result, abs_path)
        end

        result
      end

      private def self.import_luster_manifest(
        config : Config,
        manifest_path : String,
        existing_names : Set(String),
      ) : Nil
        luster_manifest = Luster::PBR::Manifest.load(manifest_path)
        luster_dir = File.dirname(manifest_path)
        defs = luster_manifest.defaults

        luster_manifest.sets.each do |entry|
          if existing_names.includes?(entry.name)
            raise ConfigError.new("Imported luster set '#{entry.name}' from '#{manifest_path}' collides with an existing pipeline name")
          end

          opts = {} of String => YAML::Any
          set_opt_int(opts, "max_size", entry.max_size || defs.try(&.max_size))
          set_opt_str(opts, "format", entry.format || defs.try(&.format))
          set_opt_int(opts, "quality", entry.quality || defs.try(&.quality))
          set_opt_str(opts, "filter", entry.filter || defs.try(&.filter))
          set_opt_str(opts, "normal_convention", entry.normal_convention || defs.try(&.normal_convention))
          set_opt_bool(opts, "bleed", pick_bool(entry.bleed?, defs.try(&.bleed?)))
          set_opt_int(opts, "bleed_radius", entry.bleed_radius || defs.try(&.bleed_radius))
          set_opt_bool(opts, "emit_material", pick_bool(entry.emit_material?, defs.try(&.emit_material?)))
          set_opt_bool(opts, "strict", pick_bool(entry.strict?, defs.try(&.strict?)))

          pipeline = PipelineEntry.new(
            name: entry.name,
            provider: "luster.pbr",
            source: File.expand_path(entry.source, luster_dir),
            output: File.expand_path(entry.output, luster_dir),
            options: opts
          )
          config.pipelines << pipeline
          existing_names << entry.name
        end
      rescue ex : Luster::Error
        raise ConfigError.new("Failed to import luster manifest '#{manifest_path}': #{ex.message}")
      end

      private def self.import_facet_pipeline(config : Config, json_path : String) : Nil
        facet_cfg = Facet::PipelineConfig.load(json_path)
        config.imported_facet_pipelines << facet_cfg

        if defs = facet_cfg.defaults
          config.pipelines.each do |pipeline|
            next unless pipeline.provider == "facet.3d"
            apply_facet_pipeline_defaults(pipeline.options, defs)
          end
        end
      rescue ex : Facet::Error
        raise ConfigError.new("Failed to import facet pipeline config '#{json_path}': #{ex.message}")
      end

      private def self.import_facet_budget(config : Config, json_path : String) : Nil
        budget_cfg = Facet::BudgetConfig.load(json_path)
        config.imported_facet_budgets << budget_cfg
      rescue ex : Facet::Error
        raise ConfigError.new("Failed to import facet budget config '#{json_path}': #{ex.message}")
      end

      private def self.apply_facet_pipeline_defaults(
        opts : Hash(String, YAML::Any),
        defs : Facet::PipelineConfig::PipelineRule,
      ) : Nil
        set_default_bool(opts, "dedup", defs.dedup)
        set_default_bool(opts, "weld", defs.weld)
        set_default_float(opts, "weld_tolerance", defs.weld_tolerance)
        set_default_bool(opts, "reorder", defs.reorder)
        set_default_bool(opts, "join", defs.join)
        set_default_bool(opts, "join_keep_nodes", defs.join_keep_nodes)
        set_default_bool(opts, "join_keep_largest_name", defs.join_keep_largest_name)
        set_default_str_array(opts, "preserve_prefixes", defs.preserve_prefixes)
        set_default_str_array(opts, "preserve_nodes", defs.preserve_nodes)
        set_default_str_array(opts, "preserve_globs", defs.preserve_globs)
        set_default_str_array(opts, "preserve_markers", defs.preserve_markers)
        set_default_str_array(opts, "preserve_materials", defs.preserve_materials)
        set_default_bool(opts, "merge_identical_anims", defs.merge_identical_anims)
        set_default_bool(opts, "anim_resample", defs.anim_resample)
        set_default_float(opts, "anim_tolerance", defs.anim_tolerance)
        set_default_float(opts, "simplify_ratio", defs.simplify_ratio)
        set_default_float(opts, "simplify_error", defs.simplify_error)
        set_default_bool(opts, "simplify_lock_border", defs.simplify_lock_border)
        set_default_bool(opts, "tangents", defs.tangents)
        set_default_bool(opts, "prune", defs.prune)
        set_default_bool(opts, "strip_default_extensions", defs.strip_default_extensions)
        set_default_int(opts, "max_texture_size", defs.max_texture_size)
        set_default_int(opts, "color_max_size", defs.color_max_size)
        set_default_int(opts, "normal_max_size", defs.normal_max_size)
        set_default_int(opts, "orm_max_size", defs.orm_max_size)
        set_default_int(opts, "emissive_max_size", defs.emissive_max_size)
        set_default_str(opts, "format", defs.format)
        set_default_int(opts, "quality", defs.quality)
        set_default_str(opts, "filter", defs.filter)
        set_default_bool(opts, "pow2", defs.pow2)
        set_default_bool(opts, "lossless", defs.lossless)
        set_default_bool(opts, "lossless_data", defs.lossless_data)
        set_default_str(opts, "ktx2_mode", defs.ktx2_mode)
        set_default_bool(opts, "renormalize_normals", defs.renormalize_normals)
        set_default_bool(opts, "quantize", defs.quantize)
        set_default_bool(opts, "compress", defs.compress)
        set_default_str(opts, "lod_tiers", defs.lod_tiers)
        set_default_float(opts, "lod_error", defs.lod_error)
        set_default_bool(opts, "lod_lock_border", defs.lod_lock_border)
        set_default_bool(opts, "lod_join", defs.lod_join)
      end

      private def self.pick_bool(primary : Bool?, fallback : Bool?) : Bool?
        primary.nil? ? fallback : primary
      end

      private def self.set_opt_int(opts : Hash(String, YAML::Any), key : String, val : Int32?) : Nil
        opts[key] = YAML::Any.new(val.to_i64) if val
      end

      private def self.set_opt_str(opts : Hash(String, YAML::Any), key : String, val : String?) : Nil
        opts[key] = YAML::Any.new(val) if val
      end

      private def self.set_opt_bool(opts : Hash(String, YAML::Any), key : String, val : Bool?) : Nil
        opts[key] = YAML::Any.new(val) unless val.nil?
      end

      private def self.set_default_bool(opts : Hash(String, YAML::Any), key : String, val : Bool?) : Nil
        return if opts.has_key?(key) || val.nil?
        opts[key] = YAML::Any.new(val)
      end

      private def self.set_default_int(opts : Hash(String, YAML::Any), key : String, val : Int32?) : Nil
        return if opts.has_key?(key) || val.nil?
        opts[key] = YAML::Any.new(val.to_i64)
      end

      private def self.set_default_float(opts : Hash(String, YAML::Any), key : String, val : Float64?) : Nil
        return if opts.has_key?(key) || val.nil?
        opts[key] = YAML::Any.new(val)
      end

      private def self.set_default_str(opts : Hash(String, YAML::Any), key : String, val : String?) : Nil
        return if opts.has_key?(key) || val.nil?
        opts[key] = YAML::Any.new(val)
      end

      private def self.set_default_str_array(opts : Hash(String, YAML::Any), key : String, val : Array(String)?) : Nil
        return if opts.has_key?(key) || val.nil?
        opts[key] = YAML::Any.new(val.map { |str| YAML::Any.new(str) })
      end
    end
  end
end
