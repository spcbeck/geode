require "yaml"

module Geode
  module Manifest
    # Expands `templates:`, `extends:`, and `vars:` placeholders in `geode.yml` before `Config` deserialization.
    module TemplateResolver
      SUBST_REGEX = /\$\{([A-Za-z0-9_.-]+)\}|\{([A-Za-z0-9_.-]+)\}/

      def self.parse_and_resolve(yaml_content : String) : Config
        parsed = YAML.parse(yaml_content)
        root_h = parsed.as_h?
        return Config.from_yaml(yaml_content) unless root_h

        has_templates = root_h.has_key?(YAML::Any.new("templates"))
        pipelines_any = root_h[YAML::Any.new("pipelines")]?
        pipelines_arr = pipelines_any.try(&.as_a?)

        needs_resolution = has_templates || (pipelines_arr.try(&.any? do |entry|
          h = entry.as_h?
          h && (h.has_key?(YAML::Any.new("extends")) || h.has_key?(YAML::Any.new("vars")))
        end) == true)

        return Config.from_yaml(yaml_content) unless needs_resolution

        raw_templates = {} of String => Hash(YAML::Any, YAML::Any)
        if tmpl_any = root_h[YAML::Any.new("templates")]?
          if tmpl_h = tmpl_any.as_h?
            tmpl_h.each do |k, v|
              name = k.as_s? || k.raw.to_s
              val_h = v.as_h? || raise ConfigError.new("Template '#{name}' must be a YAML mapping")
              raw_templates[name] = val_h
            end
          elsif !tmpl_any.raw.nil?
            raise ConfigError.new("'templates' must be a YAML mapping")
          end
        end

        resolved_templates = {} of String => Hash(YAML::Any, YAML::Any)
        raw_templates.each_key do |name|
          resolve_template(name, raw_templates, resolved_templates, Set(String).new)
        end

        if pipelines_arr
          resolved_pipelines = pipelines_arr.map_with_index do |entry, idx|
            entry_h = entry.as_h? || raise ConfigError.new("Pipeline entry ##{idx + 1} must be a YAML mapping")
            resolved_entry = resolve_pipeline_entry(entry_h, idx, resolved_templates)
            YAML::Any.new(resolved_entry)
          end

          new_root = clone_yaml_hash(root_h)
          new_root[YAML::Any.new("pipelines")] = YAML::Any.new(resolved_pipelines)
          return Config.from_yaml(YAML::Any.new(new_root).to_yaml)
        end

        Config.from_yaml(yaml_content)
      end

      private def self.resolve_template(
        name : String,
        raw_templates : Hash(String, Hash(YAML::Any, YAML::Any)),
        cache : Hash(String, Hash(YAML::Any, YAML::Any)),
        visiting : Set(String),
      ) : Hash(YAML::Any, YAML::Any)
        if cached = cache[name]?
          return cached
        end
        if visiting.includes?(name)
          raise ConfigError.new("Template inheritance cycle detected involving '#{name}'")
        end
        raw = raw_templates[name]?
        unless raw
          available = raw_templates.keys.sort!
          hint = available.empty? ? "none defined" : available.join(", ")
          raise ConfigError.new("Unknown template '#{name}' (available: #{hint})")
        end

        visiting << name
        merged = if ext_any = raw[YAML::Any.new("extends")]?
                   if parent_name = ext_any.as_s?
                     parent = resolve_template(parent_name, raw_templates, cache, visiting)
                     merge_pipeline_hashes(parent, raw)
                   else
                     clone_yaml_hash(raw)
                   end
                 else
                   clone_yaml_hash(raw)
                 end
        visiting.delete(name)

        cache[name] = merged
        merged
      end

      private def self.resolve_pipeline_entry(
        entry : Hash(YAML::Any, YAML::Any),
        idx : Int32,
        templates : Hash(String, Hash(YAML::Any, YAML::Any)),
      ) : Hash(YAML::Any, YAML::Any)
        name_val = entry[YAML::Any.new("name")]?.try(&.as_s?)
        pipeline_label = name_val || "##{idx + 1}"

        merged = if ext_any = entry[YAML::Any.new("extends")]?
                   if parent_name = ext_any.as_s?
                     parent = templates[parent_name]?
                     unless parent
                       available = templates.keys.sort!
                       hint = available.empty? ? "none defined" : available.join(", ")
                       raise ConfigError.new("Pipeline '#{pipeline_label}' extends unknown template '#{parent_name}' (available: #{hint})")
                     end
                     merge_pipeline_hashes(parent, entry)
                   else
                     clone_yaml_hash(entry)
                   end
                 else
                   clone_yaml_hash(entry)
                 end

        vars = build_vars(merged, name_val)
        unless vars.empty?
          apply_vars_to_pipeline!(merged, vars)
        end

        provider_val = merged[YAML::Any.new("provider")]?
        if provider_val.nil? || provider_val.raw.nil? || (provider_val.as_s? && provider_val.as_s.empty?)
          raise ConfigError.new("Pipeline '#{pipeline_label}' is missing required field 'provider' after template resolution")
        end

        required_fields = provider_val.as_s? == "cmd" ? {"provider"} : {"provider", "source", "output"}
        required_fields.each do |req_field|
          val = merged[YAML::Any.new(req_field)]?
          if val.nil? || val.raw.nil? || (val.as_s? && val.as_s.empty?)
            raise ConfigError.new("Pipeline '#{pipeline_label}' is missing required field '#{req_field}' after template resolution")
          end
        end

        merged
      end

      private def self.merge_pipeline_hashes(
        base : Hash(YAML::Any, YAML::Any),
        override : Hash(YAML::Any, YAML::Any),
      ) : Hash(YAML::Any, YAML::Any)
        result = clone_yaml_hash(base)

        override.each do |k_any, v_any|
          key = k_any.as_s? || k_any.raw.to_s
          next if key == "extends"

          if v_any.raw.nil?
            result.delete(k_any) unless key.in?("tags", "groups")
            next
          end

          case key
          when "tags", "groups"
            base_arr = result[k_any]?.try(&.as_a?) || [] of YAML::Any
            ov_arr = v_any.as_a? || [] of YAML::Any
            combined = (base_arr + ov_arr).uniq
            result[k_any] = YAML::Any.new(combined)
          when "options", "budgets", "vars"
            base_h = result[k_any]?.try(&.as_h?)
            ov_h = v_any.as_h?
            if base_h && ov_h
              result[k_any] = YAML::Any.new(deep_merge_yaml_any_hashes(base_h, ov_h))
            else
              result[k_any] = v_any
            end
          when "overrides"
            base_arr = result[k_any]?.try(&.as_a?) || [] of YAML::Any
            ov_arr = v_any.as_a? || [] of YAML::Any
            result[k_any] = YAML::Any.new(base_arr + ov_arr)
          else
            result[k_any] = v_any
          end
        end

        result.delete(YAML::Any.new("extends"))
        result
      end

      private def self.deep_merge_yaml_any_hashes(
        base : Hash(YAML::Any, YAML::Any),
        override : Hash(YAML::Any, YAML::Any),
      ) : Hash(YAML::Any, YAML::Any)
        merged = clone_yaml_hash(base)
        override.each do |k, v|
          if v.raw.nil?
            merged.delete(k)
          elsif (existing = merged[k]?) && (ex_h = existing.as_h?) && (ov_h = v.as_h?)
            merged[k] = YAML::Any.new(deep_merge_yaml_any_hashes(ex_h, ov_h))
          else
            merged[k] = v
          end
        end
        merged
      end

      private def self.clone_yaml_hash(src : Hash(YAML::Any, YAML::Any)) : Hash(YAML::Any, YAML::Any)
        copy = {} of YAML::Any => YAML::Any
        src.each do |k, v|
          if h = v.as_h?
            copy[k] = YAML::Any.new(clone_yaml_hash(h))
          elsif arr = v.as_a?
            copy[k] = YAML::Any.new(arr.dup)
          else
            copy[k] = v
          end
        end
        copy
      end

      private def self.build_vars(merged : Hash(YAML::Any, YAML::Any), pipeline_name : String?) : Hash(String, String)
        vars = {} of String => String
        if pipeline_name && !pipeline_name.empty?
          vars["name"] = pipeline_name
        end

        if vars_any = merged[YAML::Any.new("vars")]?
          if vars_h = vars_any.as_h?
            vars_h.each do |k, v|
              next if v.raw.nil?
              k_str = k.as_s? || k.raw.to_s
              vars[k_str] = v.raw.to_s
            end
          end
        end

        vars
      end

      private def self.apply_vars_to_pipeline!(
        merged : Hash(YAML::Any, YAML::Any),
        vars : Hash(String, String),
      ) : Nil
        {"source", "output", "command", "inputs", "outputs", "tags", "groups", "match", "exclude", "depends_on", "pre_hooks", "post_hooks", "options", "budgets", "overrides"}.each do |field|
          k_any = YAML::Any.new(field)
          if val = merged[k_any]?
            merged[k_any] = substitute_yaml_any(val, vars)
          end
        end
      end

      private def self.substitute_yaml_any(val : YAML::Any, vars : Hash(String, String)) : YAML::Any
        case raw = val.raw
        when String
          YAML::Any.new(substitute_string(raw, vars))
        when Array
          YAML::Any.new(raw.map { |item| substitute_yaml_any(item, vars) })
        when Hash
          mapped = {} of YAML::Any => YAML::Any
          raw.each do |k, v|
            new_k = if ks = k.as_s?
                      YAML::Any.new(substitute_string(ks, vars))
                    else
                      k
                    end
            mapped[new_k] = substitute_yaml_any(v, vars)
          end
          YAML::Any.new(mapped)
        else
          val
        end
      end

      private def self.substitute_string(str : String, vars : Hash(String, String)) : String
        return str unless str.includes?('{')
        str.gsub(SUBST_REGEX) do |match_str, match|
          key = match[1]? || match[2]?
          if key && (replacement = vars[key]?)
            replacement
          else
            match_str
          end
        end
      end
    end
  end
end
