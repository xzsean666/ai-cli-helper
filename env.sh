#!/usr/bin/env bash

# Environment initialization script for AI CLI Helper
# Sourced by ~/.bashrc or ~/.zshrc to configure PATH, completions, and shell environment.

AI_CONFIG_DIR="${AI_CONFIG_DIR:-${AI_ORIGINAL_HOME:-$HOME}/.config/ai}"

# Add AI CLI Helper bin directory to PATH
if [ -d "$AI_CONFIG_DIR/bin" ]; then
    case ":$PATH:" in
        *:"$AI_CONFIG_DIR/bin":*) ;;
        *) export PATH="$AI_CONFIG_DIR/bin:$PATH" ;;
    esac
fi

# Ensure user's local bin directory is in PATH (common location for agy/claude/uv/pnpm)
USER_HOME="${AI_ORIGINAL_HOME:-$HOME}"
if [ -d "$USER_HOME/.local/bin" ]; then
    case ":$PATH:" in
        *:"$USER_HOME/.local/bin":*) ;;
        *) export PATH="$USER_HOME/.local/bin:$PATH" ;;
    esac
fi

# Determine if script is being sourced or executed directly
IS_SOURCED=0
if [ -n "${ZSH_VERSION:-}" ]; then
    case "${ZSH_EVAL_CONTEXT:-}" in
        *:file*) IS_SOURCED=1 ;;
    esac
elif [ -n "${BASH_VERSION:-}" ]; then
    if [ "${BASH_SOURCE[0]:-}" != "$0" ] && [ -n "${BASH_SOURCE[0]:-}" ]; then
        IS_SOURCED=1
    fi
fi

# Load interactive shell completions when sourced
if [ "$IS_SOURCED" -eq 1 ]; then
    case "$-" in
        *i*)
            if [ -n "${ZSH_VERSION:-}" ] && [ -f "$AI_CONFIG_DIR/completions/ai.zsh" ]; then
                # shellcheck source=/dev/null
                source "$AI_CONFIG_DIR/completions/ai.zsh"
            elif [ -n "${BASH_VERSION:-}" ] && [ -f "$AI_CONFIG_DIR/completions/ai.bash" ]; then
                # shellcheck source=/dev/null
                source "$AI_CONFIG_DIR/completions/ai.bash"
            fi
            ;;
    esac
fi

# If executed directly (not sourced by shell), run installation/setup
if [ "$IS_SOURCED" -eq 0 ]; then
    SOURCE="${BASH_SOURCE[0]:-$0}"
    while [ -h "$SOURCE" ]; do
      DIR="$( cd -P "$( dirname "$SOURCE" )" >/dev/null 2>&1 && pwd )"
      SOURCE="$(readlink "$SOURCE")"
      [[ $SOURCE != /* ]] && SOURCE="$DIR/$SOURCE"
    done
    SCRIPT_DIR="$( cd -P "$( dirname "$SOURCE" )" >/dev/null 2>&1 && pwd )"

    if [ -f "$SCRIPT_DIR/install.sh" ]; then
        exec "$SCRIPT_DIR/install.sh" "$@"
    elif [ -f "$AI_CONFIG_DIR/bin/ai" ]; then
        exec "$AI_CONFIG_DIR/bin/ai" init "$@"
    fi
fi
