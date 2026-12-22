require "digest/sha256"
require "prism"

module Geode
  module Providers
    # Built-in shader preprocessor, branch/dead-helper optimizer, and GPU budget auditor backed by `Prism::Shader`.
    class PrismShader < Provider
      DEFAULT_GLOBS = ["**/*.gdshader", "**/*.glsl"]

      KNOWN_OPTIONS = Set{
        "include_paths",
        "defines",
        "specialize_uniforms",
        "strip_dead_helpers",
        "minify",
      }

      KNOWN_BUDGETS = Set{
        "profile",
        "max_instance_uniforms",
        "warn_instance_uniforms",
        "max_uniforms",
        "max_samplers",
        "max_sampler3d",
        "max_varyings",
        "max_loop_iterations",
        "max_nested_loop_product",
        "max_discards",
        "warn_discard_on_mobile",
        "warn_screen_texture_on_mobile",
        "warn_depth_texture_on_mobile",
        "check_stencil",
        "check_hdr_output",
        "forbid_runtime_baked_branch",
        "forbid_duplicate_helpers",
        "require_uniforms",
        "require_global_uniforms",
        "validate_godot",
        "godot_bin",
        "strict",
      }

      def known_option_keys : Set(String)?
        KNOWN_OPTIONS
      end

      def known_budget_keys : Set(String)?
        KNOWN_BUDGETS
      end

      def name : String
        "prism.shader"
      end

      def version : String
        Prism::VERSION
      end

      def discover(pipeline : Manifest::PipelineEntry, ctx : Core::BuildContext) : Array(Core::WorkUnit)
        source_path = ctx.resolve_pipeline_source(pipeline)
        files = Helpers.collect_matching_files(source_path, DEFAULT_GLOBS, pipeline.match, pipeline.exclude)
        out_base = ctx.resolve_output(pipeline.output)

        files.map do |input_path|
          rel_path = File.file?(source_path) ? File.basename(input_path) : Helpers.relative_posix(input_path, source_path)
          unit_pipeline = pipeline.resolve_overrides_for(rel_path)
          rel_dir = File.dirname(rel_path)
          unit_out_dir = File.expand_path(rel_dir == "." ? out_base : File.join(out_base, rel_dir))
          out_path = File.expand_path(File.join(unit_out_dir, File.basename(input_path)))

          Core::WorkUnit.new(
            id: "#{pipeline.name}:#{rel_path}",
            pipeline: unit_pipeline,
            provider_name: name,
            inputs: [input_path],
            output_dir: unit_out_dir,
            expected_outputs: [out_path],
            depends_on_pipelines: unit_pipeline.depends_on.dup,
            meta: {"output_path" => out_path, "rel_path" => rel_path}
          )
        end
      rescue ex : Prism::Error
        raise ProviderError.new("prism.shader discover failed for '#{pipeline.name}': #{ex.message}")
      end

      def fingerprint(unit : Core::WorkUnit, ctx : Core::BuildContext) : String
        inc_dirs = resolve_include_paths(unit.pipeline, ctx)
        inc_hash = hash_include_directories(inc_dirs)
        "prism.shader|#{Helpers.canonical_yaml_signature(unit.pipeline.options)}|inc=#{inc_hash}"
      end

      def cook(unit : Core::WorkUnit, ctx : Core::BuildContext) : Core::CookOutcome
        started = Time.instant
        input_path = File.expand_path(unit.inputs.first)
        out_path = File.expand_path(unit.meta["output_path"])
        p = unit.pipeline

        inc_paths = resolve_include_paths(p, ctx)
        defines = parse_defines(p)
        specialize = parse_specialize_uniforms(p)
        minify = p.option_bool("minify") == true
        strip_opt = p.option_bool("strip_dead_helpers")

        in_place_passthrough = (input_path == out_path) &&
                               inc_paths.empty? &&
                               defines.empty? &&
                               specialize.empty? &&
                               !minify &&
                               strip_opt != true

        if in_place_passthrough
          Helpers.ensure_dir(File.dirname(out_path))
          artifact = Helpers.build_artifact(out_path, name, p.name, ctx, kind: "shader")
        else
          strip_dead = strip_opt.nil? ? true : strip_opt
          cook_opts = Prism::Shader::CookOptions.new(
            include_paths: inc_paths,
            defines: defines,
            specialize_uniforms: specialize,
            strip_dead_helpers: strip_dead,
            minify: minify
          )
          Prism::Shader::Cooker.cook_file(input_path, out_path, options: cook_opts)
          artifact = Helpers.build_artifact(out_path, name, p.name, ctx, kind: "shader")
        end

        elapsed = (Time.instant - started).total_milliseconds
        Core::CookOutcome.new(unit_id: unit.id, artifacts: [artifact], duration_ms: elapsed)
      rescue ex : Prism::Error
        raise ProviderError.new("prism.shader cook failed for '#{unit.id}': #{ex.message}")
      end

      def check(unit : Core::WorkUnit, ctx : Core::BuildContext) : Array(Core::Diagnostic)
        out_path = unit.meta["output_path"]
        target_path = File.file?(out_path) ? out_path : unit.inputs.first
        return [] of Core::Diagnostic unless File.file?(target_path)

        opts = self.class.build_check_options(unit.pipeline, ctx, include_duplicate_helpers: false)
        report = Prism::Shader::Checker.check_paths([target_path], opts, jobs: 1)

        report.issues.map do |issue|
          Core::Diagnostic.new(
            severity: Core::Severity.parse(issue.severity.label),
            provider: name,
            pipeline: unit.pipeline.name,
            path: issue.path,
            rule: issue.rule,
            message: issue.message
          )
        end
      rescue ex : Prism::Error
        raise ProviderError.new("prism.shader check failed for '#{unit.id}': #{ex.message}")
      end

      def inspect(unit : Core::WorkUnit, ctx : Core::BuildContext) : Array(Core::AssetRecord)
        return [] of Core::AssetRecord if unit.pipeline.staging?

        out_path = unit.meta["output_path"]
        return [] of Core::AssetRecord unless File.file?(out_path)

        m = Prism::Shader::Analyzer.analyze_file(out_path)
        ext = File.extname(out_path).downcase.lstrip('.')

        meta = {
          "shader_type"             => m.shader_type,
          "lines"                   => m.lines.to_s,
          "uniforms"                => m.uniforms.to_s,
          "instance_uniforms"       => m.instance_uniforms.to_s,
          "samplers"                => m.samplers.to_s,
          "sampler3d_count"         => m.sampler3d_count.to_s,
          "varyings"                => m.varyings.to_s,
          "loops"                   => m.loops.to_s,
          "max_loop_iterations"     => m.max_loop_iterations.to_s,
          "max_nested_loop_product" => m.max_nested_loop_product.to_s,
          "discards"                => m.discards.to_s,
          "uses_depth_texture"      => m.uses_depth_texture?.to_s,
          "uses_screen_texture"     => m.uses_screen_texture?.to_s,
          "uses_stencil"            => m.uses_stencil?.to_s,
          "uses_hdr_output_clamp"   => m.uses_hdr_output_clamp?.to_s,
        }
        meta["stencil_modes"] = m.stencil_modes.join(",") unless m.stencil_modes.empty?
        meta["use_baked_flags"] = m.use_baked_flags.join(",") unless m.use_baked_flags.empty?
        unless m.global_uniform_names.empty?
          meta["global_uniform_names"] = m.global_uniform_names.join(",")
          meta["global_uniforms"] = m.global_uniform_names.size.to_s
        end

        [
          Core::AssetRecord.new(
            path: out_path,
            logical_path: ctx.logical_path(out_path),
            provider: name,
            pipeline: unit.pipeline.name,
            category: "shader",
            disk_bytes: m.bytes,
            vram_bytes: 0_i64,
            format: ext.empty? ? "gdshader" : ext,
            meta: meta
          ),
        ]
      rescue ex : Prism::Error
        raise ProviderError.new("prism.shader inspect failed for '#{unit.id}': #{ex.message}")
      end

      def self.build_check_options(
        pipeline : Manifest::PipelineEntry,
        ctx : Core::BuildContext,
        include_duplicate_helpers : Bool = true,
      ) : Prism::Shader::CheckOptions
        target = ctx.manifest.target == "godot4" ? Luster::Target::Godot4 : nil
        profile = pipeline.budget_string("profile").try(&.strip.downcase)
        strict = ctx.strict? || (pipeline.budget_bool("strict") == true)

        opts = Prism::Shader::CheckOptions.new(
          target: target,
          profile: profile,
          max_instance_uniforms: pipeline.budget_int("max_instance_uniforms") || 16,
          warn_instance_uniforms: pipeline.budget_int("warn_instance_uniforms") || 12,
          max_uniforms: pipeline.budget_int("max_uniforms"),
          max_samplers: pipeline.budget_int("max_samplers"),
          max_sampler3d: pipeline.budget_int("max_sampler3d"),
          max_varyings: pipeline.budget_int("max_varyings"),
          max_loop_iterations: pipeline.budget_int("max_loop_iterations"),
          max_nested_loop_product: pipeline.budget_int("max_nested_loop_product"),
          max_discards: pipeline.budget_int("max_discards"),
          warn_discard_on_mobile: pipeline.budget_bool("warn_discard_on_mobile") == true || profile == "mobile",
          warn_screen_texture_on_mobile: pipeline.budget_bool("warn_screen_texture_on_mobile") == true || profile == "mobile",
          warn_depth_texture_on_mobile: pipeline.budget_bool("warn_depth_texture_on_mobile") == true || profile == "mobile",
          check_stencil: pipeline.budget_bool("check_stencil") != false,
          check_hdr_output: pipeline.budget_bool("check_hdr_output") == true || profile == "hdr",
          forbid_runtime_baked_branch: pipeline.budget_bool("forbid_runtime_baked_branch") == true,
          forbid_duplicate_helpers: include_duplicate_helpers && (pipeline.budget_bool("forbid_duplicate_helpers") == true),
          require_uniforms: pipeline.budget_string_array("require_uniforms") || [] of String,
          require_global_uniforms: pipeline.budget_string_array("require_global_uniforms") || [] of String,
          strict: strict
        )
        opts
      end

      private def resolve_include_paths(pipeline : Manifest::PipelineEntry, ctx : Core::BuildContext) : Array(String)
        dirs = pipeline.option_string_array("include_paths") || [] of String
        dirs.map do |dir|
          if dir.starts_with?("cache://")
            File.expand_path(ctx.resolve_output(dir))
          else
            cand_src = File.expand_path(dir, ctx.source_root)
            cand_res = File.expand_path(dir, ctx.res_root)
            Dir.exists?(cand_res) ? cand_res : (Dir.exists?(cand_src) ? cand_src : cand_res)
          end
        end
      end

      private def hash_include_directories(dirs : Array(String)) : String
        return "none" if dirs.empty?
        digest = Digest::SHA256.new
        files = [] of String
        dirs.each do |dir|
          next unless Dir.exists?(dir)
          Dir.glob(File.join(dir, "**", "*")).each do |file_path|
            next unless File.file?(file_path)
            next unless File.extname(file_path).downcase.in?(".gdshaderinc", ".glsl")
            files << File.expand_path(file_path)
          end
        end
        files.uniq!.sort!
        files.each do |file_path|
          digest.update(file_path)
          digest.update(Engine::CacheStore.hash_file(file_path))
        end
        digest.final.hexstring
      end

      private def parse_defines(pipeline : Manifest::PipelineEntry) : Hash(String, String)
        result = {} of String => String
        val = pipeline.options["defines"]?
        return result unless val

        raw = val.raw
        unless raw.is_a?(Hash)
          raise ConfigError.new("Pipeline '#{pipeline.name}' options.defines must be a mapping")
        end
        raw.each do |k, v|
          key = k.raw.to_s
          v_raw = v.raw
          raise ConfigError.new("Pipeline '#{pipeline.name}' options.defines.#{key} cannot be null") if v_raw.nil?
          result[key] = v_raw.to_s
        end
        result
      end

      private def parse_specialize_uniforms(pipeline : Manifest::PipelineEntry) : Hash(String, Bool)
        result = {} of String => Bool
        val = pipeline.options["specialize_uniforms"]?
        return result unless val

        raw = val.raw
        unless raw.is_a?(Hash)
          raise ConfigError.new("Pipeline '#{pipeline.name}' options.specialize_uniforms must be a mapping of uniform_name => boolean")
        end
        raw.each do |k, v|
          key = k.raw.to_s
          v_raw = v.raw
          unless v_raw.is_a?(Bool)
            raise ConfigError.new("Pipeline '#{pipeline.name}' options.specialize_uniforms.#{key} must be a boolean")
          end
          result[key] = v_raw
        end
        result
      end
    end
  end
end
