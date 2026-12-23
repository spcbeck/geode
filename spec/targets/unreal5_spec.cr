require "../spec_helper"

private def write_test_wav(path : String, sample_rate : Int32 = 44100) : Nil
  FileUtils.mkdir_p(File.dirname(path))
  frames = (sample_rate * 0.1).to_i
  samples = Slice(Float32).new(frames) do |i|
    (Math.sin(2.0 * Math::PI * 440.0 * i.to_f64 / sample_rate.to_f64) * 0.2).to_f32
  end
  buf = Chime::AudioBuffer.new(samples, channels: 1, sample_rate: sample_rate)
  Chime.write(path, buf, format: Chime::Format::WAV)
end

private def write_mock_unreal_module(dir : String, state_path : String) : Nil
  File.write(File.join(dir, "unreal.py"), <<-PY)
    import json
    from pathlib import Path

    STATE_FILE = Path(#{state_path.to_json})

    def _load_state():
        if STATE_FILE.is_file():
            return json.loads(STATE_FILE.read_text(encoding="utf-8"))
        return {"imports": [], "saved": []}

    def _save_state(state):
        STATE_FILE.write_text(json.dumps(state), encoding="utf-8")

    class _Enum:
        TC_DEFAULT = "TC_DEFAULT"
        TC_NORMALMAP = "TC_NORMALMAP"
        TC_MASKS = "TC_MASKS"
        TC_HDR = "TC_HDR"
        TC_USER_INTERFACE2D = "TC_USER_INTERFACE2D"
        TC_EDITOR_ICON = "TC_EDITOR_ICON"
        TC_BC7 = "TC_BC7"
        TMGS_NO_MIPMAPS = "TMGS_NO_MIPMAPS"
        TMGS_FROM_TEXTURE_GROUP = "TMGS_FROM_TEXTURE_GROUP"

    TextureCompressionSettings = _Enum
    TextureMipGenSettings = _Enum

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

    class _FakeAsset:
        def __init__(self, obj_path):
            self.obj_path = obj_path
            self.props = {"nanite_settings": _FakeNanite()}
        def set_editor_property(self, key, value):
            self.props[key] = value
        def get_editor_property(self, key):
            return self.props.get(key)

    class _FakeManager:
        def import_asset(self, dest_path, source_data, params):
            state = _load_state()
            state["imports"].append({
                "dest": dest_path,
                "source": source_data,
                "automated": params.is_automated,
                "replace": params.replace_existing,
            })
            _save_state(state)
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
            state = _load_state()
            props = {k: v for k, v in asset.props.items() if k != "nanite_settings"}
            state["saved"].append({"path": asset.obj_path, "props": props})
            _save_state(state)
    PY
end

describe Geode::Targets::Unreal5 do
  it "validates Windows reserved names, illegal chars, path length, and case collisions" do
    res = Geode::Targets::Unreal5.validate_windows_path("textures/CON.png")
    res.any? { |diag| diag.rule == "ue5.windows_reserved_name" && diag.error? }.should be_true

    illegal = Geode::Targets::Unreal5.validate_windows_path("textures/bad:name*.png")
    illegal.any? { |diag| diag.rule == "ue5.windows_illegal_path" && diag.error? }.should be_true

    trailing = Geode::Targets::Unreal5.validate_windows_path("textures/bad./file.png")
    trailing.any? { |diag| diag.rule == "ue5.windows_illegal_path" && diag.error? }.should be_true

    too_long = Geode::Targets::Unreal5.validate_windows_path("a/" + ("x" * 250) + ".png", max_path_length: 240, strict: false)
    too_long.any? { |diag| diag.rule == "ue5.path_too_long" && diag.warning? }.should be_true

    collisions = Geode::Targets::Unreal5.detect_case_collisions(["Textures/Wall.png", "textures/wall.png", "audio/sfx.wav"])
    collisions.size.should eq(1)
    collisions.first.rule.should eq("ue5.case_collision")
  end

  it "builds a portable UE5 staging folder with DX normals, 48kHz WAV, manifest, and runnable Interchange sync script" do
    with_temp_dir do |dir|
      src = File.join(dir, "assets_src")
      staging = File.join(dir, "ArtStaging")
      FileUtils.mkdir_p(File.join(src, "textures"))
      FileUtils.mkdir_p(File.join(src, "audio"))
      FileUtils.mkdir_p(File.join(src, "models"))
      FileUtils.mkdir_p(File.join(src, "ui"))

      # PBR set with GL normal (G = 0.8) + albedo + ORM
      write_solid_png(File.join(src, "textures", "T_Brick_albedo.png"), 8, 8, 0.8_f32, 0.2_f32, 0.2_f32)
      write_solid_png(File.join(src, "textures", "T_Brick_normal.png"), 8, 8, 0.5_f32, 0.8_f32, 0.9_f32, color_space: Luster::ColorSpace::Linear)
      write_solid_png(File.join(src, "textures", "T_Brick_orm.png"), 8, 8, 1.0_f32, 0.5_f32, 0.0_f32, color_space: Luster::ColorSpace::Linear)

      write_test_wav(File.join(src, "audio", "S_Ping.wav"), sample_rate: 44100)
      write_grid_gltf(File.join(src, "models", "SM_Tile.gltf"), cols: 2, rows: 2)
      write_solid_png(File.join(src, "ui", "T_Icon.png"), 16, 16, 0.2_f32, 0.6_f32, 1.0_f32)

      manifest_path = File.join(dir, "geode.yml")
      File.write(manifest_path, <<-YAML)
        version: 1
        target: ue5
        source_root: ./assets_src
        res_root: ./ArtStaging
        cache_dir: .geode-cache

        ue5:
          game_mount_prefix: /Game/TestImport
          master_material: /Game/Materials/M_Master
          enforce_naming: true

        pipelines:
          - name: textures
            provider: luster.pbr
            source: textures
            output: textures
            options:
              format: png
          - name: audio
            provider: chime.audio
            source: audio
            output: audio
          - name: models
            provider: facet.3d
            source: models
            output: models
          - name: ui
            provider: strata.sprite
            source: ui
            output: ui
        YAML

      out_io = IO::Memory.new
      err_io = IO::Memory.new
      code = Geode::CLI.run(["-m", manifest_path, "build", "--json"], stdout: out_io, stderr: err_io)
      code.should eq(0), "stderr: #{err_io} stdout: #{out_io}"

      # Verify DX normal flip and no .tres emitted
      cooked_normal = File.join(staging, "textures", "T_Brick_normal.png")
      File.file?(cooked_normal).should be_true
      norm_g = Luster.read(cooked_normal, color_space: Luster::ColorSpace::Linear).pixel(4, 4)[1]
      norm_g.should be_close(0.2_f32, 0.02_f32)
      Dir.glob(File.join(staging, "**", "*.tres")).should be_empty

      # Verify default 48kHz WAV output
      cooked_wav = File.join(staging, "audio", "S_Ping.wav")
      File.file?(cooked_wav).should be_true
      Chime.inspect_file(cooked_wav).sample_rate.should eq(48000)

      # Verify portable import manifest
      ue5_manifest_path = File.join(staging, "ue5_import_manifest.json")
      File.file?(ue5_manifest_path).should be_true
      parsed = Geode::Targets::Unreal5::ImportManifest.from_json(File.read(ue5_manifest_path))
      parsed.target.should eq("ue5")
      parsed.game_mount_prefix.should eq("/Game/TestImport")
      parsed.assets.size.should eq(6)

      parsed.assets.each do |asset|
        asset.source_rel_path.starts_with?("/").should be_false
        asset.source_rel_path.includes?(dir).should be_false
        asset.source_rel_path.includes?('\\').should be_false
      end

      by_path = parsed.assets.index_by(&.source_rel_path)
      by_path["textures/T_Brick_normal.png"].compression_settings.should eq("TC_Normalmap")
      by_path["textures/T_Brick_normal.png"].srgb.should be_false
      by_path["textures/T_Brick_normal.png"].normal_convention.should eq("dx")
      by_path["textures/T_Brick_orm.png"].compression_settings.should eq("TC_Masks")
      by_path["textures/T_Brick_orm.png"].srgb.should be_false
      by_path["textures/T_Brick_albedo.png"].compression_settings.should eq("TC_Default")
      by_path["textures/T_Brick_albedo.png"].srgb.should be_true
      by_path["textures/T_Brick_albedo.png"].master_material.should eq("/Game/Materials/M_Master")
      by_path["ui/T_Icon.png"].compression_settings.should eq("TC_UserInterface2D")
      by_path["ui/T_Icon.png"].mip_gen_settings.should eq("NoMipmaps")
      by_path["audio/S_Ping.wav"].asset_class.should eq("SoundWave")
      by_path["models/SM_Tile.glb"].asset_class.should eq("StaticMesh")

      # Verify ue5_sync.py syntax and runtime behavior with mocked `unreal`
      script_path = File.join(staging, "ue5_sync.py")
      File.file?(script_path).should be_true
      py_compile_status = Process.run("python3", ["-m", "py_compile", script_path])
      py_compile_status.success?.should be_true

      mock_dir = File.join(dir, "mock_py")
      FileUtils.mkdir_p(mock_dir)
      state_path = File.join(dir, "mock_state.json")
      ledger_path = File.join(dir, "ue5_ledger.json")
      report1 = File.join(dir, "report1.json")
      report2 = File.join(dir, "report2.json")
      report3 = File.join(dir, "report3.json")
      write_mock_unreal_module(mock_dir, state_path)

      env = {"PYTHONPATH" => mock_dir}
      # Run 1: imports all 6 assets
      r1 = Process.run("python3", [script_path, "--ledger", ledger_path, "--report-json", report1], env: env)
      r1.success?.should be_true
      p1 = JSON.parse(File.read(report1))
      p1["assets_total"].as_i.should eq(6)
      p1["assets_imported"].as_i.should eq(6)
      p1["assets_skipped"].as_i.should eq(0)

      # Verify Texture2D settings were applied on mocked assets
      state = JSON.parse(File.read(state_path))
      saved_by_path = {} of String => JSON::Any
      state["saved"].as_a.each { |item| saved_by_path[item["path"].as_s] = item["props"] }
      saved_by_path["/Game/TestImport/textures/T_Brick_normal"]["compression_settings"].as_s.should eq("TC_NORMALMAP")
      saved_by_path["/Game/TestImport/textures/T_Brick_normal"]["srgb"].as_bool.should be_false
      saved_by_path["/Game/TestImport/ui/T_Icon"]["mip_gen_settings"].as_s.should eq("TMGS_NO_MIPMAPS")

      # Run 2: unchanged hashes -> skips all 6
      r2 = Process.run("python3", [script_path, "--ledger", ledger_path, "--report-json", report2], env: env)
      r2.success?.should be_true
      p2 = JSON.parse(File.read(report2))
      p2["assets_imported"].as_i.should eq(0)
      p2["assets_skipped"].as_i.should eq(6)

      # Run 3: mutate one sha256 in manifest -> reimports only that 1 asset
      raw_manifest = JSON.parse(File.read(ue5_manifest_path))
      mutated_assets = raw_manifest["assets"].as_a.map do |entry|
        h = entry.as_h.dup
        if h["source_rel_path"].as_s == "ui/T_Icon.png"
          h["sha256"] = JSON::Any.new("0" * 64)
        end
        JSON::Any.new(h)
      end
      mutated = raw_manifest.as_h.dup
      mutated["assets"] = JSON::Any.new(mutated_assets)
      File.write(ue5_manifest_path, mutated.to_json)

      r3 = Process.run("python3", [script_path, "--ledger", ledger_path, "--report-json", report3], env: env)
      r3.success?.should be_true
      p3 = JSON.parse(File.read(report3))
      p3["assets_imported"].as_i.should eq(1)
      p3["assets_skipped"].as_i.should eq(5)

      # Verify check, sync --emit-script-only, sync --dry-run, and doctor
      chk_out = IO::Memory.new
      Geode::CLI.run(["-m", manifest_path, "check", "--json"], stdout: chk_out, stderr: IO::Memory.new).should eq(0)
      JSON.parse(chk_out.to_s)["passed"].as_bool.should be_true

      sync_out = IO::Memory.new
      Geode::CLI.run(["-m", manifest_path, "sync", "--no-build", "--emit-script-only", "--json"], stdout: sync_out, stderr: IO::Memory.new).should eq(0)
      sync_json = JSON.parse(sync_out.to_s)
      sync_json["passed"].as_bool.should be_true
      sync_json["sync"]["emitted_script_only"].as_bool.should be_true

      dry_out = IO::Memory.new
      Geode::CLI.run(["-m", manifest_path, "sync", "--dry-run", "--json"], stdout: dry_out, stderr: IO::Memory.new).should eq(0)
      JSON.parse(dry_out.to_s)["passed"].as_bool.should be_true

      doc_out = IO::Memory.new
      Geode::CLI.run(["-m", manifest_path, "doctor", "--json"], stdout: doc_out, stderr: IO::Memory.new).should eq(0)
      doc_json = JSON.parse(doc_out.to_s)
      doc_json["passed"].as_bool.should be_true
      doc_json["checks"].as_a.any? { |c| c["name"].as_s == "toolchain.bin.ue5_editor_cmd" }.should be_true
    end
  end

  it "audits staging_inside_content, Windows reserved names, and UE5 naming violations" do
    with_temp_dir do |dir|
      FileUtils.mkdir_p(File.join(dir, "Content", "Raw"))
      File.write(File.join(dir, "Demo.uproject"), %({"FileVersion":3}))
      write_solid_png(File.join(dir, "Content", "Raw", "CON.png"), 4, 4, 1.0_f32, 0.0_f32, 0.0_f32)
      write_solid_png(File.join(dir, "Content", "Raw", "bad_texture.png"), 4, 4, 1.0_f32, 0.0_f32, 0.0_f32)

      manifest_path = File.join(dir, "geode.yml")
      File.write(manifest_path, <<-YAML)
        version: 1
        target: ue5
        source_root: ./src
        res_root: ./Content/Raw
        ue5:
          uproject: ./Demo.uproject
          enforce_naming: true
        pipelines: []
        YAML

      cfg = Geode.load_manifest(manifest_path)
      ctx = Geode::Core::BuildContext.new(manifest: cfg, manifest_path: manifest_path)
      target = Geode::Targets::Unreal5.new
      diags = target.audit(ctx, strict: false)

      diags.any? { |diag| diag.rule == "ue5.staging_inside_content" }.should be_true
      diags.any? { |diag| diag.rule == "ue5.windows_reserved_name" }.should be_true
      diags.any? { |diag| diag.rule == "ue5.naming_convention" }.should be_true
    end
  end

  it "scaffolds a valid ue5 manifest with auto-detected .uproject" do
    with_temp_dir do |dir|
      File.write(File.join(dir, "MyGame.uproject"), %({"FileVersion":3}))
      FileUtils.mkdir_p(File.join(dir, "assets_src", "audio"))
      manifest_path = File.join(dir, "geode.yml")

      out_io = IO::Memory.new
      code = Geode::CLI.run(["-m", manifest_path, "init", "--target", "ue5", "--json"], stdout: out_io, stderr: IO::Memory.new)
      code.should eq(0)
      report = JSON.parse(out_io.to_s)
      report["target"].as_s.should eq("ue5")
      report["res_root"].as_s.should eq("./ArtStaging")

      yaml = File.read(manifest_path)
      yaml.includes?("uproject: ./MyGame.uproject").should be_true
      yaml.includes?("format: wav").should be_true
      yaml.includes?("sample_rate: 48000").should be_true

      cfg = Geode.load_manifest(manifest_path)
      cfg.target.should eq("ue5")
      cfg.ue5.try(&.uproject).should eq("./MyGame.uproject")
    end
  end

  it "supports geode sync invoking a mock UnrealEditor-Cmd executable" do
    with_temp_dir do |dir|
      src = File.join(dir, "assets_src")
      FileUtils.mkdir_p(File.join(src, "ui"))
      write_solid_png(File.join(src, "ui", "T_Btn.png"), 8, 8, 1.0_f32, 1.0_f32, 1.0_f32)
      File.write(File.join(dir, "Demo.uproject"), %({"FileVersion":3}))

      mock_editor = File.join(dir, "mock_editor.sh")
      File.write(mock_editor, <<-SH)
        #!/bin/sh
        for arg in "$@"; do
          case "$arg" in
            -script=*)
              script_val="${arg#-script=}"
              report_path=$(printf '%s' "$script_val" | sed -n 's/.*--report-json \\([^ ]*\\).*/\\1/p')
              if [ -n "$report_path" ]; then
                printf '{"assets_total":1,"assets_imported":1,"assets_skipped":0,"errors":[]}\n' > "$report_path"
              fi
              ;;
          esac
        done
        exit 0
        SH
      File.chmod(mock_editor, 0o755)

      manifest_path = File.join(dir, "geode.yml")
      File.write(manifest_path, <<-YAML)
        version: 1
        target: ue5
        source_root: ./assets_src
        res_root: ./ArtStaging
        ue5:
          uproject: ./Demo.uproject
        pipelines:
          - name: ui
            provider: strata.sprite
            source: ui
            output: ui
        YAML

      out_io = IO::Memory.new
      err_io = IO::Memory.new
      code = Geode::CLI.run(["-m", manifest_path, "sync", "--ue5-editor-cmd", mock_editor, "--json"], stdout: out_io, stderr: err_io)
      code.should eq(0), "stderr: #{err_io} stdout: #{out_io}"
      parsed = JSON.parse(out_io.to_s)
      parsed["passed"].as_bool.should be_true
      parsed["sync"]["assets_imported"].as_i.should eq(1)
      parsed["sync"]["assets_skipped"].as_i.should eq(0)
    end
  end
end
