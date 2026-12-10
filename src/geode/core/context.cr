require "path"

module Geode
  module Core
    # Output verbosity level for build and watch commands.
    enum Verbosity
      Quiet
      Normal
      Verbose
    end

    # Shared runtime execution context passed to planners, providers, and targets.
    class BuildContext
      getter manifest : Manifest::Config
      getter manifest_path : String
      getter base_dir : String
      getter source_root : String
      getter origin_res_root : String
      getter res_root : String
      getter cache_dir : String
      getter profile : String?
      getter only : Set(String)?
      getter jobs : Int32
      getter? force : Bool
      getter? dry_run : Bool
      getter? strict : Bool
      getter? keep_going : Bool
      getter? cow_staged : Bool
      getter verbosity : Verbosity
      getter cooked_shared_normals : Set(String)
      getter shared_normal_mutex : Mutex

      def initialize(
        @manifest : Manifest::Config,
        @manifest_path : String,
        @profile : String? = nil,
        @only : Set(String)? = nil,
        @jobs : Int32 = 4,
        @force : Bool = false,
        @dry_run : Bool = false,
        @strict : Bool = false,
        @keep_going : Bool = false,
        @verbosity : Verbosity = Verbosity::Normal,
        output_root : String? = nil,
        @cow_staged : Bool = false,
      )
        expanded_manifest = File.expand_path(@manifest_path)
        @manifest_path = expanded_manifest
        @base_dir = File.dirname(expanded_manifest)
        @source_root = File.expand_path(@manifest.source_root, @base_dir)
        @origin_res_root = File.expand_path(@manifest.res_root, @base_dir)
        @res_root = output_root ? File.expand_path(output_root) : @origin_res_root
        @cache_dir = File.expand_path(@manifest.cache_dir, @base_dir)
        @cooked_shared_normals = Set(String).new
        @shared_normal_mutex = Mutex.new
      end

      def staged_output? : Bool
        @res_root != @origin_res_root
      end

      # Resolves a pipeline `source` path relative to `source_root` (`origin_res_root` for `res://`, `cache_dir` for `cache://`).
      def resolve_source(path : String) : String
        return File.expand_path(path.lchop("res://"), @origin_res_root) if path.starts_with?("res://")
        return File.expand_path(path.lchop("cache://"), @cache_dir) if path.starts_with?("cache://")
        File.expand_path(path, @source_root)
      end

      # Resolves a pipeline `source` path, falling back to `res_root` when the pipeline
      # depends on upstream waves and consumes cooked artifacts generated under `res_root`.
      def resolve_pipeline_source(pipeline : Manifest::PipelineEntry) : String
        if pipeline.source.starts_with?("res://")
          if !pipeline.depends_on.empty? && staged_output?
            staged_cand = File.expand_path(pipeline.source.lchop("res://"), @res_root)
            return staged_cand if File.exists?(staged_cand)
          end
          return resolve_source(pipeline.source)
        end
        if pipeline.source.starts_with?("cache://")
          return resolve_source(pipeline.source)
        end

        src_cand = resolve_source(pipeline.source)
        return src_cand if File.exists?(src_cand)

        unless pipeline.depends_on.empty?
          out_cand = resolve_output(pipeline.source)
          return out_cand if File.exists?(out_cand)
        end

        src_cand
      end

      # Resolves a pipeline `output` path relative to `res_root` (or `cache_dir` when prefixed with `cache://`).
      def resolve_output(path : String) : String
        return File.expand_path(path.lchop("cache://"), @cache_dir) if path.starts_with?("cache://")
        File.expand_path(path, @res_root)
      end

      # Maps an absolute filesystem path to a target-logical path (e.g. `res://...` for Godot 4).
      def logical_path(abs_path : String) : String
        expanded = File.expand_path(abs_path)
        rel = Path[expanded].relative_to(@res_root).to_s.gsub('\\', '/')
        return expanded if rel.starts_with?("..") || Path[rel].absolute?

        clean_rel = rel == "." ? "" : rel
        if @manifest.target == "godot4"
          "res://#{clean_rel}"
        else
          clean_rel
        end
      end
    end
  end
end
