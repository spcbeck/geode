# Geode Benchmark Suite

Reproducible, zero-dependency benchmark harness for `geode` comparing:

- **Tier 1 — Orchestration & Cache Overhead:** Cold, Warm (0%-dirty), and Incremental (1%-dirty) 2-wave DAG runs (`geode` `exec` vs. GNU `make` and `ninja`).
- **Tier 2 — Real Asset Cooking & Parallel Scaling:**
  - **2a Audio:** `chime.audio` (mono, -16 LUFS, Vorbis OGG) vs. `make + ffmpeg` (or `ffmpeg | oggenc`).
  - **2b PBR Textures:** `luster.pbr` (resize + ORM pack + GL normal + bleed) vs. `make + magick` (resize only).
  - **2c 2D Sprites & Atlases:** `strata.sprite` + `strata.atlas` vs. PixiJS `AssetPack` (when installed).
  - **2d 3D glTF + LODs:** `facet.3d` vs. `gltfpack` / `gltf-transform` (when installed).
  - **2e Full Multi-Domain Scaling:** Cold `-j 1` vs. Cold `-j <CPUs>`, Warm 0%-dirty, and Incremental ~1%-dirty across all 5 pipelines.
- **Tier 3 — CI Gate & Validation:** `geode check --strict`, `geode inspect --snapshot`, and `geode diff`.

## Quickstart

```sh
# Fast verification run (small corpus, 1 warmup, 3 timed runs)
make bench-small

# Medium corpus run
make bench
```

## CLI Options (`benchmarks/run.cr`)

```sh
crystal run --release benchmarks/run.cr -- [options]
  --scale small|medium|large   Corpus size (default: small)
  --warmup N                   Warmup runs per case (default: 1)
  --runs N                     Timed runs per case (default: 3)
  -j N, --jobs N               Parallel jobs (default: host CPU count)
  --tiers 1,2,3                Comma-separated tiers to run
  --geode PATH                 Geode binary (default: ./bin/geode)
  --regenerate                 Force deterministic corpus regeneration
  --hyperfine                  Also export hyperfine JSON if installed
```

Results are written to `benchmarks/results/latest.md`, `benchmarks/results/latest.json`, and timestamped `bench_<YYYYMMDD_HHMMSS>.json` (both `benchmarks/corpus/` and `benchmarks/results/` are gitignored).

## Optional Competitors

Missing optional tools are skipped cleanly and listed in the report. Install any of them to include them automatically:

```sh
brew install ninja hyperfine
npm i -g @assetpack/core @gltf-transform/cli gltfpack
```

*(For native C++ `gltfpack` instead of the npm WASM package, build `zeux/meshoptimizer` with `make gltfpack config=release`.)*

## Output Parity Notes

- **2a Audio:** Both `chime.audio` and `Makefile.audio` target mono, `-16 LUFS` loudness normalization, and Vorbis quality `0.6` / `6`.
- **2b PBR Textures:** `luster.pbr` performs full PBR set detection, ORM channel packing, normal convention enforcement, alpha bleed, and resizing, whereas `Makefile.pbr` (`magick`) only performs resizing—so their output file counts and work performed differ by design.
- **2d 3D Models:** `Makefile.models_gltfpack` generates the base optimized GLB plus 0.5 and 0.2 LOD tiers to match `facet.3d`'s `lod_tiers: "0.5@1024,0.2@512"`.

## Measured Results (`medium` corpus)

- **Host:** `Darwin 25.6.0 arm64` (10 logical CPUs, `-j 10`)
- **Geode:** `geode 0.10.0-rc.3`
- **Corpus:** `medium` (500 orch files, 60 PBR PNGs, 100 UI sprites, 200 atlas sprites, 50 WAVs, 24 GLBs; 134.97 MB raw)
- **Methodology:** 2 warmup run(s), 5 timed run(s); median wall-clock time; Peak RSS via `/usr/bin/time`

### Tier 1 — Orchestration & Cache Overhead

| Suite | Tool | Mode | Median | Min – Max | Peak RSS | Output | Notes |
| :--- | :--- | :--- | ---: | ---: | ---: | ---: | :--- |
| geode (2-wave exec DAG) | `geode` | Cold | **1.55 s** | 1.52 s – 1.64 s | 20.4 MB | 500 files (1.89 MB) | 500 files x 2 stages |
| geode (2-wave exec DAG) | `geode` | Warm (0% dirty) | **83.7 ms** | 83.1 ms – 90.8 ms | 16.6 MB | 500 files (1.89 MB) |  |
| geode (2-wave exec DAG) | `geode` | Incremental (1% dirty) | **110.8 ms** | 102.5 ms – 118.4 ms | 18.0 MB | 500 files (1.89 MB) | 5 dirty sources |
| GNU make (2-stage DAG) | `make` | Cold | **1.44 s** | 1.37 s – 1.67 s | 4.5 MB | 1000 files (3.78 MB) |  |
| GNU make (2-stage DAG) | `make` | Warm (0% dirty) | **74.6 ms** | 74.5 ms – 76.7 ms | 3.6 MB | 1000 files (3.78 MB) |  |
| GNU make (2-stage DAG) | `make` | Incremental (1% dirty) | **74.4 ms** | 73.4 ms – 80.4 ms | 3.6 MB | 1000 files (3.78 MB) | 5 dirty sources |
| Ninja (2-stage DAG) | `ninja` | Cold | **877.8 ms** | 833.5 ms – 1.05 s | 2.8 MB | 1000 files (3.78 MB) |  |
| Ninja (2-stage DAG) | `ninja` | Warm (0% dirty) | **21.4 ms** | 20.7 ms – 22.2 ms | 2.8 MB | 1000 files (3.78 MB) |  |
| Ninja (2-stage DAG) | `ninja` | Incremental (1% dirty) | **20.5 ms** | 19.7 ms – 22.8 ms | 2.8 MB | 1000 files (3.78 MB) | 5 dirty sources |

### Tier 2 — Real Asset Cooking & Parallel Scaling

| Suite | Tool | Mode | Median | Min – Max | Peak RSS | Output | Notes |
| :--- | :--- | :--- | ---: | ---: | ---: | ---: | :--- |
| geode chime.audio (LUFS + OGG) | `geode` | Cold | **291.2 ms** | 274.9 ms – 298.0 ms | 47.2 MB | 50 files (1.22 MB) | mono -16 LUFS, Vorbis q=0.6 |
| make + ffmpeg (loudnorm + OGG) | `make+ffmpeg` | Cold | **825.6 ms** | 781.1 ms – 957.3 ms | 87.9 MB | 50 files (1.47 MB) | mono -16 LUFS, Vorbis q=6 |
| geode luster.pbr (resize+ORM+bleed) | `geode` | Cold | **708.6 ms** | 589.7 ms – 767.4 ms | 329.2 MB | 36 files (18.43 MB) | resize + ORM pack + normal GL + bleed |
| make + ImageMagick (resize only) | `make+magick` | Cold | **1.69 s** | 1.46 s – 1.77 s | 32.3 MB | 60 files (16.38 MB) | resize only (no ORM packing/bleed) |
| geode strata.sprite + strata.atlas | `geode` | Cold | **449.1 ms** | 439.0 ms – 462.7 ms | 38.3 MB | 102 files (2.94 MB) | WebP sprites + 2048 MaxRects atlas |
| PixiJS AssetPack | `assetpack` | Cold | **1.39 s** | 1.35 s – 1.83 s | 249.4 MB | 204 files (10.92 MB) | WebP/PNG UI + {tps} 2048 atlas |
| geode facet.3d (opt + 2 LODs) | `geode` | Cold | **67.8 ms** | 62.8 ms – 106.6 ms | 24.5 MB | 72 files (2.66 MB) | weld+tangents+quantize + 0.5/0.2 LODs |
| make + gltfpack (opt + 2 LODs) | `make+gltfpack` | Cold | **71.0 ms** | 65.8 ms – 72.9 ms | 3.1 MB | 72 files (2.27 MB) |  |
| make + gltf-transform (opt only) | `make+gltf-transform` | Cold | **1.51 s** | 1.45 s – 1.81 s | 131.1 MB | 24 files (525.1 KB) |  |
| geode full pipeline (-j 1) | `geode` | Cold (-j 1) | **3.91 s** | 3.88 s – 4.4 s | 70.4 MB | 260 files (25.24 MB) | all 5 pipelines |
| geode full pipeline (-j 10) | `geode` | Cold (-j 10) | **1.09 s** | 1.01 s – 1.11 s | 369.2 MB | 260 files (25.24 MB) | all 5 pipelines; 3.59x vs -j 1 |
| geode full pipeline (-j 10) | `geode` | Warm (0% dirty) | **29.9 ms** | 28.9 ms – 31.0 ms | 12.5 MB | 260 files (25.24 MB) |  |
| geode full pipeline (-j 10) | `geode` | Incremental (~1% dirty) | **29.5 ms** | 28.1 ms – 30.1 ms | 13.6 MB | 260 files (25.24 MB) | 1 sprite + 1 wav mutated |

### Tier 3 — CI Gate & Validation

| Suite | Tool | Mode | Median | Min – Max | Peak RSS | Output | Notes |
| :--- | :--- | :--- | ---: | ---: | ---: | ---: | :--- |
| geode check --strict | `geode` | Budget & duplicate audit | **96.8 ms** | 89.2 ms – 103.9 ms | 28.7 MB | 260 files (25.24 MB) |  |
| geode inspect --snapshot | `geode` | Inventory snapshot | **26.2 ms** | 24.7 ms – 28.5 ms | 14.0 MB | 260 files (25.24 MB) |  |
| geode diff <baseline> | `geode` | Regression diff gate | **25.8 ms** | 25.1 ms – 27.5 ms | 14.7 MB | 260 files (25.24 MB) |  |

## Ecosystem Comparison

| Capability | `geode` | GNU `make` / `ninja` + shell scripts | PixiJS `AssetPack` | Engine Importers (Godot / Unity) |
| :--- | :---: | :---: | :---: | :---: |
| **In-process multi-domain asset cooking** *(3D, PBR, audio, 2D, shaders)* | Yes | No (spawns external CLIs per file) | Partial (2D/audio/basic assets) | Partial (import-time only) |
| **DAG wave orchestration & `cache://` staging** | Yes | Yes (Makefile / build.ninja) | No (linear pipe plugins) | No |
| **Per-pipeline & aggregate VRAM/disk budgets** | Yes (`geode check`) | No | No | No |
| **Cross-build inventory diff & PR regression gates** | Yes (`geode inspect` / `diff`) | No | No | No |
| **Godot 4 `.import` enforcement & orphan pruning** | Yes | No | No | Built-in (GUI-coupled) |
| **Content-addressed incremental cache** | Yes (`.geode-cache/`) | Mtime-based (`make`/`ninja`) | Yes (manifest cache) | Engine cache |
