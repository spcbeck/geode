# Experimental Recipe: Khronos Slang Shader Compiler (`slangc`)

Khronos Slang (`slangc`) compiles unified `.slang` shader modules into Vulkan SPIR-V, D3D12 DXIL, Metal, or WebGPU WGSL. If your project targets Vulkan compute, WebGPU, or custom native rendering alongside Godot assets, you can run `slangc` cleanly inside `geode`.

## Prerequisites

- `slangc` available on `PATH`

## Manifest Snippet

```yaml
version: 1
target: generic
source_root: ./raw
res_root: ./dist

pipelines:
  - name: slang_shaders
    provider: exec
    source: shaders
    output: shaders/compiled
    match: ["**/*.slang"]
    options:
      category: shader
      output_ext: ".spv"
      cook_cmd: "slangc {input} -target spirv -profile spirv_1_5 -o {output}"
      check_cmd: "test -s {output}"
    budgets:
      max_file_size: "512KB"

profiles:
  web:
    pipelines:
      slang_shaders:
        options:
          output_ext: ".wgsl"
          cook_cmd: "slangc {input} -target wgsl -o {output}"
```

## Notes

- Run `geode build -m geode.yml --profile web` to switch outputs from SPIR-V (`.spv`) to WebGPU WGSL (`.wgsl`).
- Pair with a downstream `spirv-val {output}` inside `check_cmd` if you want Vulkan SDK SPIR-V validation on every `geode check`.
