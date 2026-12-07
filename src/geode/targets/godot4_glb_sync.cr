require "digest/sha256"
require "facet"
require "json"
require "random/secure"

module Geode
  module Targets
    # Summary returned by `Godot4GlbSync.sync`.
    struct GlbTextureSyncReport
      include JSON::Serializable

      getter glbs_scanned : Int32
      getter fresh : Int32
      getter stale : Int32
      getter synced : Int32
      getter missing_extracted : Int32
      getter stale_paths : Array(String)
      getter synced_paths : Array(String)
      getter cross_ext_leftovers : Array(String)

      def initialize(
        @glbs_scanned : Int32 = 0,
        @fresh : Int32 = 0,
        @stale : Int32 = 0,
        @synced : Int32 = 0,
        @missing_extracted : Int32 = 0,
        @stale_paths : Array(String) = [] of String,
        @synced_paths : Array(String) = [] of String,
        @cross_ext_leftovers : Array(String) = [] of String,
      )
      end
    end

    # Audits and refreshes Godot-extracted `<glb_stem>_<img_name>.<ext>` sibling textures
    # against embedded GLB2 image bufferViews.
    module Godot4GlbSync
      IMAGE_EXTS = {".png", ".webp", ".jpg"}
      LOD_REGEX  = /_lod\d+\.glb\z/i

      def self.sync(root : String, fix : Bool = false, dry_run : Bool = false) : GlbTextureSyncReport
        return GlbTextureSyncReport.new unless Dir.exists?(root)

        glbs_scanned = 0
        fresh = 0
        stale = 0
        synced = 0
        missing_extracted = 0
        stale_paths = [] of String
        synced_paths = [] of String
        cross_ext_leftovers = [] of String

        collect_glb_files(root).each do |glb_path|
          raw_bytes = File.open(glb_path, "rb", &.getb_to_end)
          container = begin
            Facet::GLB::Reader.read(raw_bytes)
          rescue Facet::ParseError
            next
          end

          bin_bytes = container.bin_bytes
          next if bin_bytes.nil? || bin_bytes.empty?

          gltf = begin
            JSON.parse(String.new(container.json_bytes).rstrip("\0 "))
          rescue JSON::ParseException
            next
          end

          images = gltf["images"]?.try(&.as_a?)
          buffer_views = gltf["bufferViews"]?.try(&.as_a?)
          next if images.nil? || images.empty? || buffer_views.nil?

          glbs_scanned += 1
          stem = File.basename(glb_path, File.extname(glb_path))
          parent = File.dirname(glb_path)
          glb_mtime = File.info(glb_path).modification_time

          images.each_with_index do |img, idx|
            bv_idx = img["bufferView"]?.try(&.as_i?)
            next unless bv_idx && bv_idx >= 0 && bv_idx < buffer_views.size

            bv = buffer_views[bv_idx]
            off = bv["byteOffset"]?.try(&.as_i64?) || 0_i64
            len = bv["byteLength"]?.try(&.as_i64?)
            next unless len
            next if off < 0 || len < 0 || off + len > bin_bytes.size.to_i64

            emb_bytes = bin_bytes[off.to_i, len.to_i]
            raw_name = img["name"]?.try(&.as_s?)
            img_name = (raw_name && !raw_name.empty?) ? raw_name : "image_#{idx}"
            ext = extension_for_mime(img["mimeType"]?.try(&.as_s?))

            target = File.join(parent, "#{stem}_#{img_name}#{ext}")
            if File.file?(target)
              disk_bytes = File.open(target, "rb", &.getb_to_end)
              if Digest::SHA256.hexdigest(emb_bytes) != Digest::SHA256.hexdigest(disk_bytes)
                stale += 1
                stale_paths << target
                if fix && !dry_run
                  write_atomic(target, emb_bytes)
                  synced += 1
                  synced_paths << target
                end
              else
                fresh += 1
              end
            else
              missing_extracted += 1
            end

            IMAGE_EXTS.each do |other_ext|
              next if other_ext == ext
              other_cand = File.join(parent, "#{stem}_#{img_name}#{other_ext}")
              next unless File.file?(other_cand)
              if File.info(other_cand).modification_time < glb_mtime - 1.second
                cross_ext_leftovers << other_cand
              end
            end
          end
        end

        GlbTextureSyncReport.new(
          glbs_scanned: glbs_scanned,
          fresh: fresh,
          stale: stale,
          synced: synced,
          missing_extracted: missing_extracted,
          stale_paths: stale_paths,
          synced_paths: synced_paths,
          cross_ext_leftovers: cross_ext_leftovers
        )
      end

      private def self.collect_glb_files(root : String) : Array(String)
        files = [] of String
        walk_glb_files(root, files)
        files.sort!
        files
      end

      private def self.walk_glb_files(dir : String, out_files : Array(String)) : Nil
        Dir.children(dir).sort!.each do |entry|
          next if entry.starts_with?('.') || Godot4::SKIP_DIRS.includes?(entry)
          full = File.join(dir, entry)
          next if File.symlink?(full)
          if File.directory?(full)
            walk_glb_files(full, out_files)
          elsif File.file?(full) && File.extname(entry).downcase == ".glb" && !LOD_REGEX.matches?(entry)
            out_files << full
          end
        end
      end

      private def self.extension_for_mime(mime_type : String?) : String
        mime = (mime_type || "image/png").downcase
        if mime.includes?("webp")
          ".webp"
        elsif mime.includes?("jpeg") || mime.includes?("jpg")
          ".jpg"
        else
          ".png"
        end
      end

      private def self.write_atomic(target : String, bytes : Bytes) : Nil
        parent = File.dirname(target)
        tmp = File.join(parent, ".#{File.basename(target)}.#{Random::Secure.hex(6)}.tmp")
        begin
          File.open(tmp, "wb", &.write(bytes))
          File.rename(tmp, target)
        rescue ex
          File.delete(tmp) if File.file?(tmp)
          raise ex
        end
      end
    end
  end
end
