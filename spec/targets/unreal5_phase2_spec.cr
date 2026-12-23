require "../spec_helper"

private def write_phase2_mock_unreal(dir : String, state_path : String) : Nil
  File.write(File.join(dir, "unreal.py"), <<-PY)
    import json
    from pathlib import Path

    STATE_FILE = Path(#{state_path.to_json})

    def _load():
        if STATE_FILE.is_file():
            return json.loads(STATE_FILE.read_text(encoding="utf-8"))
        return {"imports": [], "saved": [], "lods": {}}

    def _save(data):
        STATE_FILE.write_text(json.dumps(data), encoding="utf-8")

    class _Enum:
        TC_DEFAULT = "TC_DEFAULT"
        TC_NORMALMAP = "TC_NORMALMAP"
        TC_MASKS = "TC_MASKS"
        TC_HDR = "TC_HDR"
        TC_USER_INTERFACE2D = "TC_USER_INTERFACE2D"
        TC_EDITOR_ICON = "TC_EDITOR_ICON"
        TMGS_NO_MIPMAPS = "TMGS_NO_MIPMAPS"
        TMGS_FROM_TEXTURE_GROUP = "TMGS_FROM_TEXTURE_GROUP"

    TextureCompressionSettings = _Enum
    TextureMipGenSettings = _Enum
    CollisionTraceFlag = _Enum

    class Paths:
        @staticmethod
        def project_saved_dir():
            return str(STATE_FILE.parent / "Saved")

    class ImportAssetParameters:
        def __init__(self):
            self.is_automated = False
            self.replace_existing = False

    class _FakeNanite:
        def __init__(self):
            self.enabled = False

    class _FakeBodySetup:
        pass

    class _FakeAsset:
        def __init__(self, obj_path):
            self.obj_path = obj_path
            self.props = {
                "nanite_settings": _FakeNanite(),
                "body_setup": _FakeBodySetup(),
            }
        def set_editor_property(self, key, value):
            self.props[key] = value
        def get_editor_property(self, key):
            return self.props.get(key)

    class _FakeStaticMeshSubsystem:
        def set_lods(self, asset, lod_paths):
            data = _load()
            data["lods"][asset.obj_path] = lod_paths
            _save(data)

    def get_editor_subsystem(cls):
        if cls is StaticMeshEditorSubsystem:
            return _FakeStaticMeshSubsystem()
        return None

    class StaticMeshEditorSubsystem:
        pass

    class _FakeManager:
        def import_asset(self, dest_path, source_data, params):
            data = _load()
            data["imports"].append({
                "dest": dest_path,
                "source": source_data,
                "automated": params.is_automated,
                "replace": params.replace_existing,
            })
            _save(data)
            return True

    class InterchangeManager:
        @staticmethod
        def get_interchange_manager_scripted():
            return _FakeManager()

        @staticmethod
        def create_source_data(path):
            return path

    class EditorAssetLibrary:
        @staticmethod
        def load_asset(object_path):
            return _FakeAsset(object_path)

        @staticmethod
        def save_loaded_asset(asset, only_if_is_dirty=False):
            data = _load()
            ns = asset.props.get("nanite_settings")
            data["saved"].append({
                "path": asset.obj_path,
                "nanite": bool(ns.enabled) if ns else False,
            })
            _save(data)
    PY
end

describe "Geode UE5 Phase 2 integration" do
  it "cooks UE5 facet.3d (nanite, lods, usda, ue5 collider) and crystalline.geo (sockets, snap, uv2, pcg) into ue5_import_manifest.json and ue5_sync.py" do
    with_temp_dir do |dir|
      src = File.join(dir, "assets_src")
      staging = File.join(dir, "ArtStaging")
      FileUtils.mkdir_p(File.join(src, "nanite_models"))
      FileUtils.mkdir_p(File.join(src, "lod_models"))
      FileUtils.mkdir_p(File.join(src, "usda_models"))
      FileUtils.mkdir_p(File.join(src, "proc"))

      write_grid_gltf(File.join(src, "nanite_models", "SM_Hero.gltf"), cols: 4, rows: 4)
      write_grid_gltf(File.join(src, "lod_models", "SM_Prop.gltf"), cols: 6, rows: 6)
      write_grid_gltf(File.join(src, "usda_models", "SM_UsdAsset.gltf"), cols: 2, rows: 2)

      File.write(File.join(src, "proc", "SM_Lamp.cryst.yml"), <<-YAML)
        kind: streetscape
        name: SM_Lamp
        seed: 7
        params:
          part: lamp
        YAML

      manifest_path = File.join(dir, "geode.yml")
      File.write(manifest_path, <<-YAML)
        version: 1
        target: ue5
        source_root: ./assets_src
        res_root: ./ArtStaging
        cache_dir: .geode-cache

        ue5:
          game_mount_prefix: /Game/Phase2

        pipelines:
          - name: nanite_meshes
            provider: facet.3d
            source: nanite_models
            output: nanite_models
            options:
              nanite: true
              emit_lods: true
              lod_tiers: "0.5,0.25"
              normalize_preset: ue5
              collider:
                mode: box
                convention: ue5
                embed: true
            budgets:
              max_material_slots: 4

          - name: lod_meshes
            provider: facet.3d
            source: lod_models
            output: lod_models
            options:
              emit_lods: true
              lod_tiers: "0.5"
              collider:
                mode: convex
                convention: ue5
                embed: true

          - name: usda_meshes
            provider: facet.3d
            source: usda_models
            output: usda_models
            options:
              output_ext: .usda
              normalize_preset: ue5
              collider:
                mode: box
                convention: ue5
                embed: true
            budgets:
              max_material_slots: 4

          - name: proc_meshes
            provider: crystalline.geo
            source: proc
            output: proc
            options:
              output_ext: .usda
              collision_convention: ue5
              emit_physics: true
              emit_sockets: true
              grid_snap_cm: 10
              uv2_lightmap_res: 128
              uv2_pad_px: 2
              pcg_export: both
              tags:
                - modular
                - street
        YAML

      out_io = IO::Memory.new
      err_io = IO::Memory.new
      code = Geode::CLI.run(["-m", manifest_path, "build", "--json"], stdout: out_io, stderr: err_io)
      code.should eq(0), "stderr: #{err_io} stdout: #{out_io}"

      # Nanite mesh must skip external LODs
      Dir.glob(File.join(staging, "nanite_models", "*_lod*.glb")).should be_empty
      # Non-Nanite mesh must emit LOD1
      File.file?(File.join(staging, "lod_models", "SM_Prop_lod1.glb")).should be_true
      # USDA outputs and PCG sidecars exist
      File.file?(File.join(staging, "usda_models", "SM_UsdAsset.usda")).should be_true
      File.file?(File.join(staging, "proc", "SM_Lamp.usda")).should be_true
      File.file?(File.join(staging, "proc", "SM_Lamp.pcg.json")).should be_true
      File.file?(File.join(staging, "proc", "SM_Lamp.pcg.csv")).should be_true

      ue5_manifest = Geode::Targets::Unreal5::ImportManifest.from_json(File.read(File.join(staging, "ue5_import_manifest.json")))
      by_path = ue5_manifest.assets.index_by(&.source_rel_path)

      hero = by_path["nanite_models/SM_Hero.glb"]
      hero.nanite.should be_true
      hero.lods.should be_nil
      hero.has_ue5_collision.should be_true

      prop = by_path["lod_models/SM_Prop.glb"]
      prop.nanite.should be_nil
      prop.lods.should eq(["lod_models/SM_Prop_lod1.glb"])
      prop.has_ue5_collision.should be_true
      by_path["lod_models/SM_Prop_lod1.glb"].asset_class.should eq("StaticMeshLOD")
      by_path["lod_models/SM_Prop_lod1.glb"].lod_of.should eq("lod_models/SM_Prop.glb")

      usd = by_path["usda_models/SM_UsdAsset.usda"]
      usd.has_ue5_collision.should be_true

      lamp = by_path["proc/SM_Lamp.usda"]
      lamp.has_ue5_collision.should be_true
      lamp.sockets.should eq(["SOCKET_Top"])
      lamp.material_slots.should_not be_nil
      by_path["proc/SM_Lamp.pcg.json"].asset_class.should eq("DataTableSource")
      by_path["proc/SM_Lamp.pcg.csv"].asset_class.should eq("DataTableSource")

      # Verify ue5_sync.py compiles and runs cleanly with mocked `unreal`
      script_path = File.join(staging, "ue5_sync.py")
      py_compile = Process.run("python3", ["-m", "py_compile", script_path])
      py_compile.success?.should be_true

      mock_dir = File.join(dir, "mock_py")
      FileUtils.mkdir_p(mock_dir)
      state_path = File.join(dir, "mock_state.json")
      ledger_path = File.join(dir, "ue5_ledger.json")
      report_path = File.join(dir, "sync_report.json")
      write_phase2_mock_unreal(mock_dir, state_path)

      res = Process.run("python3", [script_path, "--ledger", ledger_path, "--report-json", report_path], env: {"PYTHONPATH" => mock_dir})
      res.success?.should be_true
      rep = JSON.parse(File.read(report_path))
      rep["assets_imported"].as_i.should eq(4) # Hero, Prop, UsdAsset, Lamp (LOD1 + PCG skipped as standalone)
      rep["meshes"]["nanite_models/SM_Hero.glb"]["nanite"].as_bool.should be_true
      rep["meshes"]["lod_models/SM_Prop.glb"]["lods"].as_a.size.should eq(1)
      rep["meshes"]["proc/SM_Lamp.usda"]["sockets"].as_a.map(&.as_s).should eq(["SOCKET_Top"])
      rep["meshes"]["proc/SM_Lamp.usda"]["has_ue5_collision"].as_bool.should be_true

      state = JSON.parse(File.read(state_path))
      state["lods"]["/Game/Phase2/lod_models/SM_Prop"].as_a.size.should eq(1)
      saved_hero = state["saved"].as_a.find! { |e| e["path"].as_s == "/Game/Phase2/nanite_models/SM_Hero" }
      saved_hero["nanite"].as_bool.should be_true

      # Ensure no legacy UE APIs leaked into generated script
      py_src = File.read(script_path)
      py_src.should_not contain("AssetImportTask")
      py_src.should_not contain("FbxImportUI")
    end
  end
end
