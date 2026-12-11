# CI Asset-Gating Guide

Geode is designed to run deterministically in CI pipelines to enforce asset budgets, validate Godot 4 `.import` hygiene, and prevent silent size/VRAM/triangle regressions on pull requests.

## Exit Codes & JSON Error Contract

| Code | Meaning |
| :--- | :--- |
| `0` | Success (all checks/thresholds passed) |
| `1` | Configuration, planning, provider, I/O, or CLI usage error |
| `2` | Budget, `--strict` warning/error, `.import`, or `geode diff` threshold violation |

When `--json` is passed, `build`, `check`, `diff`, `watch`, `imports`, `audit-unused`, and `doctor` all include `"passed": true|false`. On any failure with `--json`, `geode` emits a machine-readable error envelope on `stdout`:

```json
{
  "passed": false,
  "error": "Manifest file not found: ...",
  "kind": "config_error",
  "exit_code": 1,
  "command": "build"
}
```

Use `geode doctor --strict --json` in CI preflight steps to verify `-Dexecution_context`, native codec capabilities, external tools, and manifest validity. By default, `-j`/`--jobs` scales to `System.cpu_count`.

---

## Portable `.geode-cache/`

`CacheStore` normalizes cache keys relative to `source_root`, `res_root`, and `geode.yml`'s directory, and resolves restored blobs into the active `res_root`. That makes `.geode-cache/` portable across CI runners and container paths via `actions/cache@v4`.

---

## Sample GitHub Actions Workflow

```yaml
name: Asset Pipeline Gate

on:
  pull_request:
  push:
    branches: [main]

jobs:
  assets:
    runs-on: ubuntu-latest
    steps:
      - uses: actions/checkout@v4
        with:
          fetch-depth: 0 # Needed for geode diff --git-ref origin/main

      - name: Install Geode
        run: |
          curl -fsSL https://github.com/spcbeck/geode/releases/download/v0.10.0-rc.3/geode-linux-x86_64.tar.gz -o geode.tar.gz
          tar -xzf geode.tar.gz
          sudo install -m 0755 geode-linux-x86_64/geode /usr/local/bin/geode

      - name: Preflight runtime & manifest check
        run: geode doctor --profile release --strict --json

      - name: Restore .geode-cache
        uses: actions/cache@v4
        with:
          path: .geode-cache
          key: geode-${{ runner.os }}-${{ hashFiles('geode.yml', 'assets_src/**') }}
          restore-keys: |
            geode-${{ runner.os }}-

      - name: Cook release assets
        run: geode build --profile release --jobs 4

      - name: Enforce per-asset, aggregate, and duplicate budgets
        run: geode check --profile release --strict --jobs 4

      - name: Audit Godot 4 .import files and orphans
        run: geode imports --profile release --check --strict

      - name: Gate asset regressions against main snapshot
        if: github.event_name == 'pull_request'
        run: |
          geode diff --profile release \
            --git-ref origin/main \
            --snapshot-path assets_baseline.json \
            --max-vram-delta 10MB \
            --max-disk-delta 25MB \
            --max-audio-ram-delta 8MB \
            --max-triangles-delta 50k
```

---

## Managing Baseline Snapshots

1. Track `snapshot_path: ./assets_baseline.json` in `geode.yml` (so `--snapshot-path` can be omitted on `geode diff`).
2. Update the baseline snapshot on `main` (or as part of intentional asset PRs):

```sh
geode build --profile release
geode inspect --profile release --snapshot assets_baseline.json
```

3. Use `--fail-on-added` on release-freeze branches to block unapproved new assets.
