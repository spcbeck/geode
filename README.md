# geode

Unified Crystal asset pipeline orchestrator for [`facet`](https://github.com/spbeck/facet) (3D / glTF 2.0), [`luster`](https://github.com/spbeck/luster) (PBR textures, HDR skyboxes, and Godot 4 materials), and extensible game asset tools (`exec` CLI/JSON adapters for audio, 2D sprites, and custom scripts), with first-class **Godot 4** support.

## Installation & Build

### Build from source

```sh
shards install
shards build --release -Dexecution_context
```

The standalone binary is placed at `bin/geode`. Compiling with `-Dexecution_context` enables multi-core Crystal parallel execution across independent work units.

### Local Co-Development (`shard.override.yml`)

When developing `geode`, `facet`, and `luster` side-by-side locally, copy `shard.override.yml.example` to `shard.override.yml` (gitignored) and install with `SHARDS_OVERRIDE`:

```sh
cp shard.override.yml.example shard.override.yml
SHARDS_OVERRIDE=shard.override.yml shards install
shards build --release -Dexecution_context
```

## CLI Commands

| Command | Purpose |
| :--- | :--- |
| `geode init` | Scaffold a starter `geode.yml` (auto-detecting `project.godot` and legacy configs) |
| `geode build` | Plan DAG waves and cook pipelines incrementally via `.geode-cache/` |
| `geode check` | Validate per-pipeline budgets, aggregate VRAM/disk limits, duplicates, and Godot `.import` rules |
| `geode inspect` | Summarize cooked asset metrics across all pipelines and optionally write a JSON snapshot |
| `geode diff` | Compare current cooked state against a saved snapshot file or `--git-ref` |
| `geode watch` | Watch `source_root` and `geode.yml` and incrementally re-cook affected pipelines |
| `geode imports` | Enforce, audit (`--check`), or prune orphaned `.godot/imported/` files in Godot 4 |
| `geode clean` | Clear `.geode-cache/` entries/blobs and/or remove stale cooked outputs (`--stale`) |

Exit codes: `0` on success, `1` on config/planning/execution error, `2` on budget or hygiene check violation.

```sh
# Scaffold a starter manifest
geode init --source-root ./assets_src --res-root ./game

# Preview DAG execution waves without cooking
geode build --profile dev --dry-run

# Build release profile in parallel
geode build --profile release --jobs 8

# Run all per-asset, aggregate VRAM/disk, duplicate, and Godot .import checks
geode check --profile release --strict

# Save an inventory snapshot and diff against a baseline or git ref
geode inspect --snapshot baseline.json
geode diff baseline.json
geode diff --git-ref main

# Watch for source changes
geode watch --profile dev --debounce-ms 250

# Enforce Godot 4 .import rules and prune orphaned .godot/imported/ files
geode imports --prune-orphans

# Clean stale cooked outputs after removing source assets
geode clean --stale
```

## Manifest (`geode.yml`)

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
          compress: false
          lod_tiers: null
    godot:
      prune_orphans: false
  release:
    pipelines:
      "*":
        options:
          compress: true
          strict: true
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
      compress: true
      lod_tiers: "0.5@1024,0.2@512"
    budgets:
      deep: true
      max_triangles: "50k"
      max_draw_calls: 20
      require_pow2: true

  - name: sfx
    provider: exec
    max_jobs: 1 # Optional: serialize single-instance or GPU tools
    source: audio/sfx
    output: assets/audio/sfx
    match: ["**/*.wav"]
    options:
      output_ext: ".ogg"
      cook_cmd: "ffmpeg -y -i {input} -c:a libvorbis -q:a 6 {output}"

budgets:
  vram_format: bc7
  max_total_vram: "256MB"
  max_total_disk: "512MB"
  forbid_duplicates: true
  forbid_orphan_imports: true

godot:
  enforce_imports_on_build: true
  sync_glb_textures: true
  prune_orphans: false
  strict_imports: false
```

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
