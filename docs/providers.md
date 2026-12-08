# Geode Provider Reference

Geode includes eight built-in providers covering 3D/glTF, PBR textures, HDR skyboxes, audio, 2D sprites/atlases, and external CLI tools. Unknown `options` or `budgets` keys trigger `manifest.unknown_option` / `manifest.unknown_budget` diagnostics during `geode build` and `geode check` (validated against [`schemas/geode.schema.json`](../schemas/geode.schema.json)).

---

## 1. `facet.3d` (3D / glTF 2.0)

* **Default `match`:** `["**/*.glb", "**/*.gltf"]`
* **Outputs:** `<stem><output_ext>` (default `.glb`), plus `<stem>_lod<N><output_ext>` when `lod_tiers` is set.
* **Godot 4 handling:** Embedded GLB textures can be synced against sibling extracted textures via `godot.sync_glb_textures`.

### `options`
* **Output & geometry:** `output_ext`, `dedup`, `weld`, `weld_tolerance`, `reorder`, `prune`, `strip_default_extensions`, `tangents`, `quantize`, `compress`
* **Node joining & preservation:** `join`, `join_keep_nodes`, `join_keep_largest_name`, `preserve_prefixes`, `preserve_nodes`, `preserve_globs`, `preserve_markers`, `preserve_materials`
* **Mesh simplification & LODs:** `simplify_ratio`, `simplify_error`, `simplify_lock_border`, `lod_tiers`, `lod_error`, `lod_lock_border`, `lod_join`, `lod_preserve_prefixes`, `lod_preserve_globs`, `lod_preserve_markers`, `lod_preserve_materials`, `lod_merge_identical_anims`
* **Animation:** `merge_identical_anims`, `anim_resample`, `anim_tolerance`
* **Normalization & colliders:** `normalize`, `normalize_center`, `normalize_ground`, `normalize_scale_to`, `collider`
* **Embedded textures:** `max_texture_size`, `color_max_size`, `normal_max_size`, `orm_max_size`, `emissive_max_size`, `format`, `quality`, `filter`, `pow2`, `lossless`, `lossless_data`, `ktx2_mode`, `renormalize_normals`, `replace_images`

### `budgets`
* **Geometry & draw calls:** `max_triangles`, `min_triangles`, `max_draw_calls`, `max_file_size`, `check_degenerate_tris`, `check_non_manifold`, `strict`, `deep`
* **Textures & UVs:** `max_texture_size`, `require_pow2`, `require_normals`, `require_uvs`, `check_uv_bounds`, `min_uv_utilization`, `max_uv_overlap`, `min_texel_density`, `max_texel_density`, `check_textures`, `check_normal_maps`, `min_texture_std`
* **Hierarchy, scale & animations:** `require_nodes`, `require_animations`, `no_anim_overlaps`, `forbid_node_prefixes`, `require_node_prefixes`, `target_length`, `length_axis`, `length_tol`

---

## 2. `luster.pbr` (PBR Texture Sets)

* **Discovery:** Groups slot-suffixed PBR textures (`albedo`, `normal`, `roughness`, `metallic`, `ao`, `orm`, `emissive`, `height`) into material sets via `Luster::PBR::Detector`.
* **Outputs:** Cooked texture files and optional Godot 4 `.tres` `ORMMaterial3D` resources (`emit_material: true`).
* **Godot 4 `.import` audit:** Checked by `Luster::Godot::ImportAuditor` (`godot4.normal_invert_y`, `godot4.normal_map_disabled`, `godot4.uncompressed_vram`, `godot4.missing_mipmaps`).

### `options`
`recursive`, `format`, `filter`, `normal_convention`, `max_size`, `quality`, `bleed`, `bleed_radius`, `emit_material`, `strict`, `mips`, `pixel_format`, `supercompression`, `bit_depth`

### `budgets`
`vram_format`, `max_vram`, `max_size`, `require_pot`, `strict`

---

## 3. `luster.sky` (HDR Skyboxes & Cubemaps)

* **Default `match`:** `["**/*.hdr", "**/*.png", "**/*.jpg", "**/*.jpeg", "**/*.tga", "**/*.ktx2", "**/*.dds"]`
* **Outputs:** Cubemap/equirect GPU containers (`.ktx2`, `.dds`) or unfolded cross layouts (`cross`, `hcross`, `vcross`, `strip`).

### `options`
`format`, `exposure`, `tonemap`, `to`, `face_size`, `mips`, `quality`, `pixel_format`, `supercompression`, `width`, `height`, `color_space`, `bit_depth`

### `budgets`
`vram_format`, `max_vram`, `max_size`, `require_pot`, `strict`

---

## 4. `chime.audio` (WAV / AIFF / FLAC / OGG Audio DSP)

* **Default `match`:** `["**/*.wav", "**/*.ogg", "**/*.flac", "**/*.aiff", "**/*.aif", "**/*.aifc"]`
* **Outputs:** `<stem>.ogg`, `<stem>.wav`, or `<stem>.aiff`
* **Telemetry:** Reports `audio_ram_bytes` (decoded PCM RAM) and `duration_sec` to `geode inspect`, `geode diff`, and project-wide `max_total_audio_ram` / `max_total_audio_duration` budgets.
* **Duplicate detection:** Acoustic + exact PCM deduplication via `Chime::Deduplicator` when `budgets.forbid_duplicates: true`.
* **Godot 4 `.import` handling:** Enforced by `Chime::Godot::ImportEnforcer` (syncs loop state, `smpl`/`LOOPSTART` offsets, large WAV compression mode, and disables double-processing) and audited by `Chime::Godot::ImportAuditor`.

### `options`
* **Encoding & format:** `format`, `quality`, `bit_depth`, `mono`, `channels`, `auto_mono`, `sample_rate`, `dither`, `preserve_loop_markers`, `verify_encoded`
* **DSP & normalization:** `highpass_hz`, `remove_dc`, `trim_silence`, `trim_threshold_db`, `trim_pad_ms`, `trim_fade_ms`, `fade_in_ms`, `fade_out_ms`, `loop_crossfade_ms`, `auto_loop_crossfade_ms`, `target_lufs`, `target_peak_db`, `ceiling_db`, `no_limiter`

### `budgets`
`max_duration`, `min_duration`, `max_file_size`, `max_ram`, `sample_rate`, `channels`, `require_mono`, `max_peak_db`, `max_true_peak_dbtp`, `min_lufs`, `max_lufs`, `min_rms_db`, `max_rms_db`, `forbid_clipping`, `max_dc_offset`, `max_leading_silence_ms`, `max_trailing_silence_ms`, `forbid_fake_stereo`, `min_stereo_correlation`, `max_loop_seam_db`, `max_lra_lu`, `strict`

---

## 4b. `chime.randomizer` (Godot 4 `AudioStreamRandomizer`)

* **Default `match`:** `["**/*.ogg", "**/*.wav", "**/*.mp3"]`
* **Outputs:** `<prefix>.tres` Godot 4 `AudioStreamRandomizer` resources grouping variation sets (`*_01`, `*_02`, …).

### `options`
`playback_mode`, `random_pitch`, `random_volume_offset_db`, `streams_weight`, `min_group_size`

### `budgets`
None.

---

## 5. `strata.sprite` (2D Sprites & UI Textures)

* **Default `match`:** `["**/*.png", "**/*.webp", "**/*.jpg", "**/*.jpeg", "**/*.tga"]`
* **Outputs:** Cooked 2D image files.
* **Godot 4 `.import` handling:** Output directories automatically receive `2d_ui` import rules (`compress/mode=0`, `mipmaps/generate=false`, `compress/normal_map=0`) and are audited by `Strata::Godot::ImportAuditor` instead of `Luster`.

### `options`
`format`, `quality`, `max_size`, `width`, `height`, `scale`, `filter`, `trim`, `alpha_threshold`, `bleed`, `bleed_radius`, `pot`, `pot_mode`, `margin`, `premultiply_alpha`

### `budgets`
`max_width`, `max_height`, `min_width`, `min_height`, `max_size`, `max_file_size`, `max_ram`, `require_pot`, `require_even_dimensions`, `max_transparent_ratio`, `max_wasted_margin_ratio`, `forbid_unused_alpha`, `forbid_fully_transparent`, `forbid_semitransparent`, `require_lossless`, `strict`

---

## 6. `strata.atlas` (MaxRects 2D Texture Atlases)

* **Default `match`:** `["**/*.png", "**/*.webp", "**/*.jpg", "**/*.jpeg", "**/*.tga"]`
* **Outputs:** `<name>_<page>.<ext>`, optional JSON atlas manifest (`emit_json`), Godot `AtlasTexture` `.tres` (`emit_godot_atlas`), and `SpriteFrames` `.tres` (`emit_godot_sprite_frames`).
* **Godot 4 `.import` handling:** Automatically assigned `2d_ui` rules and audited by `Strata::Godot::ImportAuditor`.

### `options`
`name`, `format`, `max_width`, `max_height`, `padding`, `extrude`, `trim`, `alpha_threshold`, `bleed`, `bleed_radius`, `pot`, `quality`, `emit_json`, `emit_godot_atlas`, `emit_godot_sprite_frames`, `godot_filter_clip`, `anim_config`, `nine_slice_config`, `preserve_subdirs`, `heuristic`, `compact`, `deduplicate`, `allow_rotation`, `clean_stale`, `debug_overlay`, `fps`, `tile_width`, `tile_height`, `columns`, `rows`, `sheet_margin`, `sheet_spacing`, `sheet_prefix`, `skip_empty`

### `budgets`
`max_width`, `max_height`, `min_width`, `min_height`, `max_size`, `max_file_size`, `max_ram`, `require_pot`, `require_even_dimensions`, `require_lossless`, `forbid_fully_transparent`, `max_pages`, `min_fill_ratio`, `strict`

---

## 7. `exec` (Custom CLI / JSON Adapter)

* **Default `match`:** `["**/*"]`
* **Template variables:** `{input}`, `{input_dir}`, `{stem}`, `{ext}`, `{output}`, `{output_dir}`, `{source_root}`, `{res_root}`, `{profile}` (all expanded with quote-context-aware POSIX shell escaping).
* **JSON stdout contract:** Optional JSON object with `"outputs": [...]` and `"diagnostics": [{"severity": "warning|error", "path": "...", "rule": "...", "message": "..."}]`. Exit code `2` on `check_cmd` reports check failure.

### `options`
`output_ext`, `cook_cmd`, `check_cmd`, `category`

### `budgets`
None (`exec` pipelines validate via `options.check_cmd`).
