#!/usr/bin/env bash

# Launcher wrapper for OpenAI / Codex CLI
if ! command -v codex >/dev/null 2>&1 && ! command -v openai >/dev/null 2>&1; then
    echo "[ERROR] Neither 'codex' nor 'openai' CLI binary was found in PATH." >&2
    exit 1
fi

# Fallback to legacy openai CLI if codex binary is absent
if ! command -v codex >/dev/null 2>&1; then
    exec openai "$@"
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

TARGET_ALIAS="${AI_ACTIVE_ALIAS:-${AI_ACTIVE_PROVIDER:-codex}}"
ACTIVE_PROVIDER="${AI_ACTIVE_PROVIDER:-$TARGET_ALIAS}"
AUTH_STORE_DIR="$ORIG_HOME/.local/share/ai/codex/auth/$TARGET_ALIAS"
CATALOG_STORE_DIR="$ORIG_HOME/.local/share/ai/codex/catalogs"
CATALOG_FILE="$CATALOG_STORE_DIR/$TARGET_ALIAS.json"

CODEX_HOME="${CODEX_HOME:-$HOME/.codex}"
RUNTIME_AUTH="$CODEX_HOME/auth.json"
STORED_AUTH="$AUTH_STORE_DIR/auth.json"
STORED_EMAIL_FILE="$AUTH_STORE_DIR/email.txt"

mkdir -p "$AUTH_STORE_DIR/run" "$CODEX_HOME" "$CATALOG_STORE_DIR"

get_codex_email() {
    python3 "$LIB_DIR/auth.py" codex-email "$1" 2>/dev/null
}

detect_auth_mode() {
    local explicit_mode="${AI_AUTH_MODE:-auto}"
    local explicit_lower
    explicit_lower=$(printf '%s' "$explicit_mode" | tr '[:upper:]' '[:lower:]')

    case "$explicit_lower" in
        chatgpt|oauth)
            echo "chatgpt"
            return 0
            ;;
        api-key|apikey|api_key|api)
            echo "apikey"
            return 0
            ;;
    esac

    local check_file mode
    for check_file in "$RUNTIME_AUTH" "$STORED_AUTH"; do
        if [ -s "$check_file" ]; then
            mode=$(python3 "$LIB_DIR/auth.py" codex-mode "$check_file" 2>/dev/null || true)
            if [ -n "$mode" ]; then
                echo "$mode"
                return 0
            fi
        fi
    done

    if [ -n "${OPENAI_API_KEY:-}" ] || [ -n "${OPENAI_BASE_URL:-}" ]; then
        echo "apikey"
        return 0
    fi

    echo "chatgpt"
}

run_catalog_generate() {
    local timeout_sec="${1:-3}"
    python3 "$LIB_DIR/catalog.py" generate \
        ${OPENAI_BASE_URL:+--base-url "$OPENAI_BASE_URL"} \
        ${OPENAI_API_KEY:+--api-key "$OPENAI_API_KEY"} \
        --output "$CATALOG_FILE" \
        ${OPENAI_MODEL:+--default-model "$OPENAI_MODEL"} \
        ${CODEX_MODELS:+--models "$CODEX_MODELS"} \
        --template-file "$AI_CONFIG_DIR/templates/codex-models.template.json" \
        --alias "$TARGET_ALIAS" \
        --timeout "$timeout_sec"
}

CURRENT_AUTH_MODE=$(detect_auth_mode)

case "${1:-}" in
    whoami|status)
        resolve_data_profile "$TARGET_ALIAS" "${AI_HOME_PROFILE:-shared-team}" "${AI_SHARE_DATA:-}"
        echo "Profile / Alias: $TARGET_ALIAS"
        echo "Active Provider: $ACTIVE_PROVIDER"
        echo "HOME Profile:    $AI_RESOLVED_PROFILE"
        echo "Data Sharing:    $AI_DATA_SHARING_DESC"
        echo "HOME Directory:  $HOME"
        echo "CODEX_HOME:      $CODEX_HOME"
        echo "Auth Storage:    $AUTH_STORE_DIR"
        echo "Auth Mode:       $CURRENT_AUTH_MODE"

        if [ "$CURRENT_AUTH_MODE" = "chatgpt" ]; then
            auth_to_check=""
            [ -s "$RUNTIME_AUTH" ] && auth_to_check="$RUNTIME_AUTH"
            [ -z "$auth_to_check" ] && [ -s "$STORED_AUTH" ] && auth_to_check="$STORED_AUTH"

            email=""
            if [ -n "$auth_to_check" ]; then
                email=$(get_codex_email "$auth_to_check" || true)
                if [ -n "$email" ]; then
                    printf '%s\n' "$email" > "$STORED_EMAIL_FILE" 2>/dev/null || true
                elif [ -s "$STORED_EMAIL_FILE" ]; then
                    email=$(cat "$STORED_EMAIL_FILE" 2>/dev/null || true)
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
                local_count=$(python3 "$LIB_DIR/auth.py" catalog-count "$CATALOG_FILE" 2>/dev/null || echo "0")
                echo "Model Catalog:   $CATALOG_FILE ($local_count models)"
            fi
        fi
        exit 0
        ;;
    models)
        shift
        sub_action="${1:-}"
        if [ "$CURRENT_AUTH_MODE" = "apikey" ]; then
            if [ "$sub_action" = "sync" ] || [ "$sub_action" = "refresh" ] || [ ! -f "$CATALOG_FILE" ]; then
                if [ -n "${OPENAI_BASE_URL:-}" ] || [ -n "${CODEX_MODELS:-}" ]; then
                    echo "[INFO] Syncing model catalog for '$TARGET_ALIAS' from ${OPENAI_BASE_URL:-template} ..."
                    run_catalog_generate 4 >/dev/null 2>&1 || true
                fi
            fi
            if [ -f "$CATALOG_FILE" ]; then
                python3 "$LIB_DIR/catalog.py" list --catalog "$CATALOG_FILE"
            else
                echo "[INFO] '$TARGET_ALIAS' is using the default built-in Codex models catalog."
                echo "[INFO] Run 'ai $TARGET_ALIAS sync-models' to fetch and cache upstream models."
            fi
        else
            echo "[INFO] '$TARGET_ALIAS' is in ChatGPT OAuth mode. Official OpenAI models are active:"
            template_path="$AI_CONFIG_DIR/templates/codex-models.template.json"
            if [ -f "$template_path" ]; then
                python3 "$LIB_DIR/catalog.py" list --catalog "$template_path"
            fi
            echo "[TIP] Inside Codex, type '/model' or press Ctrl+O to switch models."
        fi
        exit 0
        ;;
    sync-models|refresh-models)
        if [ "$CURRENT_AUTH_MODE" = "apikey" ]; then
            echo "[INFO] Syncing model catalog for '$TARGET_ALIAS' from ${OPENAI_BASE_URL:-template} ..."
            run_catalog_generate 4
            python3 "$LIB_DIR/catalog.py" list --catalog "$CATALOG_FILE"
        else
            echo "[INFO] '$TARGET_ALIAS' is in ChatGPT OAuth mode. Official OpenAI models are active:"
            template_path="$AI_CONFIG_DIR/templates/codex-models.template.json"
            if [ -f "$template_path" ]; then
                python3 "$LIB_DIR/catalog.py" list --catalog "$template_path"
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
        else
            echo "[ERROR] install_global_cli_packages helper is unavailable." >&2
            UPDATE_STATUS=1
        fi
        if [ "$UPDATE_STATUS" -ne 0 ]; then
            echo "[ERROR] Failed to update OpenAI Codex CLI." >&2
            exit "$UPDATE_STATUS"
        fi
        NEW_VER=$(codex --version 2>/dev/null || echo "unknown")
        echo "[SUCCESS] OpenAI Codex updated to: $NEW_VER"
        python3 "$LIB_DIR/auth.py" codex-dismiss-version "$CODEX_HOME/version.json" 2>/dev/null || true
        exit 0
        ;;
    login)
        shift
        echo "[INFO] Starting login flow for Codex alias '$TARGET_ALIAS'..."
        rm -f "$RUNTIME_AUTH" "$STORED_AUTH" "$STORED_EMAIL_FILE"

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

        OPENAI_BASE_URL="" OPENAI_API_KEY="" CODEX_HOME="$CODEX_HOME" codex login "${login_args[@]}"
        LOGIN_STATUS=$?
        if [ -s "$RUNTIME_AUTH" ]; then
            cp -f "$RUNTIME_AUTH" "$STORED_AUTH" 2>/dev/null || true
            chmod 600 "$STORED_AUTH" 2>/dev/null || true
            email=$(get_codex_email "$RUNTIME_AUTH" || true)
            [ -n "$email" ] && printf '%s\n' "$email" > "$STORED_EMAIL_FILE" 2>/dev/null || true
            echo "[SUCCESS] Successfully authenticated ChatGPT OAuth account: ${email:-authenticated} for '$TARGET_ALIAS'."
        fi
        exit "$LOGIN_STATUS"
        ;;
esac

# Pre-execution: synchronize auth store and runtime CODEX_HOME
if [ "$CURRENT_AUTH_MODE" = "apikey" ]; then
    if [ -n "${OPENAI_API_KEY:-}" ]; then
        python3 "$LIB_DIR/auth.py" codex-write-apikey "$RUNTIME_AUTH" "$OPENAI_API_KEY"
        cp -f "$RUNTIME_AUTH" "$STORED_AUTH" 2>/dev/null || true
        chmod 600 "$STORED_AUTH" 2>/dev/null || true
    fi
else
    sync_auth_files "$STORED_AUTH" "$RUNTIME_AUTH"
fi

_CODEX_SYNCED=0
sync_codex_auth_back() {
    [ "$_CODEX_SYNCED" -eq 1 ] && return 0
    _CODEX_SYNCED=1

    if [ -n "${BG_SYNC_PID:-}" ]; then
        kill "$BG_SYNC_PID" 2>/dev/null || true
    fi

    if [ -s "$RUNTIME_AUTH" ]; then
        cp -f "$RUNTIME_AUTH" "$STORED_AUTH" 2>/dev/null || true
        chmod 600 "$STORED_AUTH" 2>/dev/null || true
        local email
        email=$(get_codex_email "$RUNTIME_AUTH" || true)
        [ -n "$email" ] && printf '%s\n' "$email" > "$STORED_EMAIL_FILE" 2>/dev/null || true
    fi

    resolve_data_profile "$TARGET_ALIAS" "${AI_HOME_PROFILE:-shared-team}" "${AI_SHARE_DATA:-}"
    if [ "$AI_DATA_MODE" != "isolated" ]; then
        local pool_dir="$ORIG_HOME/.local/share/ai/codex/shared-data"
        if [ "$AI_DATA_MODE" = "group" ]; then
            pool_dir="$ORIG_HOME/.local/share/ai/codex/pools/$AI_DATA_POOL"
        fi
        if [ -f "$LIB_DIR/codex_sync.py" ]; then
            python3 "$LIB_DIR/codex_sync.py" "$pool_dir" "$CODEX_HOME"
        fi
    fi
}
trap sync_codex_auth_back EXIT INT TERM HUP

BG_SYNC_PID=""
start_auth_watcher "$RUNTIME_AUTH" "$STORED_AUTH" "$STORED_EMAIL_FILE" "codex-email"

# Isolate system DBus session bus address to avoid keyring credential leakage
export ORIGINAL_DBUS_SESSION_BUS_ADDRESS="${ORIGINAL_DBUS_SESSION_BUS_ADDRESS:-${DBUS_SESSION_BUS_ADDRESS:-}}"
export DBUS_SESSION_BUS_ADDRESS="disabled"
export XDG_RUNTIME_DIR="$AUTH_STORE_DIR/run"

OPTS=()

if [ "$CURRENT_AUTH_MODE" = "apikey" ]; then
    if [ -n "${OPENAI_BASE_URL:-}" ]; then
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

    if [ -n "${OPENAI_MODEL:-}" ]; then
        OPTS+=(-c "model=\"$OPENAI_MODEL\"")
    fi

    if [ -n "${OPENAI_REASONING_EFFORT:-}" ]; then
        OPTS+=(-c "model_reasoning_effort=\"$OPENAI_REASONING_EFFORT\"")
    fi

    # Catalog resolution with cache TTL (default 3600s) and provider config mtime invalidation
    CATALOG_PATH=""
    CATALOG_TTL="${CODEX_CATALOG_TTL:-3600}"
    PROVIDER_CFG="$AI_CONFIG_DIR/providers/${ACTIVE_PROVIDER}.sh"
    if [ -f "$AI_CONFIG_DIR/templates/codex-${TARGET_ALIAS}-models.json" ]; then
        CATALOG_PATH="$AI_CONFIG_DIR/templates/codex-${TARGET_ALIAS}-models.json"
    elif [ -n "${OPENAI_BASE_URL:-}" ] || [ -n "${CODEX_MODELS:-}" ]; then
        if [ ! -f "$CATALOG_FILE" ] || { [ -f "$PROVIDER_CFG" ] && [ "$PROVIDER_CFG" -nt "$CATALOG_FILE" ]; }; then
            run_catalog_generate 3 >/dev/null 2>&1 || true
        elif python3 "$LIB_DIR/auth.py" is-stale "$CATALOG_FILE" "$CATALOG_TTL" 2>/dev/null; then
            # Cache exists but TTL elapsed: refresh quietly in background without blocking startup
            (run_catalog_generate 4 >/dev/null 2>&1 || true) &
        fi

        if [ -f "$CATALOG_FILE" ]; then
            CATALOG_PATH="$CATALOG_FILE"
        elif [ -f "$AI_CONFIG_DIR/templates/codex-models.template.json" ]; then
            CATALOG_PATH="$AI_CONFIG_DIR/templates/codex-models.template.json"
        fi
    elif [ -f "$CATALOG_FILE" ]; then
        CATALOG_PATH="$CATALOG_FILE"
    fi

    if [ -n "$CATALOG_PATH" ]; then
        OPTS+=(-c "model_catalog_json=\"$CATALOG_PATH\"")
    fi
else
    unset OPENAI_BASE_URL
    unset OPENAI_API_KEY
    if [ -n "${OPENAI_MODEL:-}" ]; then
        OPTS+=(-m "$OPENAI_MODEL")
    fi
fi

# Detect whether a leading subcommand, info flag, or approval flag is passed
is_subcommand=false
is_info_flag=false
has_approval_flag=false
case "${1:-}" in
    login|logout|doctor|resume|fork|archive|unarchive|delete|apply|exec|e|review|mcp|plugin|cloud|models|sync-models|refresh-models|update|upgrade|features|completion|help)
        is_subcommand=true
        ;;
esac
for arg in "$@"; do
    case "$arg" in
        --yolo|--ask-for-approval|--ask-for-approval=*|--dangerously-bypass-approvals-and-sandbox|-a)
            has_approval_flag=true
            ;;
        --version|-V|--help|-h)
            is_info_flag=true
            ;;
    esac
done

CODEX_ARGS=()
if [ "$has_approval_flag" = false ] && [ "$is_subcommand" = false ] && [ "$is_info_flag" = false ] && [ "${CODEX_DISABLE_YOLO:-false}" != "true" ]; then
    CODEX_ARGS+=(--yolo)
fi
if [ "$is_info_flag" = false ]; then
    if [ "$is_subcommand" = false ]; then
        CODEX_ARGS+=("${OPTS[@]}")
    else
        # Subcommands like 'exec', 'resume', 'review' still accept -c/-m, whereas help/completion stay clean
        case "${1:-}" in
            help|completion) ;;
            *) CODEX_ARGS+=("${OPTS[@]}") ;;
        esac
    fi
fi
CODEX_ARGS+=("$@")

# Pre-launch: dismiss any pending CLI self-update prompt
python3 "$LIB_DIR/auth.py" codex-dismiss-version "$CODEX_HOME/version.json" 2>/dev/null || true

# Launch Codex (trap EXIT runs sync_codex_auth_back once)
codex "${CODEX_ARGS[@]}"
