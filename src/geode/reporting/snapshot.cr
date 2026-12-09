require "json"
require "path"

module Geode
  module Reporting
    # Per-pipeline rollup inside an `InventorySnapshot`.
    struct PipelineSummary
      include JSON::Serializable

      getter pipeline : String
      getter provider : String
      getter asset_count : Int32
      getter disk_bytes : Int64
      getter vram_bytes : Int64
      getter triangles : Int64
      getter draw_calls : Int32
      getter audio_ram_bytes : Int64 = 0_i64
      getter audio_duration_sec : Float64 = 0.0
      @[JSON::Field(emit_null: false)]
      getter gzip_bytes : Int64? = nil
      getter extracted_texture_disk_bytes : Int64 = 0_i64
      getter extracted_texture_vram_bytes : Int64 = 0_i64
      getter estimated_pck_bytes : Int64 = 0_i64

      def initialize(
        @pipeline : String,
        @provider : String,
        @asset_count : Int32,
        @disk_bytes : Int64,
        @vram_bytes : Int64,
        @triangles : Int64,
        @draw_calls : Int32,
        @audio_ram_bytes : Int64 = 0_i64,
        @audio_duration_sec : Float64 = 0.0,
        @gzip_bytes : Int64? = nil,
        @extracted_texture_disk_bytes : Int64 = 0_i64,
        @extracted_texture_vram_bytes : Int64 = 0_i64,
        @estimated_pck_bytes : Int64 = 0_i64,
      )
      end
    end

    # Portable inventory snapshot written by `geode inspect --snapshot` and consumed by `geode diff`.
    struct InventorySnapshot
      include JSON::Serializable

      getter version : Int32
      getter profile : String?
      getter target : String
      getter vram_format : String
      getter generated_at : String
      getter total_assets : Int32
      getter total_disk_bytes : Int64
      getter total_vram_bytes : Int64
      getter total_triangles : Int64
      getter total_draw_calls : Int32
      getter total_audio_ram_bytes : Int64 = 0_i64
      getter total_audio_duration_sec : Float64 = 0.0
      @[JSON::Field(emit_null: false)]
      getter total_gzip_bytes : Int64? = nil
      getter extracted_texture_disk_bytes : Int64 = 0_i64
      getter extracted_texture_vram_bytes : Int64 = 0_i64
      getter estimated_pck_bytes : Int64 = 0_i64
      getter by_pipeline : Array(PipelineSummary)
      getter assets : Array(Core::AssetRecord)

      def initialize(
        @profile : String?,
        @target : String,
        @vram_format : String,
        @generated_at : String,
        @total_assets : Int32,
        @total_disk_bytes : Int64,
        @total_vram_bytes : Int64,
        @total_triangles : Int64,
        @total_draw_calls : Int32,
        @by_pipeline : Array(PipelineSummary),
        @assets : Array(Core::AssetRecord),
        @version : Int32 = 1,
        @total_audio_ram_bytes : Int64 = 0_i64,
        @total_audio_duration_sec : Float64 = 0.0,
        @total_gzip_bytes : Int64? = nil,
        @extracted_texture_disk_bytes : Int64 = 0_i64,
        @extracted_texture_vram_bytes : Int64 = 0_i64,
        @estimated_pck_bytes : Int64 = 0_i64,
      )
      end
    end

    # Reads, writes, and loads git-tracked `InventorySnapshot` JSON files.
    module Snapshot
      def self.save(snapshot : InventorySnapshot, path : String) : Nil
        expanded = File.expand_path(path)
        Providers::Helpers.ensure_dir(File.dirname(expanded))
        File.write(expanded, snapshot.to_pretty_json)
      end

      def self.load(path : String) : InventorySnapshot
        expanded = File.expand_path(path)
        raise ConfigError.new("Snapshot file not found: #{expanded}") unless File.file?(expanded)
        InventorySnapshot.from_json(File.read(expanded))
      rescue ex : JSON::ParseException | JSON::SerializableError
        raise ConfigError.new("Invalid snapshot JSON in '#{path}': #{ex.message}")
      end

      def self.load_from_git(git_ref : String, snapshot_path : String, repo_dir : String) : InventorySnapshot
        root_out = IO::Memory.new
        root_err = IO::Memory.new
        root_status = Process.run("git", ["-C", repo_dir, "rev-parse", "--show-toplevel"], output: root_out, error: root_err)
        unless root_status.success?
          detail = root_err.to_s.strip
          raise ConfigError.new("Failed to locate git repository at '#{repo_dir}': #{detail}")
        end

        git_root = File.realpath(root_out.to_s.strip)
        abs_snapshot = File.expand_path(snapshot_path, repo_dir)
        rel_path = Path[abs_snapshot].relative_to(git_root).to_s.gsub('\\', '/')

        if rel_path.starts_with?("..")
          # Fallback when snapshot_path uses symlinked parent (e.g. /var vs /private/var on macOS).
          parent_real = File.realpath(File.dirname(abs_snapshot))
          real_snapshot = File.join(parent_real, File.basename(abs_snapshot))
          rel_path = Path[real_snapshot].relative_to(git_root).to_s.gsub('\\', '/')
        end

        show_out = IO::Memory.new
        show_err = IO::Memory.new
        spec = "#{git_ref}:#{rel_path}"
        status = Process.run("git", ["-C", git_root, "show", spec], output: show_out, error: show_err)
        unless status.success?
          detail = show_err.to_s.strip
          raise ConfigError.new("Failed to read snapshot '#{spec}' from git: #{detail}")
        end

        InventorySnapshot.from_json(show_out.to_s)
      rescue ex : JSON::ParseException | JSON::SerializableError
        raise ConfigError.new("Invalid snapshot JSON at git ref '#{git_ref}': #{ex.message}")
      end
    end
  end
end
