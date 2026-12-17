# geode

Unified Crystal asset pipeline orchestrator for [`facet`](https://github.com/spcbeck/facet) (3D / glTF 2.0), [`crystalline`](https://github.com/spcbeck/crystalline) (procedural 3D geometry synthesis), [`luster`](https://github.com/spcbeck/luster) (PBR textures, HDR skyboxes, and Godot 4 materials), [`chime`](https://github.com/spcbeck/chime) (WAV/OGG audio DSP & Godot 4 `.import` auditing), [`strata`](https://github.com/spcbeck/strata) (2D sprites, UI art & MaxRects atlases), [`prism`](https://github.com/spcbeck/prism) (shaders, procedural 2D/3D noise & physical atmosphere LUTs), and extensible game asset tools (`exec` CLI/JSON adapters for custom scripts), with first-class **Godot 4** support.

## Installation & Build

### Prebuilt Binaries (GitHub Releases)

Download the archive for your platform (`geode-linux-x86_64.tar.gz` or `geode-macos-arm64.tar.gz`) from [GitHub Releases](https://github.com/spcbeck/geode/releases), verify against `SHA256SUMS.txt`, and place `geode` on your `PATH`.

### Homebrew

A formula template is provided at [`packaging/homebrew/geode.rb`](packaging/homebrew/geode.rb):

```sh
brew install --build-from-source ./packaging/homebrew/geode.rb
```

### Prerequisites (Build from source)

- Crystal `>= 1.22.0` and a C/C++ toolchain + `cmake` (`facet` builds native extensions via `ext/build_all.sh` during `shards install`)
- `libogg`, `libvorbis`, `libmpg123`, `libmp3lame`, and `libwebp` development libraries (`chime` links against native Vorbis/Ogg, `libmpg123`, and `libmp3lame` for audio; pass `-Dwithout_mpg123` or `-Dwithout_lame` to build without them)

### Build from source

```sh
shards install
shards build --release
```

The standalone binary is placed at `bin/geode`. Multi-core Crystal parallel execution (`Fiber::ExecutionContext::Parallel`) is enabled by default across independent work units.

### Local Co-Development (`shard.override.yml`)

When developing `geode`, `facet`, `crystalline`, `luster`, `chime`, `strata`, and `prism` side-by-side locally, use the `Makefile` targets (which automatically apply `SHARDS_OVERRIDE=shard.override.yml` when `shard.override.yml` is present so symlinks in `lib/` are preserved):

```sh
# Link ../facet, ../crystalline, ../luster, ../chime, ../strata, and ../prism into lib/
make dev-install

# Build release or fast dev binary, or run specs
make build
make build-dev
make test

# Watch src/ and all sibling subpackage src/ directories and auto-rebuild on save
make watch

# Install git post-commit/post-merge/post-checkout hooks in sibling repos to auto-rebuild geode
make install-hooks
```

To check or sync `shard.yml` dependency constraints against released subpackage tags (or local sibling `shard.yml` versions):

```sh
make check-updates
make sync
make sync-local
```

### Automated Subpackage Bumps (GitHub Actions)

[`.github/workflows/update-subpackages.yml`](.github/workflows/update-subpackages.yml) checks for new `spcbeck/*` subpackage tags daily (and can be triggered manually via `workflow_dispatch` or immediately on release via `repository_dispatch` with event type `subpackage-released`), verifies `shards install`, `crystal spec`, and `shards build --release`, and opens/updates a PR on `chore/bump-subpackages`.

- In GitHub repository settings (**Settings → Actions → General → Workflow permissions**), enable **Allow GitHub Actions to create and approve pull requests**.
- Optional: to trigger `geode` immediately when a subpackage cuts a release, add a step to the subpackage's `release.yml` using a PAT/App token stored in `GEODE_DISPATCH_TOKEN`:

```yaml
- name: Notify geode of release
  uses: peter-evans/repository-dispatch@v3
  with:
    token: ${{ secrets.GEODE_DISPATCH_TOKEN }}
    repository: spcbeck/geode
    event-type: subpackage-released
    client-payload: '{"shard": "facet", "version": "${{ github.ref_name }}"}'
```

## CLI Commands

| Command | Purpose |
| :--- | :--- |
| `geode init` | Scaffold a starter `geode.yml` (auto-detecting `godot4`/`web`/`generic` targets, source folders, and legacy configs) |
| `geode build` | Plan DAG waves and cook pipelines incrementally via `.geode-cache/` (supports `[paths...]`, `-f/--filter`, `--sync-godot`, `--strict`, `--keep-going`, `--include-deps`) |
| `geode sync` | One-shot Godot workflow: build, seed initial `.import`s, run headless Godot import, enforce `.import` rules + GLB sync, reimport only if changed, and run `check` |
| `geode check` | Validate per-asset, per-pipeline, working-set group, aggregate VRAM/disk/audio limits, duplicates, and target hygiene rules (supports `[paths...]` and `-f/--filter`) |
| `geode inspect` | Summarize cooked asset metrics across pipelines and optionally write a JSON snapshot (supports `[paths...]` and `-f/--filter`) |
| `geode diff` | Compare current cooked state against a saved snapshot file or `--git-ref` (supports `[paths...]`, `-f/--filter`, `--max-*-delta` / `--fail-on-added`) |
| `geode watch` | Watch `source_root` and `geode.yml` and incrementally re-cook affected pipelines (supports `--clean-stale`, `--settle-ms`, Ctrl-C summary) |
| `geode imports` | Enforce, audit (`--check`), or prune orphaned `.godot/imported/` files in Godot 4 (supports `--profile`) |
| `geode audit-unused` | Detect or prune unreferenced extracted GLB textures in Godot 4 projects |
| `geode clean` | Clear or garbage-collect `.geode-cache/` (`--gc`, `--max-age`, `--max-size`), `cache://` staging dirs (`--staging`), `--output-root`, and/or stale outputs (`--stale`) |
| `geode doctor` | Verify runtime (multi-threaded execution context, default `-j`), companion shard versions, native/CLI tools, and manifest health |
| `geode completions` | Generate `bash`, `zsh`, or `fish` shell completion scripts |

Exit codes: `0` on success, `1` on config/planning/provider/execution/CLI usage error, `2` on budget, `--strict`, or hygiene check violation. When `--json` is passed on a failing invocation, `geode` writes a structured JSON error envelope (`{"passed": false, "error": ..., "kind": ..., "exit_code": ...}`) to `stdout`.

```sh
# Scaffold a starter manifest
geode init --source-root ./assets_src --res-root ./game

# Preview DAG execution waves without cooking
geode build --profile dev --dry-run

# Build release profile in parallel (or target a pipeline/tag + its upstream dependencies)
geode build --profile release --jobs 8
geode build --only hero_ships --include-deps --verbose
geode build --tag ships --include-deps
geode build --profile release --output-root ./dist_stage --cow
geode build --keep-going --quiet

# Run all per-asset, aggregate VRAM/disk, duplicate, and Godot .import checks
geode check --profile release --strict

# Save an inventory snapshot and diff against a baseline or git ref (failing CI on regressions)
geode inspect --snapshot baseline.json
geode diff baseline.json
geode diff --git-ref main --max-vram-delta 10MB --max-triangles-delta 25k --fail-on-added

# Watch for source changes (pruning stale outputs on delete, clean summary on Ctrl-C)
geode watch --profile dev --debounce-ms 250 --clean-stale

# Enforce Godot 4 .import rules, prune orphaned .godot/imported/ files, and audit unused GLB textures
geode imports --prune-orphans
geode audit-unused --prune --dry-run

# Build a single asset or glob, or run one-shot Godot sync
geode build raw/heroes/knight.glb
geode build --sync-godot
geode sync --prune-orphans

# Garbage-collect unreferenced cache blobs or enforce an LRU size/age cap
geode clean --gc --max-age 14d --max-size 4GB
geode clean --stale --staging

# Verify runtime, companion shards, external tools, and generate shell completions
geode doctor --strict
geode completions zsh > _geode
```

## Manifest (`geode.yml`)

A JSON Schema for `geode.yml` validation and editor autocomplete is available at [`schemas/geode.schema.json`](schemas/geode.schema.json).

```yaml
version: 1
target: godot4
source_root: ./assets_src
res_root: ../my_godot_game
cache_dir: .geode-cache

profiles:
  dev:
    pipelines:
      "*":
        options:
          lod_tiers: null
    godot:
      prune_orphans: false
  release:
    pipelines:
      "*":
        options:
          strict: true
    providers:
      facet.3d:
        options:
          format: webp
    godot:
      enforce_imports_on_build: true
      prune_orphans: true
      strict_imports: true

pipelines:
  - name: ship_textures
    provider: luster.pbr
    source: textures/ships
    output: assets/textures/ships
    options:
      recursive: true
      max_size: 2048
      format: png
      normal_convention: dx
      emit_material: true
    budgets:
      max_size: 2048
      require_pot: true

  - name: skyboxes
    provider: luster.sky
    source: skyboxes
    output: assets/skyboxes
    options:
      to: cubemap
      face_size: 512
      mips: true
      pixel_format: rgba16f
      format: ktx2

  - name: hero_ships
    provider: facet.3d
    depends_on: [ship_textures]
    source: models/ships
    output: assets/models/ships
    options:
      dedup: true
      weld: true
      tangents: true
      quantize: true
      format: webp # Use compress: true (EXT_meshopt_compression) only for non-Godot targets such as target: web
      lod_tiers: "0.5@1024,0.2@512"
    budgets:
      deep: true
      max_triangles: "50k"
      max_draw_calls: 20
      require_pow2: true

  - name: ui_sprites
    provider: strata.sprite
    source: ui
    output: assets/ui
    options:
      format: png
      trim: true
      bleed: true
    budgets:
      require_lossless: true

  - name: character_atlas
    provider: strata.atlas
    source: sprites/characters
    output: assets/atlases
    options:
      name: characters
      max_width: 2048
      max_height: 2048
      pot: true
      emit_godot_atlas: true
      emit_godot_sprite_frames: true
    budgets:
      require_pot: true
      require_lossless: true

  - name: sfx
    provider: chime.audio
    source: audio/sfx
    output: assets/audio/sfx
    options:
      format: ogg
      quality: 0.6
      mono: true
      target_lufs: -16.0
      ceiling_db: -1.0
    budgets:
      forbid_clipping: true
      require_mono: true

  - name: custom_data
    provider: exec
    max_jobs: 1 # Optional: serialize single-instance or GPU tools
    source: data/raw
    output: assets/data
    match: ["**/*.csv"]
    options:
      output_ext: ".json"
      cook_cmd: "python3 scripts/compile_table.py {input} {output}"

budgets:
  vram_format: bc7
  max_total_vram: "256MB"
  max_total_disk: "512MB"
  max_total_audio_ram: "64MB"
  max_total_audio_duration: 180.0
  forbid_duplicates: true
  forbid_orphan_imports: true

godot:
  enforce_imports_on_build: true
  sync_glb_textures: true
  prune_orphans: false
  strict_imports: false
  import_rules:
    defaults:
      kind: auto
      compress_mode: 2
      mipmaps: true
      max_size: 2048
    rules:
      - match: "**/*_normal.png.import"
        kind: normal
        normal_map: 1
        extra_params:
          process/normal_map_invert_y: "false"
```

## Benchmarks & Ecosystem Comparison

Measured on macOS (`Darwin 25.6.0 arm64`, Apple M5 10 cores, `-j 10`, `geode 0.10.0-rc.3`) across the `medium` corpus (500 orch files, 60 PBR PNGs, 100 UI sprites, 200 atlas sprites, 50 WAVs, 24 GLBs; 134.97 MB raw; median of 5 timed runs after 2 warmups):

| Workload | `geode` | Competitor Baseline(s) | Result |
| :--- | ---: | :--- | :--- |
| **Audio (`chime.audio`: 50 WAV → -16 LUFS OGG)** | **291.2 ms** (`47.2 MB` RSS) | `make + ffmpeg` (`loudnorm` + OGG): 825.6 ms (`87.9 MB` RSS) | **2.8× faster**, **1.9× lower RSS** |
| **PBR Textures (`luster.pbr`: resize + ORM + normal GL + bleed)** | **708.6 ms** (`36` cooked files) | `make + ImageMagick` (resize only, no ORM/bleed): 1.69 s | **2.4× faster** while performing full PBR packing |
| **2D Sprites & Atlas (`strata.sprite` + `strata.atlas`)** | **449.1 ms** (`38.3 MB` RSS) | PixiJS `AssetPack` (WebP/PNG + 2048 atlas): 1.39 s (`249.4 MB` RSS) | **3.1× faster**, **6.5× lower RSS** |
| **3D glTF Optimize + 2 LODs (`facet.3d`, 24 GLBs → 72 files)** | **67.8 ms** (`24.5 MB` RSS) | `make + gltfpack`: 71.0 ms · `make + gltf-transform` (opt only): 1.51 s | Matches C++ `gltfpack`; **22.3× faster** than `gltf-transform` |
| **Full 5-Pipeline Multi-Domain Build (260 outputs)** | **1.09 s** (`-j 10` cold) · **29.9 ms** (warm) · **29.5 ms** (~1% dirty) | `geode -j 1` cold: 3.91 s | **3.59×** parallel scaling; sub-30 ms warm/incremental |
| **2-Wave Generic `exec` DAG Overhead (500 files × 2 stages)** | **1.55 s** (cold) · **83.7 ms** (warm) | GNU `make`: 1.44 s / 74.6 ms · `ninja`: 877.8 ms / 21.4 ms | Subprocess `exec` overhead tracks `make`; `ninja` faster on raw shell DAGs |
| **CI Validation & Diff Gates (260 cooked assets)** | **96.8 ms** (`check --strict`) · **26.2 ms** (`inspect`) · **25.8 ms** (`diff`) | — | Sub-100 ms budget, duplicate, `.import`, and PR diff gating |

See [`benchmarks/README.md`](benchmarks/README.md) for full Tier 1–3 tables, output parity notes, the ecosystem comparison matrix, and reproduction instructions (`make bench`).

## Library Usage

```crystal
require "geode"

config = Geode.load_manifest("geode.yml", profile: "release")
ctx = Geode::Core::BuildContext.new(config, "geode.yml", profile: "release", jobs: 8)
registry = Geode.default_registry
target = Geode::Targets.resolve(config.target)
cache = Geode::Engine::CacheStore.new(ctx.cache_dir)

plan = Geode::Engine::Planner.plan(ctx, registry)
report = Geode::Engine::Executor.run(plan, ctx, registry, target, cache)
puts "Cooked #{report.cooked_units}, cached #{report.cached_units}"
```

## Documentation

- [Manifest Reference](docs/manifest.md) — templates, tags/groups, profile override precedence, hooks, project/tag budgets, Godot/Web config, legacy imports, and CoW staging
- [Provider Reference](docs/providers.md) — options, budgets, and Godot 4 `.import` rules for all 17 built-in providers
- [Experimental Recipes](docs/recipes/README.md) — ready-to-copy `exec` DAG snippets for NVIDIA NTC, Khronos Slang, and IAMF 2.0
- [CI Asset-Gating Guide](docs/ci-guide.md) — GitHub Actions workflow, `.geode-cache/` caching, and `geode diff` PR regression gates
- [Manifest JSON Schema](schemas/geode.schema.json) — Draft 2020-12 schema for `geode.yml` validation and editor autocomplete
- [Changelog](CHANGELOG.md) — release history and unreleased changes
- [Roadmap](docs/roadmap.md) — completed Phase 1–2 milestones and upcoming Phase 3–4 plans (remote cache, voxelized occlusion, cage baking, engine targets)
