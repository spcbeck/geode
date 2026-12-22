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
      getter path_filters : Array(String)?
      getter path_filter : PathFilter?
      getter jobs : Int32
      getter? force : Bool
      getter? dry_run : Bool
      getter? strict : Bool
      getter? keep_going : Bool
      getter? cow_staged : Bool
      getter verbosity : Verbosity
      getter cooked_shared_normals : Set(String)
      getter shared_normal_mutex : Sync::Mutex

      def initialize(
        @manifest : Manifest::Config,
        @manifest_path : String,
        @profile : String? = nil,
        @only : Set(String)? = nil,
        @jobs : Int32 = Geode.default_jobs,
        @force : Bool = false,
        @dry_run : Bool = false,
        @strict : Bool = false,
        @keep_going : Bool = false,
        @verbosity : Verbosity = Verbosity::Normal,
        output_root : String? = nil,
        @cow_staged : Bool = false,
        path_filters : Array(String)? = nil,
      )
        expanded_manifest = File.expand_path(@manifest_path)
        @manifest_path = expanded_manifest
        @base_dir = File.dirname(expanded_manifest)
        @source_root = File.expand_path(@manifest.source_root, @base_dir)
        @origin_res_root = File.expand_path(@manifest.res_root, @base_dir)
        @res_root = output_root ? File.expand_path(output_root) : @origin_res_root
        @cache_dir = File.expand_path(@manifest.cache_dir, @base_dir)
        cleaned_filters = path_filters.try { |list| list.map(&.strip).reject(&.empty?) }
        if cleaned_filters && !cleaned_filters.empty?
          @path_filters = cleaned_filters
          @path_filter = PathFilter.new(
            cleaned_filters,
            base_dir: @base_dir,
            source_root: @source_root,
            res_root: @res_root,
            origin_res_root: @origin_res_root
          )
        else
          @path_filters = nil
          @path_filter = nil
        end
        @cooked_shared_normals = Set(String).new
        @shared_normal_mutex = Sync::Mutex.new
        @image_info_cache = Hash(String, {Int128, Int64, Luster::ImageInfo}).new
        @audio_info_cache = Hash(String, {Int128, Int64, Chime::AudioInfo}).new
        @inspection_mutex = Sync::Mutex.new
        @unit_jobs = Hash(String, Int32).new
        @unit_jobs_mutex = Sync::Mutex.new
      end

      def with_decode_limits(&)
        dl = @manifest.decode_limits
        if dl && (dl.max_pixels || dl.max_decoded_mb)
          limits = Luster::DecodeLimits.from_mb(
            max_pixels: dl.max_pixels,
            max_decoded_mb: dl.max_decoded_mb
          )
          Luster.with_decode_limits(limits) do
            yield
          end
        else
          yield
        end
      end

      def inspect_image(path : String) : Luster::ImageInfo
        expanded = File.expand_path(path)
        if st = File.info?(expanded)
          mtime_ns = st.modification_time.to_unix_ns
          fsize = st.size
          @inspection_mutex.synchronize do
            if entry = @image_info_cache[expanded]?
              return entry[2] if entry[0] == mtime_ns && entry[1] == fsize
            end
          end
          info = Luster.inspect_file(expanded)
          @inspection_mutex.synchronize { @image_info_cache[expanded] = {mtime_ns, fsize, info} }
          return info
        end
        Luster.inspect_file(path)
      end

      def inspect_audio(path : String) : Chime::AudioInfo
        expanded = File.expand_path(path)
        if st = File.info?(expanded)
          mtime_ns = st.modification_time.to_unix_ns
          fsize = st.size
          @inspection_mutex.synchronize do
            if entry = @audio_info_cache[expanded]?
              return entry[2] if entry[0] == mtime_ns && entry[1] == fsize
            end
          end
          info = Chime.inspect_file(expanded)
          @inspection_mutex.synchronize { @audio_info_cache[expanded] = {mtime_ns, fsize, info} }
          return info
        end
        Chime.inspect_file(path)
      end

      def set_unit_jobs(unit_id : String, inner_jobs : Int32) : Nil
        @unit_jobs_mutex.synchronize do
          @unit_jobs[unit_id] = inner_jobs.clamp(1, Math.max(1, @jobs))
        end
      end

      def unit_jobs(unit : WorkUnit) : Int32
        @unit_jobs_mutex.synchronize do
          (@unit_jobs[unit.id]? || 1).clamp(1, Math.max(1, @jobs))
        end
      end

      def staged_output? : Bool
        @res_root != @origin_res_root
      end

      def path_scoped? : Bool
        !@path_filter.nil?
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

        if !pipeline.depends_on.empty? && staged_output?
          out_cand = resolve_output(pipeline.source)
          return out_cand if File.exists?(out_cand)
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
        if Path[path].absolute? && staged_output?
          rel = Path[File.expand_path(path)].relative_to(@origin_res_root).to_s.gsub('\\', '/')
          if !rel.starts_with?("..") && !Path[rel].absolute?
            return (rel.empty? || rel == ".") ? @res_root : File.expand_path(rel, @res_root)
          end
        end
        File.expand_path(path, @res_root)
      end

      # Maps an absolute filesystem path to a target-logical path (`cache://...`, `res://...`, or relative path).
      def logical_path(abs_path : String) : String
        expanded = File.expand_path(abs_path)
        rel_cache = Path[expanded].relative_to(@cache_dir).to_s.gsub('\\', '/')
        if !rel_cache.starts_with?("..") && !Path[rel_cache].absolute? && !rel_cache.empty? && rel_cache != "."
          return "cache://#{rel_cache}"
        end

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
