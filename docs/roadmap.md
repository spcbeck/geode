# Geode Ecosystem Roadmap

This document tracks planned architectural additions across `geode` and its sibling packages: what belongs inside existing tools versus what warrants a dedicated new sibling tool.

## Overview & Current Baseline

The suite currently centers on orchestrated asset cooking, optimization, and engine validation:

- **`geode` `0.10.0-rc.3`** — Unified asset pipeline orchestrator (`godot4`, `web`, and `generic` targets) coordinating **17 built-in providers** (`facet.3d` with single-mesh surface baking, `crystalline.geo`, `luster.pbr`, `luster.sky`, `chime.audio`, `chime.randomizer`, `strata.sprite`, `strata.atlas`, `strata.tileset`, `strata.svg`, `prism.bake`, `prism.atmo`, `prism.vol`, `prism.lut`, `prism.ibl`, `prism.shader`, and `exec`), `cache://` staging pipelines, tags/templates/profiles, APFS `--cow` staging, pixel-hash duplicate checking, headless Godot shader validation (`validate_godot`), `geode audit-unused`, `geode doctor`, `geode completions`, and the frozen 1.0.0 CLI/JSON contract.
- **`facet` `~> 0.6.0`** — Fast native glTF 2.0 / GLB analyzer, optimizer, UV surface baker (`facet bake`), LOD generator, GPU instancer, collider builder, and diff/audit CLI.
- **`crystalline` `~> 0.2.1`** — Deterministic procedural 3D geometry synthesizer (`*.cryst.yml` / `*.geo.yml`) with spline sweeping, ear-clipping polygon extrusion, UV2 atlas packing (`emit_uv2`), and `.glb` output.
- **`luster` `~> 0.8.1`** — PBR texture set pipeline, channel/ORM packer, normal operations, mip/KTX2 compression, and HDR skyboxes.
- **`strata` `~> 0.6.2`** — 2D/UI sprites, `.aseprite` slicing, SVG rasterization, MaxRects atlases, extruded tilesets, and Godot `.tres` generation.
- **`chime` `~> 0.6.2`** — Audio mastering DSP (LUFS/true-peak limiting, loop crossfading/pre-roll, onset slicing, WAV/OGG/FLAC/AIFF/MP3 encoding) and Godot `AudioStreamRandomizer` `.tres` generation.
- **`prism` `~> 0.4.0`** — Offline procedural 2D/3D textures, physical atmosphere LUTs, six-axis volumetric shadows/AO, grading LUTs, L2 SH IBL maps, and Godot `.gdshader` specialization/static GPU budgets.

With Phase 1 (`facet bake` UV surface baking) and Phase 2 (`crystalline` / `crystalline.geo` procedural 3D geometry synthesis) shipped in `v0.10.0-rc.1`–`rc.3`, the remaining queued roadmap gaps focus on distributed remote build caching, mesh-voxelized 3D crevice occlusion, high-to-low-poly cage baking, and additional engine targets.

---

## 1. Shipped Sibling Package (Phase 2 — Completed) — `crystalline` (Procedural 3D Geometry Generator)

Unlike `facet` (which ingests, inspects, simplifies, packs, and validates existing glTF 2.0 files), **generating procedural 3D geometry from rules, recipes, and spatial inputs** is a distinct authoring domain implemented in its own standalone Crystal shard (`crystalline` at sibling repo `../crystalline`) and corresponding `geode` provider (`crystalline.geo`).

### Rationale for a Separate Package

- Keeps `facet` focused strictly on glTF 2.0 geometry/texture optimization and compliance without bloating it with domain-specific botanical, architectural, or hard-surface rulesets.
- Lets upstream world generators (whether standalone `crystalline` CLI users or `geode` pipelines targeting `cache://` staging) share deterministic seed/recipe-driven 3D synthesis without duplicating math, spline sweeping, ear-clipping triangulation, or glTF writer primitives.
- Pairs cleanly with `geode` DAG waves: generate procedural `.glb` meshes into `cache://` -> optimize, bake self-AO/curvature, instance, generate LODs, and validate budgets in downstream `facet.3d` and `luster.pbr` pipelines.

### Architecture (`crystalline`)

- **`Crystalline::Geometry`:** Indexed mesh builder, parallel-transport Catmull-Rom spline sweeper, ear-clipping polygon extruder, oriented box/prism primitives, smooth/flat normal computation, and automatic box/planar/cylindrical/UV2 (`TEXCOORD_1`) generators.
- **`Crystalline::Generators`:** Parametric architecture/facades (cornices, trim, porches/steps, roofs), multi-order recursive botanical trees/shrubs/sprays, and hard-surface orthogonal trusses & scaffolding assemblies.
- **`Crystalline::Recipe`:** Declarative `*.cryst.yml` / `*.geo.yml` YAML schema + deterministic `UInt64` seed hashing for repeatable batch variation.
- **`Crystalline::GlbWriter`:** Self-contained binary glTF 2.0 / `.glb` exporter writing directly to output directories or `geode` `cache://` staging for downstream `facet.3d` (`simplify`, `bake`, `lod` with material/prefix protection, `instance` via `EXT_mesh_gpu_instancing`) and `luster.pbr`.

### Shipped Capabilities

- **Declarative Recipe / YAML + Seed-Driven Synthesis (`*.cryst.yml` / `*.geo.yml` / `crystalline` CLI):** Deterministic offline `.glb` output suitable for static pre-runtime builds as well as variation batching (`variations`, `seed_offset`, `seed_step`, `variation_pattern`, `params` overrides).
- **UV2 Atlas Packing (`emit_uv2`, `uv2_margin`):** Automatic `TEXCOORD_1` non-overlapping UV2 unwrapping added in `crystalline ~> 0.2.0` / `geode v0.10.0-rc.2` for downstream surface baking and lightmapping.
- **Parametric Architecture & Urban Structures:** Extruded footprint facades, cornice/trim/eaves profiles, grounded porch/stair/stoop helpers, rooftops, and modular streetscape hardware.
- **Recursive Botanical & Organic Branching:** Multi-order spline-swept skeletal trunks, bifurcating scaffold boughs, fine twiglets, and layered canopy/needle foliage sprays.
- **Hard-Surface Structural Assemblies:** Orthogonal 3D truss bays, scaffolding lattices, girder skeletons, and modular megastructure cutouts (enabling rich LOD0 3D trusses that fall back cleanly to alpha-card lattices in LOD1/LOD2).
- **Direct `geode` Integration (`crystalline.geo`):** A `cache://`-capable provider emitting raw `.glb` assets straight into `facet.3d` and `luster.pbr`.

---

## 2. Per-Package Additions (Extending Existing Tools)

Capabilities that operate directly on existing glTF meshes, textures, shaders, audio clips, or build manifests fit cleanly inside existing packages instead of creating extra repositories to maintain.

### `facet` — Surface Baking & Geometry Transforms

- **`facet bake` — Single-Mesh UV Surface Baking (Phase 1 — Completed):**
  - CPU BVH raycaster + conservative UV rasterizer + UV island margin dilation (bleed) operating directly on a single `.glb` file.
  - Generates **self-ambient occlusion (AO)**, **curvature**, **thickness**, and **bent-normal** maps (or packs directly into ORM channels).
  - Exposing `facet bake` as a first-class CLI subcommand inside `facet` gives external developers a fast standalone CLI surface baker—without needing `geode`—while reusing `facet`'s existing glTF 2.0 parser, tangent frames, image codecs, and CI infrastructure.
- **`facet bake --high` — High-to-Low-Poly Cage Baking (Medium-Term / Optional):**
  - Cage-projected tangent-space normal, height, and displacement map baking from high-poly source meshes onto UV-unwrapped low-poly `.glb` targets for workflows replacing Blender/Substance baking.
- **Draco Geometry Transform Support (Low Priority):**
  - Vendor the C++ Draco decoder/encoder under `ext/` alongside `meshopt` and `basisu` so `weld`, `join`, `simplify`, `reorder`, `tangents`, `quantize`, and `compress` no longer skip Draco-compressed primitives (`draco_primitives_skipped`).

### `prism` — Volumetric Mesh & Surface Shading Extensions

- **Mesh-Voxelized 3D Crevice Occlusion (`prism.vol`):**
  - Optional GLB voxelization inside `prism.vol` (consuming geometry via `facet`'s shared loader) to bake compact 3D directional (`six_axis`) or bent-AO LUTs for large concave/cutaway megastructures without manual volume authoring.

### `chime` — Spatial Audio DSP Extensions

- **FFT Convolution & HRTF Filter Baking (Low Priority):**
  - Optional impulse-response (IR) convolution reverb and offline spatial HRTF pre-baking inside `chime cook` alongside LUFS normalization, EQ, pitch shifting, and loop pre-roll.

### `geode` — Distributed Caching & Engine Targets

- **Shared / Remote Build Cache (`Engine::CacheStore`):**
  - Pluggable S3, Cloudflare R2, HTTP, or LAN remote cache backend for `.geode-cache/` artifacts and metadata hashes—enabling fast shared builds across CI runners and multi-workstation setups (e.g., macOS + Windows laptops).
- **Additional First-Class Engine Targets (`Targets::*`):**
  - Expand `target:` beyond `godot4` and `web` on demand (e.g., Unity `.meta` / asset validation, Unreal metadata exports, or Bevy asset manifests).

---

## 3. Priority & Effort Summary

| Work Item | Package | Estimated Effort | Status / Priority | Notes |
| :--- | :--- | :--- | :--- | :--- |
| **Single-mesh UV baker (`facet bake`)** | `facet` | ~2–3 days | **Completed (Phase 1)** | Self-AO, curvature, thickness & bent normals (`facet bake` + `geode` `facet.3d` `bake_*` options) |
| **`crystalline` Procedural 3D Generator (`crystalline.geo`)** | Sibling package `../crystalline` + `geode` provider | ~1–2 weeks | **Completed (Phase 2)** | Deterministic `truss`/`tree`/`building` synthesis, polygon ear-clipping & variation batching (`crystalline.geo` -> `cache://` -> `facet.3d`) |
| **Shared / remote build cache** | `geode` | ~2–4 days | **Queued (Phase 3)** | R2 / S3 / HTTP / LAN backing for `Engine::CacheStore` across multiple machines and CI |
| **Mesh-voxelized 3D occlusion LUTs** | `prism` | ~3–5 days | **Queued (Phase 3)** | Deep cutaway self-shadowing (`prism.vol` reading GLBs via `facet`) |
| **High-to-low-poly cage baking** | `facet` | ~1–2 weeks | **Queued (Phase 4)** | Cage normal/displacement projection; lower ROI while Blender/Substance handle hero props |
| **Draco decode/re-encode transforms** | `facet` | ~2–3 days | **Queued (Phase 4)** | `meshopt` + `KHR_mesh_quantization` already preferred for Godot 4 |
| **Spatial IR / HRTF filter baking** | `chime` | ~1–2 days | **Queued (Phase 4)** | Godot 4 runtime `AudioStreamPlayer3D` + buses cover most needs |
| **Unity / Unreal / Bevy targets** | `geode` | ~3–5 days / target | **Queued (Phase 4)** | Add only when targeting another engine runtime |
