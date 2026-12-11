# Experimental Recipe: NVIDIA RTX Neural Texture Compression (`ntc-cli`)

NVIDIA RTX Neural Texture Compression (`ntc-cli`) compresses multi-channel PBR material sets (albedo, normal, roughness/metallic/AO) together into compact neural `.ntc` archives for GPU decompression in custom D3D12/Vulkan/Slang renderers.

Because `ntc-cli` relies on external CUDA/Slang runtimes and Godot 4 does not decode `.ntc` natively, this recipe stages clean 16-bit/8-bit PBR inputs via `luster.pbr` into `cache://` and delegates final `.ntc` compression to `exec`.

## Prerequisites

- `ntc-cli` available on `PATH`

## Manifest Snippet

```yaml
version: 1
target: generic
source_root: ./raw
res_root: ./dist

pipelines:
  - name: pbr_prep
    provider: luster.pbr
    source: materials
    output: cache://pbr_prep
    options:
      format: png
      mips: false
      normal_convention: opengl
      max_size: 2048

  - name: ntc_compress
    provider: exec
    depends_on: [pbr_prep]
    source: cache://pbr_prep
    output: assets/materials
    match: ["**/*.png"]
    options:
      category: texture
      output_ext: ".ntc"
      cook_cmd: "ntc-cli compress --input {input} --output {output} --format bc7-ntc"
      check_cmd: "ntc-cli validate --input {output}"
    budgets:
      max_file_size: "2MB"

profiles:
  release:
    pipelines:
      ntc_compress:
        options:
          cook_cmd: "ntc-cli compress --input {input} --output {output} --format bc7-ntc --quality high"
```

## Notes

- Check inputs stay incremental through `cache://pbr_prep` so `ntc-cli` only re-runs when source textures change.
- Switch `output_ext` or CLI flags in `profiles.release` as `ntc-cli` flags evolve without touching `geode` or `luster`.
