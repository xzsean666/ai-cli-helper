#!/usr/bin/env bash

# Installation & setup script for AI CLI Helper
# Compatible with Linux (bash) and macOS (zsh / bash)
set -e

SOURCE="${BASH_SOURCE[0]:-$0}"
while [ -h "$SOURCE" ]; do
  DIR="$( cd -P "$( dirname "$SOURCE" )" >/dev/null 2>&1 && pwd )"
  SOURCE="$(readlink "$SOURCE")"
  [[ $SOURCE != /* ]] && SOURCE="$DIR/$SOURCE"
done
SCRIPT_DIR="$( cd -P "$( dirname "$SOURCE" )" >/dev/null 2>&1 && pwd )"

# Ensure core scripts and executables have execution permissions
chmod +x "$SCRIPT_DIR/ai" "$SCRIPT_DIR/install.sh" "$SCRIPT_DIR/env.sh" 2>/dev/null || true
[ -d "$SCRIPT_DIR/cli" ] && chmod +x "$SCRIPT_DIR/cli/"*.sh 2>/dev/null || true
[ -d "$SCRIPT_DIR/lib" ] && chmod +x "$SCRIPT_DIR/lib/"*.sh "$SCRIPT_DIR/lib/"*.py 2>/dev/null || true

echo "=== Installing / Updating AI CLI Helper ==="
if ! command -v python3 >/dev/null 2>&1; then
    echo "[WARN] python3 was not found in PATH. Auth, catalog, and sync helpers require Python 3.11+." >&2
elif ! python3 -c 'import sys; raise SystemExit(0 if sys.version_info >= (3, 11) else 1)' 2>/dev/null; then
    echo "[WARN] Python $(python3 -V 2>&1) detected; Codex workspace sync requires Python 3.11+." >&2
fi
"$SCRIPT_DIR/ai" init "$@"
