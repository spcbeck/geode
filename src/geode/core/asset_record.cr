require "json"

module Geode
  module Core
    # Normalized inspection telemetry for a cooked asset across all domains.
    struct AssetRecord
      include JSON::Serializable

      getter path : String
      getter logical_path : String
      getter provider : String
      getter pipeline : String
      getter category : String
      getter disk_bytes : Int64
      getter vram_bytes : Int64
      getter triangles : Int64?
      getter draw_calls : Int32?
      getter width : Int32?
      getter height : Int32?
      getter mip_levels : Int32?
      getter format : String?
      getter audio_ram_bytes : Int64? = nil
      getter duration_sec : Float64? = nil
      @[JSON::Field(emit_null: false)]
      getter gzip_bytes : Int64? = nil
      @[JSON::Field(emit_null: false)]
      getter pck_estimate_bytes : Int64? = nil
      getter meta : Hash(String, String)

      def initialize(
        @path : String,
        @logical_path : String,
        @provider : String,
        @pipeline : String,
        @category : String,
        @disk_bytes : Int64,
        @vram_bytes : Int64 = 0_i64,
        @triangles : Int64? = nil,
        @draw_calls : Int32? = nil,
        @width : Int32? = nil,
        @height : Int32? = nil,
        @mip_levels : Int32? = nil,
        @format : String? = nil,
        @meta : Hash(String, String) = {} of String => String,
        @audio_ram_bytes : Int64? = nil,
        @duration_sec : Float64? = nil,
        @gzip_bytes : Int64? = nil,
        @pck_estimate_bytes : Int64? = nil,
      )
      end

      def with_gzip_bytes(bytes : Int64) : AssetRecord
        AssetRecord.new(
          path: @path,
          logical_path: @logical_path,
          provider: @provider,
          pipeline: @pipeline,
          category: @category,
          disk_bytes: @disk_bytes,
          vram_bytes: @vram_bytes,
          triangles: @triangles,
          draw_calls: @draw_calls,
          width: @width,
          height: @height,
          mip_levels: @mip_levels,
          format: @format,
          meta: @meta,
          audio_ram_bytes: @audio_ram_bytes,
          duration_sec: @duration_sec,
          gzip_bytes: bytes,
          pck_estimate_bytes: @pck_estimate_bytes
        )
      end

      def with_pck_estimate_bytes(bytes : Int64) : AssetRecord
        AssetRecord.new(
          path: @path,
          logical_path: @logical_path,
          provider: @provider,
          pipeline: @pipeline,
          category: @category,
          disk_bytes: @disk_bytes,
          vram_bytes: @vram_bytes,
          triangles: @triangles,
          draw_calls: @draw_calls,
          width: @width,
          height: @height,
          mip_levels: @mip_levels,
          format: @format,
          meta: @meta,
          audio_ram_bytes: @audio_ram_bytes,
          duration_sec: @duration_sec,
          gzip_bytes: @gzip_bytes,
          pck_estimate_bytes: bytes
        )
      end
    end
  end
end
