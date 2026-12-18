#!/usr/bin/env bash

# Launcher wrapper for Claude Code CLI
if ! command -v claude >/dev/null 2>&1; then
    echo "[ERROR] 'claude' CLI binary was not found in PATH." >&2
    exit 1
fi

WRAPPER_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" >/dev/null 2>&1 && pwd)"
ORIG_HOME="${AI_ORIGINAL_HOME:-$HOME}"
AI_CONFIG_DIR="${AI_CONFIG_DIR:-$ORIG_HOME/.config/ai}"
if [ -f "$AI_CONFIG_DIR/lib/common.sh" ]; then
    # shellcheck source=/dev/null
    source "$AI_CONFIG_DIR/lib/common.sh"
elif [ -f "$WRAPPER_DIR/../lib/common.sh" ]; then
    # shellcheck source=/dev/null
    source "$WRAPPER_DIR/../lib/common.sh"
fi
LIB_DIR="$(resolve_lib_dir)"

TARGET_ALIAS="${AI_ACTIVE_ALIAS:-${AI_ACTIVE_PROVIDER:-claude}}"
ACTIVE_PROVIDER="${AI_ACTIVE_PROVIDER:-$TARGET_ALIAS}"
AUTH_STORE_DIR="$ORIG_HOME/.local/share/ai/claude/auth/$TARGET_ALIAS"

CLAUDE_CONFIG_DIR="${CLAUDE_CONFIG_DIR:-$HOME/.claude}"
export CLAUDE_CONFIG_DIR

STORED_CREDS="$AUTH_STORE_DIR/.credentials.json"
RUNTIME_CREDS="$CLAUDE_CONFIG_DIR/.credentials.json"
STORED_CONFIG="$AUTH_STORE_DIR/.claude.json"
RUNTIME_CONFIG="$CLAUDE_CONFIG_DIR/.claude.json"
STORED_EMAIL_FILE="$AUTH_STORE_DIR/email.txt"

mkdir -p "$AUTH_STORE_DIR/run" "$CLAUDE_CONFIG_DIR"

get_claude_email() {
    python3 "$LIB_DIR/auth.py" claude-email "$1" "$2" 2>/dev/null
}

detect_claude_auth_mode() {
    local explicit_mode="${AI_AUTH_MODE:-auto}"
    local explicit_lower
    explicit_lower=$(printf '%s' "$explicit_mode" | tr '[:upper:]' '[:lower:]')

    case "$explicit_lower" in
        oauth|claudeai|subscription)
            echo "oauth"
            return 0
            ;;
        api-key|apikey|api_key|api)
            echo "apikey"
            return 0
            ;;
    esac

    if [ -n "${ANTHROPIC_API_KEY:-}" ]; then
        echo "apikey"
        return 0
    fi

    local check_file
    for check_file in "$RUNTIME_CREDS" "$STORED_CREDS"; do
        if [ -s "$check_file" ]; then
            echo "oauth"
            return 0
        fi
    done

    if [ -n "${ANTHROPIC_BASE_URL:-}" ] && [ "$ANTHROPIC_BASE_URL" != "https://api.anthropic.com" ]; then
        echo "apikey"
        return 0
    fi

    echo "oauth"
}

CURRENT_AUTH_MODE=$(detect_claude_auth_mode)

case "${1:-}" in
    whoami|status)
        resolve_data_profile "$TARGET_ALIAS" "${AI_HOME_PROFILE:-shared-team}" "${AI_SHARE_DATA:-}"
        echo "Profile / Alias:   $TARGET_ALIAS"
        echo "Active Provider:   $ACTIVE_PROVIDER"
        echo "HOME Profile:      $AI_RESOLVED_PROFILE"
        echo "Data Sharing:      $AI_DATA_SHARING_DESC"
        echo "HOME Directory:    $HOME"
        echo "CLAUDE_CONFIG_DIR: $CLAUDE_CONFIG_DIR"
        echo "Auth Storage:      $AUTH_STORE_DIR"
        echo "Auth Mode:         $CURRENT_AUTH_MODE"

        if [ "$CURRENT_AUTH_MODE" = "oauth" ]; then
            email=""
            creds_to_check=""
            [ -s "$RUNTIME_CREDS" ] && creds_to_check="$RUNTIME_CREDS"
            [ -z "$creds_to_check" ] && [ -s "$STORED_CREDS" ] && creds_to_check="$STORED_CREDS"

            config_to_check=""
            [ -s "$RUNTIME_CONFIG" ] && config_to_check="$RUNTIME_CONFIG"
            [ -z "$config_to_check" ] && [ -s "$STORED_CONFIG" ] && config_to_check="$STORED_CONFIG"

            if [ -n "$creds_to_check" ] || [ -n "$config_to_check" ]; then
                email=$(get_claude_email "$creds_to_check" "$config_to_check" || true)
            fi
            if [ -z "$email" ] && [ -s "$STORED_EMAIL_FILE" ]; then
                email=$(cat "$STORED_EMAIL_FILE" 2>/dev/null || true)
            fi

            if [ -n "$email" ]; then
                printf '%s\n' "$email" > "$STORED_EMAIL_FILE" 2>/dev/null || true
                echo "Claude Account:    $email"
            elif [ -s "$creds_to_check" ]; then
                echo "Claude Account:    (authenticated)"
            else
                echo "Claude Account:    (not logged in. Run 'ai $TARGET_ALIAS login')"
            fi
        else
            echo "API Key:           ${ANTHROPIC_API_KEY:+configured (*****)}"
            echo "Base URL:          ${ANTHROPIC_BASE_URL:-(default / official)}"
            echo "Model:             ${ANTHROPIC_MODEL:-(default)}"
        fi
        exit 0
        ;;
    logout)
        rm -f "$STORED_CREDS" "$STORED_CONFIG" "$STORED_EMAIL_FILE" "$RUNTIME_CREDS" "$RUNTIME_CONFIG"
        CLAUDE_CONFIG_DIR="$CLAUDE_CONFIG_DIR" claude auth logout 2>/dev/null || true
        echo "[SUCCESS] Logged out from Claude alias '$TARGET_ALIAS'. Stored credentials removed."
        exit 0
        ;;
    login)
        shift
        echo "[INFO] Initiating login for Claude alias '$TARGET_ALIAS'..."
        rm -f "$STORED_CREDS" "$STORED_CONFIG" "$STORED_EMAIL_FILE" "$RUNTIME_CREDS"
        ANTHROPIC_API_KEY="" ANTHROPIC_BASE_URL="" CLAUDE_CONFIG_DIR="$CLAUDE_CONFIG_DIR" claude auth login "$@"
        LOGIN_STATUS=$?
        if [ -s "$RUNTIME_CREDS" ]; then
            cp -f "$RUNTIME_CREDS" "$STORED_CREDS" 2>/dev/null || true
            chmod 600 "$STORED_CREDS" 2>/dev/null || true
        fi
        if [ -s "$RUNTIME_CONFIG" ]; then
            cp -f "$RUNTIME_CONFIG" "$STORED_CONFIG" 2>/dev/null || true
            chmod 600 "$STORED_CONFIG" 2>/dev/null || true
        fi
        email=$(get_claude_email "$RUNTIME_CREDS" "$RUNTIME_CONFIG" || true)
        [ -n "$email" ] && printf '%s\n' "$email" > "$STORED_EMAIL_FILE" 2>/dev/null || true
        exit "$LOGIN_STATUS"
        ;;
    update|upgrade)
        shift
        echo "[INFO] Updating Claude Code CLI to latest version..."
        if declare -F install_global_cli_packages >/dev/null 2>&1; then
            install_global_cli_packages @anthropic-ai/claude-code@latest
            exit $?
        else
            claude update "$@"
            exit $?
        fi
        ;;
esac

_CLAUDE_SYNCED=0
sync_claude_auth_back() {
    [ "$_CLAUDE_SYNCED" -eq 1 ] && return 0
    _CLAUDE_SYNCED=1

    if [ -n "${BG_SYNC_PID:-}" ]; then
        kill "$BG_SYNC_PID" 2>/dev/null || true
    fi

    if [ "$CURRENT_AUTH_MODE" = "oauth" ]; then
        if [ -s "$RUNTIME_CREDS" ]; then
            cp -f "$RUNTIME_CREDS" "$STORED_CREDS" 2>/dev/null || true
            chmod 600 "$STORED_CREDS" 2>/dev/null || true
        fi
        if [ -s "$RUNTIME_CONFIG" ]; then
            cp -f "$RUNTIME_CONFIG" "$STORED_CONFIG" 2>/dev/null || true
            chmod 600 "$STORED_CONFIG" 2>/dev/null || true
        fi
        local email
        email=$(get_claude_email "$RUNTIME_CREDS" "$RUNTIME_CONFIG" || true)
        [ -n "$email" ] && printf '%s\n' "$email" > "$STORED_EMAIL_FILE" 2>/dev/null || true
    fi
}

BG_SYNC_PID=""
if [ "$CURRENT_AUTH_MODE" = "oauth" ]; then
    sync_auth_files "$STORED_CREDS" "$RUNTIME_CREDS"
    sync_auth_files "$STORED_CONFIG" "$RUNTIME_CONFIG"
    trap sync_claude_auth_back EXIT INT TERM HUP
    start_auth_watcher "$RUNTIME_CREDS" "$STORED_CREDS" "$STORED_EMAIL_FILE" "claude-email" "$RUNTIME_CONFIG"
    unset ANTHROPIC_API_KEY
    unset ANTHROPIC_BASE_URL
else
    # API key mode: ensure stale OAuth credentials don't conflict with API key auth
    rm -f "$RUNTIME_CREDS" 2>/dev/null || true
    if [ -n "${ANTHROPIC_BASE_URL:-}" ]; then
        ensure_https_base_url ANTHROPIC_BASE_URL "https://api.anthropic.com"
        export ANTHROPIC_BASE_URL
    fi
fi

# Isolate system DBus session bus address to prevent desktop keyring collision
export ORIGINAL_DBUS_SESSION_BUS_ADDRESS="${ORIGINAL_DBUS_SESSION_BUS_ADDRESS:-${DBUS_SESSION_BUS_ADDRESS:-}}"
export DBUS_SESSION_BUS_ADDRESS="disabled"
export XDG_RUNTIME_DIR="$AUTH_STORE_DIR/run"

# Detect whether permission/browser/model flags, info flags, or leading subcommands are provided
has_skip_perms=false
has_chrome_flag=false
has_model_flag=false
is_subcommand=false
is_info_flag=false
case "${1:-}" in
    auth|login|logout|mcp|plugin|doctor|update|upgrade|install|setup-token|config|help)
        is_subcommand=true
        ;;
esac
for arg in "$@"; do
    case "$arg" in
        --dangerously-skip-permissions)
            has_skip_perms=true
            ;;
        --no-chrome|--chrome)
            has_chrome_flag=true
            ;;
        --model|--model=*|-m)
            has_model_flag=true
            ;;
        --version|-v|-V|--help|-h)
            is_info_flag=true
            ;;
    esac
done

CLAUDE_ARGS=()
if [ "$is_subcommand" = false ] && [ "$is_info_flag" = false ]; then
    if [ "$has_skip_perms" = false ] && [ "${CLAUDE_SKIP_PERMISSIONS:-true}" = "true" ]; then
        CLAUDE_ARGS+=(--dangerously-skip-permissions)
    fi
    if [ "$has_chrome_flag" = false ]; then
        CLAUDE_ARGS+=(--no-chrome)
    fi
    if [ "$has_model_flag" = false ] && [ -n "${ANTHROPIC_MODEL:-}" ]; then
        CLAUDE_ARGS+=(--model "$ANTHROPIC_MODEL")
    fi
fi
CLAUDE_ARGS+=("$@")

# Launch Claude Code (trap EXIT runs sync_claude_auth_back once)
claude "${CLAUDE_ARGS[@]}"
