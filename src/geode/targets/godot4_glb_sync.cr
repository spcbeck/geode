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
      getter leftovers_removed : Int32

      def initialize(
        @glbs_scanned : Int32 = 0,
        @fresh : Int32 = 0,
        @stale : Int32 = 0,
        @synced : Int32 = 0,
        @missing_extracted : Int32 = 0,
        @stale_paths : Array(String) = [] of String,
        @synced_paths : Array(String) = [] of String,
        @cross_ext_leftovers : Array(String) = [] of String,
        @leftovers_removed : Int32 = 0,
      )
      end
    end

    # Audits and refreshes Godot-extracted `<glb_stem>_<img_name>.<ext>` sibling textures
    # against embedded GLB2 image bufferViews and data URIs.
    module Godot4GlbSync
      IMAGE_EXTS = {".png", ".webp", ".jpg", ".jpeg", ".ktx2"}
      LOD_REGEX  = /_lod\d+\.glb\z/i

      def self.sync(root : String, fix : Bool = false, dry_run : Bool = false, prune_leftovers : Bool = false) : GlbTextureSyncReport
        return GlbTextureSyncReport.new unless Dir.exists?(root)

        glbs_scanned = 0
        fresh = 0
        stale = 0
        synced = 0
        missing_extracted = 0
        stale_paths = [] of String
        synced_paths = [] of String
        cross_ext_leftovers = [] of String
        leftovers_removed = 0

        collect_glb_files(root).each do |glb_path|
          doc = begin
            Facet::Document.load(glb_path, strict: false)
          rescue Facet::ParseError | Facet::IOError
            next
          end

          images = doc.root.images
          next if images.nil? || images.empty?

          glbs_scanned += 1
          stem = File.basename(glb_path, File.extname(glb_path))
          parent = File.dirname(glb_path)
          glb_mtime = File.info(glb_path).modification_time

          images.each_with_index do |image, idx|
            # Skip external file URIs (they aren't embedded payloads)
            if (uri = image.uri) && !Facet::Document.data_uri?(uri) && image.buffer_view.nil?
              next
            end

            emb_bytes = doc.image_bytes(idx)
            next if emb_bytes.nil? || emb_bytes.empty?

            raw_name = image.name
            img_name = sanitize_image_name(raw_name, idx)
            mime = image.mime_type || Facet::ImageInfo.inspect(emb_bytes).mime_type
            ext = Facet::ImageInfo.extension_for_mime(mime)
            next if ext == ".bin"

            target = resolve_target_path(parent, stem, img_name, ext)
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
              next if equivalent_extensions?(other_ext, ext)
              other_cand = File.join(parent, "#{stem}_#{img_name}#{other_ext}")
              next unless File.file?(other_cand)
              if File.info(other_cand).modification_time < glb_mtime - 1.second
                if fix && !dry_run && prune_leftovers
                  File.delete?(other_cand)
                  File.delete?("#{other_cand}.import")
                  leftovers_removed += 1
                else
                  cross_ext_leftovers << other_cand
                end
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
          cross_ext_leftovers: cross_ext_leftovers,
          leftovers_removed: leftovers_removed
        )
      end

      private def self.sanitize_image_name(raw_name : String?, idx : Int32) : String
        return "image_#{idx}" if raw_name.nil? || raw_name.empty?
        sanitized = raw_name.gsub('\\', '_').gsub('/', '_').gsub("..", "_")
        base_ext = File.extname(sanitized).downcase
        if IMAGE_EXTS.includes?(base_ext)
          sanitized = sanitized[0...(sanitized.size - base_ext.size)]
        end
        sanitized.empty? ? "image_#{idx}" : sanitized
      end

      private def self.resolve_target_path(parent : String, stem : String, img_name : String, ext : String) : String
        primary = File.join(parent, "#{stem}_#{img_name}#{ext}")
        return primary if File.file?(primary) || ext != ".jpg"
        alt = File.join(parent, "#{stem}_#{img_name}.jpeg")
        File.file?(alt) ? alt : primary
      end

      private def self.equivalent_extensions?(ext_a : String, ext_b : String) : Bool
        return true if ext_a == ext_b
        (ext_a == ".jpg" && ext_b == ".jpeg") || (ext_a == ".jpeg" && ext_b == ".jpg")
      end

      private def self.collect_glb_files(root : String) : Array(String)
        files = [] of String
        walk_glb_files(root, files)
        files.sort!
        files
      end

      private def self.walk_glb_files(dir : String, out_files : Array(String)) : Nil
        Dir.children(dir).sort!.each do |entry|
          next if Godot4::SKIP_DIRS.includes?(entry)
          full = File.join(dir, entry)
          if File.directory?(full)
            walk_glb_files(full, out_files)
          elsif File.file?(full) && File.extname(entry).downcase == ".glb" && !LOD_REGEX.matches?(entry)
            out_files << full
          end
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
