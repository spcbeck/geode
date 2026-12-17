# Geode Manifest & Workflow Reference (`geode.yml`)

This guide documents the structure, templating, profile overrides, hooks, budgets, target configuration, legacy imports, and staging workflows supported by `geode.yml` (validated against [`schemas/geode.schema.json`](../schemas/geode.schema.json)).

---

## Top-Level Keys

| Key | Type | Default | Description |
| :--- | :--- | :--- | :--- |
| `version` | `integer` | *(required)* | Manifest schema version (`1`). |
| `target` | `string` | `"godot4"` | Target runtime: `"godot4"`, `"web"`, or `"generic"`. |
| `source_root` | `string` | `"."` | Root directory for raw source assets. |
| `res_root` | `string` | `"."` | Output root directory (`res://` for Godot 4, `dist/` for Web). |
| `cache_dir` | `string` | `".geode-cache"` | Content-addressed cache, ledger, and `cache://` staging root. |
| `max_cache_size` | `byteSize \| null` | `null` | Optional `.geode-cache/` size cap pruned via post-build LRU GC. |
| `snapshot_path` | `string \| null` | `null` | Default inventory snapshot JSON path used by `geode diff`. |
| `imports` | `object` | — | Legacy `luster`, `chime`, and `facet` config imports. |
| `templates` | `object` | `{}` | Reusable pipeline templates referenced via `extends:`. |
| `profiles` | `object` | `{}` | Named build profile overrides (e.g., `dev`, `release`). |
| `pipelines` | `array` | `[]` | Asset processing pipelines executed in topological wave order. |
| `budgets` | `object` | — | Project-wide and per-tag aggregate limits & hygiene rules. |
| `godot` | `object` | — | Godot 4 `.import`, GLB sync, and orphan pruning policy. |
| `web` | `object` | — | Web/WebGL2 manifest emission, hashing, and audio checks. |

---

## Reusable Templates (`templates:`, `extends:`, `vars:`)

Define shared pipeline blueprints under `templates:` and inherit them in `pipelines:` (or in another template) with `extends:`.

```yaml
templates:
  base_2d:
    provider: strata.sprite
    tags: [ui]
    options:
      format: png
      bleed: true
    budgets:
      require_lossless: true

  hud_icon:
    extends: base_2d
    source: ui/icons/{group}
    output: assets/ui/{group}
    options:
      max_size: 128

pipelines:
  - name: combat_icons
    extends: hud_icon
    vars:
      group: combat
    tags: [hud]        # merged with inherited [ui] -> [ui, hud]
    options:
      bleed: null      # removes inherited `bleed` option
```

Resolution rules (`Manifest::TemplateResolver`):

* **Placeholder syntax:** Both `{var}` and `${var}` are expanded recursively across `source`, `output`, `command`, `inputs`, `outputs`, `tags`, `groups`, `match`, `exclude`, `depends_on`, `pre_hooks`, `post_hooks`, `options`, `budgets`, and `overrides`.
* **Automatic `{name}` variable:** Every pipeline automatically binds `{name}` to its own `name` field unless overridden in `vars:`.
* **Template inheritance:** Templates may `extends:` other templates (inheritance cycles raise a configuration error).
* **Merge behavior:** `options`, `budgets`, and `vars` deep-merge; `tags` and `groups` concatenate with duplicates removed; scalar fields (`provider`, `source`, `output`, `match`, `exclude`, `depends_on`, `staging`, `max_jobs`, `pre_hooks`, `post_hooks`) override; setting any non-tag field to `null` deletes the inherited value.

---

## Pipeline Entries, Tags/Groups & Shell Hooks

Each entry in `pipelines:` supports:

* **Required fields** (either directly or resolved from a template): `name`, `provider`, plus `source` and `output` (optional for `provider: cmd` when `options.inputs` / `options.outputs` or top-level `inputs` / `outputs` are given).
* **Selection & DAG fields:** `match`, `exclude`, `depends_on`, `staging` (`true` or `output: cache://...`), `max_jobs` (per-pipeline concurrency cap).
* **Tags & groups:** `tags` and `groups` (alias merged into `all_tags`). Filter any scoped CLI command (`build`, `sync`, `check`, `inspect`, `diff`, `imports`, `audit-unused`) with `--tag NAME`, `--group NAME`, `--only NAME`, `--include-deps`, positional `[paths...]`, or `-f/--filter PATTERN`.
* **Per-asset overrides (`overrides:`):** Override `options` and/or `budgets` selectively for matching files inside a pipeline without splitting it into multiple pipelines:

```yaml
- name: textures
  provider: luster.pbr
  source: raw/textures
  output: assets/textures
  options:
    max_size: 1024
  overrides:
    - match: "**/atlas_*"
      options:
        max_size: 2048
    - match: ["hero_*", "boss_*"]
      exclude: ["*_lod*"]
      budgets:
        max_asset_vram: "8MB"
```

Overrides are applied in order on top of pipeline/profile defaults (setting a key to `null` removes it) and feed directly into per-asset cache fingerprints and `geode check`.
* **Provider configuration:** `options` and `budgets` (see [Provider Reference](providers.md)).
* **Shell hooks:** `pre_hooks` (run before cooking) and `post_hooks` (run after cooking) execute shell commands per work unit using quote-context-aware POSIX escaping (`Helpers.expand_shell_template`):
  * Available placeholders: `{input}`, `{input_dir}`, `{stem}`, `{ext}`, `{output}`, `{output_dir}`, `{source_root}`, `{res_root}`, `{profile}`.
  * Files modified or created by `post_hooks` are automatically re-hashed before saving to `.geode-cache/`.

---

## Named Profiles (`profiles:`) & Override Precedence

Profiles under `profiles:<name>` can override `pipelines`, `providers`, `tags`, `budgets`, `godot`, and `web`.

```yaml
profiles:
  release:
    pipelines:
      "*":
        options:
          strict: true
      "hero_*":
        options:
          lod_tiers: "0.5@1024,0.2@512"
      sfx:
        options:
          quality: 0.8
    providers:
      facet.3d:
        options:
          format: webp
    tags:
      ships:
        budgets:
          max_triangles: "50k"
    godot:
      enforce_imports_on_build: true
      prune_orphans: true
      strict_imports: true
```

When a profile is active (`--profile NAME`), overrides are applied to each pipeline in the following order (later rules win; `null` deletes an inherited option or budget key):

1. `pipelines["*"]` (global wildcard)
2. `providers[<provider>]`, then `pipelines["provider:<provider>"]`
3. `tags[<tag>]`, then `pipelines["tag:<tag>"]` (for each tag/group on the pipeline)
4. Specific pipeline name globs in `pipelines` (sorted from broader to narrower)
5. Exact pipeline name `pipelines[<name>]`

Note that keys introduced only via wildcard/tag entries (`*`, `tag:*`, `tags`, or globs) do not trigger `manifest.unknown_option` / `manifest.unknown_budget` diagnostics on pipelines whose provider doesn't recognize them, whereas exact pipeline/provider overrides are strictly validated.

---

## Project-Wide Budgets (`budgets:`) & Per-Tag Caps (`by_tag:`)

Configure aggregate limits across all non-staging pipelines under top-level `budgets:` (or per-profile `profiles.<name>.budgets:`):

```yaml
budgets:
  vram_format: bc7
  max_total_vram: "256MB"
  max_total_disk: "512MB"
  max_pck_estimate: "384MB"
  max_bundle_bytes: "384MB"
  max_total_audio_ram: "64MB"
  max_total_audio_duration: 180.0
  max_asset_vram: "16MB"
  max_asset_disk: "8MB"
  max_asset_audio_ram: "4MB"
  max_asset_pck: "8MB"
  forbid_duplicates: true
  duplicate_mode: pixels         # "bytes" (default) or "pixels"
  forbid_orphan_imports: true
  forbid_unused_assets: true
  by_tag:
    ships:
      max_total_vram: "96MB"
      max_total_disk: "128MB"
      max_pck_estimate: "128MB"
      max_bundle_bytes: "128MB"
      max_total_audio_ram: "16MB"
      max_total_audio_duration: 45.0
      max_asset_vram: "12MB"
  groups:
    sector_alpha_streaming:
      match: ["assets/zones/alpha/**", "assets/shared/**"]
      max_total_vram: "64MB"
      max_asset_vram: "8MB"
```

* `max_asset_vram`, `max_asset_disk`, `max_asset_audio_ram`, and `max_asset_pck` cap individual assets (and can also be set or raised per-pipeline / per-override inside `budgets:`).
* `duplicate_mode: pixels` delegates image duplicate detection to `Facet.audit_dups(..., pixel_hash: true)` to catch identical pixel payloads across different file formats/encodings.
* `forbid_unused_assets: true` fails `geode check` on `target: godot4` if unreferenced extracted GLB textures exist (same scanner as `geode audit-unused`).
* `by_tag` enforces independent aggregate and per-asset caps on pipelines carrying each tag/group.
* `groups` defines working-set budgets using `match` globs, `tags`, and/or `pipelines` selectors so streamed open-world zones can be bounded independently of the full on-disk total.

---

## Godot 4 Configuration (`godot:`)

When `target: godot4` (the default), the `godot:` block controls `.import` enforcement, GLB texture syncing, and orphan cleanup:

* **Policy flags:**
  * `enforce_imports_on_build` (`bool`): Enforce `.import` rules automatically at the end of `geode build`.
  * `seed_imports` (`bool`): Generate valid initial `.import` sidecars (VRAM compression, loop flags) for newly cooked assets before Godot's import pass.
  * `godot_bin` (`string`): Explicit path or executable name for Godot 4 (`geode sync` / `geode build --sync-godot`).
  * `sync_glb_textures` (`bool`): Sync stale extracted GLB textures from embedded GLB payloads.
  * `prune_orphans` (`bool`): Remove unreferenced files in `.godot/imported/` during `geode imports` / build enforcement.
  * `strict_imports` (`bool`): Treat `.import` audit warnings as errors.
  * `fail_unknown_imports` (`bool`): Fail when `.import` files match no rule.
  * `import_config` (`string`): Path to an external `godot_import_config.json` file.
* **Inline image rules (`import_rules:`):**
  * `defaults` & `rules[]`: Each rule supports `match`, `kind`, `compress_mode`, `mipmaps`, `normal_map`, `max_size`, `orm_max_size`, and `extra_params` (key/value map written to `[params]`).
  * `exclude` (`string[]`) & `extensions` (`string[]`).
* **Audio import rules (`audio_import_rules:`):**
  * `loop_globs`, `non_loop_globs`
  * `large_wav_ram_threshold` (byte size, e.g. `"512KB"`), `large_wav_compress_mode`, `small_wav_compress_mode`
  * `enforce_non_loop_off`, `disable_godot_dsp`, `sync_wav_loop_markers`

Related CLI commands:

* `geode sync [paths...] [--godot-bin PATH] [--no-build] [--no-check] [--no-seed-imports] [--prune-orphans] [--strict]`
* `geode build --sync-godot [paths...] [--godot-bin PATH]`
* `geode imports [paths...] [--only NAMES] [--tag NAMES] [--output-root PATH] [--check] [--dry-run] [--prune-orphans] [--strict] [--fail-unknown] [--sync-glb-textures | --no-sync-glb-textures]`
* `geode audit-unused [paths...] [--only NAMES] [--tag NAMES] [--output-root PATH] [--prune] [--dry-run] [--strict]`
* `geode clean [--gc] [--max-age 7d] [--max-size 2GB] [--stale] [--staging] [--dry-run]`

---

## Web & Generic Targets (`web:`)

* **`target: web`:** Configures browser/WebGL2 manifest emission (`emit_manifest`), content-hashed output copies (`content_hash_filenames`), Safari/iOS `.ogg` fallback warnings (`warn_ogg_without_fallback`), uncompressed WAV thresholds (`max_wav_duration_sec`, `max_wav_bytes`), and stale output auditing (`check_stale_files`). See [Provider Reference — `target: web`](providers.md#9-target-web-browser--webgl2-games) for details.
* **`target: generic`:** Engine-agnostic filesystem output with no `.import` rules, manifest generation, or engine sidecar checks.

---

## Legacy Tool Config Imports (`imports:`)

Existing `luster`, `chime`, and `facet` manifests can be composed directly into `geode.yml` without rewriting them:

```yaml
imports:
  luster_manifests:
    - legacy/luster.yml
  chime_manifests:
    - legacy/chime.yml
  facet_pipelines:
    - legacy/facet_pipeline.json
  facet_budgets:
    - legacy/facet_budgets.json
```

Imported `luster.yml` sets become `luster.pbr` pipelines and imported `chime.yml` sets become `chime.audio` (plus `chime.randomizer` when `emit_randomizer: true`) pipelines. Colliding pipeline names raise a configuration error.

---

## Staged & Copy-on-Write Builds (`--output-root`, `--cow`)

To build into an isolated staging directory instead of mutating `res_root` in place (for export packaging, CI comparisons, or clean dist bundles):

```sh
# Clone res_root with APFS/reflink CoW into ./dist_stage and cook release assets there
geode build --profile release --output-root ./dist_stage --cow

# Check or enforce imports against the staged root
geode check --profile release --output-root ./dist_stage
geode imports --profile release --output-root ./dist_stage --check

# Clean a staged output directory (protected against deleting res_root, source_root, cache_dir, or manifest dir)
geode clean --output-root ./dist_stage
```

On macOS (`cp -cR`) and Linux (`cp --reflink=auto -a`), `--cow` uses filesystem copy-on-write clones when supported and falls back to standard recursive copying otherwise.
