#!/usr/bin/env bash

# Launcher wrapper for Gemini CLI
WRAPPER_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" >/dev/null 2>&1 && pwd)"
AI_CONFIG_DIR="${AI_CONFIG_DIR:-${AI_ORIGINAL_HOME:-$HOME}/.config/ai}"
if [ -f "$AI_CONFIG_DIR/lib/common.sh" ]; then
    # shellcheck source=/dev/null
    source "$AI_CONFIG_DIR/lib/common.sh"
elif [ -f "$WRAPPER_DIR/../lib/common.sh" ]; then
    # shellcheck source=/dev/null
    source "$WRAPPER_DIR/../lib/common.sh"
fi

generic_cli_dispatch "gemini" "GEMINI_BASE_URL" "GEMINI_MODEL" "GEMINI_API_KEY" "$@"
