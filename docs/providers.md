# Geode Provider Reference

Geode includes seventeen built-in providers covering 3D/glTF, procedural 3D geometry, PBR textures, HDR skyboxes, audio, 2D sprites/atlases/tilesets/SVG UI icons, offline procedural/atmosphere/volume/LUT/IBL baking, shader optimization/auditing, and external CLI tools. Unknown `options` or `budgets` keys trigger `manifest.unknown_option` / `manifest.unknown_budget` diagnostics during `geode build` and `geode check` (validated against [`schemas/geode.schema.json`](../schemas/geode.schema.json)).

---

## 1. `facet.3d` (3D / glTF 2.0)

* **Default `match`:** `["**/*.glb", "**/*.gltf"]`
* **Outputs:** `<stem><output_ext>` (default `.glb`), plus `<stem>_lod<N><output_ext>` when `lod_tiers` is set.
* **Godot 4 handling:** Embedded GLB textures can be synced against sibling extracted textures via `godot.sync_glb_textures`.

### `options`
* **Output & geometry:** `output_ext`, `dedup`, `weld`, `weld_tolerance`, `reorder`, `prune`, `strip_default_extensions`, `tangents`, `quantize`, `compress`
* **Node joining & preservation:** `join`, `join_keep_nodes`, `join_keep_largest_name`, `preserve_prefixes`, `preserve_nodes`, `preserve_globs`, `preserve_markers`, `preserve_materials`
* **Mesh simplification & LODs:** `simplify_ratio`, `simplify_error`, `simplify_lock_border`, `simplify_protect_prefixes`, `simplify_skip_materials`, `emit_lods`, `lod_output_dir`, `lod_tiers`, `lod_error`, `lod_lock_border`, `lod_join`, `lod_preserve_prefixes`, `lod_preserve_globs`, `lod_preserve_markers`, `lod_preserve_materials`, `lod_protect_prefixes`, `lod_skip_materials`, `lod_merge_identical_anims`
* **Animation:** `merge_identical_anims`, `anim_resample`, `anim_tolerance`
* **Normalization & colliders:** `normalize`, `normalize_center`, `normalize_ground`, `normalize_scale_to`, `collider`
* **Surface baking (`facet bake`):** `bake_maps` (`ao`, `curvature`, `thickness`, `bent_normal`, `all`), `bake_size`, `bake_samples`, `bake_bias`, `bake_distance`, `bake_bleed`, `bake_pack_orm`, `bake_format`, `bake_uv_set`, `bake_normal_space`, `bake_embed`, `bake_output_dir`, `bake_curvature_strength`, `bake_ao_strength`
* **Embedded textures:** `max_texture_size`, `color_max_size`, `normal_max_size`, `orm_max_size`, `emissive_max_size`, `format`, `quality`, `filter`, `pow2`, `lossless`, `lossless_data`, `ktx2_mode`, `renormalize_normals`, `replace_images`, `externalize_images`

### `budgets`
* **Geometry & draw calls:** `max_triangles`, `min_triangles`, `max_draw_calls`, `max_file_size`, `check_degenerate_tris`, `check_non_manifold`, `include_metrics`, `strict`, `deep`
* **Textures & UVs:** `max_texture_size`, `require_pow2`, `require_normals`, `require_uvs`, `check_uv_bounds`, `min_uv_utilization`, `max_uv_overlap`, `min_texel_density`, `max_texel_density`, `check_textures`, `check_normal_maps`, `min_texture_std`
* **Hierarchy, scale & animations:** `require_nodes`, `require_animations`, `no_anim_overlaps`, `check_animation_overlaps`, `forbid_node_prefixes`, `require_node_prefixes`, `target_length`, `length_axis`, `length_tol`

---

## 1b. `crystalline.geo` (Procedural 3D Geometry Synthesis)

* **Default `match`:** `["**/*.cryst.yml", "**/*.cryst.yaml", "**/*.geo.yml", "**/*.geo.yaml"]`
* **Outputs:** `<stem>.glb` (or variation batch `<stem>_v01.glb` ... `<stem>_vN.glb` when `variations > 1`). Pairs cleanly with `output: cache://<dir>` feeding downstream `facet.3d` (`bake_maps`, `lod_tiers`, `simplify_ratio`) in a multi-wave DAG.

### `options`
`seed`, `seed_offset`, `seed_step`, `variations`, `variation_pattern` (default `"{stem}_v{index}"`, supports `{stem}`, `{index}`, `{seed}`), `emit_uv2`, `uv2_margin`, `params` (YAML mapping merged onto recipe `params`)

### `budgets`
`max_triangles`, `min_triangles`, `max_draw_calls`, `max_file_size`, `require_normals`, `require_uvs`, `check_degenerate_tris`, `check_non_manifold`, `deep`, `strict`

---

## 2. `luster.pbr` (PBR Texture Sets)

* **Discovery:** Groups slot-suffixed PBR textures (`albedo`, `normal`, `roughness`, `metallic`, `ao`, `orm`, `emissive`, `height`) into material sets via `Luster::PBR::Detector`.
* **Outputs:** Cooked texture files and optional Godot 4 `.tres` `ORMMaterial3D` resources (`emit_material: true`).
* **Godot 4 `.import` audit:** Checked by `Luster::Godot::ImportAuditor` (`godot4.normal_invert_y`, `godot4.normal_map_disabled`, `godot4.uncompressed_vram`, `godot4.missing_mipmaps`).

### `options`
`recursive`, `format`, `filter`, `normal_convention`, `max_size`, `color_max_size`, `normal_max_size`, `orm_max_size`, `emissive_max_size`, `data_max_size`, `quality`, `bleed`, `bleed_radius`, `emit_material`, `include_unmatched`, `strict`, `mips`, `pixel_format`, `supercompression`, `ktx2_mode`, `bit_depth`, `lossless`

### `budgets`
`vram_format`, `max_vram`, `max_size`, `min_size`, `color_max_size`, `normal_max_size`, `orm_max_size`, `emissive_max_size`, `data_max_size`, `max_file_size`, `require_pot`, `check_normal_maps`, `check_orm`, `check_pbr_channels`, `min_channel_std`, `forbid_unused_alpha`, `include_unmatched`, `strict`

---

## 3. `luster.sky` (HDR Skyboxes & Cubemaps)

* **Default `match`:** `["**/*.hdr", "**/*.png", "**/*.jpg", "**/*.jpeg", "**/*.tga", "**/*.ktx2", "**/*.dds"]`
* **Outputs:** Cubemap/equirect GPU containers (`.ktx2`, `.dds`) or unfolded cross layouts (`cross`, `hcross`, `vcross`, `strip`).

### `options`
`format`, `exposure`, `tonemap`, `to`, `face_size`, `mips`, `quality`, `pixel_format`, `supercompression`, `width`, `height`, `color_space`, `bit_depth`, `lossless`

### `budgets`
`vram_format`, `max_vram`, `max_size`, `min_size`, `color_max_size`, `normal_max_size`, `orm_max_size`, `emissive_max_size`, `data_max_size`, `max_file_size`, `require_pot`, `check_normal_maps`, `check_orm`, `check_pbr_channels`, `min_channel_std`, `forbid_unused_alpha`, `include_unmatched`, `strict`

---

## 4. `chime.audio` (WAV / AIFF / FLAC / OGG / MP3 Audio DSP)

* **Default `match`:** `["**/*.wav", "**/*.wave", "**/*.ogg", "**/*.oga", "**/*.flac", "**/*.aiff", "**/*.aif", "**/*.aifc", "**/*.mp3"]`
* **Outputs:** `<stem>.ogg`, `<stem>.wav`, or `<stem>.aiff` (or multiple sibling files per source when `formats: ["ogg", "wav"]` is specified)
* **Telemetry:** Reports `audio_ram_bytes` (decoded PCM RAM) and `duration_sec` to `geode inspect`, `geode diff`, and project-wide `max_total_audio_ram` / `max_total_audio_duration` budgets.
* **Duplicate detection:** Acoustic + exact PCM deduplication via `Chime::Deduplicator` when `budgets.forbid_duplicates: true`. (For `target: web`, same-stem codec siblings such as `clip.ogg` + `clip.mp3` are not flagged as duplicates.)
* **Godot 4 `.import` handling:** Enforced by `Chime::Godot::ImportEnforcer` (syncs loop state, `smpl`/`LOOPSTART` offsets, large WAV compression mode, and disables double-processing) and audited by `Chime::Godot::ImportAuditor`.

### `options`
* **Encoding & format:** `format`, `formats`, `quality`, `bitrate`, `preset`, `bit_depth`, `mono`, `channels`, `auto_mono`, `sample_rate`, `dither`, `preserve_loop_markers`, `verify_encoded`
* **DSP & normalization:** `highpass_hz`, `lowpass_hz`, `eq`, `remove_dc`, `trim_silence`, `trim_threshold_db`, `trim_pad_ms`, `trim_fade_ms`, `fade_in_ms`, `fade_out_ms`, `loop_crossfade_ms`, `auto_loop_crossfade_ms`, `loop_preroll_ms`, `target_lufs`, `target_peak_db`, `ceiling_db`, `no_limiter`, `true_peak_limit`, `auto_headroom`, `compress`, `compress_mode`, `pitch_semitones`

### `budgets`
`max_duration`, `min_duration`, `max_file_size`, `max_ram`, `sample_rate`, `channels`, `require_mono`, `max_peak_db`, `max_true_peak_dbtp`, `min_lufs`, `max_lufs`, `min_rms_db`, `max_rms_db`, `forbid_clipping`, `max_dc_offset`, `max_leading_silence_ms`, `max_trailing_silence_ms`, `forbid_fake_stereo`, `min_stereo_correlation`, `max_loop_seam_db`, `max_lra_lu`, `loop_globs`, `non_loop_globs`, `strict`

---

## 4b. `chime.randomizer` (Godot 4 `AudioStreamRandomizer`)

* **Default `match`:** `["**/*.ogg", "**/*.wav", "**/*.mp3"]`
* **Outputs:** `<prefix>.tres` Godot 4 `AudioStreamRandomizer` resources grouping variation sets (`*_01`, `*_02`, …).

### `options`
`playback_mode`, `random_pitch`, `random_volume_offset_db`, `streams_weight`, `weights`, `min_group_size`, `group_suffix_regex`, `output_suffix`, `preserve_subdirs`

### `budgets`
`min_streams`, `max_streams`, `strict`

---

## 5. `strata.sprite` (2D Sprites & UI Textures)

* **Default `match`:** `["**/*.png", "**/*.webp", "**/*.jpg", "**/*.jpeg", "**/*.tga", "**/*.ase", "**/*.aseprite"]`
* **Outputs:** Cooked 2D image files.
* **Godot 4 `.import` handling:** Output directories automatically receive `2d_ui` import rules (`compress/mode=0`, `mipmaps/generate=false`, `compress/normal_map=0`) and are audited by `Strata::Godot::ImportAuditor` instead of `Luster`.

### `options`
`format`, `quality`, `lossless`, `max_size`, `width`, `height`, `scale`, `filter`, `fit_mode`, `trim`, `alpha_threshold`, `bleed`, `bleed_radius`, `pot`, `pot_mode`, `margin`, `premultiply_alpha`, `strip_opaque_alpha`, `overlay_path`, `overlay_fit`, `sharpen_amount`, `sharpen_radius`, `sharpen_threshold`, `vignette`, `vignette_softness`, `corner_radius`, `outline_width`, `outline_color`, `outline_expand`, `shadow_offset_x`, `shadow_offset_y`, `shadow_blur`, `shadow_color`, `shadow_expand`, `quantize_colors`, `dither`, `frame`, `layers`, `exclude_layers`, `include_hidden`

### `budgets`
`max_width`, `max_height`, `min_width`, `min_height`, `exact_size`, `exact_width`, `exact_height`, `aspect_ratio`, `aspect_tol`, `aspect_ratio_tolerance`, `max_size`, `max_file_size`, `max_ram`, `require_pot`, `require_even_dimensions`, `max_transparent_ratio`, `max_wasted_margin_ratio`, `forbid_unused_alpha`, `forbid_fully_transparent`, `forbid_semitransparent`, `require_lossless`, `strict`

---

## 6. `strata.atlas` (MaxRects 2D Texture Atlases)

* **Default `match`:** `["**/*.png", "**/*.webp", "**/*.jpg", "**/*.jpeg", "**/*.tga", "**/*.ase", "**/*.aseprite"]`
* **Outputs:** `<name>_<page>.<ext>`, companion map pages (`<name>_<page><suffix>.<ext>`), optional JSON atlas manifest (`emit_json`), Godot `CanvasTexture` `.tres` (`emit_godot_canvas_texture`), `AtlasTexture` `.tres` (`emit_godot_atlas`), `SpriteFrames` `.tres` (`emit_godot_sprite_frames`), `StyleBoxTexture` `.tres` (`nine_slice_config` / `extract_slices`), and `Polygon2D` `.tscn` (`emit_godot_polygon_mesh`).
* **Godot 4 `.import` handling:** Automatically assigned `2d_ui` rules and audited by `Strata::Godot::ImportAuditor`.

### `options`
`name`, `format`, `lossless`, `max_width`, `max_height`, `padding`, `extrude`, `trim`, `alpha_threshold`, `bleed`, `bleed_radius`, `pot`, `quality`, `quantize_colors`, `dither`, `companion_suffixes`, `emit_json`, `emit_godot_atlas`, `emit_godot_sprite_frames`, `emit_godot_canvas_texture`, `emit_godot_polygon_mesh`, `polygon_max_vertices`, `godot_filter_clip`, `emit_anchor_metrics`, `anchor_alpha_threshold`, `anchor_min_row_pixels`, `emit_caster_mask`, `caster_alpha_threshold`, `pivots`, `user_data`, `anim_config`, `nine_slice_config`, `preserve_subdirs`, `group_by_dir`, `heuristic`, `compact`, `deduplicate`, `allow_rotation`, `clean_stale`, `debug_overlay`, `fps`, `tile_width`, `tile_height`, `columns`, `rows`, `sheet_margin`, `sheet_spacing`, `sheet_prefix`, `skip_empty`, `layers`, `exclude_layers`, `include_hidden`, `extract_slices`

### `budgets`
`max_width`, `max_height`, `min_width`, `min_height`, `exact_size`, `exact_width`, `exact_height`, `aspect_ratio`, `aspect_tol`, `aspect_ratio_tolerance`, `max_size`, `max_file_size`, `max_ram`, `require_pot`, `require_even_dimensions`, `require_lossless`, `forbid_unused_alpha`, `forbid_fully_transparent`, `max_pages`, `min_fill_ratio`, `strict`

---

## 6b. `strata.tileset` (Extruded 2D & Aseprite TileSets)

* **Default `match`:** `["**/*.png", "**/*.webp", "**/*.jpg", "**/*.jpeg", "**/*.tga", "**/*.ase", "**/*.aseprite"]`
* **Outputs:** `<name>.<ext>` extruded tileset atlas, `<name>.json` manifest, and optional non-destructively merged Godot 4 `TileSet` (`<name>.tres`) / `TileSetAtlasSource` (`<name>_source.tres`).
* **Godot 4 `.import` handling:** Automatically assigned `2d_ui` rules and audited by `Strata::Godot::ImportAuditor` with `is_atlas: true`.

### `options`
`name`, `mode`, `format`, `lossless`, `quality`, `quantize_colors`, `dither`, `tile_width`, `tile_height`, `columns`, `rows`, `sheet_margin`, `sheet_spacing`, `preserve_layout`, `skip_empty`, `extrude`, `padding`, `bleed`, `bleed_radius`, `alpha_threshold`, `pot`, `emit_json`, `emit_godot_tileset`, `emit_godot_atlas_source`, `merge_existing`, `prune_removed_tiles`, `debug_overlay`, `tileset_index`, `tileset_name`, `layers`, `exclude_layers`, `include_hidden`

### `budgets`
`max_width`, `max_height`, `min_width`, `min_height`, `exact_size`, `exact_width`, `exact_height`, `aspect_ratio`, `aspect_tol`, `aspect_ratio_tolerance`, `max_size`, `max_file_size`, `max_ram`, `require_pot`, `require_even_dimensions`, `require_lossless`, `forbid_unused_alpha`, `forbid_fully_transparent`, `strict`

---

## 6c. `strata.svg` (Vector HUD / UI Icons -> Raster & Atlas Staging)

* **Default `match`:** `["**/*.svg"]`
* **Backends (`backend`):** Auto-detects `resvg`, `rsvg-convert`, `magick`, or `inkscape` (prefer `resvg` for crisp anti-aliased UI icons).
* **Outputs:** Rasterized 2D textures under `res_root`, or staged inside `.geode-cache/` when `output: cache://...` so downstream `strata.atlas` pipelines pack them into a single HUD atlas without cluttering `res://`.
* **Godot 4 `.import` handling:** Outputs under `res_root` automatically receive `2d_ui` import rules (`compress/mode=0`, `mipmaps/generate=false`, `compress/normal_map=0`) and are audited by `Strata::Godot::ImportAuditor`; `cache://` staging outputs are skipped from `res://` import rules and `inspect` VRAM totals.

### `options`
`backend`, `width`, `height`, `scale`, `dpi`, `format`, `lossless`, `quality`, `trim`, `alpha_threshold`, `bleed`, `bleed_radius`, `pot`, `pot_mode`, `margin`, `premultiply_alpha`, `strip_opaque_alpha`, `overlay_path`, `overlay_fit`, `sharpen_amount`, `sharpen_radius`, `sharpen_threshold`, `vignette`, `vignette_softness`, `corner_radius`, `outline_width`, `outline_color`, `outline_expand`, `shadow_offset_x`, `shadow_offset_y`, `shadow_blur`, `shadow_color`, `shadow_expand`, `quantize_colors`, `dither`

### `budgets`
`max_width`, `max_height`, `min_width`, `min_height`, `exact_size`, `exact_width`, `exact_height`, `aspect_ratio`, `aspect_tol`, `aspect_ratio_tolerance`, `max_size`, `max_file_size`, `max_ram`, `require_pot`, `require_even_dimensions`, `max_transparent_ratio`, `max_wasted_margin_ratio`, `forbid_unused_alpha`, `forbid_fully_transparent`, `forbid_semitransparent`, `require_lossless`, `strict`

### Space-Game HUD 2-Wave Example (`strata.svg` -> `strata.atlas`)

```yaml
pipelines:
  - name: hud_svg
    provider: strata.svg
    source: ui/svg_icons
    output: cache://hud_icons_2x      # Stages PNGs inside .geode-cache/, keeps res:// clean
    options:
      width: 64
      height: 64
      bleed: true

  - name: hud_atlas
    provider: strata.atlas
    depends_on: [hud_svg]
    source: cache://hud_icons_2x      # Consumes Wave 1 staged PNGs
    output: assets/ui/hud
    options:
      name: hud
      extrude: 2
      pot: true
      emit_godot_atlas: true
```

*(Need custom rasterization flags not covered by `strata.svg`? Use the `exec` provider with `output: cache://...` and `cook_cmd: "resvg --width 64 --height 64 {input} {output}"` feeding the same downstream `strata.atlas` pipeline.)*

---

## 6d. `prism.bake` (Offline 2D & 3D Procedural Textures)

* **Default `match`:** `["**/*.prism.yml", "**/*.prism.yaml"]`
* **Outputs:** 2D linear PNG/KTX2 procedural textures or 3D slice-sheet PNGs (`CompressedTexture3D` in Godot 4) generated via `Prism::Bake` (including built-in presets such as `nebula_volume` and divergence-free `128³` `nebula_curl`, plus `curl3_*` / `fbm_curl3_*` channel generators).
* **Godot 4 `.import` handling:** Automatically preserves `3d_texture` and procedural VRAM import settings without being overwritten by `Facet::GodotImports`.

### `options`
`format`, `bit_depth`, `emit_godot_import`, `scale`, `vram_compress`, `mipmaps`

### `budgets`
`vram_format`, `max_vram`, `max_size`, `max_file_size`, `require_pot`, `strict`

---

## 6e. `prism.atmo` (Physical Atmosphere LUTs)

* **Default `match`:** `["**/*.atmo.yml", "**/*.atmo.yaml"]`
* **Outputs:** Bruneton/Hillaire `<name>_transmittance.<ext>` and `<name>_multiscatter.<ext>` (`hdr` or `RGBA16F` `ktx2`), plus optional `<name>_atmo.gdshaderinc` LUT sampling helper.
* **Godot 4 `.import` handling:** Preserves lossless HDR import settings (`compress/mode=0`, `mipmaps/generate=false`) and audits LUT `.import` files against accidental VRAM compression.

### `options`
`format`, `emit_gdshaderinc`, `include_output_dir`, `emit_godot_import`

### `budgets`
`max_vram`, `max_file_size`, `strict`

---

## 6f. `prism.vol` (Offline 3D Volumetric Shadows, AO & Dual-Lobe Scatter LUTs)

* **Default `match`:** `["**/*.vol.yml", "**/*.vol.yaml"]`
* **Outputs:** Compact 3D slice-sheet textures (`<name>_occ_pos.<ext>` + `<name>_occ_neg.<ext>` in `six_axis` mode, or `<name>_bent_ao.<ext>` in `bent_ao` mode), optional lossless `128x32` `<name>_scatter_lut.png`, and `<name>_vol.gdshaderinc`.
* **Godot 4 `.import` handling:** Automatically preserves `3d_texture` (`CompressedTexture3D`) and lossless un-mipped scatter LUT `.import` settings, and audits scatter LUT `.import` files against compression/mipmaps (`godot4.vol_lut_compressed`, `godot4.vol_lut_mipmaps`).

### `options`
`format`, `mode`, `scale`, `emit_scatter_lut`, `emit_gdshaderinc`, `include_output_dir`, `emit_godot_import`, `vram_compress`

### `budgets`
`vram_format`, `max_vram`, `max_size`, `max_file_size`, `require_pot`, `strict`

---

## 6g. `prism.lut` (3D & 2D Color Grading LUTs)

* **Default `match`:** `["**/*.lut.yml", "**/*.lut.yaml", "**/*.cube"]`
* **Outputs:** Lossless `CompressedTexture3D` horizontal strip (`3d_strip`) or grid (`3d_grid`) PNGs (or `2d_strip` textures) from `.cube` files or parametric grade recipes, compatible with Godot 4 `Environment.adjustment_color_correction`.
* **Godot 4 `.import` handling:** Preserves `compress/mode=0` and `mipmaps/generate=false` (`3d_texture` for 3D LUTs) and audits against compression (`godot4.lut_compressed`, `godot4.lut_mipmaps`).

### `options`
`size`, `layout`, `format`, `bit_depth`, `emit_godot_import`

### `budgets`
`max_size`, `max_vram`, `max_file_size`, `strict`

---

## 6h. `prism.ibl` (Offline IBL Sky Irradiance, GGX Radiance & BRDF LUT)

* **Default `match`:** `["**/*.ibl.yml", "**/*.ibl.yaml"]`
* **Outputs:** Lossless HDR or multi-mip `RGBA16F` `.ktx2` equirect maps (`<name>_irradiance.<ext>`, `<name>_radiance.<ext>`), optional split-sum GGX `<name>_brdf_lut.png`, and `<name>_ibl.gdshaderinc` with L2 SH coefficients.
* **Godot 4 `.import` handling:** Preserves `compress/mode=0` lossless HDR import rules (`mipmaps/generate=false` on irradiance/BRDF LUT, `mipmaps/generate=true` on radiance) and audits against compression (`godot4.ibl_compressed`, `godot4.ibl_lut_mipmaps`).

### `options`
`format`, `emit_brdf_lut`, `emit_gdshaderinc`, `include_output_dir`, `emit_godot_import`

### `budgets`
`max_size`, `max_vram`, `max_file_size`, `strict`

---

## 6i. `prism.shader` (Shader Cooking & Static GPU Budgets)

* **Default `match`:** `["**/*.gdshader", "**/*.glsl"]`
* **Outputs:** Processed `.gdshader`/`.glsl` files with bundled `#include`s, `#define`/`const` specialization, folded `specialize_uniforms` (`use_baked_*`), and unreachable helper tree-shaking (or non-destructive pass-through when source equals output with no transforms).
* **Cross-file & Godot compiler audit:** `geode check` runs duplicate helper detection when `forbid_duplicate_helpers: true`, and validates compiled `.gdshader` files against headless Godot 4 when `validate_godot: true`.

### `options`
`include_paths`, `defines`, `specialize_uniforms`, `strip_dead_helpers`, `minify`

### `budgets`
`profile`, `max_instance_uniforms`, `warn_instance_uniforms`, `max_uniforms`, `max_samplers`, `max_sampler3d`, `max_varyings`, `max_loop_iterations`, `max_nested_loop_product`, `max_discards`, `warn_discard_on_mobile`, `warn_screen_texture_on_mobile`, `forbid_runtime_baked_branch`, `forbid_duplicate_helpers`, `validate_godot`, `godot_bin`, `strict`

---

## 7. `exec` (Custom CLI / JSON Adapter)

* **Default `match`:** `["**/*"]`
* **Template variables:** `{input}`, `{input_dir}`, `{stem}`, `{ext}`, `{output}`, `{output_dir}`, `{source_root}`, `{res_root}`, `{profile}` (all expanded with quote-context-aware POSIX shell escaping).
* **JSON stdout contract:** Optional JSON object with `"outputs": [...]` and `"diagnostics": [{"severity": "warning|error", "path": "...", "rule": "...", "message": "..."}]`. Exit code `2` on `check_cmd` reports check failure.
* **Auto-inspection & native budgets:** When `category` is `sprite`/`texture`/`atlas` (or output extension is `.png`/`.webp`/`.jpg`/`.tga`), `exec` automatically inspects via `Strata.inspect_file` (`width`, `height`, `vram_bytes`) and enforces `strata.sprite` `budgets:`. When `category` is `audio` (or output extension is `.wav`/`.ogg`/`.flac`/`.aiff`/`.mp3`/`.m4a`), `exec` automatically inspects via `Chime.inspect_file` (`audio_ram_bytes`, `duration_sec`) and enforces `chime.audio` `budgets:`. Both run alongside `options.check_cmd`.

### `options`
`output_ext`, `cook_cmd` (or `command`), `check_cmd`, `category`

### `budgets`
Supports all `strata.sprite` budgets (for sprite/image outputs) and all `chime.audio` budgets (for audio outputs).

---

## 7b. `cmd` (Declarative Custom Command Provider)

Run arbitrary procedural generators, skybox converters, or binary builders as first-class DAG nodes with `.geode-cache/` content-hashed caching:

```yaml
- name: procedural_skybox
  provider: cmd
  depends_on: [sky_lut]
  options:
    command: "tools/gen_sky {inputs} -o {output}"
    inputs: ["raw/sky/*.json", "res://assets/luts/sky.png"]
    outputs: ["res://assets/sky/generated_sky.ktx2"]
    cwd: "."
    env:
      SKY_QUALITY: "high"
```

* **Execution modes:** Aggregate (default, single unit hashing all matched `inputs` and producing `outputs` / `output_globs`) or per-file (`per_file: true`, scanning `source:` like `exec`).
* **Template variables:** `{input}`, `{inputs}`, `{output}`, `{outputs}`, `{output_dir}`, `{source_dir}`, `{source_root}`, `{res_root}`, `{base_dir}`, `{cache_dir}`, `{profile}`, `{pipeline}`, `{stem}`, `{ext}`.
* **Telemetry & checks:** Auto-inspects `.glb`/`.gltf`, raster images, and audio outputs for `geode inspect`, `geode diff`, and per-asset/group budgets, and supports `options.check_cmd` with the same JSON/exit-code contract as `exec`.

### `options`
`command`, `cook_cmd`, `inputs`, `outputs`, `cwd`, `env`, `check_cmd`, `category`, `output_ext`, `per_file` (top-level `command`, `inputs`, and `outputs` on the pipeline entry are also accepted).

---

## 8. Staging Pipelines (`cache://` and `staging: true`)

Any pipeline whose `output` starts with `cache://` or sets `staging: true` on its manifest entry:
* Still executes in topological wave order and runs its own per-pipeline `check` / `budgets:` rules on staged outputs.
* Is excluded globally from `geode inspect` totals, `geode diff` snapshots, duplicate-audit texture directories, and project-wide `max_total_disk` / `max_total_vram` / `max_total_audio_ram` / `max_total_audio_duration` budgets so shipped payload metrics remain exact.

---

## 9. `target: web` (Browser / WebGL2 Games)

Set `target: web` in `geode.yml` with an optional `web:` configuration block:

```yaml
target: web
web:
  emit_manifest: "assets_manifest.json"
  content_hash_filenames: true
  warn_ogg_without_fallback: true   # default true
  max_wav_duration_sec: 3.0         # default 3.0
  max_wav_bytes: "256KB"            # default 256KB
  check_stale_files: true           # default false
```

* **Manifest & cache busting:** `emit_manifest` writes a JSON manifest under `res_root` mapping logical paths to cooked paths, `sha256`, `bytes`, `gzip_bytes`, `pipeline`, `provider`, and `kind` (excluding staging pipelines). Setting `content_hash_filenames: true` emits `<stem>.<8hex><ext>` copies and prunes superseded hashed siblings.
* **Web diagnostics (`geode check`):**
  * `web.ogg_without_fallback`: Warns on `.ogg`/`.oga` audio without a sibling `.mp3` or `.m4a` Safari/iOS fallback.
  * `web.large_uncompressed_wav`: Warns on uncompressed `.wav` files exceeding `max_wav_duration_sec` or `max_wav_bytes`.
  * `web.stale_cooked_file`: When `check_stale_files: true`, warns on unreferenced or stale cooked files in output directories.
* **Transfer telemetry:** `geode inspect` and `geode diff` report `gzip_bytes` / `total_gzip_bytes` / `gzip_delta` when `target: web` is active.

---

## 10. `target: generic` & `target: godot4`

* **`target: generic`:** Engine-agnostic filesystem target with no `.import` enforcement, manifest emission, or engine-specific sidecar audits. Useful for custom engines, standalone asset packs, or raw build artifacts.
* **`target: godot4` (default):** Enables `.import` enforcement, GLB extracted texture syncing, `audit-unused`, and semantic import audits. See the [Manifest Reference](manifest.md#godot-4-configuration-godot) for full `godot:` configuration details.
