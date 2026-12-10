#!/bin/sh
set -eu

MODE="install"
while [ "$#" -gt 0 ]; do
  case "$1" in
    --install)
      MODE="install"
      ;;
    --uninstall)
      MODE="uninstall"
      ;;
    -h|--help)
      echo "Usage: $0 [--install | --uninstall]"
      exit 0
      ;;
    *)
      echo "Unknown option: $1" >&2
      exit 1
      ;;
  esac
  shift
done

SCRIPT_DIR=$(CDPATH= cd -- "$(dirname -- "$0")" && pwd)
GEODE_ROOT=$(CDPATH= cd -- "$SCRIPT_DIR/.." && pwd)
SIBLINGS="facet luster chime strata prism crystalline"
HOOKS="post-commit post-merge post-checkout"
BEGIN_MARKER="# >>> geode-auto-rebuild >>>"
END_MARKER="# <<< geode-auto-rebuild <<<"

strip_block() {
  src="$1"
  dst="$2"
  awk -v b="$BEGIN_MARKER" -v e="$END_MARKER" '
    $0 == b { skip = 1; next }
    $0 == e { skip = 0; next }
    !skip { print }
  ' "$src" > "$dst"
}

write_hook_block() {
  target="$1"
  cat >> "$target" <<EOF
$BEGIN_MARKER
if [ "\${GEODE_NO_REBUILD:-0}" != "1" ]; then
  _geode_rebuild() {
    LOCK_DIR="/tmp/geode-rebuild.lock"
    LOG_FILE="/tmp/geode-rebuild.log"
    if ! mkdir "\$LOCK_DIR" 2>/dev/null; then
      return 0
    fi
    trap 'rmdir "\$LOCK_DIR" 2>/dev/null || true' EXIT INT TERM
    (
      cd "$GEODE_ROOT" || exit 1
      if [ -f "shard.override.yml" ]; then
        SHARDS_OVERRIDE=shard.override.yml shards build --release -Dexecution_context
      else
        shards build --release -Dexecution_context
      fi
    ) >"\$LOG_FILE" 2>&1
    rc=\$?
    rmdir "\$LOCK_DIR" 2>/dev/null || true
    trap - EXIT INT TERM
    return \$rc
  }
  if [ "\${GEODE_HOOK_SYNC:-0}" = "1" ]; then
    _geode_rebuild
  else
    _geode_rebuild >/dev/null 2>&1 &
  fi
fi
$END_MARKER
EOF
}

for repo in $SIBLINGS; do
  repo_dir="$GEODE_ROOT/../$repo"
  hooks_dir="$repo_dir/.git/hooks"
  if [ ! -d "$hooks_dir" ]; then
    echo "skip $repo ($hooks_dir not found)"
    continue
  fi

  for hook in $HOOKS; do
    hook_file="$hooks_dir/$hook"
    tmp_file=$(mktemp "${TMPDIR:-/tmp}/geode-hook.XXXXXX")

    if [ "$MODE" = "install" ]; then
      if [ -f "$hook_file" ]; then
        strip_block "$hook_file" "$tmp_file"
      else
        printf '#!/bin/sh\n' > "$tmp_file"
      fi
      # Ensure shebang exists if existing hook was empty
      if [ ! -s "$tmp_file" ]; then
        printf '#!/bin/sh\n' > "$tmp_file"
      fi
      write_hook_block "$tmp_file"
      mv "$tmp_file" "$hook_file"
      chmod +x "$hook_file"
      echo "installed $repo/.git/hooks/$hook"
    else
      if [ -f "$hook_file" ]; then
        strip_block "$hook_file" "$tmp_file"
        # Check if anything besides shebang/whitespace remains
        non_empty=$(awk 'NR==1 && $0 ~ /^#!\// { next } /^[[:space:]]*$/ { next } { c++ } END { print c+0 }' "$tmp_file")
        if [ "$non_empty" -eq 0 ]; then
          rm -f "$hook_file" "$tmp_file"
          echo "removed $repo/.git/hooks/$hook"
        else
          mv "$tmp_file" "$hook_file"
          chmod +x "$hook_file"
          echo "cleaned $repo/.git/hooks/$hook"
        fi
      else
        rm -f "$tmp_file"
      fi
    fi
  done
done
