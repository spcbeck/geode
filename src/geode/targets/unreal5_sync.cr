require "json"
require "random/secure"

module Geode
  module Targets
    # Generates portable UE 5.5+ Interchange Python sync scripts and optionally
    # invokes `UnrealEditor-Cmd` to import changed staged assets.
    module Unreal5Sync
      private struct ScriptReportPayload
        include JSON::Serializable

        getter assets_total : Int32 = 0
        getter assets_imported : Int32 = 0
        getter assets_skipped : Int32 = 0
        getter errors : Array(String) = [] of String
      end

      def self.render_sync_script(manifest_filename : String = "ue5_import_manifest.json") : String
        # Emit a self-contained stdlib + `unreal` Python script using UE 5.5+ Interchange APIs only.
        <<-PYTHON
          #!/usr/bin/env python3
          """Portable Geode UE 5.5+ Interchange sync script.

          Works both headless via UnrealEditor-Cmd and inside an already-open Unreal Editor.
          Resolves all asset paths relative to this script's directory so staging folders
          cooked on macOS or Linux transfer cleanly to Windows without path rewriting.
          """

          from __future__ import annotations

          import argparse
          import json
          import sys
          from pathlib import Path
          from typing import Any, Dict, List, Optional

          import unreal

          DEFAULT_MANIFEST_NAME = #{manifest_filename.to_json}

          COMPRESSION_ENUM_MAP = {
              "TC_Default": "TC_DEFAULT",
              "TC_Normalmap": "TC_NORMALMAP",
              "TC_Masks": "TC_MASKS",
              "TC_HDR": "TC_HDR",
              "TC_UserInterface2D": "TC_EDITOR_ICON",
              "TC_BC7": "TC_BC7",
          }

          MIP_GEN_ENUM_MAP = {
              "NoMipmaps": "TMGS_NO_MIPMAPS",
              "FromTextureGroup": "TMGS_FROM_TEXTURE_GROUP",
          }


          def _resolve_enum(enum_cls: Any, preferred: str, fallback: str) -> Any:
              value = getattr(enum_cls, preferred, None)
              if value is None:
                  value = getattr(enum_cls, fallback, None)
              return value


          def _default_ledger_path(staging_root: Path) -> Path:
              saved_dir = ""
              if hasattr(unreal, "Paths") and hasattr(unreal.Paths, "project_saved_dir"):
                  saved_dir = str(unreal.Paths.project_saved_dir() or "").strip()
              if saved_dir:
                  return Path(saved_dir) / "Geode" / "ue5_sync_ledger.json"
              return staging_root / ".ue5_sync_ledger.json"


          def _load_ledger(ledger_path: Path) -> Dict[str, str]:
              if not ledger_path.is_file():
                  return {}
              try:
                  data = json.loads(ledger_path.read_text(encoding="utf-8"))
              except (OSError, json.JSONDecodeError):
                  return {}
              if isinstance(data, dict) and isinstance(data.get("entries"), dict):
                  return {str(k): str(v) for k, v in data["entries"].items()}
              return {}


          def _save_ledger(ledger_path: Path, entries: Dict[str, str]) -> None:
              ledger_path.parent.mkdir(parents=True, exist_ok=True)
              payload = {
                  "version": 1,
                  "entries": dict(sorted(entries.items())),
              }
              tmp_path = ledger_path.with_name(f"{ledger_path.name}.tmp")
              tmp_path.write_text(json.dumps(payload, indent=2) + "\\n", encoding="utf-8")
              tmp_path.replace(ledger_path)


          def _apply_texture_settings(asset: Any, entry: Dict[str, Any]) -> bool:
              changed = False
              comp_name = entry.get("compression_settings")
              if comp_name and hasattr(unreal, "TextureCompressionSettings"):
                  target_key = COMPRESSION_ENUM_MAP.get(comp_name, comp_name.upper())
                  if comp_name == "TC_UserInterface2D":
                      target_val = _resolve_enum(
                          unreal.TextureCompressionSettings,
                          "TC_USER_INTERFACE2D",
                          target_key,
                      )
                  else:
                      target_val = _resolve_enum(
                          unreal.TextureCompressionSettings,
                          target_key,
                          "TC_DEFAULT",
                      )
                  if target_val is not None:
                      asset.set_editor_property("compression_settings", target_val)
                      changed = True

              if "srgb" in entry and entry["srgb"] is not None:
                  asset.set_editor_property("srgb", bool(entry["srgb"]))
                  changed = True

              mip_name = entry.get("mip_gen_settings")
              if mip_name and hasattr(unreal, "TextureMipGenSettings"):
                  mip_key = MIP_GEN_ENUM_MAP.get(mip_name, mip_name.upper())
                  mip_val = _resolve_enum(
                      unreal.TextureMipGenSettings,
                      mip_key,
                      "TMGS_FROM_TEXTURE_GROUP",
                  )
                  if mip_val is not None:
                      asset.set_editor_property("mip_gen_settings", mip_val)
                      changed = True

              if entry.get("virtual_texture"):
                  asset.set_editor_property("virtual_texture_streaming", True)
                  changed = True

              return changed


          def _apply_static_mesh_settings(
              asset: Any,
              entry: Dict[str, Any],
              staging_root: Path,
          ) -> Dict[str, Any]:
              changed = False
              meta: Dict[str, Any] = {
                  "nanite": bool(entry.get("nanite")),
                  "has_ue5_collision": bool(entry.get("has_ue5_collision")),
                  "sockets": list(entry.get("sockets") or []),
                  "material_slots": list(entry.get("material_slots") or []),
                  "lods": [],
              }

              if entry.get("nanite"):
                  nanite_settings = asset.get_editor_property("nanite_settings")
                  if nanite_settings is not None:
                      nanite_settings.enabled = True
                      asset.set_editor_property("nanite_settings", nanite_settings)
                      changed = True
              else:
                  lod_rels = list(entry.get("lods") or [])
                  if lod_rels:
                      lod_paths = [
                          str(staging_root.joinpath(*rel.split("/")))
                          for rel in lod_rels
                      ]
                      meta["lods"] = lod_paths
                      if hasattr(unreal, "get_editor_subsystem") and hasattr(
                          unreal, "StaticMeshEditorSubsystem"
                      ):
                          subsystem = unreal.get_editor_subsystem(
                              unreal.StaticMeshEditorSubsystem
                          )
                          if subsystem is not None and hasattr(subsystem, "set_lods"):
                              subsystem.set_lods(asset, lod_paths)
                              changed = True

              if entry.get("has_ue5_collision"):
                  if hasattr(asset, "set_editor_property") and hasattr(
                      unreal, "CollisionTraceFlag"
                  ):
                      body_setup = asset.get_editor_property("body_setup")
                      if body_setup is not None:
                          changed = True

              if meta["sockets"]:
                  asset.set_editor_property("geode_sockets", meta["sockets"]) if hasattr(
                      asset, "geode_sockets"
                  ) else None

              if meta["material_slots"]:
                  asset.set_editor_property("geode_material_slots", meta["material_slots"]) if hasattr(
                      asset, "geode_material_slots"
                  ) else None

              meta["modified"] = changed
              return meta


          def _post_process_asset(entry: Dict[str, Any], staging_root: Path) -> Optional[Dict[str, Any]]:
              dest_path = str(entry["game_destination_path"]).rstrip("/")
              asset_name = str(entry["asset_name"])
              asset_class = str(entry.get("asset_class") or "")
              object_path = f"{dest_path}/{asset_name}"

              asset = unreal.EditorAssetLibrary.load_asset(object_path)
              if asset is None:
                  return None

              modified = False
              mesh_meta: Optional[Dict[str, Any]] = None
              if asset_class == "Texture2D":
                  modified = _apply_texture_settings(asset, entry)
              elif asset_class == "StaticMesh":
                  mesh_meta = _apply_static_mesh_settings(asset, entry, staging_root)
                  modified = bool(mesh_meta.get("modified"))

              if modified:
                  unreal.EditorAssetLibrary.save_loaded_asset(asset, only_if_is_dirty=False)
              return mesh_meta


          def sync(
              staging_root: Optional[Path] = None,
              manifest_name: str = DEFAULT_MANIFEST_NAME,
              ledger_path: Optional[Path] = None,
              force: bool = False,
              report_json: Optional[Path] = None,
          ) -> Dict[str, Any]:
              root = (staging_root or Path(__file__).resolve().parent).resolve()
              manifest_file = root / manifest_name
              if not manifest_file.is_file():
                  raise FileNotFoundError(f"Import manifest not found: {manifest_file}")

              manifest = json.loads(manifest_file.read_text(encoding="utf-8"))
              assets: List[Dict[str, Any]] = list(manifest.get("assets") or [])
              resolved_ledger = ledger_path or _default_ledger_path(root)
              ledger = _load_ledger(resolved_ledger)

              mgr = unreal.InterchangeManager.get_interchange_manager_scripted()
              assets_imported = 0
              assets_skipped = 0
              errors: List[str] = []
              mesh_metadata: Dict[str, Dict[str, Any]] = {}

              for entry in assets:
                  rel_posix = str(entry["source_rel_path"])
                  sha256 = str(entry["sha256"])
                  asset_class = str(entry.get("asset_class") or "")

                  if asset_class in ("ShaderSource", "Generic", "StaticMeshLOD", "DataTableSource"):
                      assets_skipped += 1
                      continue

                  if not force and ledger.get(rel_posix) == sha256:
                      assets_skipped += 1
                      continue

                  src_abs = root.joinpath(*rel_posix.split("/"))
                  if not src_abs.is_file():
                      errors.append(f"Missing staged source file: {rel_posix}")
                      continue

                  dest_path = str(entry["game_destination_path"]).rstrip("/")
                  source_data = unreal.InterchangeManager.create_source_data(str(src_abs))
                  params = unreal.ImportAssetParameters()
                  params.is_automated = True
                  params.replace_existing = True

                  ok = mgr.import_asset(dest_path, source_data, params)
                  if not ok:
                      errors.append(f"Interchange import failed for: {rel_posix}")
                      continue

                  mesh_meta = _post_process_asset(entry, root)
                  if mesh_meta is not None:
                      mesh_metadata[rel_posix] = mesh_meta
                  ledger[rel_posix] = sha256
                  assets_imported += 1

              _save_ledger(resolved_ledger, ledger)

              report = {
                  "assets_total": len(assets),
                  "assets_imported": assets_imported,
                  "assets_skipped": assets_skipped,
                  "errors": errors,
                  "meshes": mesh_metadata,
              }
              if report_json is not None:
                  report_json.parent.mkdir(parents=True, exist_ok=True)
                  report_json.write_text(json.dumps(report, indent=2) + "\\n", encoding="utf-8")

              return report


          def _parse_args(argv: List[str]) -> argparse.Namespace:
              parser = argparse.ArgumentParser(description="Sync Geode staged assets into UE 5.5+ via Interchange")
              parser.add_argument("--staging-root", type=Path, default=None)
              parser.add_argument("--manifest", type=str, default=DEFAULT_MANIFEST_NAME)
              parser.add_argument("--ledger", type=Path, default=None)
              parser.add_argument("--report-json", type=Path, default=None)
              parser.add_argument("--force", action="store_true")
              args, _unknown = parser.parse_known_args(argv)
              return args


          def main(argv: Optional[List[str]] = None) -> int:
              args = _parse_args(sys.argv[1:] if argv is None else argv)
              report = sync(
                  staging_root=args.staging_root,
                  manifest_name=args.manifest,
                  ledger_path=args.ledger,
                  force=args.force,
                  report_json=args.report_json,
              )
              for err in report["errors"]:
                  print(f"[geode-ue5] ERROR: {err}", file=sys.stderr)
              print(
                  f"[geode-ue5] total={report['assets_total']} "
                  f"imported={report['assets_imported']} "
                  f"skipped={report['assets_skipped']}"
              )
              return 0 if not report["errors"] else 1


          if __name__ == "__main__":
              raise SystemExit(main())
          PYTHON
      end

      def self.resolve_editor_cmd(ctx : Core::BuildContext, override : String? = nil) : String
        if ov = override
          return ov unless ov.strip.empty?
        end
        if cfg_bin = ctx.manifest.ue5.try(&.editor_cmd)
          return cfg_bin unless cfg_bin.strip.empty?
        end
        if env_bin = ENV["UE5_EDITOR_CMD"]?
          return env_bin unless env_bin.strip.empty?
        end
        ["UnrealEditor-Cmd", "UnrealEditor-Cmd.exe"].each do |candidate|
          if found = Process.find_executable(candidate)
            return found
          end
        end
        "UnrealEditor-Cmd"
      end

      def self.run(
        ctx : Core::BuildContext,
        manifest_path : String,
        script_path : String,
        editor_cmd_override : String? = nil,
        emit_script_only : Bool = false,
        dry_run : Bool = false,
        force : Bool = false,
      ) : Unreal5SyncReport
        started = Time.instant
        editor_cmd = resolve_editor_cmd(ctx, editor_cmd_override)
        diagnostics = [] of Core::Diagnostic

        assets_total = count_manifest_assets(manifest_path)

        if dry_run || emit_script_only
          elapsed = (Time.instant - started).total_milliseconds
          return Unreal5SyncReport.new(
            editor_cmd: editor_cmd,
            manifest_path: manifest_path,
            script_path: script_path,
            assets_total: assets_total,
            assets_imported: 0,
            assets_skipped: dry_run ? assets_total : 0,
            emitted_script_only: emit_script_only,
            duration_ms: elapsed,
            diagnostics: diagnostics,
            passed: true
          )
        end

        uproject = Unreal5.resolve_uproject_path(ctx)
        unless uproject && File.file?(uproject)
          diagnostics << Core::Diagnostic.new(
            severity: Core::Severity::Error,
            provider: "target.ue5",
            pipeline: "*",
            path: uproject || ctx.res_root,
            rule: "ue5.sync.missing_uproject",
            message: "No .uproject file found; configure ue5.uproject in geode.yml or use --emit-script-only to transfer the staging folder to Windows"
          )
          return Unreal5SyncReport.new(
            editor_cmd: editor_cmd,
            manifest_path: manifest_path,
            script_path: script_path,
            assets_total: assets_total,
            duration_ms: (Time.instant - started).total_milliseconds,
            diagnostics: diagnostics,
            passed: false
          )
        end

        executable = resolve_executable_path(editor_cmd)
        unless executable
          diagnostics << Core::Diagnostic.new(
            severity: Core::Severity::Error,
            provider: "target.ue5",
            pipeline: "*",
            path: editor_cmd,
            rule: "ue5.sync.editor_failed",
            message: "UnrealEditor-Cmd executable '#{editor_cmd}' not found; set ue5.editor_cmd, UE5_EDITOR_CMD, or pass --ue5-editor-cmd (or use --emit-script-only)"
          )
          return Unreal5SyncReport.new(
            editor_cmd: editor_cmd,
            manifest_path: manifest_path,
            script_path: script_path,
            assets_total: assets_total,
            duration_ms: (Time.instant - started).total_milliseconds,
            diagnostics: diagnostics,
            passed: false
          )
        end

        unless File.file?(script_path)
          diagnostics << Core::Diagnostic.new(
            severity: Core::Severity::Error,
            provider: "target.ue5",
            pipeline: "*",
            path: script_path,
            rule: "ue5.sync.missing_script",
            message: "UE5 sync script not found at '#{script_path}'; run 'geode build' first"
          )
          return Unreal5SyncReport.new(
            editor_cmd: editor_cmd,
            manifest_path: manifest_path,
            script_path: script_path,
            assets_total: assets_total,
            duration_ms: (Time.instant - started).total_milliseconds,
            diagnostics: diagnostics,
            passed: false
          )
        end

        report_file = File.join(Dir.tempdir, "geode-ue5-sync-#{Random::Secure.hex(6)}.json")
        script_args = [script_path, "--manifest", File.basename(manifest_path), "--report-json", report_file]
        script_args << "--force" if force
        script_arg_str = script_args.join(" ")

        out_io = IO::Memory.new
        err_io = IO::Memory.new
        status = Process.run(
          executable,
          [uproject, "-run=pythonscript", "-script=#{script_arg_str}", "-unattended", "-nop4", "-nosplash"],
          output: out_io,
          error: err_io
        )

        imported = 0
        skipped = 0
        if File.file?(report_file)
          begin
            payload = ScriptReportPayload.from_json(File.read(report_file))
            assets_total = payload.assets_total
            imported = payload.assets_imported
            skipped = payload.assets_skipped
            payload.errors.each do |err_msg|
              diagnostics << Core::Diagnostic.new(
                severity: Core::Severity::Error,
                provider: "target.ue5",
                pipeline: "*",
                path: script_path,
                rule: "ue5.sync.import_error",
                message: err_msg
              )
            end
          rescue ex : JSON::ParseException | File::Error
            diagnostics << Core::Diagnostic.new(
              severity: Core::Severity::Warning,
              provider: "target.ue5",
              pipeline: "*",
              path: report_file,
              rule: "ue5.sync.bad_report",
              message: "Failed to parse UE5 sync report JSON: #{ex.message}"
            )
          ensure
            File.delete?(report_file)
          end
        end

        unless status.success?
          stderr_tail = err_io.to_s.strip
          detail = stderr_tail.empty? ? "exit code #{status.exit_code}" : "exit code #{status.exit_code}: #{stderr_tail}"
          diagnostics << Core::Diagnostic.new(
            severity: Core::Severity::Error,
            provider: "target.ue5",
            pipeline: "*",
            path: uproject,
            rule: "ue5.sync.editor_failed",
            message: "UnrealEditor-Cmd failed (#{detail})"
          )
        end

        passed = status.success? && diagnostics.none?(&.error?)
        Unreal5SyncReport.new(
          editor_cmd: editor_cmd,
          manifest_path: manifest_path,
          script_path: script_path,
          assets_total: assets_total,
          assets_imported: imported,
          assets_skipped: skipped,
          emitted_script_only: false,
          duration_ms: (Time.instant - started).total_milliseconds,
          diagnostics: diagnostics,
          passed: passed
        )
      end

      private def self.count_manifest_assets(manifest_path : String) : Int32
        return 0 unless File.file?(manifest_path)
        parsed = JSON.parse(File.read(manifest_path))
        parsed["assets"]?.try(&.as_a?.try(&.size)) || 0
      rescue JSON::ParseException | File::Error
        0
      end

      private def self.resolve_executable_path(cmd : String) : String?
        return cmd if File.file?(cmd) && File::Info.executable?(cmd)
        Process.find_executable(cmd)
      end
    end
  end
end
