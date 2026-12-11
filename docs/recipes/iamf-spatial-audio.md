# Experimental Recipe: IAMF 2.0 Spatial Audio (`iamf_encoder`)

The Immersive Audio Model and Formats (IAMF) 2.0 specification packages scene-based Ambisonics and object-based spatial audio mixes alongside Opus/FLAC/PCM substreams. While Godot 4 does not decode `.iamf` natively yet, you can master clean 48 kHz stems in `chime.audio` and feed them directly into an IAMF CLI encoder with `exec`.

## Prerequisites

- `iamf_encoder` (from `libiamf` / AOM `iamf-tools`) available on `PATH`

## Manifest Snippet

```yaml
version: 1
target: generic
source_root: ./raw
res_root: ./dist

pipelines:
  - name: spatial_stems
    provider: chime.audio
    source: audio/ambisonics
    output: cache://spatial_stems
    options:
      format: wav
      bit_depth: 24
      sample_rate: 48000
      target_lufs: -16.0
      ceiling_db: -1.0

  - name: iamf_containers
    provider: exec
    depends_on: [spatial_stems]
    source: cache://spatial_stems
    output: audio/iamf
    match: ["**/*.wav"]
    options:
      category: audio
      output_ext: ".iamf"
      cook_cmd: "iamf_encoder --input {input} --output {output} --codec opus"
      check_cmd: "test -s {output}"
    budgets:
      max_file_size: "4MB"
```

## Notes

- Putting `chime.audio` upstream gives you deterministic DC removal, loudness normalization (`target_lufs`), true-peak limiting (`ceiling_db`), and 48 kHz resampling before encoding `.iamf`.
- Add extra stems or profile-specific bitrates using `profiles:` overrides just like any other `geode` pipeline.
