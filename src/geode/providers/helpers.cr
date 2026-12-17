require "compress/gzip"
require "file_utils"
require "json"
require "path"
require "yaml"

module Geode
  module Providers
    # Shared file-matching, template expansion, hook execution, and fingerprint helpers for providers.
    module Helpers
      SKIP_DIRS = Set{".git", ".godot", ".geode-cache", "node_modules", ".shards"}
      @@dir_mutex = Sync::Mutex.new

      # Thread-safe directory creation under parallel execution.
      def self.ensure_dir(path : String) : Nil
        return if path.empty? || path == "." || Dir.exists?(path)
        @@dir_mutex.synchronize do
          return if Dir.exists?(path)
          begin
            FileUtils.mkdir_p(path)
          rescue File::AlreadyExistsError
            raise ProviderError.new("Path exists and is not a directory: #{path}") unless Dir.exists?(path)
          end
        end
      end

      # Recursively collects files matching `match_globs` (or `default_globs`) and not matching `exclude_globs`.
      def self.collect_matching_files(
        source_path : String,
        default_globs : Array(String),
        match_globs : Array(String)? = nil,
        exclude_globs : Array(String)? = nil,
        path_filter : Core::PathFilter? = nil,
      ) : Array(String)
        expanded = File.expand_path(source_path)
        unless File.exists?(expanded)
          raise ProviderError.new("Source path does not exist: #{expanded}")
        end

        effective_match = (match_globs && !match_globs.empty?) ? match_globs : default_globs
        effective_exclude = exclude_globs || [] of String

        if File.file?(expanded)
          rel = File.basename(expanded)
          return matches_filters?(rel, effective_match, effective_exclude) ? [expanded] : [] of String
        end

        if pf = path_filter
          if pf.all_literal_files_under?(expanded)
            direct = pf.literal_files_under(expanded).select do |file_path|
              rel = relative_posix(file_path, expanded)
              matches_filters?(rel, effective_match, effective_exclude)
            end
            return direct.sort!
          end

          if subdirs = pf.literal_subdirs_under(expanded)
            results = [] of String
            subdirs.each do |sub|
              walk_files(sub, expanded, results, effective_match, effective_exclude)
            end
            return results.uniq!.sort!
          end
        end

        results = [] of String
        walk_files(expanded, expanded, results, effective_match, effective_exclude)
        results.sort!
        results
      end

      def self.filter_files_by_globs(
        files : Array(String),
        base_dir : String,
        default_globs : Array(String),
        match_globs : Array(String)? = nil,
        exclude_globs : Array(String)? = nil,
      ) : Array(String)
        effective_match = (match_globs && !match_globs.empty?) ? match_globs : default_globs
        effective_exclude = exclude_globs || [] of String
        files.select do |file_path|
          rel = relative_posix(file_path, base_dir)
          matches_filters?(rel, effective_match, effective_exclude)
        end
      end

      def self.relative_posix(path : String, root : String) : String
        rel = Path[File.expand_path(path)].relative_to(File.expand_path(root)).to_s.gsub('\\', '/')
        rel == "." ? "" : rel
      end

      def self.build_artifact(
        path : String,
        provider : String,
        pipeline : String,
        ctx : Core::BuildContext,
        kind : String = "asset",
      ) : Core::Artifact
        expanded = File.expand_path(path)
        Core::Artifact.new(
          path: expanded,
          logical_path: ctx.logical_path(expanded),
          provider: provider,
          pipeline: pipeline,
          sha256: Engine::CacheStore.hash_file(expanded),
          byte_size: File.size(expanded).to_i64,
          kind: kind
        )
      end

      private class CountingIO < IO
        getter bytes_written : Int64 = 0_i64

        def read(slice : Bytes) : Int32
          0
        end

        def write(slice : Bytes) : Nil
          @bytes_written += slice.size.to_i64
        end
      end

      def self.gzip_file_size(path : String) : Int64
        counter = CountingIO.new
        File.open(path, "rb") do |file|
          Compress::Gzip::Writer.open(counter) do |gzip_io|
            IO.copy(file, gzip_io)
          end
        end
        counter.bytes_written
      end

      def self.canonical_yaml_signature(hash : Hash(String, YAML::Any)) : String
        JSON.build do |json|
          write_sorted_yaml_map(json, hash)
        end
      end

      def self.hook_vars(unit : Core::WorkUnit, ctx : Core::BuildContext) : Hash(String, String)
        first_input = unit.inputs.first? || ""
        input_dir = first_input.empty? ? ctx.resolve_source(unit.pipeline.source) : File.dirname(first_input)
        ext = first_input.empty? ? "" : File.extname(first_input)
        stem = first_input.empty? ? unit.pipeline.name : File.basename(first_input, ext)
        out_path = unit.meta["output_path"]? || unit.expected_outputs.first? || unit.output_dir

        {
          "input"       => first_input,
          "input_dir"   => input_dir,
          "stem"        => stem,
          "ext"         => ext,
          "output"      => out_path,
          "output_dir"  => unit.output_dir,
          "source_root" => ctx.source_root,
          "res_root"    => ctx.res_root,
          "profile"     => ctx.profile || "",
        }
      end

      def self.expand_template(template : String, vars : Hash(String, String)) : String
        result = template
        vars.each do |key, val|
          result = result.gsub("{#{key}}", val)
        end
        result
      end

      # Expands `{var}` placeholders safely for `sh -c` execution according to surrounding quote context.
      def self.expand_shell_template(
        template : String,
        vars : Hash(String, String),
        raw_list_vars : Hash(String, Array(String))? = nil,
      ) : String
        String.build(template.bytesize + 32) do |io|
          quote = :none
          escaped = false
          i = 0

          while i < template.size
            ch = template[i]

            if escaped
              io << ch
              escaped = false
              i += 1
              next
            end

            if ch == '\\' && quote != :single
              io << ch
              escaped = true
              i += 1
              next
            end

            if ch == '\'' && quote != :double
              quote = quote == :single ? :none : :single
              io << ch
              i += 1
              next
            end

            if ch == '"' && quote != :single
              quote = quote == :double ? :none : :double
              io << ch
              i += 1
              next
            end

            if ch == '{'
              close_idx = template.index('}', i + 1)
              if close_idx
                key = template[(i + 1)...close_idx]
                if list = raw_list_vars.try(&.[key]?)
                  if quote == :none
                    io << list.map { |item| Process.quote_posix(item) }.join(" ")
                  else
                    io << quote_shell_var(list.join(" "), quote)
                  end
                  i = close_idx + 1
                  next
                elsif val = vars[key]?
                  io << quote_shell_var(val, quote)
                  i = close_idx + 1
                  next
                end
              end
            end

            io << ch
            i += 1
          end
        end
      end

      private def self.quote_shell_var(val : String, quote : Symbol) : String
        case quote
        when :single
          val.gsub("'", "'\\''")
        when :double
          val
            .gsub("\\", "\\\\")
            .gsub("\"", "\\\"")
            .gsub("$", "\\$")
            .gsub("`", "\\`")
        else
          Process.quote_posix(val)
        end
      end

      def self.run_shell_hooks(hooks : Array(String), vars : Hash(String, String), label : String) : Nil
        hooks.each_with_index do |hook, idx|
          cmd = expand_shell_template(hook, vars)
          stdout_io = IO::Memory.new
          stderr_io = IO::Memory.new
          status = Process.run("sh", ["-c", cmd], output: stdout_io, error: stderr_io)
          unless status.success?
            err_msg = stderr_io.to_s.strip
            detail = err_msg.empty? ? "exit code #{status.exit_code}" : err_msg
            raise ProviderError.new("#{label} ##{idx + 1} failed (#{cmd}): #{detail}")
          end
        end
      end

      private def self.walk_files(
        dir : String,
        root : String,
        out_files : Array(String),
        match_globs : Array(String),
        exclude_globs : Array(String),
      ) : Nil
        Dir.children(dir).sort!.each do |entry|
          next if SKIP_DIRS.includes?(entry)
          full = File.join(dir, entry)
          next if File.symlink?(full)
          if File.directory?(full)
            walk_files(full, root, out_files, match_globs, exclude_globs)
          elsif File.file?(full)
            rel = relative_posix(full, root)
            out_files << full if matches_filters?(rel, match_globs, exclude_globs)
          end
        end
      end

      private def self.matches_filters?(
        rel_path : String,
        match_globs : Array(String),
        exclude_globs : Array(String),
      ) : Bool
        return false if exclude_globs.any? { |pat| Core::Units.glob_match?(pat, rel_path) }
        match_globs.any? { |pat| Core::Units.glob_match?(pat, rel_path) }
      end

      private def self.write_sorted_yaml_map(json : JSON::Builder, hash : Hash(String, YAML::Any)) : Nil
        json.object do
          hash.keys.sort!.each do |key|
            json.field(key) do
              write_yaml_any(json, hash[key])
            end
          end
        end
      end

      private def self.write_yaml_any(json : JSON::Builder, any : YAML::Any) : Nil
        case raw = any.raw
        when Nil
          json.null
        when Bool
          json.bool(raw)
        when Int64
          json.number(raw)
        when Float64
          json.number(raw)
        when String
          json.string(raw)
        when Time
          json.string(raw.to_rfc3339)
        when Array
          json.array do
            raw.each { |item| write_yaml_any(json, item) }
          end
        when Hash
          json.object do
            pairs = raw.map { |k, v| {k.raw.to_s, v} }.sort_by!(&.[0])
            pairs.each do |key, val|
              json.field(key) { write_yaml_any(json, val) }
            end
          end
        else
          json.string(raw.to_s)
        end
      end
    end
  end
end
