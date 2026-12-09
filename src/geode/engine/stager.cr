require "file_utils"
require "json"

module Geode
  module Engine
    # Result returned by `Stager.stage_cow`.
    struct StageResult
      include JSON::Serializable

      getter output_root : String
      getter entries_cloned : Int32
      getter? used_cow : Bool

      def initialize(
        @output_root : String,
        @entries_cloned : Int32 = 0,
        @used_cow : Bool = false,
      )
      end
    end

    # Stages an isolated copy of `origin_res_root` into `output_root` using APFS/Btrfs/XFS CoW clones when available.
    module Stager
      SKIP_DIRS = Set{".git", ".geode-cache", "builds", "node_modules", ".shards"}

      def self.stage_cow(origin_res_root : String, output_root : String) : StageResult
        origin_abs = File.expand_path(origin_res_root)
        out_abs = File.expand_path(output_root)

        unless Dir.exists?(origin_abs)
          raise ConfigError.new("Cannot stage CoW output: res_root does not exist: #{origin_abs}")
        end
        if origin_abs == out_abs
          raise ConfigError.new("Cannot stage CoW output: --output-root (#{out_abs}) matches res_root")
        end
        if File.exists?(out_abs)
          unless File.directory?(out_abs)
            raise ConfigError.new("Cannot stage CoW output: --output-root exists and is not a directory: #{out_abs}")
          end
          unless Dir.empty?(out_abs)
            raise ConfigError.new("Cannot stage CoW output: --output-root directory is not empty: #{out_abs}")
          end
        end

        FileUtils.mkdir_p(out_abs)
        origin_real = File.realpath(origin_abs)
        out_real = File.realpath(out_abs)

        entries_cloned, used_cow = clone_tree(origin_real, out_real, out_real)

        StageResult.new(
          output_root: out_abs,
          entries_cloned: entries_cloned,
          used_cow: used_cow
        )
      end

      private def self.clone_tree(src_dir : String, dst_dir : String, target_root : String) : {Int32, Bool}
        cloned = 0
        cow_ok = true

        Dir.children(src_dir).sort!.each do |entry|
          next if SKIP_DIRS.includes?(entry)
          src_path = File.join(src_dir, entry)
          dst_path = File.join(dst_dir, entry)

          next if src_path == target_root

          if File.directory?(src_path) && !File.symlink?(src_path) && ancestor_of?(src_path, target_root)
            FileUtils.mkdir_p(dst_path)
            sub_cloned, sub_cow = clone_tree(src_path, dst_path, target_root)
            cloned += sub_cloned
            cow_ok = cow_ok && sub_cow
          else
            used_cow = clone_entry(src_path, dst_path)
            cloned += 1
            cow_ok = cow_ok && used_cow
          end
        end

        {cloned, cow_ok}
      end

      private def self.ancestor_of?(dir_path : String, target_path : String) : Bool
        target_path.starts_with?(dir_path + File::SEPARATOR)
      end

      private def self.clone_entry(src : String, dst : String) : Bool
        {% if flag?(:darwin) %}
          err_io = IO::Memory.new
          status = Process.run("cp", ["-cR", src, dst], error: err_io)
          return true if status.success?

          # Fall back to standard recursive copy on non-APFS or cross-volume targets.
          FileUtils.rm_rf(dst) if File.exists?(dst) || File.symlink?(dst)
          fallback_err = IO::Memory.new
          fb_status = Process.run("cp", ["-R", src, dst], error: fallback_err)
          unless fb_status.success?
            detail = fallback_err.to_s.strip
            raise ConfigError.new("Failed to stage '#{src}' to '#{dst}': #{detail}")
          end
          false
        {% elsif flag?(:linux) %}
          err_io = IO::Memory.new
          status = Process.run("cp", ["--reflink=auto", "-a", src, dst], error: err_io)
          unless status.success?
            detail = err_io.to_s.strip
            raise ConfigError.new("Failed to stage '#{src}' to '#{dst}': #{detail}")
          end
          true
        {% else %}
          FileUtils.cp_r(src, dst)
          false
        {% end %}
      end
    end
  end
end
