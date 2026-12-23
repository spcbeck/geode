require "json"
require "random/secure"

module Geode
  module Targets
    # Unreal Engine 5 target emitting a portable staging folder with relative POSIX
    # `ue5_import_manifest.json` metadata, a standalone UE 5.5+ Interchange `ue5_sync.py`
    # script, and Windows-safe / UE5 naming hygiene audits.
    class Unreal5 < Target
      DEFAULT_IMPORT_MANIFEST = "ue5_import_manifest.json"
      DEFAULT_SYNC_SCRIPT     = "ue5_sync.py"
      DEFAULT_MOUNT_PREFIX    = "/Game/Imported"
      DEFAULT_CONTENT_ROOT    = "Content"
      DEFAULT_MAX_PATH_LENGTH = 240

      SKIP_DIRS = Set{".git", ".geode-cache", ".cache", "node_modules", ".shards"}

      WINDOWS_RESERVED_NAMES = Set{
        "CON", "PRN", "AUX", "NUL",
        "COM1", "COM2", "COM3", "COM4", "COM5", "COM6", "COM7", "COM8", "COM9",
        "LPT1", "LPT2", "LPT3", "LPT4", "LPT5", "LPT6", "LPT7", "LPT8", "LPT9",
      }
      WINDOWS_ILLEGAL_CHARS = Set{'<', '>', ':', '"', '|', '?', '*'}

      MESH_EXTS   = Set{".glb", ".gltf", ".usd", ".usda", ".usdc", ".fbx", ".obj"}
      TEX_EXTS    = Set{".png", ".jpg", ".jpeg", ".tga", ".bmp", ".webp", ".hdr", ".exr", ".dds", ".ktx2"}
      AUDIO_EXTS  = Set{".wav", ".wave", ".ogg", ".oga", ".mp3", ".flac", ".aiff", ".aif", ".opus", ".qoa"}
      SHADER_EXTS = Set{".usf", ".ush", ".gdshader", ".glsl"}

      struct ImportManifestEntry
        include JSON::Serializable

        getter source_rel_path : String
        getter sha256 : String
        getter bytes : Int64
        getter pipeline : String
        getter provider : String
        getter kind : String
        getter asset_class : String
        getter game_destination_path : String
        getter asset_name : String
        @[JSON::Field(emit_null: false)]
        getter compression_settings : String? = nil
        @[JSON::Field(emit_null: false)]
        getter srgb : Bool? = nil
        @[JSON::Field(emit_null: false)]
        getter mip_gen_settings : String? = nil
        @[JSON::Field(emit_null: false)]
        getter virtual_texture : Bool? = nil
        @[JSON::Field(emit_null: false)]
        getter nanite : Bool? = nil
        @[JSON::Field(emit_null: false)]
        getter lods : Array(String)? = nil
        @[JSON::Field(emit_null: false)]
        getter lod_of : String? = nil
        @[JSON::Field(emit_null: false)]
        getter has_ue5_collision : Bool? = nil
        @[JSON::Field(emit_null: false)]
        getter sockets : Array(String)? = nil
        @[JSON::Field(emit_null: false)]
        getter material_slots : Array(String)? = nil
        @[JSON::Field(emit_null: false)]
        getter normal_convention : String? = nil
        @[JSON::Field(emit_null: false)]
        getter master_material : String? = nil

        def initialize(
          @source_rel_path : String,
          @sha256 : String,
          @bytes : Int64,
          @pipeline : String,
          @provider : String,
          @kind : String,
          @asset_class : String,
          @game_destination_path : String,
          @asset_name : String,
          @compression_settings : String? = nil,
          @srgb : Bool? = nil,
          @mip_gen_settings : String? = nil,
          @virtual_texture : Bool? = nil,
          @nanite : Bool? = nil,
          @lods : Array(String)? = nil,
          @lod_of : String? = nil,
          @has_ue5_collision : Bool? = nil,
          @sockets : Array(String)? = nil,
          @material_slots : Array(String)? = nil,
          @normal_convention : String? = nil,
          @master_material : String? = nil,
        )
        end
      end

      struct ImportManifest
        include JSON::Serializable

        getter version : Int32 = 1
        getter target : String = "ue5"
        getter game_mount_prefix : String
        @[JSON::Field(emit_null: false)]
        getter master_material : String? = nil
        getter assets : Array(ImportManifestEntry)

        def initialize(
          @game_mount_prefix : String,
          @assets : Array(ImportManifestEntry),
          @master_material : String? = nil,
          @version : Int32 = 1,
          @target : String = "ue5",
        )
        end
      end

      def name : String
        "ue5"
      end

      def self.resolve_uproject_path(ctx : Core::BuildContext) : String?
        base_dir = File.dirname(File.expand_path(ctx.manifest_path))
        if configured = ctx.manifest.ue5.try(&.uproject)
          stripped = configured.strip
          return File.expand_path(stripped, base_dir) unless stripped.empty?
        end

        matches = Dir.glob(File.join(base_dir, "*.uproject")).sort!
        matches.first?
      end

      def self.manifest_filename(ctx : Core::BuildContext) : String
        raw = ctx.manifest.ue5.try(&.emit_import_manifest).try(&.strip)
        (raw && !raw.empty?) ? raw : DEFAULT_IMPORT_MANIFEST
      end

      def self.sync_script_filename(ctx : Core::BuildContext) : String?
        cfg = ctx.manifest.ue5
        return DEFAULT_SYNC_SCRIPT unless cfg
        raw = cfg.emit_sync_script
        return DEFAULT_SYNC_SCRIPT if raw.nil?
        stripped = raw.strip
        stripped.empty? ? nil : stripped
      end

      def self.sanitize_asset_name(stem : String) : String
        cleaned = stem.gsub(/[^A-Za-z0-9_]/, "_")
        cleaned = "Asset" if cleaned.empty?
        cleaned = "_#{cleaned}" if cleaned[0].ascii_number?
        cleaned
      end

      def self.validate_windows_path(rel_path : String, max_path_length : Int32 = DEFAULT_MAX_PATH_LENGTH, strict : Bool = false) : Array(Core::Diagnostic)
        diags = [] of Core::Diagnostic
        posix = rel_path.gsub('\\', '/')

        posix.split('/').each do |segment|
          next if segment.empty?
          upper = segment.upcase
          stem = upper.split('.', 2).first
          if WINDOWS_RESERVED_NAMES.includes?(upper) || WINDOWS_RESERVED_NAMES.includes?(stem)
            diags << Core::Diagnostic.new(
              severity: Core::Severity::Error,
              provider: "target.ue5",
              pipeline: "*",
              path: posix,
              rule: "ue5.windows_reserved_name",
              message: "Path segment '#{segment}' is a reserved Windows device name"
            )
          end

          if segment.chars.any? { |ch| WINDOWS_ILLEGAL_CHARS.includes?(ch) }
            diags << Core::Diagnostic.new(
              severity: Core::Severity::Error,
              provider: "target.ue5",
              pipeline: "*",
              path: posix,
              rule: "ue5.windows_illegal_path",
              message: "Path segment '#{segment}' contains characters disallowed on Windows"
            )
          end

          if segment.ends_with?('.') || segment.ends_with?(' ')
            diags << Core::Diagnostic.new(
              severity: Core::Severity::Error,
              provider: "target.ue5",
              pipeline: "*",
              path: posix,
              rule: "ue5.windows_illegal_path",
              message: "Path segment '#{segment}' ends with a trailing dot or space disallowed on Windows"
            )
          end
        end

        if posix.size > max_path_length
          sev = strict ? Core::Severity::Error : Core::Severity::Warning
          diags << Core::Diagnostic.new(
            severity: sev,
            provider: "target.ue5",
            pipeline: "*",
            path: posix,
            rule: "ue5.path_too_long",
            message: "Relative path length #{posix.size} exceeds max_path_length #{max_path_length}"
          )
        end

        diags
      end

      def self.detect_case_collisions(rel_paths : Array(String)) : Array(Core::Diagnostic)
        seen = Hash(String, String).new
        diags = [] of Core::Diagnostic
        rel_paths.sort.each do |rel_path|
          posix = rel_path.gsub('\\', '/')
          key = posix.downcase
          if existing = seen[key]?
            if existing != posix
              diags << Core::Diagnostic.new(
                severity: Core::Severity::Error,
                provider: "target.ue5",
                pipeline: "*",
                path: posix,
                rule: "ue5.case_collision",
                message: "Case-insensitive Windows path collision between '#{existing}' and '#{posix}'"
              )
            end
          else
            seen[key] = posix
          end
        end
        diags
      end

      def validate_project(ctx : Core::BuildContext) : Array(Core::Diagnostic)
        diagnostics = [] of Core::Diagnostic
        base_dir = File.dirname(File.expand_path(ctx.manifest_path))
        ue5_cfg = ctx.manifest.ue5

        if configured = ue5_cfg.try(&.uproject)
          stripped = configured.strip
          unless stripped.empty?
            uproject_abs = File.expand_path(stripped, base_dir)
            unless File.file?(uproject_abs)
              diagnostics << Core::Diagnostic.new(
                severity: Core::Severity::Warning,
                provider: "target.ue5",
                pipeline: "*",
                path: uproject_abs,
                rule: "ue5.missing_uproject",
                message: "UE5 .uproject file not found at '#{uproject_abs}'"
              )
            end
          end
        end

        if uproject_abs = self.class.resolve_uproject_path(ctx)
          if File.file?(uproject_abs)
            content_rel = ue5_cfg.try(&.content_root).try(&.strip)
            content_rel = DEFAULT_CONTENT_ROOT if content_rel.nil? || content_rel.empty?
            content_abs = File.expand_path(content_rel, File.dirname(uproject_abs))
            res_abs = File.expand_path(ctx.res_root)
            if path_within?(res_abs, content_abs)
              diagnostics << Core::Diagnostic.new(
                severity: Core::Severity::Warning,
                provider: "target.ue5",
                pipeline: "*",
                path: res_abs,
                rule: "ue5.staging_inside_content",
                message: "res_root points inside UE5 Content/ ('#{content_abs}'); stage outside Content/ so raw source files do not pollute Unreal"
              )
            end
          end
        end

        diagnostics
      end

      def post_build(ctx : Core::BuildContext, cooked : Array(Core::Artifact)) : TargetBuildReport
        ue5_cfg = ctx.manifest.ue5
        mount_prefix = normalize_mount_prefix(ue5_cfg.try(&.game_mount_prefix))
        master_mat = ue5_cfg.try(&.master_material).try(&.strip)
        master_mat = nil if master_mat && master_mat.empty?

        manifest_rel = self.class.manifest_filename(ctx)
        manifest_abs = File.expand_path(manifest_rel, ctx.res_root)
        script_rel = self.class.sync_script_filename(ctx)
        script_abs = script_rel ? File.expand_path(script_rel, ctx.res_root) : nil

        staging_pipelines = ctx.manifest.pipelines.select(&.staging?).map(&.name).to_set
        pipeline_map = ctx.manifest.pipelines.index_by(&.name)
        entries_by_rel = {} of String => ImportManifestEntry

        if ctx.only && File.file?(manifest_abs)
          load_existing_entries(manifest_abs, entries_by_rel)
        end

        cooked.each do |art|
          next if staging_pipelines.includes?(art.pipeline)
          next unless File.file?(art.path)
          rel_posix = Providers::Helpers.relative_posix(art.path, ctx.res_root)
          next if rel_posix.starts_with?("../") || rel_posix == ".."
          entries_by_rel[rel_posix] = build_entry(art, rel_posix, mount_prefix, master_mat, pipeline_map[art.pipeline]?)
        end

        link_mesh_lods!(entries_by_rel)

        sorted_entries = entries_by_rel.keys.sort!.map { |k| entries_by_rel[k] }
        manifest = ImportManifest.new(
          game_mount_prefix: mount_prefix,
          assets: sorted_entries,
          master_material: master_mat
        )

        unless ctx.dry_run?
          write_atomic(manifest_abs, manifest.to_pretty_json + "\n")
          if dest_script = script_abs
            write_atomic(dest_script, Unreal5Sync.render_sync_script(manifest_filename: File.basename(manifest_abs)))
          end
        end

        TargetBuildReport.new(
          manifest_path: manifest_abs,
          sync_script_path: script_abs
        )
      end

      def audit(ctx : Core::BuildContext, strict : Bool) : Array(Core::Diagnostic)
        diagnostics = validate_project(ctx)
        res_abs = File.expand_path(ctx.res_root)
        return diagnostics unless Dir.exists?(res_abs)

        ue5_cfg = ctx.manifest.ue5
        max_path_len = ue5_cfg.try(&.max_path_length) || DEFAULT_MAX_PATH_LENGTH
        enforce_naming = ue5_cfg.try(&.enforce_naming) == true
        check_stale = ue5_cfg.try(&.check_stale_files) == true

        generated_rel = Set(String).new
        generated_rel << self.class.manifest_filename(ctx).gsub('\\', '/').lchop("./")
        if sr = self.class.sync_script_filename(ctx)
          generated_rel << sr.gsub('\\', '/').lchop("./")
        end
        generated_rel << ".ue5_sync_ledger.json"

        rel_files = collect_staged_rel_paths(res_abs, generated_rel)
        diagnostics.concat(self.class.detect_case_collisions(rel_files))

        rel_files.each do |rel_posix|
          diagnostics.concat(self.class.validate_windows_path(rel_posix, max_path_length: max_path_len, strict: strict))

          if enforce_naming
            if diag = check_ue5_naming(rel_posix, strict)
              diagnostics << diag
            end
          end
        end

        if check_stale
          diagnostics.concat(check_stale_staged_files(ctx, res_abs, rel_files, strict))
        end

        diagnostics
      end

      def sync_ue5(
        ctx : Core::BuildContext,
        editor_cmd_override : String? = nil,
        emit_script_only : Bool = false,
        dry_run : Bool = false,
        force : Bool = false,
      ) : Unreal5SyncReport
        manifest_rel = self.class.manifest_filename(ctx)
        manifest_abs = File.expand_path(manifest_rel, ctx.res_root)
        script_rel = self.class.sync_script_filename(ctx) || DEFAULT_SYNC_SCRIPT
        script_abs = File.expand_path(script_rel, ctx.res_root)

        if emit_script_only && !dry_run
          write_atomic(script_abs, Unreal5Sync.render_sync_script(manifest_filename: File.basename(manifest_abs)))
        end

        Unreal5Sync.run(
          ctx: ctx,
          manifest_path: manifest_abs,
          script_path: script_abs,
          editor_cmd_override: editor_cmd_override,
          emit_script_only: emit_script_only,
          dry_run: dry_run,
          force: force
        )
      end

      private def normalize_mount_prefix(raw : String?) : String
        val = raw.try(&.strip) || DEFAULT_MOUNT_PREFIX
        val = DEFAULT_MOUNT_PREFIX if val.empty?
        val = "/#{val}" unless val.starts_with?('/')
        val.rstrip('/')
      end

      private def build_entry(
        art : Core::Artifact,
        rel_posix : String,
        mount_prefix : String,
        master_mat : String?,
        pipeline : Manifest::PipelineEntry?,
      ) : ImportManifestEntry
        ext = File.extname(rel_posix).downcase
        dir = File.dirname(rel_posix)
        stem = File.basename(rel_posix, ext)
        asset_name = self.class.sanitize_asset_name(stem)
        dest_dir = dir == "." ? mount_prefix : "#{mount_prefix}/#{dir}"

        asset_class, comp, srgb, mip_gen, norm_conv, mat_parent = classify_asset(art, stem, ext, master_mat)
        nanite : Bool? = nil
        has_ue5_col : Bool? = nil
        sockets : Array(String)? = nil
        mat_slots : Array(String)? = nil

        if asset_class == "StaticMesh"
          if pl = pipeline
            resolved_pl = pl.resolve_overrides_for(rel_posix)
            nanite = true if resolved_pl.option_bool("nanite") == true
          end
          has_ue5_col, sockets, mat_slots = extract_mesh_metadata(art.path, ext)
        end

        ImportManifestEntry.new(
          source_rel_path: rel_posix,
          sha256: art.sha256,
          bytes: art.byte_size,
          pipeline: art.pipeline,
          provider: art.provider,
          kind: art.kind,
          asset_class: asset_class,
          game_destination_path: dest_dir,
          asset_name: asset_name,
          compression_settings: comp,
          srgb: srgb,
          mip_gen_settings: mip_gen,
          nanite: nanite,
          has_ue5_collision: has_ue5_col,
          sockets: sockets,
          material_slots: mat_slots,
          normal_convention: norm_conv,
          master_material: mat_parent
        )
      end

      private def extract_mesh_metadata(path : String, ext : String) : {Bool?, Array(String)?, Array(String)?}
        if ext == ".usda"
          urep = Facet::USDA.inspect(path)
          has_col = urep.ue5_collision_nodes.empty? ? nil : true
          socks = urep.socket_nodes.empty? ? nil : urep.socket_nodes
          mats = urep.material_names.empty? ? nil : urep.material_names
          return {has_col, socks, mats}
        elsif ext == ".glb" || ext == ".gltf"
          rep = Facet.inspect(path)
          cols = rep.ue5_collision_nodes
          socks = rep.socket_nodes
          mats = rep.material_names
          return {cols.empty? ? nil : true, socks.empty? ? nil : socks, mats.empty? ? nil : mats}
        end
        {nil, nil, nil}
      rescue Facet::Error
        {nil, nil, nil}
      end

      private def link_mesh_lods!(entries_by_rel : Hash(String, ImportManifestEntry)) : Nil
        lods_by_parent = Hash(String, Array(String)).new { |hash, key| hash[key] = [] of String }
        entries_by_rel.each do |rel, entry|
          next unless entry.asset_class == "StaticMeshLOD" || entry.kind == "lod"
          ext = File.extname(rel)
          stem = File.basename(rel, ext)
          if md = stem.match(/\A(.+)_lod([0-9]+)\z/i)
            dir = File.dirname(rel)
            parent_base = "#{md[1]}#{ext}"
            parent_rel = dir == "." ? parent_base : "#{dir}/#{parent_base}"
            if parent = entries_by_rel[parent_rel]?
              next if parent.nanite == true
              lods_by_parent[parent_rel] << rel
            end
          end
        end

        lods_by_parent.each do |parent_rel, lod_list|
          sorted_lods = lod_list.sort!
          parent = entries_by_rel[parent_rel]
          entries_by_rel[parent_rel] = ImportManifestEntry.new(
            source_rel_path: parent.source_rel_path,
            sha256: parent.sha256,
            bytes: parent.bytes,
            pipeline: parent.pipeline,
            provider: parent.provider,
            kind: parent.kind,
            asset_class: parent.asset_class,
            game_destination_path: parent.game_destination_path,
            asset_name: parent.asset_name,
            compression_settings: parent.compression_settings,
            srgb: parent.srgb,
            mip_gen_settings: parent.mip_gen_settings,
            virtual_texture: parent.virtual_texture,
            nanite: parent.nanite,
            lods: sorted_lods,
            lod_of: nil,
            has_ue5_collision: parent.has_ue5_collision,
            sockets: parent.sockets,
            material_slots: parent.material_slots,
            normal_convention: parent.normal_convention,
            master_material: parent.master_material
          )
          sorted_lods.each do |lod_rel|
            le = entries_by_rel[lod_rel]
            entries_by_rel[lod_rel] = ImportManifestEntry.new(
              source_rel_path: le.source_rel_path,
              sha256: le.sha256,
              bytes: le.bytes,
              pipeline: le.pipeline,
              provider: le.provider,
              kind: le.kind,
              asset_class: "StaticMeshLOD",
              game_destination_path: le.game_destination_path,
              asset_name: le.asset_name,
              lod_of: parent_rel
            )
          end
        end
      end

      private def classify_asset(
        art : Core::Artifact,
        stem : String,
        ext : String,
        master_mat : String?,
      ) : {String, String?, Bool?, String?, String?, String?}
        lower_stem = stem.downcase

        if art.kind == "lod"
          return {"StaticMeshLOD", nil, nil, nil, nil, nil}
        end

        if art.kind == "mesh" || MESH_EXTS.includes?(ext)
          return {"StaticMesh", nil, nil, nil, nil, nil}
        end

        if art.kind == "pcg"
          return {"DataTableSource", nil, nil, nil, nil, nil}
        end

        if art.kind == "audio" || AUDIO_EXTS.includes?(ext)
          return {"SoundWave", nil, nil, nil, nil, nil}
        end

        if art.kind == "shader" || SHADER_EXTS.includes?(ext)
          return {"ShaderSource", nil, nil, nil, nil, nil}
        end

        if art.kind == "texture" || TEX_EXTS.includes?(ext)
          if lower_stem.ends_with?("_normal") || lower_stem.ends_with?("_normal_dx") || lower_stem.ends_with?("_normal_gl") || lower_stem.ends_with?("_n")
            return {"Texture2D", "TC_Normalmap", false, nil, "dx", nil}
          elsif lower_stem.ends_with?("_orm") || lower_stem.ends_with?("_rma") || lower_stem.ends_with?("_mrao") || lower_stem.ends_with?("_mask") || lower_stem.ends_with?("_masks") || lower_stem.ends_with?("_data")
            return {"Texture2D", "TC_Masks", false, nil, nil, nil}
          elsif ext == ".hdr" || ext == ".exr"
            return {"Texture2D", "TC_HDR", false, nil, nil, nil}
          elsif art.provider.starts_with?("strata.")
            return {"Texture2D", "TC_UserInterface2D", true, "NoMipmaps", nil, nil}
          else
            mat = art.provider.starts_with?("luster.") ? master_mat : nil
            return {"Texture2D", "TC_Default", true, nil, nil, mat}
          end
        end

        {"Generic", nil, nil, nil, nil, nil}
      end

      private def load_existing_entries(manifest_abs : String, entries : Hash(String, ImportManifestEntry)) : Nil
        parsed = ImportManifest.from_json(File.read(manifest_abs))
        parsed.assets.each do |entry|
          entries[entry.source_rel_path] = entry
        end
      rescue JSON::ParseException | File::Error
        # Ignore corrupt existing manifest and regenerate fresh entries.
      end

      private def collect_staged_rel_paths(res_abs : String, generated_rel : Set(String)) : Array(String)
        files = [] of String
        walk = uninitialized Proc(String, Nil)
        walk = ->(dir : String) do
          Dir.each_child(dir) do |entry|
            next if SKIP_DIRS.includes?(entry)
            full = File.join(dir, entry)
            if File.directory?(full) && !File.symlink?(full)
              walk.call(full)
            elsif File.file?(full)
              rel = Providers::Helpers.relative_posix(full, res_abs)
              next if generated_rel.includes?(rel)
              files << rel
            end
          end
        end
        walk.call(res_abs)
        files.sort!
      end

      private def check_ue5_naming(rel_posix : String, strict : Bool) : Core::Diagnostic?
        base = File.basename(rel_posix)
        ext = File.extname(base).downcase
        sev = strict ? Core::Severity::Error : Core::Severity::Warning

        if MESH_EXTS.includes?(ext)
          unless base.starts_with?("SM_") || base.starts_with?("SK_")
            return Core::Diagnostic.new(
              severity: sev,
              provider: "target.ue5",
              pipeline: "*",
              path: rel_posix,
              rule: "ue5.naming_convention",
              message: "Mesh '#{base}' does not start with UE5 prefix 'SM_' or 'SK_'"
            )
          end
        elsif TEX_EXTS.includes?(ext)
          unless base.starts_with?("T_")
            return Core::Diagnostic.new(
              severity: sev,
              provider: "target.ue5",
              pipeline: "*",
              path: rel_posix,
              rule: "ue5.naming_convention",
              message: "Texture '#{base}' does not start with UE5 prefix 'T_'"
            )
          end
        elsif AUDIO_EXTS.includes?(ext)
          unless base.starts_with?("S_")
            return Core::Diagnostic.new(
              severity: sev,
              provider: "target.ue5",
              pipeline: "*",
              path: rel_posix,
              rule: "ue5.naming_convention",
              message: "Audio asset '#{base}' does not start with UE5 prefix 'S_'"
            )
          end
        end

        nil
      end

      private def check_stale_staged_files(
        ctx : Core::BuildContext,
        res_abs : String,
        rel_files : Array(String),
        strict : Bool,
      ) : Array(Core::Diagnostic)
        cache = Engine::CacheStore.new(ctx.cache_dir)
        ledger = cache.load_ledger
        return [] of Core::Diagnostic if ledger.tracked_files.empty?

        tracked = ledger.tracked_files.map { |path| File.expand_path(path) }.to_set
        sev = strict ? Core::Severity::Error : Core::Severity::Warning
        diags = [] of Core::Diagnostic
        rel_files.each do |rel_posix|
          full = File.expand_path(rel_posix, res_abs)
          unless tracked.includes?(full)
            diags << Core::Diagnostic.new(
              severity: sev,
              provider: "target.ue5",
              pipeline: "*",
              path: rel_posix,
              rule: "ue5.stale_staged_file",
              message: "Staged file '#{rel_posix}' is not tracked in Geode's build ledger"
            )
          end
        end
        diags
      end

      private def path_within?(candidate : String, root : String) : Bool
        norm_cand = candidate.gsub('\\', '/').rstrip('/')
        norm_root = root.gsub('\\', '/').rstrip('/')
        norm_cand == norm_root || norm_cand.starts_with?("#{norm_root}/")
      end

      private def write_atomic(dest : String, content : String) : Nil
        Providers::Helpers.ensure_dir(File.dirname(dest))
        tmp = "#{dest}.tmp.#{Random::Secure.hex(6)}"
        begin
          File.write(tmp, content)
          File.rename(tmp, dest)
        rescue ex : Exception
          File.delete?(tmp)
          raise ex
        end
      end
    end
  end
end
