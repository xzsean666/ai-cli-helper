#!/usr/bin/env bash

# Launcher wrapper for OpenAI / Codex CLI
if ! command -v codex >/dev/null 2>&1 && ! command -v openai >/dev/null 2>&1; then
    echo "[ERROR] Neither 'codex' nor 'openai' CLI binary was found in PATH."
    exit 1
fi

# Fallback to legacy openai CLI if codex binary is absent
if ! command -v codex >/dev/null 2>&1; then
    exec openai "$@"
fi

TARGET_ALIAS="${AI_ACTIVE_ALIAS:-${AI_ACTIVE_PROVIDER:-codex}}"
ORIG_HOME="${AI_ORIGINAL_HOME:-$HOME}"
AUTH_STORE_DIR="$ORIG_HOME/.local/share/ai/codex/auth/$TARGET_ALIAS"
CATALOG_STORE_DIR="$ORIG_HOME/.local/share/ai/codex/catalogs"
CATALOG_FILE="$CATALOG_STORE_DIR/$TARGET_ALIAS.json"
AI_CONFIG_DIR="${AI_CONFIG_DIR:-$ORIG_HOME/.config/ai}"

CODEX_HOME="${CODEX_HOME:-$HOME/.codex}"
RUNTIME_AUTH="$CODEX_HOME/auth.json"
STORED_AUTH="$AUTH_STORE_DIR/auth.json"
STORED_EMAIL_FILE="$AUTH_STORE_DIR/email.txt"

mkdir -p "$AUTH_STORE_DIR/run"
mkdir -p "$CODEX_HOME"
mkdir -p "$CATALOG_STORE_DIR"

# Helper function to extract email from a Codex auth.json file
get_codex_email() {
    local auth_file="$1"
    if [ -s "$auth_file" ]; then
        python3 -c "
import json, base64, sys

auth_path = '$auth_file'
try:
    with open(auth_path) as f:
        data = json.load(f)
    # Check tokens.id_token JWT payload
    tokens = data.get('tokens', {}) if isinstance(data, dict) else {}
    id_token = tokens.get('id_token') or (data.get('id_token') if isinstance(data, dict) else '')
    if id_token and isinstance(id_token, str) and '.' in id_token:
        parts = id_token.split('.')
        if len(parts) >= 2:
            payload = parts[1]
            payload += '=' * ((4 - len(payload) % 4) % 4)
            claims = json.loads(base64.urlsafe_b64decode(payload.encode()))
            em = claims.get('email') or claims.get('https://api.openai.com/profile', {}).get('email')
            if em:
                print(em)
                sys.exit(0)
    # Check direct user email fields
    em = data.get('email') or data.get('user', {}).get('email') if isinstance(data, dict) else ''
    if em:
        print(em)
        sys.exit(0)
except Exception:
    pass
sys.exit(1)
" 2>/dev/null
    fi
}

# Helper function to determine authentication mode (chatgpt vs apikey)
detect_auth_mode() {
    local explicit_mode="${AI_AUTH_MODE:-auto}"
    local explicit_lower
    explicit_lower=$(echo "$explicit_mode" | tr '[:upper:]' '[:lower:]')

    case "$explicit_lower" in
        "chatgpt"|"oauth")
            echo "chatgpt"
            return 0
            ;;
        "api-key"|"apikey"|"api_key"|"api")
            echo "apikey"
            return 0
            ;;
    esac

    # In auto mode:
    # 1. Check if auth.json already has stored ChatGPT OAuth tokens
    for check_file in "$RUNTIME_AUTH" "$STORED_AUTH"; do
        if [ -s "$check_file" ]; then
            local mode
            mode=$(python3 -c "
import json
try:
    with open('$check_file') as f:
        d = json.load(f)
    if d.get('auth_mode') == 'chatgpt' or ('tokens' in d and d['tokens'].get('access_token')):
        print('chatgpt')
    elif d.get('auth_mode') == 'apikey' or d.get('OPENAI_API_KEY'):
        print('apikey')
except Exception: pass
" 2>/dev/null)
            if [ -n "$mode" ]; then
                echo "$mode"
                return 0
            fi
        fi
    done

    # 2. If OPENAI_API_KEY is explicitly set and non-empty, prioritize API key mode
    if [ -n "$OPENAI_API_KEY" ]; then
        echo "apikey"
        return 0
    fi

    # 3. If OPENAI_BASE_URL is set, assume API mode
    if [ -n "$OPENAI_BASE_URL" ]; then
        echo "apikey"
        return 0
    fi

    echo "chatgpt"
}

CURRENT_AUTH_MODE=$(detect_auth_mode)

# Helper subcommands for Codex credential & profile management
case "$1" in
    whoami|status)
        raw_prof="${AI_HOME_PROFILE:-shared-team}"
        prof_lower=$(echo "$raw_prof" | tr '[:upper:]' '[:lower:]')
        share_status=""
        case "$prof_lower" in
            "isolated"|"isolate"|"private"|"standalone")
                share_status="Isolated (private to $TARGET_ALIAS)"
                ;;
            "shared"|"share"|"shared-team"|"shared-data"|"common"|"team")
                if [ "$AI_SHARE_DATA" = "false" ]; then
                    share_status="Isolated (private to $TARGET_ALIAS)"
                else
                    share_status="Shared (global: shared-data)"
                fi
                ;;
            *)
                if [ "$prof_lower" = "$TARGET_ALIAS" ]; then
                    share_status="Isolated (private to $TARGET_ALIAS)"
                else
                    share_status="Shared (group pool: $raw_prof)"
                fi
                ;;
        esac

        echo "Profile / Alias: $TARGET_ALIAS"
        echo "HOME Profile:    $raw_prof"
        echo "Data Sharing:    $share_status"
        echo "HOME Directory:  $HOME"
        echo "CODEX_HOME:      $CODEX_HOME"
        echo "Auth Storage:    $AUTH_STORE_DIR"
        echo "Auth Mode:       $CURRENT_AUTH_MODE"

        if [ "$CURRENT_AUTH_MODE" = "chatgpt" ]; then
            auth_to_check=""
            if [ -s "$RUNTIME_AUTH" ]; then
                auth_to_check="$RUNTIME_AUTH"
            elif [ -s "$STORED_AUTH" ]; then
                auth_to_check="$STORED_AUTH"
            fi

            email=""
            if [ -n "$auth_to_check" ]; then
                email=$(get_codex_email "$auth_to_check")
                if [ -n "$email" ]; then
                    echo "$email" > "$STORED_EMAIL_FILE" 2>/dev/null
                elif [ -s "$STORED_EMAIL_FILE" ]; then
                    email=$(cat "$STORED_EMAIL_FILE" 2>/dev/null)
                fi
            fi

            if [ -n "$email" ]; then
                echo "ChatGPT Account: $email"
            elif [ -n "$auth_to_check" ]; then
                echo "ChatGPT Account: (authenticated)"
            else
                echo "ChatGPT Account: (not logged in. Run 'ai $TARGET_ALIAS login' for device-auth, or 'ai $TARGET_ALIAS login --browser')"
            fi
        else
            echo "API Key:         ${OPENAI_API_KEY:+configured (*****)}"
            echo "Base URL:        ${OPENAI_BASE_URL:-(default / official)}"
            echo "Model:           ${OPENAI_MODEL:-(default)}"
            echo "Reasoning Effort:${OPENAI_REASONING_EFFORT:-(default)}"
            if [ -f "$CATALOG_FILE" ]; then
                local_count=$(python3 -c "import json; print(len(json.load(open('$CATALOG_FILE')).get('models', [])))" 2>/dev/null || echo "0")
                echo "Model Catalog:   $CATALOG_FILE ($local_count models)"
            fi
        fi
        exit 0
        ;;
    models)
        shift
        sub_action="$1"
        if [ "$CURRENT_AUTH_MODE" = "apikey" ]; then
            if [ "$sub_action" = "sync" ] || [ "$sub_action" = "refresh" ] || [ ! -f "$CATALOG_FILE" ]; then
                if [ -n "$OPENAI_BASE_URL" ] || [ -n "$CODEX_MODELS" ]; then
                    echo "[INFO] Syncing model catalog for '$TARGET_ALIAS' from ${OPENAI_BASE_URL:-template} ..."
                    python3 "$AI_CONFIG_DIR/lib/catalog.py" generate \
                        ${OPENAI_BASE_URL:+--base-url "$OPENAI_BASE_URL"} \
                        ${OPENAI_API_KEY:+--api-key "$OPENAI_API_KEY"} \
                        --output "$CATALOG_FILE" \
                        ${OPENAI_MODEL:+--default-model "$OPENAI_MODEL"} \
                        ${CODEX_MODELS:+--models "$CODEX_MODELS"} \
                        --template-file "$AI_CONFIG_DIR/templates/codex-models.template.json" \
                        --alias "$TARGET_ALIAS" 2>/dev/null || true
                fi
            fi
            if [ -f "$CATALOG_FILE" ]; then
                python3 "$AI_CONFIG_DIR/lib/catalog.py" list --catalog "$CATALOG_FILE"
            else
                echo "[INFO] '$TARGET_ALIAS' is using the default built-in Codex models catalog."
                echo "[INFO] Run 'ai $TARGET_ALIAS sync-models' to fetch and cache upstream models."
            fi
        else
            echo "[INFO] '$TARGET_ALIAS' is in ChatGPT OAuth mode. Official OpenAI models are active:"
            template_path="$AI_CONFIG_DIR/templates/codex-models.template.json"
            if [ -f "$template_path" ]; then
                python3 "$AI_CONFIG_DIR/lib/catalog.py" list --catalog "$template_path"
            fi
            echo "[TIP] Inside Codex, type '/model' or press Ctrl+O to switch models."
        fi
        exit 0
        ;;
    sync-models|refresh-models)
        if [ "$CURRENT_AUTH_MODE" = "apikey" ]; then
            echo "[INFO] Syncing model catalog for '$TARGET_ALIAS' from ${OPENAI_BASE_URL:-template} ..."
            python3 "$AI_CONFIG_DIR/lib/catalog.py" generate \
                ${OPENAI_BASE_URL:+--base-url "$OPENAI_BASE_URL"} \
                ${OPENAI_API_KEY:+--api-key "$OPENAI_API_KEY"} \
                --output "$CATALOG_FILE" \
                ${OPENAI_MODEL:+--default-model "$OPENAI_MODEL"} \
                ${CODEX_MODELS:+--models "$CODEX_MODELS"} \
                --template-file "$AI_CONFIG_DIR/templates/codex-models.template.json" \
                --alias "$TARGET_ALIAS"
            python3 "$AI_CONFIG_DIR/lib/catalog.py" list --catalog "$CATALOG_FILE"
        else
            echo "[INFO] '$TARGET_ALIAS' is in ChatGPT OAuth mode. Official OpenAI models are active:"
            template_path="$AI_CONFIG_DIR/templates/codex-models.template.json"
            if [ -f "$template_path" ]; then
                python3 "$AI_CONFIG_DIR/lib/catalog.py" list --catalog "$template_path"
            fi
            echo "[TIP] Inside Codex, type '/model' or press Ctrl+O to switch models."
        fi
        exit 0
        ;;
    logout)
        rm -f "$STORED_AUTH" "$STORED_EMAIL_FILE" "$RUNTIME_AUTH"
        CODEX_HOME="$CODEX_HOME" codex logout 2>/dev/null || true
        echo "[SUCCESS] Logged out from Codex alias '$TARGET_ALIAS'. Stored credentials removed."
        exit 0
        ;;
    update|upgrade)
        shift
        echo "[INFO] Updating OpenAI Codex CLI to latest version..."
        if declare -F install_global_cli_packages >/dev/null 2>&1; then
            install_global_cli_packages @openai/codex@latest
            UPDATE_STATUS=$?
        elif command -v pnpm >/dev/null 2>&1; then
            HOME="${AI_ORIGINAL_HOME:-$HOME}" COREPACK_ENABLE_DOWNLOAD_PROMPT=0 pnpm add -g @openai/codex@latest </dev/null
            UPDATE_STATUS=$?
        elif command -v npm >/dev/null 2>&1; then
            HOME="${AI_ORIGINAL_HOME:-$HOME}" npm install -g @openai/codex@latest </dev/null
            UPDATE_STATUS=$?
        elif command -v bun >/dev/null 2>&1; then
            HOME="${AI_ORIGINAL_HOME:-$HOME}" bun install -g @openai/codex@latest </dev/null
            UPDATE_STATUS=$?
        else
            echo "[ERROR] Neither pnpm, npm, nor bun was found in PATH." >&2
            UPDATE_STATUS=1
        fi
        if [ "$UPDATE_STATUS" -ne 0 ]; then
            echo "[ERROR] Failed to update OpenAI Codex CLI." >&2
            exit $UPDATE_STATUS
        fi
        NEW_VER=$(codex --version 2>/dev/null || echo "unknown")
        echo "[SUCCESS] OpenAI Codex updated to: $NEW_VER"
        if [ -f "$CODEX_HOME/version.json" ]; then
            python3 -c "
import json
fpath = '$CODEX_HOME/version.json'
try:
    with open(fpath, 'r') as f:
        data = json.load(f)
    latest = data.get('latest_version')
    if latest:
        data['dismissed_version'] = latest
        with open(fpath, 'w') as f:
            json.dump(data, f)
except Exception:
    pass
" 2>/dev/null || true
        fi
        exit 0
        ;;
    login)
        shift
        echo "[INFO] Starting login flow for Codex alias '$TARGET_ALIAS'..."
        # If user is logging in with ChatGPT, clear previous apikey or tokens to avoid stale state
        rm -f "$RUNTIME_AUTH" "$STORED_AUTH" "$STORED_EMAIL_FILE"

        # Default to --device-auth unless user explicitly asks for browser flow or passes another auth mode/subcommand
        use_device_auth=true
        login_args=()
        for arg in "$@"; do
            case "$arg" in
                --browser|--web)
                    use_device_auth=false
                    ;;
                --device-auth|--with-api-key|--with-access-token|-h|--help|status|help)
                    use_device_auth=false
                    login_args+=("$arg")
                    ;;
                *)
                    login_args+=("$arg")
                    ;;
            esac
        done
        if [ "$use_device_auth" = true ] && [ "${CODEX_LOGIN_BROWSER:-false}" != "true" ]; then
            login_args+=(--device-auth)
        fi

        # Temporarily isolate OPENAI_BASE_URL and OPENAI_API_KEY so login connects to official OpenAI
        OPENAI_BASE_URL="" OPENAI_API_KEY="" CODEX_HOME="$CODEX_HOME" codex login "${login_args[@]}"
        LOGIN_STATUS=$?
        if [ -s "$RUNTIME_AUTH" ]; then
            cp -f "$RUNTIME_AUTH" "$STORED_AUTH" 2>/dev/null || true
            chmod 600 "$STORED_AUTH" 2>/dev/null || true
            email=$(get_codex_email "$RUNTIME_AUTH")
            [ -n "$email" ] && echo "$email" > "$STORED_EMAIL_FILE" 2>/dev/null
            echo "[SUCCESS] Successfully authenticated ChatGPT OAuth account: ${email:-authenticated} for '$TARGET_ALIAS'."
            echo "[INFO] ChatGPT OAuth mode is now active. All official OpenAI models (GPT-6 Astra, GPT-6 Sol, GPT-5.6 Terra...) are ready."
        fi
        exit $LOGIN_STATUS
        ;;
esac

# Pre-execution: synchronize auth store and runtime CODEX_HOME
if [ "$CURRENT_AUTH_MODE" = "apikey" ]; then
    if [ -n "$OPENAI_API_KEY" ]; then
        umask 077
        printf '{"auth_mode":"apikey","OPENAI_API_KEY":"%s"}\n' "$OPENAI_API_KEY" > "$RUNTIME_AUTH"
        cp -f "$RUNTIME_AUTH" "$STORED_AUTH" 2>/dev/null || true
        chmod 600 "$STORED_AUTH" 2>/dev/null || true
    fi
else
    # ChatGPT OAuth mode: sync stored auth into runtime
    if [ -s "$STORED_AUTH" ] && [ ! -s "$RUNTIME_AUTH" ]; then
        cp -f "$STORED_AUTH" "$RUNTIME_AUTH"
        chmod 600 "$RUNTIME_AUTH" 2>/dev/null || true
    elif [ -s "$RUNTIME_AUTH" ] && [ ! -s "$STORED_AUTH" ]; then
        cp -f "$RUNTIME_AUTH" "$STORED_AUTH"
        chmod 600 "$STORED_AUTH" 2>/dev/null || true
    elif [ -s "$STORED_AUTH" ] && [ -s "$RUNTIME_AUTH" ]; then
        if [ "$STORED_AUTH" -nt "$RUNTIME_AUTH" ]; then
            cp -f "$STORED_AUTH" "$RUNTIME_AUTH"
            chmod 600 "$RUNTIME_AUTH" 2>/dev/null || true
        elif [ "$RUNTIME_AUTH" -nt "$STORED_AUTH" ]; then
            cp -f "$RUNTIME_AUTH" "$STORED_AUTH"
            chmod 600 "$STORED_AUTH" 2>/dev/null || true
        fi
    fi
fi

# Trap to sync any updated or refreshed credentials back to alias auth store
sync_codex_auth_back() {
    if [ -n "$BG_SYNC_PID" ]; then
        kill "$BG_SYNC_PID" 2>/dev/null || true
    fi

    if [ -s "$RUNTIME_AUTH" ]; then
        cp -f "$RUNTIME_AUTH" "$STORED_AUTH" 2>/dev/null || true
        chmod 600 "$STORED_AUTH" 2>/dev/null || true
        local email
        email=$(get_codex_email "$RUNTIME_AUTH")
        [ -n "$email" ] && echo "$email" > "$STORED_EMAIL_FILE" 2>/dev/null
    fi

    # Sync workspace state, sessions, index, and SQLite databases back to shared pool
    local raw_prof="${AI_HOME_PROFILE:-shared-team}"
    local prof_lower
    prof_lower=$(echo "$raw_prof" | tr '[:upper:]' '[:lower:]')
    if [ "$prof_lower" != "isolated" ] && [ "$prof_lower" != "private" ] && [ "$AI_SHARE_DATA" != "false" ]; then
        local pool_dir="$ORIG_HOME/.local/share/ai/codex/shared-data"
        if [ "$prof_lower" != "shared" ] && [ "$prof_lower" != "shared-team" ] && [ "$prof_lower" != "common" ] && [ "$prof_lower" != "team" ]; then
            pool_dir="$ORIG_HOME/.local/share/ai/codex/pools/$raw_prof"
        fi
        local sync_script="$AI_CONFIG_DIR/lib/codex_sync.py"
        [ ! -f "$sync_script" ] && sync_script="$(dirname "${BASH_SOURCE[0]}")/../lib/codex_sync.py"
        if [ -f "$sync_script" ]; then
            python3 "$sync_script" "$pool_dir" "$CODEX_HOME"
        fi
    fi
}
trap sync_codex_auth_back EXIT INT TERM HUP

# Background watcher to sync token as soon as user completes OAuth in browser/device code
(
    while kill -0 $$ 2>/dev/null; do
        sleep 3
        if [ -s "$RUNTIME_AUTH" ]; then
            if [ ! -f "$STORED_AUTH" ] || [ "$RUNTIME_AUTH" -nt "$STORED_AUTH" ]; then
                cp -f "$RUNTIME_AUTH" "$STORED_AUTH" 2>/dev/null || true
                chmod 600 "$STORED_AUTH" 2>/dev/null || true
                email=$(get_codex_email "$RUNTIME_AUTH")
                [ -n "$email" ] && echo "$email" > "$STORED_EMAIL_FILE" 2>/dev/null
            fi
        fi
    done
) >/dev/null 2>&1 &
BG_SYNC_PID=$!

# Isolate system DBus session bus address to avoid keyring credential leakage
export ORIGINAL_DBUS_SESSION_BUS_ADDRESS="${ORIGINAL_DBUS_SESSION_BUS_ADDRESS:-$DBUS_SESSION_BUS_ADDRESS}"
export DBUS_SESSION_BUS_ADDRESS="disabled"
export XDG_RUNTIME_DIR="$AUTH_STORE_DIR/run"

OPTS=()

# Configure API provider options ONLY when in apikey mode
if [ "$CURRENT_AUTH_MODE" = "apikey" ]; then
    if [ -n "$OPENAI_BASE_URL" ]; then
        ensure_https_base_url OPENAI_BASE_URL "https://api.openai.com/v1"
        OPTS+=(
            -c 'model_provider="ai_helper"'
            -c 'model_providers.ai_helper.name="AI CLI Helper"'
            -c "model_providers.ai_helper.base_url=\"$OPENAI_BASE_URL\""
            -c 'model_providers.ai_helper.env_key="OPENAI_API_KEY"'
            -c 'model_providers.ai_helper.wire_api="responses"'
            -c 'model_providers.ai_helper.supports_websockets=false'
        )
    fi

    if [ -n "$OPENAI_MODEL" ]; then
        OPTS+=(-c "model=\"$OPENAI_MODEL\"")
    fi

    if [ -n "$OPENAI_REASONING_EFFORT" ]; then
        OPTS+=(-c "model_reasoning_effort=\"$OPENAI_REASONING_EFFORT\"")
    fi

    # Automatically sync / refresh model catalog from upstream API on launch
    CATALOG_PATH=""
    if [ -f "$AI_CONFIG_DIR/templates/codex-${TARGET_ALIAS}-models.json" ]; then
        CATALOG_PATH="$AI_CONFIG_DIR/templates/codex-${TARGET_ALIAS}-models.json"
    elif [ -n "$OPENAI_BASE_URL" ] || [ -n "$CODEX_MODELS" ]; then
        if [ -f "$AI_CONFIG_DIR/lib/catalog.py" ]; then
            python3 "$AI_CONFIG_DIR/lib/catalog.py" generate \
                ${OPENAI_BASE_URL:+--base-url "$OPENAI_BASE_URL"} \
                ${OPENAI_API_KEY:+--api-key "$OPENAI_API_KEY"} \
                --output "$CATALOG_FILE" \
                ${OPENAI_MODEL:+--default-model "$OPENAI_MODEL"} \
                ${CODEX_MODELS:+--models "$CODEX_MODELS"} \
                --template-file "$AI_CONFIG_DIR/templates/codex-models.template.json" \
                --alias "$TARGET_ALIAS" \
                --timeout 3 >/dev/null 2>&1 || true
            [ -f "$CATALOG_FILE" ] && CATALOG_PATH="$CATALOG_FILE"
        fi
        if [ -z "$CATALOG_PATH" ] && [ -f "$CATALOG_FILE" ]; then
            CATALOG_PATH="$CATALOG_FILE"
        elif [ -z "$CATALOG_PATH" ] && [ -f "$AI_CONFIG_DIR/templates/codex-models.template.json" ]; then
            CATALOG_PATH="$AI_CONFIG_DIR/templates/codex-models.template.json"
        fi
    elif [ -f "$CATALOG_FILE" ]; then
        CATALOG_PATH="$CATALOG_FILE"
    fi

    if [ -n "$CATALOG_PATH" ]; then
        OPTS+=(-c "model_catalog_json=\"$CATALOG_PATH\"")
    fi
else
    # In ChatGPT OAuth mode:
    # 1. Cleanly isolate environment so third-party keys/URLs don't pollute official connection
    unset OPENAI_BASE_URL
    unset OPENAI_API_KEY
    # 2. Optionally pass model override if user explicitly set OPENAI_MODEL
    if [ -n "$OPENAI_MODEL" ]; then
        OPTS+=(-m "$OPENAI_MODEL")
    fi
fi

# Detect whether a known subcommand or approval flag is passed
is_subcommand=false
has_approval_flag=false
for arg in "$@"; do
    case "$arg" in
        --yolo|--ask-for-approval|--dangerously-bypass-approvals-and-sandbox|-a)
            has_approval_flag=true
            ;;
        login|logout|doctor|resume|fork|archive|unarchive|delete|apply|exec|e|review|mcp|plugin|cloud|models|sync-models|refresh-models|update|upgrade)
            is_subcommand=true
            ;;
    esac
done

CODEX_ARGS=()
if [ "$has_approval_flag" = false ] && [ "$is_subcommand" = false ] && [ "${CODEX_DISABLE_YOLO:-false}" != "true" ]; then
    CODEX_ARGS+=(--yolo)
fi
CODEX_ARGS+=("${OPTS[@]}")
CODEX_ARGS+=("$@")

# Pre-launch: dismiss any pending CLI self-update prompt to avoid blocking startup loop
if [ -f "$CODEX_HOME/version.json" ]; then
    python3 -c "
import json
fpath = '$CODEX_HOME/version.json'
try:
    with open(fpath, 'r') as f:
        data = json.load(f)
    latest = data.get('latest_version')
    if latest and data.get('dismissed_version') != latest:
        data['dismissed_version'] = latest
        with open(fpath, 'w') as f:
            json.dump(data, f)
except Exception:
    pass
" 2>/dev/null || true
fi

# Launch Codex
codex "${CODEX_ARGS[@]}"
EXIT_CODE=$?
sync_codex_auth_back
exit $EXIT_CODE
