# Changelog

All notable changes to `geode` are documented in this file.

## [Unreleased]

## [0.14.0] - 2026-12-23

### Added
* **UE5 target and Interchange sync (`Targets::Unreal5`, `Targets::Unreal5Sync`, `geode sync`):** Added `ue5` target support generating `ue5_import_manifest.json` and UE 5.5+ Interchange `ue5_sync.py` scripts with Nanite, LOD, collision, socket, and material slot metadata.
* **UE5 Phase 1-2 provider options & budgets (`facet.3d`, `crystalline.geo`, `luster.*`, `chime.audio`):** Exposed `.usda` output, `normalize_preset`, `nanite`, UE5 collision/socket conventions, Lumen-safe checks, cm-grid snapping, texel-snapped UV2 padding, PCG metadata export, UE5 mesh/skeleton/UV1 budgets, and UE5 texture/audio defaults.
* **JSON schema sync (`schemas/geode.schema.json`):** Added `ue5` target, `ue5Config`, and all new `facet.3d` and `crystalline.geo` option and budget definitions.

### Changed
* Updated sibling shard constraints to `facet ~> 0.12.0`, `luster ~> 0.15.0`, `chime ~> 0.11.0`, `strata ~> 0.8.1`, `prism ~> 0.6.1`, and `crystalline ~> 0.4.0`.

## [0.12.0] - 2026-12-22

### Added
* **Global image decode limits (`Manifest::DecodeLimitsConfig`, `BuildContext`, `Executor`, `Checker`, `Inspector`):** Added manifest and profile-level `decode_limits` (`max_pixels`, `max_decoded_mb`) scoped across execution, checking, and inspection.
* **New `luster.transform` & `luster.volume` providers (`Providers::LusterTransform`, `Providers::LusterVolume`):** Exposed 2D texture operations (crop, flip, rotate, pad, resize, channel/ORM unpack) and 2D slice sheet to native 3D KTX2 volume conversion with optional 3D mipmaps, plus `height_to_normal`, Toksvig roughness baking, `ktx2_rdo`, `png_compression`, `seam_aware`, and sky sizing/tonemap options in `luster.pbr` and `luster.sky`.
* **Expanded `facet.3d` & `crystalline.geo` support (`Providers::Facet3D`, `Providers::CrystallineGeo`):** Exposed PBR slot/ORM binding, material preservation/replacement options, grounding/pivot/material check budgets, splat/collider budgets, and `uv_channels` inspection telemetry.
* **Expanded `strata.*` 2D art pipeline (`Providers::Strata*`):** Wired 2D bevel/normal generation, `.cube` 3D LUT color grading, fixed palette remapping with Bayer dithering, PNG compression/auto-palette, KTX2/mipmap controls, and palette/max-colors auditing.
* **Expanded `chime.audio` & Godot 4 audio imports (`Providers::ChimeAudio`, `Targets::Godot4`):** Wired `mp3_quality`, time-range slicing, zero-crossing snapping, `loop_find`, `CHIME_*` tag guards, `loop_globs`/`non_loop_globs`, `max_loop_seam_rms_db`, and `godot.audio_import_rules.create_missing`.
* **Expanded `prism.*` providers (`Providers::Prism*`):** Wired `normal_map` overrides in `prism.bake`, space sky cubemap & `sky_format` options in `prism.ibl`, shader uniform checks in `prism.shader`, and mesh voxelization options in `prism.vol`.
* **Legacy imports & JSON Schema (`Manifest::LegacyImports`, `schemas/geode.schema.json`):** Forwarded new `luster.yml`/`chime.yml` options and updated JSON Schema parity for all providers and budgets.

### Changed
* **Dependencies:** Updated sibling shard constraints to `facet ~> 0.10.0`, `luster ~> 0.13.0`, `chime ~> 0.10.0`, `strata ~> 0.8.0`, and `prism ~> 0.6.0` (`crystalline` remains `~> 0.3.0`).

## [0.11.0] - 2026-12-16

### Added
* **`geode sync` & Godot 4 One-Shot Workflow (`Targets::Godot4`, `CLI`):** Added `geode sync` and `geode build --sync-godot` to build pipelines, seed missing `.import` files, invoke headless Godot import, enforce `.import` rules and GLB texture sync, conditionally reimport changed assets, and run `geode check`.
* **Declarative `cmd` Provider (`Providers::Cmd`):** Added built-in `cmd` provider supporting top-level/option `command`, `inputs`, `outputs`, template variable expansion, and working-directory/hook integration.
* **Path Targeting & Filtering (`Core::PathFilter`, `Engine::Planner`, `CLI`):** Added positional `[paths...]` and `-f/--filter` glob filtering across `build`, `sync`, `check`, `inspect`, and `diff`.
* **Per-Asset Overrides & Working-Set Budgets (`Manifest::Schema`, `Manifest::ProfileMerger`, `Reporting::Checker`):** Added `overrides:` on pipelines to selectively override `options`, `budgets`, `depends_on`, and `exclude` per matching asset (wired into unit cache fingerprints), along with working-set group budgets and per-asset checks.
* **Cache Garbage Collection (`Engine::CacheStore`, `Manifest::Schema`, `CLI`):** Added `geode clean --gc` (`--max-age`, `--max-size`) and manifest `max_cache_size` post-build LRU pruning of unreferenced cache blobs.
* **Visual Diff & Ecosystem Benchmarks (`Reporting::VisualDiff`, `Reporting::Diff`, `README.md`):** Added `Reporting::VisualDiff` integration for diff reporting and added ecosystem comparison and benchmark tables to `README.md`.
* **Chime BPM & Interactive Manifest Auditing (`Providers::ChimeAudio`, `Providers::ChimeInteractive`, `Targets::Godot4`):** Wired `bpm`, `beat_count`, and `bar_beats` options in `chime.audio`, `require_beat_sync_bpm` interactive manifest auditing in `chime.interactive`, and BPM/loop `.import` synchronization in `Targets::Godot4`.
* **Cross-Constraint Subpackage Sync (`scripts/sync_subpackages.cr`, `scripts/sync_subpackages_lib.cr`):** Added mutual compatibility resolution and `--verify` checks for sibling `spcbeck/*` constraints.

### Changed
* **Dependencies:** Updated sibling shard constraints to `facet ~> 0.8.0`, `luster ~> 0.12.0`, `chime ~> 0.9.0`, `strata ~> 0.7.1`, and `prism ~> 0.5.1` (`crystalline` remains `~> 0.3.0`).

## [0.10.0-rc.3] - 2026-12-10

### Added
* **`geode doctor` (`Reporting::Doctor`):** Added diagnostic command verifying `-Dexecution_context`, default `-j` worker count, companion shard versions, native codec capabilities, external tools (`rsvg-convert`, `cwebp`, `lame`, `ffmpeg`, `flac`, `godot`, `git`), and manifest/project health (`--profile`, `--strict`, `--json`).
* **`geode completions` (`CLI::Completions`):** Added `bash`, `zsh`, and `fish` completion script generator covering all 11 commands and options.
* **1.0.0 CLI / JSON / Exit-Code Contract:** Added `--strict` (exit `2` on warnings/errors) to `geode build`, `passed` boolean to `Engine::BuildReport` and `Engine::WatchReport`, structured JSON error envelopes (`ErrorEnvelope`) when `--json` is passed on failing invocations, and `System.cpu_count` default worker count (`Geode.default_jobs`) across commands.
* **`geode init` & `geode clean` Upgrades:** Added `--target <godot4|web|generic>` and multi-provider folder detection (`crystalline.geo`, `luster.sky`, `strata.*`, `prism.*`) to `geode init`, plus `--staging`, `--output-root`, and protected-path safety guards to `geode clean` and `CacheStore#clean`.
* **Packaging & Docs:** Updated `packaging/homebrew/geode.rb` (dependencies, `completions`, and test block), `README.md`, and `docs/ci-guide.md`.

### Fixed
* **GLB texture sync stat cache (`Targets::Godot4GlbSync`):** Added a 2-second racy-mtime guard before trusting `(mtime_ms, size)` stat cache shortcuts so back-to-back same-size overwrites within a coarse filesystem mtime tick (e.g., Linux `HZ=250`) are always detected.
* **Ecosystem CI & Dependencies:** Pinned Ameba `v1.7.0` with binary caching and stripped transient Microsoft apt sources on Ubuntu runners across all 7 ecosystem repositories; updated `chime` (`~> 0.6.2`) and `crystalline` (`~> 0.2.1`) constraints.

## [0.10.0-rc.2] - 2026-12-10

### Added
* **`crystalline.geo` UV2 baking controls (`Providers::CrystallineGeo`):** Added `emit_uv2` and `uv2_margin` options (backed by `crystalline ~> 0.2.0` `TEXCOORD_1` atlas packing) along with JSON Schema and docs updates, `variation_pattern` validation, and string-key parameter checks.

### Fixed
* **Cache & staging paths (`BuildContext`, `Cache`, `Executor`):** Fixed `cache://` logical path emission and restoration, redirected staged `--output-root` absolute paths for legacy imports, prevented staging prunes during staged builds or shared staging directories, synchronized shared normal-map cache restores, and re-hashed artifacts modified by `post_hooks`.
* **Watcher & staleness (`Watcher`, `Helpers`, `CLI`):** Deferred dependent waves on initial watch builds, watched `godot.import_config` and `imports.*` manifests for reload, ran `--clean-stale` after rebuilds, skipped symlinks in directory walks, and preserved ledger-recorded paths on `ProviderError` during `clean --stale`.
* **Targets & audits (`Web`, `Godot4`, `Checker`, `UnusedAuditor`):** Scoped web stale-output checks to `--only` and content-hashed siblings, rescued `Prism::Error` during shader checks, partitioned per-pipeline `chime.audio` `loop_globs`/`non_loop_globs` in Godot 4 import enforcement, skipped `output: .` in auto `2d_ui`/`ignore` rules, added `.cs` to unused-reference scanning, and enforced `.godot/imported/` path containment during pruning.
* **Ecosystem dependency bumps:** Updated `luster` (`~> 0.8.1`), `chime` (`~> 0.6.1`), and `crystalline` (`~> 0.2.0`).

## [0.10.0-rc.1] - 2026-12-10

### Added
* **`crystalline.geo` Procedural 3D Geometry Provider (`Providers::CrystallineGeo`):** Integrated the `crystalline` procedural geometry synthesizer (`**/*.cryst.yml`, `**/*.cryst.yaml`, `**/*.geo.yml`, `**/*.geo.yaml`) supporting deterministic variation batching (`variations`, `seed_offset`, `seed_step`, `variation_pattern`, `params` overrides), `Facet.check` budgets & `inspect` telemetry, and `cache://` staging pipelines feeding downstream `facet.3d` waves.
* **Single-Mesh Surface Baking in `facet.3d` (`Providers::Facet3D`):** Wired `Facet::Transforms::Bake` options (`bake_maps`, `bake_size`, `bake_samples`, `bake_bias`, `bake_distance`, `bake_bleed`, `bake_pack_orm`, `bake_format`, `bake_uv_set`, `bake_normal_space`, `bake_embed`, `bake_output_dir`, `bake_curvature_strength`, `bake_ao_strength`) including pre/post-bake optimization ordering and sidecar texture artifact/VRAM tracking.
* **Schema & Docs (`schemas/geode.schema.json`, `docs/providers.md`, `docs/roadmap.md`):** Documented all seventeen built-in providers and updated JSON Schema validation parity.

### Fixed
* **Core Context, Units, Executor, Target & Provider Refinements (`BuildContext`, `Units`, `Executor`, `Godot4`, `Web`, `Facet3D`, `Luster*`, `ChimeAudio`, `StrataHelpers`, `Prism*`):** Hardened unit parsing, path resolution, execution flow, and Godot 4 / Web target handling alongside expanded executor and Godot import specs.
* **Dependencies:** Updated sub-package constraints (`facet ~> 0.6.0`, `luster ~> 0.8.0`, `chime ~> 0.6.0`, `strata ~> 0.6.2`, `prism ~> 0.4.0`, `crystalline ~> 0.1.0`).

## [0.9.1] - 2026-12-09

### Fixed
* **Execution pooling, DAG failure safety & cache hygiene (`Engine::Parallel`, `Engine::Executor`, `Engine::CacheStore`):** Reused a mutex-guarded `ExecutionContext::Parallel` pool, skipped downstream `provider.discover` when upstream dependencies fail under `--keep-going`, preserved prior `pipeline_hashes` on failed pipelines, pruned shrunken unit outputs from `tracked_files` unless still owned by another unit, and cleaned temp files on atomic write/copy errors.
* **Provider concurrency, sidecars & relative inputs:** Capped nested threads (`jobs: 1`) in `StrataAtlas` and `StrataTileSet`, synchronized shared parent normal writes in `LusterPBR`, fixed `PrismIbl` nested `source_sky` resolution, tracked relative `.hdr`/`.vol`/`.cube` inputs, included `staging?` in Prism fingerprints, and recorded `.import` sidecars across Prism providers for cache restore.
* **Godot 4 GLB leftover pruning (`Targets::Godot4`):** Filtered missing/pruned leftover paths from `facet_targets` and scoped semantic import audit inputs after `run_glb_texture_sync`.
* **Dependencies:** Updated sub-package requirements (`facet ~> 0.5.1`, `luster ~> 0.7.1`, `chime ~> 0.5.1`, `strata ~> 0.6.1`, `prism ~> 0.3.0`).

## [0.9.0] - 2026-12-09

### Added
* **`prism.vol` Provider (`Providers::PrismVol`):** Integrated offline 3D directional shadow grids (`six_axis` / `bent_ao`), dual-lobe Henyey-Greenstein scatter LUTs, and upstream `prism.bake` source-volume cache invalidation, plus Godot 4 lossless scatter LUT `.import` auditing (`godot4.vol_lut_compressed`, `godot4.vol_lut_mipmaps`).
* **`prism.lut` Provider (`Providers::PrismLut`):** Integrated Adobe `.cube` and parametric 3D/2D color-grading strip generation with `.cube` source hashing and lossless `3d_texture` `.import` auditing (`godot4.lut_compressed`, `godot4.lut_mipmaps`).
* **`prism.ibl` Provider (`Providers::PrismIbl`):** Integrated L2 SH diffuse irradiance, GGX specular radiance (`hdr` / multi-mip `ktx2`), split-sum BRDF LUT, and `.gdshaderinc` baking with lossless HDR `.import` auditing (`godot4.ibl_compressed`, `godot4.ibl_lut_mipmaps`).
* **Headless Godot Shader Compiler Validation (`prism.shader`):** Added `validate_godot` and `godot_bin` budget keys to `Providers::PrismShader` wired through batched per-pipeline `Prism::Shader::GodotValidator` verification in `Reporting::Checker`.
* **`prism ~> 0.2.0` Procedural Updates:** Includes analytic divergence-free 3D curl noise (`curl3_*`, `fbm_curl3_*`) and the `128³` `nebula_curl` preset in `prism.bake`, plus updated `schemas/geode.schema.json` and `docs/providers.md` for all sixteen built-in providers.

## [0.8.2] - 2026-12-09

### Fixed
* Added missing `libmp3lame-dev` (Linux) and `lame` (macOS) native dependencies to CI, Release, and Update Subpackages workflows for `chime ~> 0.5.0` MP3 encoding, and fixed an Ameba `Style/VerboseBlock` lint error in `Providers::Facet3D`.

## [0.8.1] - 2026-12-09

### Fixed
* Updated `Targets::Godot4` semantic `.import` auditing for `prism.bake` 3D slice-sheet textures to recognize Godot 4's native `importer="3d_texture"` identifier and updated `prism` dependency to `~> 0.1.1`.

## [0.8.0] - 2026-12-09

### Added
* **Prism Shard Integration (`prism ~> 0.1.0` — `prism.bake`, `prism.atmo`, `prism.shader`):**
  * Added built-in `prism.bake` (`Providers::PrismBake`) for offline multi-core 2D and 3D slice-sheet procedural texture generation (`*.prism.yml`) with automatic Godot 4 `texture_3d` / VRAM `.import` preservation.
  * Added built-in `prism.atmo` (`Providers::PrismAtmo`) for Bruneton/Hillaire physical transmittance and multi-scattering LUT precomputation (`*.atmo.yml`) plus matching `.gdshaderinc` helpers and lossless HDR `.import` auditing (`godot4.hdr_lut_compressed`, `godot4.hdr_lut_mipmaps`).
  * Added built-in `prism.shader` (`Providers::PrismShader`) for `#include` bundling (with include-file cache invalidation), `#define`/`const` specialization, balanced `specialize_uniforms` dead-branch & dead-helper stripping, static GPU complexity budgets, and cross-file duplicate helper checking (`forbid_duplicate_helpers`).
  * Updated `schemas/geode.schema.json`, `docs/providers.md`, sibling watch/hook scripts, and `Reporting::Checker` duplicate auditing.

## [0.7.0] - 2026-12-09

### Added
* **Parallel, Cached & Scoped Godot `.import` Operations (`geode imports` / `geode check`):**
  * Added `--jobs N`, `--only NAMES`, `--group/--tag NAMES`, and optional positional `[paths...]` scoping to `geode imports`, plus parallel `.import` scanning and cached GLB sync (`glb_sync_cache.json`).
  * Scoped `geode check --only` / `--tag` / `--group` Godot `.import` auditing strictly to the selected pipelines.
* **First-Class `tags:` / `groups:`, Reusable `templates:`, Profiles & Staged CoW Builds:**
  * Added `tags:`/`groups:` on pipelines, `--tag`/`--group` scoping across `build`, `check`, `inspect`, `diff`, and `imports`, plus `templates:` / `extends:` / `vars:` substitution in `geode.yml` (`Manifest::TemplateResolver`).
  * Added `profiles.*.providers` and `profiles.*.tags` overrides and `geode build --output-root PATH` with optional `--cow` APFS/reflink clone staging (`Engine::Stager`).
* **PCK/Bundle Accounting, Tag Budgets & Unused Asset Auditing:**
  * Added Godot-extracted sibling GLB texture accounting in `inspect` and `diff` without double-counting embedded VRAM, `max_pck_estimate` / `max_bundle_bytes`, and `budgets.by_tag`.
  * Added `geode audit-unused` (`Reporting::UnusedAuditor`, `forbid_unused_assets`, `--fix` / `--clean`) to detect stale extracted GLB textures across `.glb.import`, `.tscn`, `.tres`, `.gd`, and `.json`.
* **Cross-Format Pixel-Hash Deduplication & Full Sub-Shard Integrations (`facet ~> 0.5.0`, `luster ~> 0.7.0`, `chime ~> 0.5.0`, `strata ~> 0.6.0`):**
  * Added `budgets.duplicate_mode: bytes | pixels` delegating to `Facet.audit_dups(..., pixel_hash: true)`.
  * Wired `facet.3d` simplify/LOD protection, `emit_lods`, `lod_output_dir`, `externalize_images`, `check_animation_overlaps`, array `require_node_prefixes`, and `include_metrics`.
  * Wired `luster.pbr` `*_basecolor`/`normal.png`/`include_unmatched` discovery, per-slot max size caps, `ktx2_mode`, native `Luster::Checker` semantic linting (`check_normal_maps`, `check_pbr_channels`, `forbid_unused_alpha`), and `luster.sky` `lossless`.
  * Wired `chime.audio` `bitrate`, `preset`, `lowpass_hz`, `eq`, `compress`, `compress_mode`, `loop_preroll_ms`, `pitch_semitones`, and `loop_globs`, plus `chime.randomizer` `group_suffix_regex` and `weights`.
  * Wired `strata.sprite`/`strata.svg` `lossless`, `overlay_path`/`overlay_fit`, `strip_opaque_alpha`; `strata.atlas` `lossless`, `emit_anchor_metrics`, `emit_caster_mask`, `pivots`, `user_data`; `strata.tileset` `lossless`; native `Strata::Checker` `exact_size` & `aspect_ratio`/`aspect_tol`; plus `LegacyImports` and `schemas/geode.schema.json` updates.

## [0.6.2] - 2026-12-09

### Fixed
* Added `libwebp`/`webp`, `pkg-config`, and `librsvg` native dependencies plus macOS Homebrew `LIBRARY_PATH`/`PKG_CONFIG_PATH` exports in GitHub Actions workflows, and switched `release.yml` from `shards install --production` to `shards install` (`shard.lock` is gitignored).

## [0.6.1] - 2026-12-09

### Fixed
* Removed invalid `>= 1.14.0` constraint from `crystal-lang/install-crystal@v1` in GitHub Actions workflows and replaced missing `crystal-ameba/github-action@v0` with cached Ameba build/lint steps in `ci.yml`.

## [0.6.0] - 2026-12-09

### Added
* **2D Color Quantization, Look-Dev & Godot Atlas Exports (`strata ~> 0.5.1`):**
  * Added `quantize_colors` / `dither` options across `strata.sprite`, `strata.atlas`, `strata.tileset`, and `strata.svg`, plus full look-dev post-processing options on `strata.svg`.
  * Added `companion_suffixes`, `emit_godot_canvas_texture`, `emit_godot_polygon_mesh`, and `polygon_max_vertices` support on `strata.atlas` and pruned stale `cache://` staging files between DAG waves.
* **Co-Development & Release Tooling:** Added `Makefile` (`dev-install`, `watch`, `sync`, `install-hooks`), `scripts/sync_subpackages.cr`, `scripts/watch_dev.cr`, and `.github/workflows/update-subpackages.yml`, and updated subpackage constraints to `facet ~> 0.4.0`, `luster ~> 0.6.0`, `chime ~> 0.4.0`, and `strata ~> 0.5.1`.

### Changed & Fixed
* Extracted shared `StrataHelpers`, disambiguated `group_by_dir` root WorkUnit IDs on collision with pipeline names, and fast-pathed Godot 4 import auditing when `process/fix_alpha_border` is disabled.

## [0.5.0] - 2026-12-08

### Added
* **2D TileSets & SVG UI Icons (`strata.tileset` & `strata.svg`):**
  * Added built-in `strata.tileset` (`Providers::StrataTileSet`) and `strata.svg` (`Providers::StrataSVG`) providers and `cache://` intermediate pipeline staging URIs.
  * Added Aseprite layer/frame/slice options (`frame`, `layers`, `exclude_layers`, `include_hidden`, `extract_slices`) across `strata.sprite`, `strata.atlas`, and `strata.tileset`.
* **Post-Downscale Look-Dev & Framing on `strata.sprite` (via `strata ~> 0.4.0`):**
  * Added `fit_mode` (`stretch`, `cover`, `contain`), linear-light unsharp mask (`sharpen_amount`, `sharpen_radius`, `sharpen_threshold`), radial `vignette` / `vignette_softness`, `corner_radius`, `outline_*`, and `shadow_*` options with updated `schemas/geode.schema.json` and `docs/providers.md`.
* **Audio Upgrades (`chime.audio`):**
  * Enabled `true_peak_limit`, `auto_headroom`, and default `libmpg123` MP3 decoding support, along with updated CI/release workflows and Homebrew formula dependencies.

## [0.4.2] - 2026-12-08

### Fixed
* Support inspecting lossy VP8 WebP imports via `luster ~> 0.5.2`.

## [0.4.1] - 2026-12-08

### Fixed
* `Manifest::Loader.audit`: Warn (`manifest.godot4_unsupported_extension`) when `target: godot4` uses `facet.3d` with `compress: true` (`EXT_meshopt_compression`), which Godot 4's built-in GLTF importer rejects.
* `Engine::Executor`: Record post-cook cache entries when an in-place pipeline (`source == output`) overwrites one of its own inputs so subsequent builds hit cache immediately instead of re-cooking once.
* `Targets::Godot4GlbSync` & `Targets::Godot4`: Remove superseded cross-extension extracted GLB texture leftovers and sibling `.import` sidecars when pruning orphans (`--prune-orphans`).
* `Providers::Facet3D`: Emit `facet.lod_no_reduction` warnings when an LOD tier with `ratio < 1.0` achieves `0%` triangle reduction.
* Bumped `facet` dependency to `~> 0.3.2` (preserving live Godot 4 `.md5` sidecars during orphan import pruning).

## [0.4.0] - 2026-12-08

### Added
* Built-in `chime.randomizer` (`Providers::ChimeRandomizer`) provider for generating Godot 4 `AudioStreamRandomizer` `.tres` variation resources from upstream `chime.audio` outputs, plus `.wave`/`.oga`/conditional `.mp3` support and per-set `budgets.strict` checks.
* Full sub-tool feature parity across providers: `luster` v0.5.0 KTX2 options (`mips`, `pixel_format`, `supercompression`, `bit_depth`) on `luster.pbr` and `luster.sky`; `facet.3d` `replace_images`, `collider`, and `.gltf` external `.bin`/texture sidecar artifact caching; `strata.atlas` `nine_slice_config`, spritesheet slicing (`tile_width`, `tile_height`, `columns`, `rows`, `sheet_margin`, `sheet_spacing`, `sheet_prefix`, `skip_empty`), and `min_width`/`min_height`/`forbid_fully_transparent` budgets.
* Wave-by-wave lazy DAG discovery for `depends_on` pipelines (`Executor.run`, `build`, and `clean --stale`), persisted `pipeline_hashes` in `Cache::Ledger` for stable `--only`/partial cache keys, and `res://` source fallback resolution.

### Fixed
* Merged `strata.*` auto-2D Godot 4 import rules cleanly over both external `godot.import_config` and inline `godot.import_rules` while honoring user exclusions; filtered audio `.import` enforcement/auditing by `exclude`/`ignore` rules.
* Fixed duplicate budget false positives across `_lodN` variants of the same model in `Reporting::Checker` (`canonical_dup_asset_key`).
* Updated `Watcher` stale-output cleanup ordering and config file watching (`anim_config`, `nine_slice_config`, `godot.import_config`, and legacy manifests), legacy `facet_pipeline.json`/`chime.yml`/`luster` import edge cases, and `Godot4GlbSync` image name sanitization.

## [0.3.1] - 2026-12-08

### Fixed
* Respect `2d_ui`, `ignore`, and `exclude` rules from external `godot.import_config` JSON files during Godot 4 semantic import auditing (`Targets::Godot4#resolve_image_rule_kind`).

## [0.3.0] - 2026-12-07

### Added
* Built-in `chime.audio` provider (`Chime::Cooker`, `Chime::Checker`, `Chime::Godot::ImportAuditor`) and `strata.sprite` / `strata.atlas` providers (`Strata::Cooker`, `Strata::Atlas::Packer`, `Strata::Checker`, `Strata::Godot::ImportAuditor`).
* Domain-aware Godot 4 `.import` enforcement: auto-generated `2d_ui` rules for `strata.*` outputs, `Strata::Godot::ImportAuditor` routing for 2D textures, `Chime::Godot::ImportAuditor` in `geode imports`, and cross-audit diagnostic deduplication.
* `--profile` support on `geode imports` and `geode clean`.
* Duplicate detection for `strata.sprite`, `strata.atlas`, and `chime.audio` (`budget.duplicate_audio` / `duplicate_audio_groups`).
* Shell-safe context-aware template expansion (`Helpers.expand_shell_template`) for `exec` commands and `pre_hooks` / `post_hooks`.
* Sibling `.import` sidecar cleanup during `geode clean --stale` on `godot4` targets.
* Aggregate audio telemetry (`audio_ram_bytes`, `duration_sec`) in `geode inspect` / `geode diff` and project budgets (`max_total_audio_ram`, `max_total_audio_duration`).
* CI regression gating flags on `geode diff` (`--max-vram-delta`, `--max-disk-delta`, `--max-triangles-delta`, `--max-draw-calls-delta`, `--max-audio-ram-delta`, `--fail-on-added`, exit code `2`).
* Strict manifest validation (`Loader.validate_providers!`, `Loader.audit` with Levenshtein suggestions and wildcard profile awareness) and [`schemas/geode.schema.json`](schemas/geode.schema.json).
* Portable relative-path cache keys and cross-workspace artifact restoration in `CacheStore`.
* Multi-core `Engine::Parallel` execution for `geode check` and `geode inspect`.
* Build UX flags: `--verbose`, `-q`/`--quiet`, `--keep-going`, and `--include-deps` for `--only`.
* Resilient `geode watch`: `Signal::INT`/`Signal::TERM` traps with shutdown summary, `StopSignal`, `--settle-ms`, `--clean-stale`, `--keep-going`, and transient manifest error recovery.
* GitHub Actions CI & release workflows, Homebrew formula (`packaging/homebrew/geode.rb`), `docs/providers.md`, and `docs/ci-guide.md`.

### Changed
* Updated `geode init` to auto-detect `audio/` and `ui/`/`sprites/` directories and scaffold `chime.audio` / `strata.*` configs.
* Aligned `geode` with `luster` v0.3 (`Luster::Target::Godot4`, `Luster::Severity`, `Luster::Format`, `has_alpha?`, `bleed?`/`emit_material?`/`strict?`).
* Pinned dependency version constraints in `shard.yml`.

## [0.2.0] - 2026-12-07

### Added
* Godot 4 GLB extracted-texture syncing (`geode imports --sync-glb-textures`, `godot.sync_glb_textures`).
* Recursive `luster.pbr` set discovery (`recursive: true`).
* Per-pipeline `max_jobs` concurrency cap in `Executor`.
* Imported `facet` pipeline/budget rule resolution (`imports.facet_pipelines`, `imports.facet_budgets`).

## [0.1.0] - 2026-12-07

### Added
* Initial `geode` asset pipeline orchestrator CLI (`init`, `build`, `check`, `inspect`, `diff`, `watch`, `imports`, `clean`) with `facet.3d`, `luster.pbr`, `luster.sky`, `exec`, content-addressed `.geode-cache/`, and Godot 4 target support.
