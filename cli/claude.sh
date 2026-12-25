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

    if [ -n "${ANTHROPIC_API_KEY:-}" ] || [ -n "${ANTHROPIC_AUTH_TOKEN:-}" ]; then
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

normalize_anthropic_base_url() {
    local url="${1:-}"
    [ -z "$url" ] && return 0
    # Strip trailing slashes and a trailing /v1 (Claude Code appends /v1/messages)
    url="${url%/}"
    url="${url%/v1}"
    printf '%s' "$url"
}

if [ "$CURRENT_AUTH_MODE" = "apikey" ] && [ -n "${ANTHROPIC_BASE_URL:-}" ]; then
    ensure_https_base_url ANTHROPIC_BASE_URL "https://api.anthropic.com"
    ANTHROPIC_BASE_URL="$(normalize_anthropic_base_url "$ANTHROPIC_BASE_URL")"
    export ANTHROPIC_BASE_URL
fi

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
            [ -n "${ANTHROPIC_AUTH_TOKEN:-}" ] && echo "Auth Token:        configured (*****)"
            echo "Base URL:          ${ANTHROPIC_BASE_URL:-(default / official)}"
            echo "Model:             ${ANTHROPIC_MODEL:-(default)}"
            [ -n "${ANTHROPIC_DEFAULT_OPUS_MODEL:-}" ] && echo "Default Opus:      $ANTHROPIC_DEFAULT_OPUS_MODEL"
            [ -n "${ANTHROPIC_DEFAULT_SONNET_MODEL:-}" ] && echo "Default Sonnet:    $ANTHROPIC_DEFAULT_SONNET_MODEL"
            [ -n "${ANTHROPIC_DEFAULT_HAIKU_MODEL:-}" ] && echo "Default Haiku:     $ANTHROPIC_DEFAULT_HAIKU_MODEL"
        fi
        exit 0
        ;;
    models)
        if [ "$CURRENT_AUTH_MODE" = "apikey" ] && [ -n "${ANTHROPIC_BASE_URL:-}" ]; then
            echo "[INFO] Fetching Anthropic-compatible models for '$TARGET_ALIAS' from ${ANTHROPIC_BASE_URL}/v1/models ..."
            CLAUDE_QUERY_URL="${ANTHROPIC_BASE_URL%/}/v1/models" \
            CLAUDE_QUERY_KEY="${ANTHROPIC_API_KEY:-${ANTHROPIC_AUTH_TOKEN:-}}" \
            CLAUDE_DEFAULT_MODEL="${ANTHROPIC_MODEL:-}" \
            python3 - << 'PY'
import json, os, sys, urllib.request

url = os.environ.get("CLAUDE_QUERY_URL", "")
key = os.environ.get("CLAUDE_QUERY_KEY", "")
default_model = os.environ.get("CLAUDE_DEFAULT_MODEL", "")

headers = {"Accept": "application/json"}
if key:
    headers["Authorization"] = f"Bearer {key}"
    headers["x-api-key"] = key

req = urllib.request.Request(url, headers=headers)
try:
    with urllib.request.urlopen(req, timeout=10) as resp:
        data = json.load(resp)
except Exception as exc:
    print(f"[WARN] Failed to fetch models from {url}: {exc}", file=sys.stderr)
    if default_model:
        print(f"  * {default_model} (configured default)")
    raise SystemExit(1)

items = data.get("data", []) if isinstance(data, dict) else []
matched = []
for m in items:
    if not isinstance(m, dict):
        continue
    mid = m.get("id", "")
    eps = m.get("supported_endpoint_types") or []
    if mid and ("claude" in mid.lower() or "anthropic" in eps):
        matched.append((mid, eps))

if not matched:
    print("[INFO] No Claude/Anthropic models reported by gateway.")
    if default_model:
        print(f"  * {default_model} (configured default)")
    raise SystemExit(0)

print(f"[SUCCESS] Available Anthropic-compatible models ({len(matched)}):")
for mid, eps in sorted(matched, key=lambda x: x[0]):
    mark = "*" if mid == default_model else " "
    ep_str = f" [{', '.join(eps)}]" if eps else ""
    print(f"  {mark} {mid}{ep_str}")
PY
            exit $?
        fi
        echo "Configured model for '$TARGET_ALIAS': ${ANTHROPIC_MODEL:-(default / subscription)}"
        exit 0
        ;;
    logout)
        if [ "${AI_AUTH_MODE:-}" = "api-key" ] || [ "${AI_AUTH_MODE:-}" = "apikey" ]; then
            echo "[INFO] Alias '$TARGET_ALIAS' uses api-key mode. Remove ANTHROPIC_API_KEY in ~/.config/ai/secrets/${ACTIVE_PROVIDER}.sh to revoke."
            exit 0
        fi
        rm -f "$STORED_CREDS" "$STORED_CONFIG" "$STORED_EMAIL_FILE" "$RUNTIME_CREDS" "$RUNTIME_CONFIG"
        CLAUDE_CONFIG_DIR="$CLAUDE_CONFIG_DIR" claude auth logout 2>/dev/null || true
        echo "[SUCCESS] Logged out from Claude alias '$TARGET_ALIAS'. Stored credentials removed."
        exit 0
        ;;
    login)
        if [ "${AI_AUTH_MODE:-}" = "api-key" ] || [ "${AI_AUTH_MODE:-}" = "apikey" ]; then
            echo "[INFO] Alias '$TARGET_ALIAS' uses api-key mode; OAuth login is not needed."
            exit 0
        fi
        shift
        echo "[INFO] Initiating login for Claude alias '$TARGET_ALIAS'..."
        rm -f "$STORED_CREDS" "$STORED_CONFIG" "$STORED_EMAIL_FILE" "$RUNTIME_CREDS"
        ANTHROPIC_API_KEY="" ANTHROPIC_AUTH_TOKEN="" ANTHROPIC_BASE_URL="" CLAUDE_CONFIG_DIR="$CLAUDE_CONFIG_DIR" claude auth login "$@"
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
    unset ANTHROPIC_AUTH_TOKEN
    unset ANTHROPIC_BASE_URL
else
    # API key mode: ensure stale OAuth credentials don't conflict with API key auth
    rm -f "$RUNTIME_CREDS" 2>/dev/null || true
    if [ -n "${ANTHROPIC_BASE_URL:-}" ]; then
        ensure_https_base_url ANTHROPIC_BASE_URL "https://api.anthropic.com"
        ANTHROPIC_BASE_URL="$(normalize_anthropic_base_url "$ANTHROPIC_BASE_URL")"
        export ANTHROPIC_BASE_URL
    fi
fi

# Isolate system DBus session bus address to prevent desktop keyring collision
export ORIGINAL_DBUS_SESSION_BUS_ADDRESS="${ORIGINAL_DBUS_SESSION_BUS_ADDRESS:-${DBUS_SESSION_BUS_ADDRESS:-}}"
export DBUS_SESSION_BUS_ADDRESS="disabled"
export XDG_RUNTIME_DIR="$AUTH_STORE_DIR/run"

# When claude is installed via pnpm, disable Claude Code's built-in auto-updater
# so it doesn't silently run `npm install -g` and create a duplicate shadowed copy.
# Users can still upgrade via `ai claude update` or `ai update --all`.
_claude_bin="$(command -v claude 2>/dev/null || true)"
if [[ "$_claude_bin" == *"/pnpm/"* ]] && [ -z "${DISABLE_AUTOUPDATER+set}" ]; then
    export DISABLE_AUTOUPDATER=1
fi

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
should_skip_perms=false
if [ "${CLAUDE_SKIP_PERMISSIONS+set}" = "set" ]; then
    [ "$CLAUDE_SKIP_PERMISSIONS" = "true" ] && should_skip_perms=true
else
    # Claude Code refuses --dangerously-skip-permissions under root unless IS_SANDBOX=1
    if [ "$(id -u 2>/dev/null || echo 1)" -ne 0 ] || [ "${IS_SANDBOX:-}" = "1" ]; then
        should_skip_perms=true
    fi
fi

if [ "$is_subcommand" = false ] && [ "$is_info_flag" = false ]; then
    if [ "$has_skip_perms" = false ] && [ "$should_skip_perms" = true ]; then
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
