require "digest/sha256"
require "facet"
require "file_utils"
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
      getter cache_hits : Int32 = 0
      getter cache_misses : Int32 = 0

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
        @cache_hits : Int32 = 0,
        @cache_misses : Int32 = 0,
      )
      end
    end

    # Cached embedded-image metadata for a single GLB file.
    struct CachedGlbImage
      include JSON::Serializable

      getter image_index : Int32
      getter img_name : String
      getter ext : String
      getter sha256 : String

      def initialize(
        @image_index : Int32,
        @img_name : String,
        @ext : String,
        @sha256 : String,
      )
      end
    end

    # Cached metadata entry keyed by expanded GLB path.
    struct GlbCacheEntry
      include JSON::Serializable

      getter mtime_ms : Int64
      getter size : Int64
      getter content_hash : String
      getter images : Array(CachedGlbImage)

      def initialize(
        @mtime_ms : Int64,
        @size : Int64,
        @content_hash : String,
        @images : Array(CachedGlbImage),
      )
      end
    end

    # Cached `(mtime_ms, size, sha256)` stamp for an extracted sibling texture on disk.
    struct CachedFileStamp
      include JSON::Serializable

      getter mtime_ms : Int64
      getter size : Int64
      getter sha256 : String

      def initialize(
        @mtime_ms : Int64,
        @size : Int64,
        @sha256 : String,
      )
      end
    end

    # Persistent cache persisted at `<cache_dir>/glb_sync_cache.json`.
    class GlbSyncCacheFile
      include JSON::Serializable

      property version : Int32 = 1
      property glbs : Hash(String, GlbCacheEntry) = {} of String => GlbCacheEntry
      property extracted : Hash(String, CachedFileStamp) = {} of String => CachedFileStamp

      def initialize(
        @version : Int32 = 1,
        @glbs : Hash(String, GlbCacheEntry) = {} of String => GlbCacheEntry,
        @extracted : Hash(String, CachedFileStamp) = {} of String => CachedFileStamp,
      )
      end
    end

    # Audits and refreshes Godot-extracted `<glb_stem>_<img_name>.<ext>` sibling textures
    # against embedded GLB2 image bufferViews and data URIs.
    module Godot4GlbSync
      IMAGE_EXTS          = {".png", ".webp", ".jpg", ".jpeg", ".ktx2"}
      LOD_REGEX           = /_lod\d+\.glb\z/i
      LOD_PREFIX_REGEX    = /\Alod\d+_/i
      RES_IMAGE_REF_REGEX = /"res:\/\/([^"]+\.(?:png|webp|jpg|jpeg|ktx2))"/i
      STAT_CACHE_GRACE    = 2.seconds

      private struct PerGlbResult
        getter glb_path : String
        getter glbs_scanned : Int32
        getter fresh : Int32
        getter stale : Int32
        getter synced : Int32
        getter missing_extracted : Int32
        getter stale_paths : Array(String)
        getter synced_paths : Array(String)
        getter cross_ext_leftovers : Array(String)
        getter leftovers_removed : Int32
        getter? cache_hit : Bool
        getter updated_glb_entry : GlbCacheEntry?
        getter updated_extracted : Hash(String, CachedFileStamp)

        def initialize(
          @glb_path : String,
          @glbs_scanned : Int32 = 0,
          @fresh : Int32 = 0,
          @stale : Int32 = 0,
          @synced : Int32 = 0,
          @missing_extracted : Int32 = 0,
          @stale_paths : Array(String) = [] of String,
          @synced_paths : Array(String) = [] of String,
          @cross_ext_leftovers : Array(String) = [] of String,
          @leftovers_removed : Int32 = 0,
          @cache_hit : Bool = false,
          @updated_glb_entry : GlbCacheEntry? = nil,
          @updated_extracted : Hash(String, CachedFileStamp) = {} of String => CachedFileStamp,
        )
        end
      end

      def self.sync(
        root : String,
        fix : Bool = false,
        dry_run : Bool = false,
        prune_leftovers : Bool = false,
        paths : Array(String)? = nil,
        jobs : Int32 = 4,
        cache_dir : String? = nil,
      ) : GlbTextureSyncReport
        return GlbTextureSyncReport.new if paths.nil? && !Dir.exists?(root)

        glb_files = if scoped = paths
                      collect_scoped_glb_files(scoped)
                    else
                      collect_glb_files(root)
                    end
        return GlbTextureSyncReport.new if glb_files.empty?

        cache = cache_dir ? load_cache(cache_dir) : GlbSyncCacheFile.new

        per_glb = Engine::Parallel.map(glb_files, jobs) do |glb_path|
          process_glb_file(
            glb_path: glb_path,
            cached_entry: cache.glbs[glb_path]?,
            cached_extracted: cache.extracted,
            fix: fix,
            dry_run: dry_run,
            prune_leftovers: prune_leftovers
          )
        end

        glbs_scanned = 0
        fresh = 0
        stale = 0
        synced = 0
        missing_extracted = 0
        stale_paths = [] of String
        synced_paths = [] of String
        cross_ext_leftovers = [] of String
        leftovers_removed = 0
        cache_hits = 0
        cache_misses = 0
        cache_dirty = false

        per_glb.each do |res|
          glbs_scanned += res.glbs_scanned
          fresh += res.fresh
          stale += res.stale
          synced += res.synced
          missing_extracted += res.missing_extracted
          stale_paths.concat(res.stale_paths)
          synced_paths.concat(res.synced_paths)
          cross_ext_leftovers.concat(res.cross_ext_leftovers)
          leftovers_removed += res.leftovers_removed
          if res.cache_hit?
            cache_hits += 1
          else
            cache_misses += 1
          end

          if entry = res.updated_glb_entry
            if cache.glbs[res.glb_path]? != entry
              cache.glbs[res.glb_path] = entry
              cache_dirty = true
            end
          end
          res.updated_extracted.each do |ext_path, stamp|
            if cache.extracted[ext_path]? != stamp
              cache.extracted[ext_path] = stamp
              cache_dirty = true
            end
          end
        end

        if cache_dir && cache_dirty
          save_cache(cache_dir, cache)
        end

        stale_paths.sort!
        synced_paths.sort!
        cross_ext_leftovers.sort!

        GlbTextureSyncReport.new(
          glbs_scanned: glbs_scanned,
          fresh: fresh,
          stale: stale,
          synced: synced,
          missing_extracted: missing_extracted,
          stale_paths: stale_paths,
          synced_paths: synced_paths,
          cross_ext_leftovers: cross_ext_leftovers,
          leftovers_removed: leftovers_removed,
          cache_hits: cache_hits,
          cache_misses: cache_misses
        )
      end

      # Discovers Godot-extracted sibling images (`<stem>_*.<ext>`) next to `glb_path`.
      def self.discover_extracted_siblings(glb_path : String, res_root : String? = nil) : Array(String)
        expanded = File.expand_path(glb_path)
        return [] of String unless File.file?(expanded)

        parent = File.dirname(expanded)
        stem = File.basename(expanded, File.extname(expanded))
        is_lod = LOD_REGEX.matches?(expanded)
        found = Set(String).new

        import_path = "#{expanded}.import"
        if File.file?(import_path)
          File.read(import_path).scan(RES_IMAGE_REF_REGEX) do |match|
            rel = match[1]
            cand = if rr = res_root
                     File.expand_path(rel, rr)
                   else
                     File.expand_path(File.join(parent, File.basename(rel)))
                   end
            found << cand if File.file?(cand)
          end
        end

        prefix = "#{stem}_"
        if Dir.exists?(parent)
          Dir.children(parent).sort!.each do |entry|
            next unless entry.starts_with?(prefix)
            ext = File.extname(entry).downcase
            next unless IMAGE_EXTS.includes?(ext)
            suffix = entry.lchop(prefix)
            next if !is_lod && LOD_PREFIX_REGEX.matches?(suffix)
            full = File.expand_path(File.join(parent, entry))
            found << full if File.file?(full)
          end
        end

        found.to_a.sort!
      end

      private def self.process_glb_file(
        glb_path : String,
        cached_entry : GlbCacheEntry?,
        cached_extracted : Hash(String, CachedFileStamp),
        fix : Bool,
        dry_run : Bool,
        prune_leftovers : Bool,
      ) : PerGlbResult
        glb_info = File.info?(glb_path)
        return PerGlbResult.new(glb_path: glb_path) unless glb_info && glb_info.file?

        glb_mtime = glb_info.modification_time
        glb_mtime_ms = glb_mtime.to_unix_ms
        glb_size = glb_info.size.to_i64

        doc : Facet::Document? = nil
        cached_images : Array(CachedGlbImage)? = nil
        updated_glb_entry : GlbCacheEntry? = nil
        cache_hit = false

        if ce = cached_entry
          if ce.mtime_ms == glb_mtime_ms && ce.size == glb_size && (Time.utc - glb_mtime) >= STAT_CACHE_GRACE
            cached_images = ce.images
            cache_hit = true
          else
            content_hash = hash_file_sha256(glb_path)
            if ce.content_hash == content_hash
              cached_images = ce.images
              cache_hit = true
              updated_glb_entry = GlbCacheEntry.new(
                mtime_ms: glb_mtime_ms,
                size: glb_size,
                content_hash: content_hash,
                images: ce.images
              )
            end
          end
        end

        if cached_images.nil?
          loaded_doc = begin
            Facet::Document.load(glb_path, strict: false)
          rescue Facet::ParseError | Facet::IOError
            return PerGlbResult.new(glb_path: glb_path)
          end
          doc = loaded_doc

          built = [] of CachedGlbImage
          if images = loaded_doc.root.images
            images.each_with_index do |image, idx|
              if (uri = image.uri) && !Facet::Document.data_uri?(uri) && image.buffer_view.nil?
                next
              end
              emb_bytes = loaded_doc.image_bytes(idx)
              next if emb_bytes.nil? || emb_bytes.empty?

              img_name = sanitize_image_name(image.name, idx)
              mime = image.mime_type || Facet::ImageInfo.inspect(emb_bytes).mime_type
              ext = Facet::ImageInfo.extension_for_mime(mime)
              next if ext == ".bin"

              built << CachedGlbImage.new(
                image_index: idx,
                img_name: img_name,
                ext: ext,
                sha256: Digest::SHA256.hexdigest(emb_bytes)
              )
            end
          end

          cached_images = built
          content_hash = hash_file_sha256(glb_path)
          updated_glb_entry = GlbCacheEntry.new(
            mtime_ms: glb_mtime_ms,
            size: glb_size,
            content_hash: content_hash,
            images: built
          )
        end

        return PerGlbResult.new(
          glb_path: glb_path,
          cache_hit: cache_hit,
          updated_glb_entry: updated_glb_entry
        ) if cached_images.empty?

        stem = File.basename(glb_path, File.extname(glb_path))
        parent = File.dirname(glb_path)

        fresh = 0
        stale = 0
        synced = 0
        missing_extracted = 0
        stale_paths = [] of String
        synced_paths = [] of String
        cross_ext_leftovers = [] of String
        leftovers_removed = 0
        updated_extracted = {} of String => CachedFileStamp

        cached_images.each do |cimg|
          target = resolve_target_path(parent, stem, cimg.img_name, cimg.ext)
          if File.file?(target)
            disk_sha, new_stamp = read_or_cached_sha256(target, cached_extracted[target]?)
            updated_extracted[target] = new_stamp if new_stamp

            if disk_sha != cimg.sha256
              stale += 1
              stale_paths << target
              if fix && !dry_run
                doc ||= Facet::Document.load(glb_path, strict: false)
                if emb_bytes = doc.image_bytes(cimg.image_index)
                  write_atomic(target, emb_bytes)
                  synced += 1
                  synced_paths << target
                  if tinfo = File.info?(target)
                    updated_extracted[target] = CachedFileStamp.new(
                      mtime_ms: tinfo.modification_time.to_unix_ms,
                      size: tinfo.size.to_i64,
                      sha256: cimg.sha256
                    )
                  end
                end
              end
            else
              fresh += 1
            end
          else
            missing_extracted += 1
          end

          IMAGE_EXTS.each do |other_ext|
            next if equivalent_extensions?(other_ext, cimg.ext)
            other_cand = File.join(parent, "#{stem}_#{cimg.img_name}#{other_ext}")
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

        PerGlbResult.new(
          glb_path: glb_path,
          glbs_scanned: 1,
          fresh: fresh,
          stale: stale,
          synced: synced,
          missing_extracted: missing_extracted,
          stale_paths: stale_paths,
          synced_paths: synced_paths,
          cross_ext_leftovers: cross_ext_leftovers,
          leftovers_removed: leftovers_removed,
          cache_hit: cache_hit,
          updated_glb_entry: updated_glb_entry,
          updated_extracted: updated_extracted
        )
      end

      private def self.read_or_cached_sha256(path : String, cached : CachedFileStamp?) : {String, CachedFileStamp?}
        info = File.info(path)
        mtime_ms = info.modification_time.to_unix_ms
        size = info.size.to_i64

        if c = cached
          if c.mtime_ms == mtime_ms && c.size == size && (Time.utc - info.modification_time) >= STAT_CACHE_GRACE
            return {c.sha256, nil}
          end
        end

        sha = hash_file_sha256(path)
        {sha, CachedFileStamp.new(mtime_ms: mtime_ms, size: size, sha256: sha)}
      end

      private def self.hash_file_sha256(path : String) : String
        digest = Digest::SHA256.new
        buf = Bytes.new(65_536)
        File.open(path, "rb") do |file_io|
          while (count = file_io.read(buf)) > 0
            digest.update(buf[0, count])
          end
        end
        digest.final.hexstring
      end

      private def self.cache_file_path(cache_dir : String) : String
        File.join(cache_dir, "glb_sync_cache.json")
      end

      private def self.load_cache(cache_dir : String) : GlbSyncCacheFile
        path = cache_file_path(cache_dir)
        return GlbSyncCacheFile.new unless File.file?(path)
        GlbSyncCacheFile.from_json(File.read(path))
      rescue JSON::ParseException | JSON::SerializableError | File::Error
        GlbSyncCacheFile.new
      end

      private def self.save_cache(cache_dir : String, cache : GlbSyncCacheFile) : Nil
        path = cache_file_path(cache_dir)
        FileUtils.mkdir_p(File.dirname(path))
        write_atomic(path, cache.to_json.to_slice)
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

      private def self.collect_scoped_glb_files(paths : Array(String)) : Array(String)
        files = Set(String).new
        paths.each do |raw_path|
          expanded = File.expand_path(raw_path)
          if File.file?(expanded)
            if File.extname(expanded).downcase == ".glb" && !LOD_REGEX.matches?(expanded)
              files << expanded
            end
          elsif Dir.exists?(expanded)
            walk_glb_files_into(expanded, files)
          end
        end
        files.to_a.sort!
      end

      private def self.collect_glb_files(root : String) : Array(String)
        files = Set(String).new
        walk_glb_files_into(File.expand_path(root), files)
        files.to_a.sort!
      end

      private def self.walk_glb_files_into(dir : String, out_files : Set(String)) : Nil
        Dir.children(dir).sort!.each do |entry|
          next if Godot4::SKIP_DIRS.includes?(entry)
          full = File.join(dir, entry)
          next if File.symlink?(full)
          if File.directory?(full)
            walk_glb_files_into(full, out_files)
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
