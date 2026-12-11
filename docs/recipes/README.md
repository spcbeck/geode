# Experimental Watch-List Recipes

Some emerging asset formats and shader compilers are useful to experiment with right away, even though Godot 4 does not consume them natively yet and bundling large third-party toolchains into the core Crystal shards would bloat builds unnecessarily.

Instead of adding native C++ bindings or heavy dependencies to `luster`, `prism`, or `chime`, you can plug external CLIs directly into any `geode.yml` build graph using `geode`'s built-in `exec` provider. Every `exec` pipeline gets incremental SHA-256 caching, parallel scheduling, `depends_on` staging via `cache://`, profile overrides, and JSON diagnostics.

## Available Recipes

- [NVIDIA RTX Neural Texture Compression (`ntc-cli`)](nvidia-ntc.md): Pair a `luster.pbr` `cache://` preparation stage with `ntc-cli` compression into `.ntc` archives.
- [Khronos Slang Shader Compiler (`slangc`)](khronos-slang.md): Compile `.slang` shader modules to SPIR-V (`.spv`) or WebGPU WGSL (`.wgsl`) with `dev` and `web` profiles.
- [IAMF 2.0 Spatial Audio (`iamf_encoder`)](iamf-spatial-audio.md): Pair a `chime.audio` mastering stage with an external IAMF 2.0 encoder for spatial object and scene audio containers.

## Template Variables Available in `cook_cmd` and `check_cmd`

The `exec` provider expands the following variables inside shell commands:

| Variable | Description |
| :--- | :--- |
| `{input}` | Full path to the current discovered input file |
| `{input_dir}` | Directory containing `{input}` |
| `{stem}` | Input filename without extension |
| `{ext}` | Input file extension including leading dot |
| `{output}` | Resolved destination path built from `output` + `{stem}` + `output_ext` |
| `{output_dir}` | Directory containing `{output}` |
| `{source_root}` | Resolved manifest `source_root` directory |
| `{res_root}` | Resolved manifest `res_root` directory |
| `{profile}` | Active `--profile` name, or empty string if none |
