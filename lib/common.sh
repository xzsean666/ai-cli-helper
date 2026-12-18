#!/usr/bin/env bash

# Shared helper functions used across ai, lib/*.sh, and cli/*.sh

if [ -z "${AI_CONFIG_DIR:-}" ]; then
    if [ -n "${AI_ORIGINAL_HOME:-}" ] && [ -d "$AI_ORIGINAL_HOME/.config/ai" ]; then
        AI_CONFIG_DIR="$AI_ORIGINAL_HOME/.config/ai"
    else
        AI_CONFIG_DIR="$HOME/.config/ai"
    fi
fi

# Locate lib directory reliably
resolve_lib_dir() {
    if [ -n "${AI_LIB_DIR:-}" ] && [ -d "$AI_LIB_DIR" ]; then
        echo "$AI_LIB_DIR"
    elif [ -d "$AI_CONFIG_DIR/lib" ]; then
        echo "$AI_CONFIG_DIR/lib"
    else
        local self_dir
        self_dir="$(cd "$(dirname "${BASH_SOURCE[0]}")" >/dev/null 2>&1 && pwd)"
        echo "$self_dir"
    fi
}

# Resolve base CLI type from a command or alias (e.g. codexa -> codex, agyb -> agy)
resolve_base_cli() {
    local target="$1"
    local base
    # Exact match first
    for base in agy codex claude gemini aider qwen openai; do
        if [ "$target" = "$base" ]; then
            echo "$base"
            return 0
        fi
    done
    # Prefix match for aliases (e.g. codexa, claudeh, agyg)
    for base in agy codex claude gemini aider qwen openai; do
        if [[ "$target" == "${base}"* ]]; then
            echo "$base"
            return 0
        fi
    done
    return 1
}

# Resolve data sharing mode and pool name from AI_HOME_PROFILE / AI_SHARE_DATA.
# Sets: AI_RESOLVED_PROFILE, AI_DATA_MODE, AI_DATA_POOL, AI_DATA_SHARING_DESC
resolve_data_profile() {
    local alias_name="$1"
    local raw_profile="${2:-${AI_HOME_PROFILE:-shared-team}}"
    local share_data="${3:-${AI_SHARE_DATA:-}}"
    local profile_lower
    profile_lower=$(printf '%s' "$raw_profile" | tr '[:upper:]' '[:lower:]')
    local alias_lower
    alias_lower=$(printf '%s' "$alias_name" | tr '[:upper:]' '[:lower:]')

    local data_mode="shared"
    local pool_name="shared-data"
    local sharing_desc="Shared (global: shared-data)"

    case "$profile_lower" in
        isolated|isolate|private|standalone)
            data_mode="isolated"
            pool_name="$alias_name"
            sharing_desc="Isolated (private to $alias_name)"
            ;;
        shared|share|shared-team|shared-data|common|team)
            if [ "$share_data" = "false" ]; then
                data_mode="isolated"
                pool_name="$alias_name"
                sharing_desc="Isolated (private to $alias_name)"
            else
                data_mode="shared"
                pool_name="shared-data"
                sharing_desc="Shared (global: shared-data)"
            fi
            ;;
        *)
            if [ "$profile_lower" = "$alias_lower" ]; then
                data_mode="isolated"
                pool_name="$alias_name"
                sharing_desc="Isolated (private to $alias_name)"
            else
                data_mode="group"
                pool_name="$raw_profile"
                sharing_desc="Shared (group pool: $raw_profile)"
            fi
            ;;
    esac

    export AI_RESOLVED_PROFILE="$raw_profile"
    export AI_DATA_MODE="$data_mode"
    export AI_DATA_POOL="$pool_name"
    export AI_DATA_SHARING_DESC="$sharing_desc"
}

# Synchronize two auth files by keeping whichever non-empty file is newer
sync_auth_files() {
    local stored_file="$1"
    local runtime_file="$2"

    if [ -s "$stored_file" ] && [ ! -s "$runtime_file" ]; then
        cp -f "$stored_file" "$runtime_file" 2>/dev/null || true
        chmod 600 "$runtime_file" 2>/dev/null || true
    elif [ -s "$runtime_file" ] && [ ! -s "$stored_file" ]; then
        cp -f "$runtime_file" "$stored_file" 2>/dev/null || true
        chmod 600 "$stored_file" 2>/dev/null || true
    elif [ -s "$stored_file" ] && [ -s "$runtime_file" ]; then
        if [ "$stored_file" -nt "$runtime_file" ]; then
            cp -f "$stored_file" "$runtime_file" 2>/dev/null || true
            chmod 600 "$runtime_file" 2>/dev/null || true
        elif [ "$runtime_file" -nt "$stored_file" ]; then
            cp -f "$runtime_file" "$stored_file" 2>/dev/null || true
            chmod 600 "$stored_file" 2>/dev/null || true
        fi
    fi
}

# Safely resolve realpath on both Linux and macOS
portable_realpath() {
    local target="$1"
    if command -v realpath >/dev/null 2>&1; then
        realpath "$target" 2>/dev/null && return 0
    fi
    local lib_dir
    lib_dir="$(resolve_lib_dir)"
    python3 "$lib_dir/auth.py" realpath "$target" 2>/dev/null || printf '%s\n' "$target"
}

# Non-clobbering recursive copy compatible with Linux and macOS
portable_copy_merge_dir() {
    local src_dir="$1"
    local dst_dir="$2"
    [ -d "$src_dir" ] || return 0
    local lib_dir
    lib_dir="$(resolve_lib_dir)"
    python3 "$lib_dir/auth.py" copy-merge-dir "$src_dir" "$dst_dir" 2>/dev/null || true
}

# Background watcher that copies updated runtime token back to auth store.
# Sets global BG_SYNC_PID.
start_auth_watcher() {
    local runtime_file="$1"
    local stored_file="$2"
    local email_file="${3:-}"
    local auth_helper_cmd="${4:-}"
    local extra_file="${5:-}"
    local parent_pid="$$"
    local lib_dir
    lib_dir="$(resolve_lib_dir)"

    (
        while kill -0 "$parent_pid" 2>/dev/null; do
            sleep 3
            if [ -s "$runtime_file" ]; then
                if [ ! -f "$stored_file" ] || [ "$runtime_file" -nt "$stored_file" ]; then
                    cp -f "$runtime_file" "$stored_file" 2>/dev/null || true
                    chmod 600 "$stored_file" 2>/dev/null || true
                    if [ -n "$email_file" ] && [ -n "$auth_helper_cmd" ]; then
                        local em=""
                        if [ -n "$extra_file" ]; then
                            em=$(python3 "$lib_dir/auth.py" "$auth_helper_cmd" "$runtime_file" "$extra_file" 2>/dev/null || true)
                        else
                            em=$(python3 "$lib_dir/auth.py" "$auth_helper_cmd" "$runtime_file" 2>/dev/null || true)
                        fi
                        [ -n "$em" ] && printf '%s\n' "$em" > "$email_file" 2>/dev/null || true
                    fi
                fi
            fi
        done
    ) >/dev/null 2>&1 &
    # shellcheck disable=SC2034
    BG_SYNC_PID=$!
}

# Shared launcher helper for simple CLI wrappers (gemini, aider, qwen, openai)
generic_cli_dispatch() {
    local bin_name="$1"
    local base_url_var="$2"
    local model_var="$3"
    local key_var="$4"
    shift 4

    if ! command -v "$bin_name" >/dev/null 2>&1; then
        echo "[ERROR] '$bin_name' CLI binary was not found in PATH." >&2
        exit 1
    fi

    case "${1:-}" in
        whoami|status)
            local target_alias="${AI_ACTIVE_ALIAS:-${AI_ACTIVE_PROVIDER:-$bin_name}}"
            resolve_data_profile "$target_alias" "${AI_HOME_PROFILE:-shared-team}" "${AI_SHARE_DATA:-}"
            echo "Profile / Alias: $target_alias"
            echo "Active Provider: ${AI_ACTIVE_PROVIDER:-$target_alias}"
            echo "HOME Profile:    $AI_RESOLVED_PROFILE"
            echo "Data Sharing:    $AI_DATA_SHARING_DESC"
            echo "HOME Directory:  $HOME"
            echo "Binary Path:     $(command -v "$bin_name")"
            if [ -n "$base_url_var" ]; then
                echo "Base URL:        ${!base_url_var:-(default)}"
            fi
            if [ -n "$model_var" ]; then
                echo "Model:           ${!model_var:-(default)}"
            fi
            if [ -n "$key_var" ]; then
                echo "API Key:         ${!key_var:+configured (*****)}"
            fi
            exit 0
            ;;
    esac

    exec "$bin_name" "$@"
}
