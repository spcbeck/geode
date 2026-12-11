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
