require "path"

module Geode
  module Core
    # Scopes discovery, execution, inspection, and checking to explicit paths or glob patterns.
    class PathFilter
      private struct Entry
        getter raw : String
        getter? is_glob : Bool
        getter resolved_paths : Array(String)
        getter glob_patterns : Array(String)

        def initialize(
          @raw : String,
          @is_glob : Bool,
          @resolved_paths : Array(String),
          @glob_patterns : Array(String),
        )
        end
      end

      getter raw_patterns : Array(String)

      @entries : Array(Entry)
      @base_dir : String
      @source_root : String
      @res_root : String
      @origin_res_root : String?

      def initialize(
        raw_patterns : Array(String),
        @base_dir : String,
        @source_root : String,
        @res_root : String,
        @origin_res_root : String? = nil,
      )
        @raw_patterns = raw_patterns.map(&.strip).reject(&.empty?).uniq!
        @entries = @raw_patterns.map { |raw| build_entry(raw) }
      end

      def empty? : Bool
        @entries.empty?
      end

      # Raises `ConfigError` if any non-glob literal path does not exist on disk.
      def validate_literal_paths! : Nil
        @entries.each do |entry|
          next if entry.is_glob?
          unless entry.resolved_paths.any? { |path| File.exists?(path) }
            raise ConfigError.new("Scoped path not found: #{entry.raw}")
          end
        end
      end

      # True when every filter entry is a non-glob literal path resolving to an existing regular file.
      def all_literal_files? : Bool
        return false if @entries.empty?
        @entries.all? do |entry|
          !entry.is_glob? && entry.resolved_paths.any? { |path| File.file?(path) }
        end
      end

      # Returns existing literal files that reside under `dir` when `all_literal_files?` is true.
      def literal_files_under(dir : String) : Array(String)
        exp_dir = File.expand_path(dir)
        prefix = exp_dir.rstrip('/') + "/"
        found = Set(String).new
        @entries.each do |entry|
          next if entry.is_glob?
          entry.resolved_paths.each do |cand|
            exp = File.expand_path(cand)
            next unless File.file?(exp)
            if exp == exp_dir || exp.starts_with?(prefix)
              found << exp
            end
          end
        end
        found.to_a.sort!
      end

      # True when every literal file in the filter lives under `dir`.
      def all_literal_files_under?(dir : String) : Bool
        return false unless all_literal_files?
        exp_dir = File.expand_path(dir)
        prefix = exp_dir.rstrip('/') + "/"
        @entries.all? do |entry|
          entry.resolved_paths.any? do |cand|
            exp = File.expand_path(cand)
            File.file?(exp) && (exp == exp_dir || exp.starts_with?(prefix))
          end
        end
      end

      # If every filter entry is a non-glob directory under `dir`, returns those subdirectories.
      def literal_subdirs_under(dir : String) : Array(String)?
        return if @entries.empty?
        exp_dir = File.expand_path(dir)
        prefix = exp_dir.rstrip('/') + "/"
        dirs = Set(String).new
        @entries.each do |entry|
          return if entry.is_glob?
          matched = false
          entry.resolved_paths.each do |cand|
            exp = File.expand_path(cand)
            if Dir.exists?(exp) && (exp == exp_dir || exp.starts_with?(prefix))
              dirs << exp
              matched = true
            end
          end
          return unless matched
        end
        dirs.empty? ? nil : dirs.to_a.sort!
      end

      # Fast-skip check: returns false when all filters are literal paths and none overlap `pipeline`'s source or output.
      def pipeline_might_match?(pipeline : Manifest::PipelineEntry, ctx : BuildContext) : Bool
        return true if @entries.empty?
        return true if @entries.any?(&.is_glob?)

        src_dir = File.expand_path(ctx.resolve_pipeline_source(pipeline))
        out_dir = File.expand_path(ctx.resolve_output(pipeline.output))

        extra_roots = [src_dir, out_dir]
        if pipeline.provider == "cmd"
          if explicit_inputs = pipeline.option_string_array("inputs") || pipeline.inputs
            explicit_inputs.each do |inp|
              next if glob_string?(inp)
              if inp.starts_with?("res://")
                extra_roots << File.expand_path(inp.lchop("res://"), ctx.res_root)
              elsif inp.starts_with?("cache://")
                extra_roots << File.expand_path(inp.lchop("cache://"), ctx.cache_dir)
              else
                extra_roots << File.expand_path(inp, ctx.base_dir)
                extra_roots << File.expand_path(inp, ctx.source_root)
              end
            end
          end
          if explicit_outputs = pipeline.option_string_array("outputs") || pipeline.outputs
            explicit_outputs.each do |outp|
              next if glob_string?(outp)
              extra_roots << File.expand_path(ctx.resolve_output(outp))
            end
          end
        end

        @entries.any? do |entry|
          entry.resolved_paths.any? do |target|
            extra_roots.any? { |root| paths_overlap?(target, root) }
          end
        end
      end

      def matches_path?(
        abs_path : String,
        ctx : BuildContext,
        extra_rel : String? = nil,
      ) : Bool
        return true if @entries.empty?
        expanded = File.expand_path(abs_path)
        candidates = path_candidates(expanded, ctx, extra_rel)

        @entries.any? do |entry|
          if !entry.is_glob?
            entry.resolved_paths.any? do |target|
              expanded == target ||
                (Dir.exists?(target) && expanded.starts_with?(target.rstrip('/') + "/")) ||
                (File.directory?(expanded) && target.starts_with?(expanded.rstrip('/') + "/"))
            end
          else
            entry.glob_patterns.any? do |pat|
              candidates.any? { |cand| Units.glob_match?(pat, cand) }
            end
          end
        end
      end

      def matches_unit?(unit : WorkUnit, ctx : BuildContext) : Bool
        return true if @entries.empty?

        rel_hint = unit.meta["rel_path"]? || unit.meta["set_name"]?
        return true if unit.inputs.any? { |inp| matches_path?(inp, ctx, extra_rel: rel_hint) }
        return true if unit.expected_outputs.any? { |outp| matches_path?(outp, ctx, extra_rel: rel_hint) }
        if out_meta = unit.meta["output_path"]?
          return true if matches_path?(out_meta, ctx, extra_rel: rel_hint)
        end

        extra_tokens = [] of String
        extra_tokens << unit.id
        if rp = unit.meta["rel_path"]?
          extra_tokens << rp
        end
        if sn = unit.meta["set_name"]?
          extra_tokens << sn
        end

        @entries.any? do |entry|
          entry.glob_patterns.any? do |pat|
            extra_tokens.any? { |tok| Units.glob_match?(pat, tok) }
          end
        end
      end

      def matches_asset_record?(rec : AssetRecord, ctx : BuildContext) : Bool
        return true if @entries.empty?
        lpath = rec.logical_path
        extra = lpath.starts_with?("res://") ? lpath.lchop("res://") : lpath
        return true if matches_path?(rec.path, ctx, extra_rel: extra)

        @entries.any? do |entry|
          if !entry.is_glob?
            cand_lpath = normalize_rel(entry.raw.starts_with?("res://") ? entry.raw.lchop("res://") : entry.raw)
            extra == cand_lpath || lpath == entry.raw || extra.starts_with?(cand_lpath.rstrip('/') + "/")
          else
            entry.glob_patterns.any? do |pat|
              Units.glob_match?(pat, lpath) || Units.glob_match?(pat, extra)
            end
          end
        end
      end

      private def build_entry(raw : String) : Entry
        is_glob = glob_string?(raw)
        resolved = [] of String
        globs = [] of String

        stripped = raw.lchop("./")
        globs << stripped
        globs << stripped.lchop("res://") if stripped.starts_with?("res://")
        globs << "res://#{stripped.lchop('/')}" unless stripped.starts_with?("res://")

        if is_glob
          if !Path[stripped].absolute? && !stripped.starts_with?("res://")
            # Also match paths relative to source_root / res_root when user passes e.g. "raw/heroes/*" or "game/assets/*"
            src_rel = normalize_rel(Path[File.expand_path(@source_root)].relative_to(@base_dir).to_s.gsub('\\', '/'))
            if !src_rel.empty? && src_rel != "." && !src_rel.starts_with?("..") && stripped.starts_with?("#{src_rel}/")
              globs << stripped.lchop("#{src_rel}/")
            end
            res_rel = normalize_rel(Path[File.expand_path(@res_root)].relative_to(@base_dir).to_s.gsub('\\', '/'))
            if !res_rel.empty? && res_rel != "." && !res_rel.starts_with?("..") && stripped.starts_with?("#{res_rel}/")
              globs << stripped.lchop("#{res_rel}/")
            end
          end
          return Entry.new(raw, true, resolved, globs.uniq!)
        end

        if raw.starts_with?("res://")
          rel = raw.lchop("res://")
          resolved << File.expand_path(rel, @res_root)
          if orig = @origin_res_root
            orig_cand = File.expand_path(rel, orig)
            resolved << orig_cand unless resolved.includes?(orig_cand)
          end
        else
          candidates = [
            File.expand_path(raw),
            File.expand_path(raw, @base_dir),
            File.expand_path(raw, @source_root),
            File.expand_path(raw, @res_root),
          ]
          existing = candidates.select { |cand| File.exists?(cand) }.uniq!
          resolved = existing.empty? ? candidates.uniq! : existing
        end

        Entry.new(raw, false, resolved, globs.uniq!)
      end

      private def path_candidates(expanded : String, ctx : BuildContext, extra_rel : String?) : Array(String)
        cands = [expanded]
        lpath = ctx.logical_path(expanded)
        cands << lpath
        cands << lpath.lchop("res://") if lpath.starts_with?("res://")

        {ctx.source_root, ctx.res_root, ctx.base_dir}.each do |root|
          rel = Path[expanded].relative_to(File.expand_path(root)).to_s.gsub('\\', '/')
          next if rel.starts_with?("..") || Path[rel].absolute?
          cands << (rel == "." ? "" : rel)
        end

        if extra = extra_rel
          cands << extra unless extra.empty?
        end
        cands.uniq!
        cands
      end

      private def glob_string?(str : String) : Bool
        str.includes?('*') || str.includes?('?')
      end

      private def normalize_rel(rel : String) : String
        rel.gsub('\\', '/').lchop("./")
      end

      private def paths_overlap?(a : String, b : String) : Bool
        ea = File.expand_path(a)
        eb = File.expand_path(b)
        ea == eb ||
          ea.starts_with?(eb.rstrip('/') + "/") ||
          eb.starts_with?(ea.rstrip('/') + "/")
      end
    end
  end
end
