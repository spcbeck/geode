require "json"

module Geode
  module Targets
    # Summary returned by `Target#post_build` after cooking completes.
    struct TargetBuildReport
      include JSON::Serializable

      getter imports_seeded : Int32 = 0
      getter imports_modified : Int32
      getter orphans_removed : Int32
      getter orphan_bytes_freed : Int64
      getter glb_textures_synced : Int32
      @[JSON::Field(emit_null: false)]
      getter manifest_path : String? = nil
      @[JSON::Field(emit_null: false)]
      getter sync_script_path : String? = nil
      getter hashed_files_emitted : Int32 = 0
      getter? shaders_baked : Bool = false
      @[JSON::Field(emit_null: false)]
      getter shader_bake_preset : String? = nil
      getter diagnostics : Array(Core::Diagnostic)

      def initialize(
        @imports_modified : Int32 = 0,
        @orphans_removed : Int32 = 0,
        @orphan_bytes_freed : Int64 = 0_i64,
        @glb_textures_synced : Int32 = 0,
        @diagnostics : Array(Core::Diagnostic) = [] of Core::Diagnostic,
        @manifest_path : String? = nil,
        @sync_script_path : String? = nil,
        @hashed_files_emitted : Int32 = 0,
        @shaders_baked : Bool = false,
        @shader_bake_preset : String? = nil,
        @imports_seeded : Int32 = 0,
      )
      end
    end

    # Summary returned by `Targets::Unreal5#sync_ue5` (`geode sync` / `geode build --sync-ue5`).
    struct Unreal5SyncReport
      include JSON::Serializable

      getter editor_cmd : String
      getter manifest_path : String
      getter script_path : String
      getter assets_total : Int32
      getter assets_imported : Int32
      getter assets_skipped : Int32
      getter? emitted_script_only : Bool
      getter duration_ms : Float64
      getter diagnostics : Array(Core::Diagnostic)
      getter? passed : Bool

      def initialize(
        @editor_cmd : String,
        @manifest_path : String,
        @script_path : String,
        @assets_total : Int32 = 0,
        @assets_imported : Int32 = 0,
        @assets_skipped : Int32 = 0,
        @emitted_script_only : Bool = false,
        @duration_ms : Float64 = 0.0,
        @diagnostics : Array(Core::Diagnostic) = [] of Core::Diagnostic,
        @passed : Bool = true,
      )
      end
    end

    # Summary returned by one-shot `Targets::Godot4#sync_godot` (`geode sync` / `geode build --sync-godot`).
    struct GodotSyncReport
      include JSON::Serializable

      getter godot_bin : String
      getter godot_passes : Int32
      getter imports_seeded : Int32
      getter imports_modified : Int32
      getter glb_textures_synced : Int32
      getter orphans_removed : Int32
      getter orphan_bytes_freed : Int64
      getter duration_ms : Float64
      getter diagnostics : Array(Core::Diagnostic)
      getter? passed : Bool

      def initialize(
        @godot_bin : String,
        @godot_passes : Int32 = 0,
        @imports_seeded : Int32 = 0,
        @imports_modified : Int32 = 0,
        @glb_textures_synced : Int32 = 0,
        @orphans_removed : Int32 = 0,
        @orphan_bytes_freed : Int64 = 0_i64,
        @duration_ms : Float64 = 0.0,
        @diagnostics : Array(Core::Diagnostic) = [] of Core::Diagnostic,
        @passed : Bool = true,
      )
      end
    end
  end

  # Abstract engine/output target (`Targets::Godot4`, `Targets::Generic`, etc.).
  abstract class Target
    abstract def name : String

    # Validates the target project root (e.g. `project.godot` presence).
    abstract def validate_project(ctx : Core::BuildContext) : Array(Core::Diagnostic)

    # Runs target-specific post-build steps (e.g. `.import` enforcement and orphan pruning).
    abstract def post_build(ctx : Core::BuildContext, cooked : Array(Core::Artifact)) : Targets::TargetBuildReport

    # Runs target-specific hygiene audits during `geode check`.
    abstract def audit(ctx : Core::BuildContext, strict : Bool) : Array(Core::Diagnostic)
  end
end
