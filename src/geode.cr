require "yaml"
require "json"
require "option_parser"
require "facet"
require "luster"
require "chime"
require "strata"
require "prism"
require "crystalline"

require "./geode/errors"
require "./geode/core/units"
require "./geode/core/path_filter"
require "./geode/core/diagnostic"
require "./geode/core/artifact"
require "./geode/core/asset_record"
require "./geode/manifest/schema"
require "./geode/core/work_unit"
require "./geode/core/context"
require "./geode/manifest/profile_merger"
require "./geode/manifest/template_resolver"
require "./geode/manifest/legacy_imports"
require "./geode/manifest/loader"
require "./geode/manifest/initializer"
require "./geode/providers/base"
require "./geode/providers/registry"
require "./geode/targets/base"
require "./geode/targets/generic"
require "./geode/targets/godot4_glb_sync"
require "./geode/targets/godot4"
require "./geode/targets/unreal5_sync"
require "./geode/targets/unreal5"
require "./geode/targets/web"
require "./geode/targets/registry"
require "./geode/engine/cache"
require "./geode/providers/helpers"
require "./geode/providers/facet_3d"
require "./geode/providers/luster_helpers"
require "./geode/providers/luster_pbr"
require "./geode/providers/luster_sky"
require "./geode/providers/luster_transform"
require "./geode/providers/luster_volume"
require "./geode/providers/chime_audio"
require "./geode/providers/chime_randomizer"
require "./geode/providers/chime_interactive"
require "./geode/providers/strata_helpers"
require "./geode/providers/strata_sprite"
require "./geode/providers/strata_atlas"
require "./geode/providers/strata_tileset"
require "./geode/providers/strata_svg"
require "./geode/providers/prism_bake"
require "./geode/providers/prism_atmo"
require "./geode/providers/prism_vol"
require "./geode/providers/prism_lut"
require "./geode/providers/prism_ibl"
require "./geode/providers/prism_shader"
require "./geode/providers/crystalline_geo"
require "./geode/providers/exec_cli"
require "./geode/providers/cmd"
require "./geode/engine/planner"
require "./geode/engine/parallel"
require "./geode/engine/executor"
require "./geode/engine/stager"
require "./geode/engine/watcher"
require "./geode/reporting/snapshot"
require "./geode/reporting/inspector"
require "./geode/reporting/unused_auditor"
require "./geode/reporting/checker"
require "./geode/reporting/diff"
require "./geode/reporting/visual_diff"
require "./geode/reporting/formatters"
require "./geode/reporting/doctor"
require "./geode/cli_completions"
require "./geode/cli"

module Facet
  lib LibCppNative
    fun zstd_compress = ZSTD_compress(dst : Void*, dst_capacity : LibC::SizeT, src : Void*, src_size : LibC::SizeT, compression_level : LibC::Int) : LibC::SizeT
    fun zstd_compress_bound = ZSTD_compressBound(src_size : LibC::SizeT) : LibC::SizeT
    fun zstd_decompress = ZSTD_decompress(dst : Void*, dst_capacity : LibC::SizeT, src : Void*, compressed_size : LibC::SizeT) : LibC::SizeT
    fun zstd_is_error = ZSTD_isError(code : LibC::SizeT) : LibC::UInt
    fun zstd_get_error_name = ZSTD_getErrorName(code : LibC::SizeT) : LibC::Char*
  end
end

# Unified Crystal asset pipeline orchestrator for `facet`, `crystalline`, `luster`, `chime`, `strata`, `prism`, and `exec` tools.
module Geode
  VERSION = "0.13.0"

  # Returns the default parallel worker count derived from host CPU cores.
  def self.default_jobs : Int32
    Math.max(1, System.cpu_count.to_i32)
  end

  # Loads, composes, and validates a `geode.yml` manifest.
  def self.load_manifest(path : String = "geode.yml", profile : String? = nil) : Manifest::Config
    Manifest::Loader.load(path, profile: profile)
  end

  # Returns the default `Providers::Registry` populated with all built-in providers.
  def self.default_registry : Providers::Registry
    registry = Providers::Registry.new
    registry.register(Providers::Facet3D.new)
    registry.register(Providers::CrystallineGeo.new)
    registry.register(Providers::LusterPBR.new)
    registry.register(Providers::LusterSky.new)
    registry.register(Providers::LusterTransform.new)
    registry.register(Providers::LusterVolume.new)
    registry.register(Providers::ChimeAudio.new)
    registry.register(Providers::ChimeRandomizer.new)
    registry.register(Providers::ChimeInteractive.new)
    registry.register(Providers::StrataSprite.new)
    registry.register(Providers::StrataAtlas.new)
    registry.register(Providers::StrataTileSet.new)
    registry.register(Providers::StrataSVG.new)
    registry.register(Providers::PrismBake.new)
    registry.register(Providers::PrismAtmo.new)
    registry.register(Providers::PrismVol.new)
    registry.register(Providers::PrismLut.new)
    registry.register(Providers::PrismIbl.new)
    registry.register(Providers::PrismShader.new)
    registry.register(Providers::ExecCLI.new)
    registry.register(Providers::Cmd.new)
    registry
  end

  # Wires `Facet::NativeImage` C/libwebp fast paths into `Luster` codecs in-process.
  def self.register_native_codecs! : Nil
    Luster::Codec.native_rgba8_decoder = ->(bytes : Bytes) do
      if dec = Facet::NativeImage.decode_rgba(bytes)
        {dec.pixels, dec.width, dec.height}
      end
    end

    if Facet::NativeImage.has_libwebp?
      Luster::Codec::WebP.native_encoder = ->(rgba : Bytes, w : Int32, h : Int32, quality : Int32, lossless : Bool) do
        Facet::NativeImage.encode_webp(
          Facet::NativeImage::DecodedRGBA.new(rgba, w, h),
          quality: quality,
          lossless: lossless
        )
      end

      Luster::Codec::WebP.native_decoder = ->(bytes : Bytes) do
        if dec = Facet::NativeImage.decode_rgba(bytes)
          {dec.pixels, dec.width, dec.height}
        end
      end
    end

    if Facet::BasisU.available?
      Luster::Codec::BasisU.in_process_ldr_encoder = ->(image : Luster::Image, mode : Luster::Ktx2Mode, is_data : Bool, _is_normal : Bool, quality : Int32, gen_mips : Bool, rdo : Bool) do
        rgba = Bytes.new(Luster::Codec::Binary.checked_byte_size(image.width, image.height, 4))
        Luster::Codec::Binary.encode_rgba8(image, rgba, !is_data)
        decoded = Facet::NativeImage::DecodedRGBA.new(rgba, image.width, image.height)
        Facet::BasisU.encode_ktx2(
          decoded,
          mode: mode.label,
          is_data: is_data,
          quality: quality,
          gen_mips: gen_mips,
          rdo: rdo,
          threads: 4
        )
      end

      Luster::Codec::BasisU.in_process_ldr_mips_encoder = ->(mips : Array(Luster::Image), mode : Luster::Ktx2Mode, is_data : Bool, _is_normal : Bool, quality : Int32, rdo : Bool) do
        decoded_mips = mips.map do |image|
          rgba = Bytes.new(Luster::Codec::Binary.checked_byte_size(image.width, image.height, 4))
          Luster::Codec::Binary.encode_rgba8(image, rgba, !is_data)
          Facet::NativeImage::DecodedRGBA.new(rgba, image.width, image.height)
        end
        Facet::BasisU.encode_ktx2_mips(
          decoded_mips,
          mode: mode.label,
          is_data: is_data,
          quality: quality,
          rdo: rdo,
          threads: 4
        )
      end

      Luster::Codec::BlockEncoder.in_process_block_encoder = ->(mip_levels : Array(Array(Luster::Image)), pixel_format : Luster::GPUPixelFormat, quality : Int32) do
        block_format = case pixel_format
                       when Luster::GPUPixelFormat::BC7Unorm       then "bc7"
                       when Luster::GPUPixelFormat::BC7SRGB        then "bc7_srgb"
                       when Luster::GPUPixelFormat::ETC2RGB8Unorm  then "etc2_rgb8"
                       when Luster::GPUPixelFormat::ETC2RGB8SRGB   then "etc2_rgb8_srgb"
                       when Luster::GPUPixelFormat::ETC2RGBA8Unorm then "etc2_rgba8"
                       when Luster::GPUPixelFormat::ETC2RGBA8SRGB  then "etc2_rgba8_srgb"
                       else
                         raise Luster::ValidationError.new("Unsupported block-compressed pixel format '#{pixel_format.label}'")
                       end
        is_srgb = pixel_format.srgb?
        decoded_levels = mip_levels.map do |faces|
          faces.map do |face|
            rgba = Bytes.new(Luster::Codec::Binary.checked_byte_size(face.width, face.height, 4))
            Luster::Codec::Binary.encode_rgba8(face, rgba, is_srgb)
            Facet::NativeImage::DecodedRGBA.new(rgba, face.width, face.height)
          end
        end
        Facet::BasisU.encode_blocks(
          decoded_levels,
          format: block_format,
          quality: quality,
          threads: 4
        )
      end

      Luster::Codec::BasisU.in_process_hdr_encoder = ->(mip_levels : Array(Array(Luster::Image)), mode : Luster::Ktx2Mode, quality : Int32, gen_mips : Bool) do
        hdr_mips = mip_levels.map do |faces|
          faces.map do |face|
            Facet::BasisU::HdrImage.new(face.width, face.height, face.pixels)
          end
        end
        Facet::BasisU.encode_ktx2_hdr(
          hdr_mips,
          mode: mode.label,
          quality: quality,
          gen_mips: gen_mips,
          threads: 4
        )
      end

      Luster::Codec::KTX2.in_process_zstd_compressor = ->(data : Bytes, level : Int32) do
        bound = Facet::LibCppNative.zstd_compress_bound(LibC::SizeT.new(data.size))
        if Facet::LibCppNative.zstd_is_error(bound) != 0 || bound > Int32::MAX.to_u64
          raise Luster::Error.new("zstd compression failed: invalid compress bound for #{data.size} bytes")
        end
        out_buf = Bytes.new(bound.to_i32)
        src_ptr = data.empty? ? Pointer(Void).null : data.to_unsafe.as(Void*)
        dst_ptr = out_buf.empty? ? Pointer(Void).null : out_buf.to_unsafe.as(Void*)
        written = Facet::LibCppNative.zstd_compress(dst_ptr, bound, src_ptr, LibC::SizeT.new(data.size), LibC::Int.new(level))
        if Facet::LibCppNative.zstd_is_error(written) != 0
          err_name = String.new(Facet::LibCppNative.zstd_get_error_name(written))
          raise Luster::Error.new("zstd compression failed: #{err_name}")
        end
        out_buf[0, written.to_i32]
      end

      Luster::Codec::KTX2.in_process_zstd_decompressor = ->(compressed : Bytes, expected_size : Int32) do
        if expected_size < 0
          raise Luster::FormatError.new("Invalid KTX2 zstd expected size #{expected_size}")
        end
        out_buf = Bytes.new(expected_size)
        src_ptr = compressed.empty? ? Pointer(Void).null : compressed.to_unsafe.as(Void*)
        dst_ptr = out_buf.empty? ? Pointer(Void).null : out_buf.to_unsafe.as(Void*)
        decoded = Facet::LibCppNative.zstd_decompress(dst_ptr, LibC::SizeT.new(expected_size), src_ptr, LibC::SizeT.new(compressed.size))
        if Facet::LibCppNative.zstd_is_error(decoded) != 0
          err_name = String.new(Facet::LibCppNative.zstd_get_error_name(decoded))
          raise Luster::FormatError.new("Failed to decompress KTX2 zstd payload: #{err_name}")
        end
        if decoded.to_i64 != expected_size.to_i64
          raise Luster::FormatError.new("KTX2 zstd decompression yielded #{decoded} bytes (expected #{expected_size})")
        end
        out_buf
      end
    end
  end
end

Geode.register_native_codecs!
