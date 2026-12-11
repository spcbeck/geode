require "facet"
require "json"

module Geode
  module Reporting
    # Detail entry for an unused extracted GLB texture discovered by `UnusedAuditor`.
    struct UnusedAssetEntry
      include JSON::Serializable

      getter path : String
      getter logical_path : String
      getter parent_glb : String
      getter disk_bytes : Int64
      getter imported_bytes : Int64
      getter? has_import_file : Bool

      def initialize(
        @path : String,
        @logical_path : String,
        @parent_glb : String,
        @disk_bytes : Int64,
        @imported_bytes : Int64 = 0_i64,
        @has_import_file : Bool = false,
      )
      end
    end

    # Summary report returned by `UnusedAuditor.run` (`geode audit-unused`).
    struct UnusedAuditReport
      include JSON::Serializable

      getter glbs_scanned : Int32
      getter reference_files_scanned : Int32
      getter unused_assets : Array(UnusedAssetEntry)
      getter reclaimable_bytes : Int64
      getter pruned_files : Int32 = 0
      getter bytes_freed : Int64 = 0_i64
      getter diagnostics : Array(Core::Diagnostic)
      getter? passed : Bool

      def initialize(
        @glbs_scanned : Int32 = 0,
        @reference_files_scanned : Int32 = 0,
        @unused_assets : Array(UnusedAssetEntry) = [] of UnusedAssetEntry,
        @reclaimable_bytes : Int64 = 0_i64,
        @pruned_files : Int32 = 0,
        @bytes_freed : Int64 = 0_i64,
        @diagnostics : Array(Core::Diagnostic) = [] of Core::Diagnostic,
        @passed : Bool = true,
      )
      end
    end

    # Scans `.glb.import`, `.tscn`, `.tres`, `.gd`, `.json`, and related project files
    # to detect (and optionally prune) stale or unreferenced Godot-extracted GLB textures.
    module UnusedAuditor
      SKIP_DIRS       = Targets::Godot4::SKIP_DIRS
      REF_EXTS        = {".tscn", ".tres", ".gd", ".cs", ".json", ".gdshader", ".cfg", ".godot"}
      REF_IMPORT_EXTS = {".glb.import", ".gltf.import"}
      RES_URI_REGEX   = /res:\/\/[^"'\s,\)\]\>]+/
      UID_URI_REGEX   = /uid:\/\/[A-Za-z0-9_-]+/
      IMPORT_UID_RE   = /uid="(uid:\/\/[A-Za-z0-9_-]+)"/
      IMPORTED_URI_RE = /"res:\/\/(\.godot\/imported\/[^"]+)"/

      private struct FileRefs
        getter res_uris : Array(String)
        getter uids : Array(String)

        def initialize(@res_uris : Array(String), @uids : Array(String))
        end
      end

      def self.run(
        ctx : Core::BuildContext,
        scoped_paths : Array(String)? = nil,
        prune : Bool = false,
        dry_run : Bool = false,
        strict : Bool = false,
        severity : Core::Severity = Core::Severity::Error,
      ) : UnusedAuditReport
        res_root = File.expand_path(ctx.res_root)
        return UnusedAuditReport.new(passed: true) unless Dir.exists?(res_root)

        glb_roots = if sp = scoped_paths
                      return UnusedAuditReport.new(passed: true) if sp.empty?
                      sp
                    else
                      [res_root]
                    end

        glbs = collect_glbs(glb_roots)
        return UnusedAuditReport.new(passed: true) if glbs.empty?

        ref_files = collect_reference_files(res_root)
        per_file_refs = Engine::Parallel.map(ref_files, ctx.jobs) do |path|
          extract_refs(path)
        end

        referenced_res = Set(String).new
        referenced_uids = Set(String).new
        per_file_refs.each do |refs|
          refs.res_uris.each { |uri| referenced_res << uri }
          refs.uids.each { |uid| referenced_uids << uid }
        end

        per_glb_unused = Engine::Parallel.map(glbs, ctx.jobs) do |glb_path|
          inspect_glb_siblings(glb_path, ctx, res_root, referenced_res, referenced_uids)
        end

        by_path = {} of String => UnusedAssetEntry
        per_glb_unused.each do |entries|
          entries.each do |entry|
            by_path[entry.path] ||= entry
          end
        end

        unused = by_path.values.sort_by!(&.logical_path)
        reclaimable = unused.sum { |item| item.disk_bytes + item.imported_bytes }

        pruned_files = 0
        bytes_freed = 0_i64
        diagnostics = [] of Core::Diagnostic

        if prune && !dry_run && !unused.empty?
          pruned_files, bytes_freed = prune_unused(unused, res_root)
        else
          eff_sev = strict ? Core::Severity::Error : severity
          unused.each do |item|
            diagnostics << Core::Diagnostic.new(
              severity: eff_sev,
              provider: "target.godot4",
              pipeline: "*",
              path: item.path,
              rule: "godot4.unused_extracted_texture",
              message: "Unreferenced extracted GLB texture '#{item.logical_path}' (#{Formatters.format_bytes(item.disk_bytes + item.imported_bytes)}, parent: #{item.parent_glb})"
            )
          end
        end

        passed = diagnostics.none?(&.error?) && (!strict || diagnostics.none?(&.warning?))

        UnusedAuditReport.new(
          glbs_scanned: glbs.size,
          reference_files_scanned: ref_files.size,
          unused_assets: unused,
          reclaimable_bytes: reclaimable,
          pruned_files: pruned_files,
          bytes_freed: bytes_freed,
          diagnostics: diagnostics,
          passed: passed
        )
      end

      private def self.inspect_glb_siblings(
        glb_path : String,
        ctx : Core::BuildContext,
        res_root : String,
        referenced_res : Set(String),
        referenced_uids : Set(String),
      ) : Array(UnusedAssetEntry)
        siblings = Targets::Godot4GlbSync.discover_extracted_siblings(glb_path, res_root)
        return [] of UnusedAssetEntry if siblings.empty?

        glb_import_path = "#{glb_path}.import"
        glb_import_has_image_refs = false
        if File.file?(glb_import_path)
          glb_import_has_image_refs = File.read(glb_import_path).matches?(Targets::Godot4GlbSync::RES_IMAGE_REF_REGEX)
        end

        active_embedded_targets = Set(String).new
        unless glb_import_has_image_refs
          active_embedded_targets = embedded_target_paths(glb_path)
        end

        parent_logical = ctx.logical_path(glb_path)
        unused = [] of UnusedAssetEntry

        siblings.each do |sib_path|
          next unless File.file?(sib_path)
          logical = ctx.logical_path(sib_path)
          next if referenced_res.includes?(logical)

          imp_path = "#{sib_path}.import"
          has_imp = File.file?(imp_path)
          imported_bytes = 0_i64

          if has_imp
            imp_content = File.read(imp_path)
            if m = IMPORT_UID_RE.match(imp_content)
              next if referenced_uids.includes?(m[1])
            end
            imported_bytes = sum_imported_sidecars(imp_content, res_root)
          end

          if !glb_import_has_image_refs && active_embedded_targets.includes?(File.expand_path(sib_path))
            next
          end

          unused << UnusedAssetEntry.new(
            path: sib_path,
            logical_path: logical,
            parent_glb: parent_logical,
            disk_bytes: File.size(sib_path).to_i64,
            imported_bytes: imported_bytes,
            has_import_file: has_imp
          )
        end

        unused
      end

      private def self.embedded_target_paths(glb_path : String) : Set(String)
        targets = Set(String).new
        begin
          doc = Facet::Document.load(glb_path, strict: false)
          images = doc.root.images
          return targets if images.nil? || images.empty?

          parent = File.dirname(glb_path)
          stem = File.basename(glb_path, File.extname(glb_path))

          images.each_with_index do |image, idx|
            if (uri = image.uri) && !Facet::Document.data_uri?(uri) && image.buffer_view.nil?
              next
            end
            emb_bytes = doc.image_bytes(idx)
            next if emb_bytes.nil? || emb_bytes.empty?

            raw_name = image.name
            img_name = if raw_name.nil? || raw_name.empty?
                         "image_#{idx}"
                       else
                         sanitized = raw_name.gsub('\\', '_').gsub('/', '_').gsub("..", "_")
                         base_ext = File.extname(sanitized).downcase
                         if Targets::Godot4GlbSync::IMAGE_EXTS.includes?(base_ext)
                           sanitized = sanitized[0...(sanitized.size - base_ext.size)]
                         end
                         sanitized.empty? ? "image_#{idx}" : sanitized
                       end

            mime = image.mime_type || Facet::ImageInfo.inspect(emb_bytes).mime_type
            ext = Facet::ImageInfo.extension_for_mime(mime)
            next if ext == ".bin"

            targets << File.expand_path(File.join(parent, "#{stem}_#{img_name}#{ext}"))
            if ext == ".jpg"
              targets << File.expand_path(File.join(parent, "#{stem}_#{img_name}.jpeg"))
            end
          end
        rescue Facet::ParseError | Facet::IOError
          # Return empty or partial targets on unreadable GLB.
        end

        targets
      end

      private def self.sum_imported_sidecars(imp_content : String, res_root : String) : Int64
        seen = Set(String).new
        total = 0_i64
        imp_content.scan(IMPORTED_URI_RE) do |match|
          rel = match[1]
          next if seen.includes?(rel)
          seen << rel
          full = File.expand_path(rel, res_root)
          total += File.size(full).to_i64 if File.file?(full)
        end
        total
      end

      private def self.prune_unused(unused : Array(UnusedAssetEntry), res_root : String) : {Int32, Int64}
        pruned = 0
        freed = 0_i64
        candidate_imported = Set(String).new

        unused.each do |item|
          imp_path = "#{item.path}.import"
          if File.file?(imp_path)
            File.read(imp_path).scan(IMPORTED_URI_RE) do |match|
              rel = match[1]
              candidate_imported << rel
              if md5_match = /\A(\.godot\/imported\/.+-[0-9a-f]{32})\./i.match(rel)
                candidate_imported << "#{md5_match[1]}.md5"
              end
            end
            freed += File.size(imp_path).to_i64
            if File.delete?(imp_path)
              pruned += 1
            end
          end

          if File.file?(item.path)
            freed += File.size(item.path).to_i64
            if File.delete?(item.path)
              pruned += 1
            end
          end
        end

        unless candidate_imported.empty?
          still_referenced = Set(String).new
          collect_all_import_files(res_root).each do |imp|
            File.read(imp).scan(IMPORTED_URI_RE) do |match|
              still_referenced << match[1]
            end
          end

          imported_root = File.expand_path(File.join(res_root, ".godot", "imported"))
          candidate_imported.each do |rel|
            next if still_referenced.includes?(rel)
            full = File.expand_path(rel, res_root)
            next unless full.starts_with?(imported_root + File::SEPARATOR)
            if File.file?(full)
              freed += File.size(full).to_i64
              if File.delete?(full)
                pruned += 1
              end
            end
          end
        end

        {pruned, freed}
      end

      private def self.collect_glbs(roots : Array(String)) : Array(String)
        found = Set(String).new
        roots.each do |raw|
          expanded = File.expand_path(raw)
          if File.file?(expanded)
            if File.extname(expanded).downcase == ".glb" && !Targets::Godot4GlbSync::LOD_REGEX.matches?(expanded)
              found << expanded
            end
          elsif Dir.exists?(expanded)
            walk_glbs(expanded, found)
          end
        end
        found.to_a.sort!
      end

      private def self.walk_glbs(dir : String, out_set : Set(String)) : Nil
        Dir.children(dir).sort!.each do |entry|
          next if entry.starts_with?('.') || SKIP_DIRS.includes?(entry)
          full = File.join(dir, entry)
          next if File.symlink?(full)
          if File.directory?(full)
            walk_glbs(full, out_set)
          elsif File.file?(full) && File.extname(entry).downcase == ".glb" && !Targets::Godot4GlbSync::LOD_REGEX.matches?(entry)
            out_set << File.expand_path(full)
          end
        end
      end

      private def self.collect_reference_files(res_root : String) : Array(String)
        files = [] of String
        walk_ref_files(res_root, files)
        files.sort!
        files
      end

      private def self.walk_ref_files(dir : String, out_files : Array(String)) : Nil
        Dir.children(dir).sort!.each do |entry|
          next if SKIP_DIRS.includes?(entry)
          next if entry.starts_with?('.') && entry != ".godot"
          full = File.join(dir, entry)
          next if File.symlink?(full)
          if File.directory?(full)
            next if entry == ".godot"
            walk_ref_files(full, out_files)
          elsif File.file?(full)
            lower = entry.downcase
            ext = File.extname(lower)
            if REF_EXTS.includes?(ext) || REF_IMPORT_EXTS.any? { |sfx| lower.ends_with?(sfx) }
              out_files << full
            end
          end
        end
      end

      private def self.collect_all_import_files(res_root : String) : Array(String)
        files = [] of String
        walk_all_imports(res_root, files)
        files
      end

      private def self.walk_all_imports(dir : String, out_files : Array(String)) : Nil
        Dir.children(dir).each do |entry|
          next if entry.starts_with?('.') || SKIP_DIRS.includes?(entry)
          full = File.join(dir, entry)
          next if File.symlink?(full)
          if File.directory?(full)
            walk_all_imports(full, out_files)
          elsif File.file?(full) && entry.downcase.ends_with?(".import")
            out_files << full
          end
        end
      end

      private def self.extract_refs(path : String) : FileRefs
        content = File.read(path)
        res_uris = [] of String
        uids = [] of String
        content.scan(RES_URI_REGEX) { |match| res_uris << match[0] }
        content.scan(UID_URI_REGEX) { |match| uids << match[0] }
        FileRefs.new(res_uris, uids)
      rescue File::Error
        FileRefs.new([] of String, [] of String)
      end
    end
  end
end
