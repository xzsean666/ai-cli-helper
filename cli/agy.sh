#!/usr/bin/env bash

# Launcher wrapper for Google Antigravity CLI (agy)
if ! command -v agy >/dev/null 2>&1; then
    echo "[ERROR] 'agy' CLI binary was not found in PATH." >&2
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

TARGET_ALIAS="${AI_ACTIVE_ALIAS:-${AI_ACTIVE_PROVIDER:-agy}}"
ACTIVE_PROVIDER="${AI_ACTIVE_PROVIDER:-$TARGET_ALIAS}"
AUTH_STORE_DIR="$ORIG_HOME/.local/share/ai/agy/auth/$TARGET_ALIAS"

APP_DATA_DIR="$HOME/.gemini/antigravity-cli"
RUNTIME_TOKEN="$APP_DATA_DIR/antigravity-oauth-token"
STORED_TOKEN="$AUTH_STORE_DIR/antigravity-oauth-token"
STORED_EMAIL_FILE="$AUTH_STORE_DIR/email.txt"

mkdir -p "$AUTH_STORE_DIR/run" "$APP_DATA_DIR" "$HOME/.gemini"

get_token_email() {
    python3 "$LIB_DIR/auth.py" google-email "$1" 2>/dev/null
}

case "${1:-}" in
    whoami|status)
        resolve_data_profile "$TARGET_ALIAS" "${AI_HOME_PROFILE:-shared-team}" "${AI_SHARE_DATA:-}"
        echo "Profile / Alias: $TARGET_ALIAS"
        echo "Active Provider: $ACTIVE_PROVIDER"
        echo "HOME Profile:    $AI_RESOLVED_PROFILE"
        echo "Data Sharing:    $AI_DATA_SHARING_DESC"
        echo "HOME Directory:  $HOME"
        echo "Auth Storage:    $AUTH_STORE_DIR"

        token_to_check=""
        [ -s "$RUNTIME_TOKEN" ] && token_to_check="$RUNTIME_TOKEN"
        [ -z "$token_to_check" ] && [ -s "$STORED_TOKEN" ] && token_to_check="$STORED_TOKEN"

        email=""
        if [ -n "$token_to_check" ]; then
            email=$(get_token_email "$token_to_check" || true)
            if [ -n "$email" ]; then
                printf '%s\n' "$email" > "$STORED_EMAIL_FILE" 2>/dev/null || true
            elif [ -s "$STORED_EMAIL_FILE" ]; then
                email=$(cat "$STORED_EMAIL_FILE" 2>/dev/null || true)
            fi
            if [ -n "$email" ]; then
                echo "Google Account:  $email"
            else
                echo "Google Account:  (authenticated)"
            fi
            exit 0
        fi

        echo "Google Account:  (not logged in. Run 'ai $TARGET_ALIAS' or 'ai $TARGET_ALIAS login' to authenticate)"
        exit 0
        ;;
    logout)
        rm -f "$STORED_TOKEN" "$STORED_EMAIL_FILE"
        rm -f "$AUTH_STORE_DIR/oauth_creds.json" "$AUTH_STORE_DIR/google_accounts.json"
        rm -f "$RUNTIME_TOKEN"
        rm -f "$HOME/.gemini/oauth_creds.json" "$HOME/.gemini/google_accounts.json"
        echo "[SUCCESS] Logged out from alias '$TARGET_ALIAS'. Stored OAuth credentials removed."
        exit 0
        ;;
    login|auth)
        echo "[INFO] Initiating Google OAuth login for alias '$TARGET_ALIAS'..."
        rm -f "$STORED_TOKEN" "$STORED_EMAIL_FILE"
        rm -f "$AUTH_STORE_DIR/oauth_creds.json" "$AUTH_STORE_DIR/google_accounts.json"
        rm -f "$RUNTIME_TOKEN"
        rm -f "$HOME/.gemini/oauth_creds.json" "$HOME/.gemini/google_accounts.json"
        shift
        ;;
esac

# Pre-execution: ensure profile runtime directory and auth store are in sync
sync_auth_files "$STORED_TOKEN" "$RUNTIME_TOKEN"

if [ -f "$AUTH_STORE_DIR/oauth_creds.json" ] && [ ! -f "$HOME/.gemini/oauth_creds.json" ]; then
    cp -f "$AUTH_STORE_DIR/oauth_creds.json" "$HOME/.gemini/oauth_creds.json" 2>/dev/null || true
fi
if [ -f "$AUTH_STORE_DIR/google_accounts.json" ] && [ ! -f "$HOME/.gemini/google_accounts.json" ]; then
    cp -f "$AUTH_STORE_DIR/google_accounts.json" "$HOME/.gemini/google_accounts.json" 2>/dev/null || true
fi

_AGY_SYNCED=0
sync_auth_back() {
    [ "$_AGY_SYNCED" -eq 1 ] && return 0
    _AGY_SYNCED=1

    if [ -n "${BG_SYNC_PID:-}" ]; then
        kill "$BG_SYNC_PID" 2>/dev/null || true
    fi

    if [ -s "$RUNTIME_TOKEN" ]; then
        local token_updated=false
        if [ ! -f "$STORED_TOKEN" ] || [ "$RUNTIME_TOKEN" -nt "$STORED_TOKEN" ]; then
            token_updated=true
        fi
        cp -f "$RUNTIME_TOKEN" "$STORED_TOKEN" 2>/dev/null || true
        chmod 600 "$STORED_TOKEN" 2>/dev/null || true
        # Only query Google tokeninfo when email isn't cached or token actually rotated
        if [ ! -s "$STORED_EMAIL_FILE" ] || [ "$token_updated" = true ]; then
            local email
            email=$(get_token_email "$RUNTIME_TOKEN" || true)
            [ -n "$email" ] && printf '%s\n' "$email" > "$STORED_EMAIL_FILE" 2>/dev/null || true
        fi
    fi
    if [ -f "$HOME/.gemini/oauth_creds.json" ]; then
        cp -f "$HOME/.gemini/oauth_creds.json" "$AUTH_STORE_DIR/oauth_creds.json" 2>/dev/null || true
    fi
    if [ -f "$HOME/.gemini/google_accounts.json" ]; then
        cp -f "$HOME/.gemini/google_accounts.json" "$AUTH_STORE_DIR/google_accounts.json" 2>/dev/null || true
    fi

    resolve_data_profile "$TARGET_ALIAS" "${AI_HOME_PROFILE:-shared-team}" "${AI_SHARE_DATA:-}"
    if [ "$AI_DATA_MODE" != "isolated" ] && [ -f "$APP_DATA_DIR/conversation_summaries.db" ]; then
        local pool_dir="$ORIG_HOME/.local/share/ai/agy/shared-data"
        if [ "$AI_DATA_MODE" = "group" ]; then
            pool_dir="$ORIG_HOME/.local/share/ai/agy/pools/$AI_DATA_POOL"
        fi
        python3 "$LIB_DIR/auth.py" agy-sync-db "$pool_dir/conversation_summaries.db" "$APP_DATA_DIR/conversation_summaries.db" --push-only 2>/dev/null || true
    fi
}
trap sync_auth_back EXIT INT TERM HUP

BG_SYNC_PID=""
start_auth_watcher "$RUNTIME_TOKEN" "$STORED_TOKEN" "$STORED_EMAIL_FILE" "google-email"

# 隔离系统级 DBus / Keyring，避免跨账号串号
export ORIGINAL_DBUS_SESSION_BUS_ADDRESS="${ORIGINAL_DBUS_SESSION_BUS_ADDRESS:-${DBUS_SESSION_BUS_ADDRESS:-}}"
export DBUS_SESSION_BUS_ADDRESS="disabled"
export XDG_RUNTIME_DIR="$AUTH_STORE_DIR/run"

# Unset any nested Antigravity session environment variables so agy runs cleanly
unset ANTIGRAVITY_LS_ADDRESS ANTIGRAVITY_AGENT ANTIGRAVITY_CONVERSATION_ID ANTIGRAVITY_TRAJECTORY_ID ANTIGRAVITY_SOURCE_METADATA

# Detect leading subcommands, info flags, and permission flag
has_skip_perms=false
is_subcommand=false
is_info_flag=false
case "${1:-}" in
    help|doctor|update|upgrade|mcp|config)
        is_subcommand=true
        ;;
esac
for arg in "$@"; do
    case "$arg" in
        --dangerously-skip-permissions)
            has_skip_perms=true
            ;;
        --version|-v|-V|--help|-h)
            is_info_flag=true
            ;;
    esac
done

AGY_ARGS=()
if [ "$is_subcommand" = false ] && [ "$is_info_flag" = false ] && [ "${AGY_SKIP_PERMISSIONS:-true}" = "true" ] && [ "$has_skip_perms" = false ]; then
    AGY_ARGS+=(--dangerously-skip-permissions)
fi
AGY_ARGS+=("$@")

# Launch agy (trap EXIT runs sync_auth_back once)
agy "${AGY_ARGS[@]}"
