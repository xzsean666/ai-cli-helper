#!/usr/bin/env bash

AI_CONFIG_DIR="${AI_CONFIG_DIR:-${AI_ORIGINAL_HOME:-$HOME}/.config/ai}"

ensure_https_base_url() {
    local variable_name="$1"
    local default_url="$2"
    local base_url="${!variable_name:-$default_url}"

    case "$base_url" in
        ws://*)
            base_url="https://${base_url#ws://}"
            ;;
        wss://*)
            base_url="https://${base_url#wss://}"
            ;;
    esac

    printf -v "$variable_name" '%s' "$base_url"
    export "${variable_name?}"
}
export -f ensure_https_base_url

# Determine effective provider for a target alias or base CLI.
# Priority:
#   1. Explicit override (AI_OVERRIDE_PROVIDER via -p/--provider or AI_PROVIDER env)
#   2. Non-base alias with dedicated providers/<alias>.sh (e.g. codexa, agya, claudeh)
#   3. Bare base CLI (claude, codex, gemini, openai, aider, qwen, agy):
#      - If current_provider is explicitly switched away from default 'openai', use current_provider
#        (for 'agy', only override with agy* providers so switching API providers doesn't break Google OAuth)
#      - Otherwise use providers/<base>.sh if present, else current_provider
resolve_provider_for_target() {
    local target="$1"
    local override_provider="${AI_OVERRIDE_PROVIDER:-${AI_PROVIDER:-}}"
    if [ -n "$override_provider" ]; then
        echo "$override_provider"
        return 0
    fi

    local base_cli=""
    base_cli=$(resolve_base_cli "$target" || true)
    local current_provider
    current_provider=$(get_current_provider)

    # Dedicated alias (target != base_cli), e.g., codexa, agyb, claudeh, openrouter
    if [ "$target" != "$base_cli" ]; then
        if [ -f "$AI_CONFIG_DIR/providers/${target}.sh" ]; then
            echo "$target"
            return 0
        fi
        if [ -n "$base_cli" ] && [ -f "$AI_CONFIG_DIR/providers/${base_cli}.sh" ]; then
            echo "$base_cli"
            return 0
        fi
        echo "$current_provider"
        return 0
    fi

    # Bare base CLI (target == base_cli)
    if [ -n "$current_provider" ] && [ "$current_provider" != "openai" ] && [ "$current_provider" != "auto" ]; then
        if [ "$base_cli" = "agy" ] && [[ "$current_provider" != agy* ]]; then
            if [ -f "$AI_CONFIG_DIR/providers/agy.sh" ]; then
                echo "agy"
                return 0
            fi
        fi
        echo "$current_provider"
        return 0
    fi

    if [ -f "$AI_CONFIG_DIR/providers/${target}.sh" ]; then
        echo "$target"
        return 0
    fi

    echo "${current_provider:-openai}"
}

load_environment() {
    local target="$1"
    local provider
    provider=$(resolve_provider_for_target "$target")

    local provider_file="$AI_CONFIG_DIR/providers/${provider}.sh"
    local secret_file="$AI_CONFIG_DIR/secrets/${provider}.sh"

    if [ ! -f "$provider_file" ]; then
        die "Provider config not found: $provider_file"
    fi

    local caller_profile="${AI_HOME_PROFILE:-}"
    # If caller_profile was inherited from a different alias, do not leak it across aliases
    if [ -n "$caller_profile" ] && [ -n "${AI_ACTIVE_ALIAS:-}" ] && [ "$caller_profile" = "$AI_ACTIVE_ALIAS" ] && [ "$caller_profile" != "$target" ]; then
        caller_profile=""
    fi

    # Unset critical variables before loading
    unset OPENAI_API_KEY ANTHROPIC_API_KEY ANTHROPIC_AUTH_TOKEN GEMINI_API_KEY
    unset OPENAI_BASE_URL ANTHROPIC_BASE_URL GEMINI_BASE_URL GOOGLE_GEMINI_BASE_URL GEMINI_API_VERSION
    unset OPENAI_MODEL ANTHROPIC_MODEL GEMINI_MODEL
    unset ANTHROPIC_DEFAULT_OPUS_MODEL ANTHROPIC_DEFAULT_SONNET_MODEL ANTHROPIC_DEFAULT_HAIKU_MODEL
    unset OPENAI_REASONING_EFFORT
    unset AI_HOME_PROFILE AI_AUTH_MODE CODEX_MODELS

    # shellcheck source=/dev/null
    source "$provider_file"

    if [ -n "$caller_profile" ]; then
        export AI_HOME_PROFILE="$caller_profile"
    fi

    if [ -f "$secret_file" ]; then
        # shellcheck source=/dev/null
        source "$secret_file"
    elif [ "${AI_AUTH_MODE:-}" != "chatgpt" ] && [ "${AI_AUTH_MODE:-}" != "google-oauth" ] && [ "${AI_AUTH_MODE:-}" != "oauth" ]; then
        warn "Secret file for '$provider' not found at: $secret_file"
    fi

    export AI_ACTIVE_PROVIDER="$provider"
}

_install_cli_shims() {
    local cli_home="$1"
    [ "${AI_DISABLE_SHIMS:-false}" = "true" ] && return 0

    local shim_dir="$cli_home/.local/bin"
    mkdir -p "$shim_dir"

    local gh_shim="$shim_dir/gh"
    if [ ! -f "$gh_shim" ] || ! grep -q "AI_CLI_HELPER_SHIM_V2" "$gh_shim" 2>/dev/null; then
        cat << 'EOF' > "$gh_shim"
#!/usr/bin/env bash
# AI_CLI_HELPER_SHIM_V2
SHIM_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" >/dev/null 2>&1 && pwd)"
REAL_GH=""
IFS=':' read -ra _path_dirs <<< "$PATH"
for _dir in "${_path_dirs[@]}"; do
    [ -z "$_dir" ] && continue
    [ "$_dir" = "$SHIM_DIR" ] && continue
    if [ -x "$_dir/gh" ] && [ ! -d "$_dir/gh" ]; then
        REAL_GH="$_dir/gh"
        break
    fi
done
if [ -z "$REAL_GH" ]; then
    echo "[ERROR] Real 'gh' binary not found in PATH." >&2
    exit 127
fi
if [ -n "${AI_ORIGINAL_HOME:-}" ]; then
    HOME="$AI_ORIGINAL_HOME" \
    DBUS_SESSION_BUS_ADDRESS="${ORIGINAL_DBUS_SESSION_BUS_ADDRESS:-unix:path=/run/user/$(id -u)/bus}" \
    exec "$REAL_GH" "$@"
else
    exec "$REAL_GH" "$@"
fi
EOF
        chmod +x "$gh_shim" 2>/dev/null || true
    fi

    local pnpm_shim="$shim_dir/pnpm"
    if [ ! -f "$pnpm_shim" ] || ! grep -q "AI_CLI_HELPER_SHIM_V2" "$pnpm_shim" 2>/dev/null; then
        cat << 'EOF' > "$pnpm_shim"
#!/usr/bin/env bash
# AI_CLI_HELPER_SHIM_V2
SHIM_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" >/dev/null 2>&1 && pwd)"
REAL_PNPM=""
ORIG_HOME="${AI_ORIGINAL_HOME:-$HOME}"

# Search well-known pnpm locations first, then PATH excluding SHIM_DIR
for _cand in \
    "$ORIG_HOME/.local/share/pnpm/pnpm" \
    "$ORIG_HOME/.local/share/pnpm/bin/pnpm" \
    "/root/.local/share/pnpm/bin/pnpm"; do
    if [ -x "$_cand" ] && [ "$(dirname "$_cand")" != "$SHIM_DIR" ]; then
        REAL_PNPM="$_cand"
        break
    fi
done

if [ -z "$REAL_PNPM" ]; then
    IFS=':' read -ra _path_dirs <<< "$PATH"
    for _dir in "${_path_dirs[@]}"; do
        [ -z "$_dir" ] && continue
        [ "$_dir" = "$SHIM_DIR" ] && continue
        if [ -x "$_dir/pnpm" ] && [ ! -d "$_dir/pnpm" ]; then
            REAL_PNPM="$_dir/pnpm"
            break
        fi
    done
fi

if [ -z "$REAL_PNPM" ]; then
    echo "[ERROR] Real 'pnpm' binary not found in PATH." >&2
    exit 127
fi

ARGS=()
has_add=false
has_global=false
for arg in "$@"; do
    case "$arg" in
        add|install|i)
            has_add=true
            ARGS+=("$arg")
            ;;
        -g|--global)
            has_global=true
            ARGS+=("$arg")
            ;;
        @openai/codex|@anthropic-ai/claude-code)
            if [ "$has_add" = true ] && [ "$has_global" = true ]; then
                ARGS+=("${arg}@latest")
            else
                ARGS+=("$arg")
            fi
            ;;
        *)
            ARGS+=("$arg")
            ;;
    esac
done

export COREPACK_ENABLE_DOWNLOAD_PROMPT="${COREPACK_ENABLE_DOWNLOAD_PROMPT:-0}"
if [ "$has_add" = true ] && [ "$has_global" = true ] && [ -n "${AI_ORIGINAL_HOME:-}" ]; then
    export HOME="$AI_ORIGINAL_HOME"
fi

exec "$REAL_PNPM" "${ARGS[@]}"
EOF
        chmod +x "$pnpm_shim" 2>/dev/null || true
    fi

    case ":$PATH:" in
        *":$shim_dir:"*) ;;
        *) export PATH="$shim_dir:$PATH" ;;
    esac
}

setup_cli_home() {
    local alias_name="$1"
    local base_cli=""
    base_cli=$(resolve_base_cli "$alias_name" || true)
    [ -z "$base_cli" ] && base_cli="$alias_name"

    export AI_ORIGINAL_HOME="${AI_ORIGINAL_HOME:-$HOME}"
    local lib_dir
    lib_dir="$(resolve_lib_dir)"

    resolve_data_profile "$alias_name" "${AI_HOME_PROFILE:-shared-team}" "${AI_SHARE_DATA:-}"
    local data_mode="$AI_DATA_MODE"
    local pool_name="$AI_DATA_POOL"
    export AI_HOME_PROFILE="$AI_RESOLVED_PROFILE"

    local cli_home
    if [ "$base_cli" = "agy" ] || [ "$base_cli" = "codex" ] || [ "$base_cli" = "claude" ]; then
        cli_home="$AI_ORIGINAL_HOME/.local/share/ai/${base_cli}/${alias_name}"
    else
        local home_profile
        if [ "$data_mode" = "isolated" ]; then
            home_profile="$alias_name"
        elif [ "$data_mode" = "shared" ]; then
            home_profile="shared-team"
        else
            home_profile="$pool_name"
        fi
        cli_home="$AI_ORIGINAL_HOME/.local/share/ai/${base_cli}/${home_profile}"
    fi

    mkdir -p "$cli_home"
    export HOME="$cli_home"

    if [ "$base_cli" = "codex" ]; then
        export CODEX_HOME="$cli_home/.codex"
        mkdir -p "$CODEX_HOME"
    elif [ "$base_cli" = "claude" ]; then
        export CLAUDE_CONFIG_DIR="$cli_home/.claude"
        mkdir -p "$CLAUDE_CONFIG_DIR"
    fi

    # 针对 agy (Google Antigravity CLI)，根据 data_mode 控制数据持久化、共享与隔离
    if [ "$base_cli" = "agy" ]; then
        local shared_config_dir="$AI_ORIGINAL_HOME/.local/share/ai/agy/shared-config"
        if [ ! -d "$shared_config_dir" ]; then
            mkdir -p "$shared_config_dir"
            if [ -d "$AI_ORIGINAL_HOME/.local/share/ai/agy/shared-team/.gemini/config" ]; then
                portable_copy_merge_dir "$AI_ORIGINAL_HOME/.local/share/ai/agy/shared-team/.gemini/config" "$shared_config_dir"
            elif [ -d "$AI_ORIGINAL_HOME/.gemini/config" ]; then
                portable_copy_merge_dir "$AI_ORIGINAL_HOME/.gemini/config" "$shared_config_dir"
            fi
        fi
        mkdir -p "$cli_home/.gemini"
        if [ ! -e "$cli_home/.gemini/config" ]; then
            ln -s "$shared_config_dir" "$cli_home/.gemini/config" 2>/dev/null || true
        fi

        local profile_app_dir="$cli_home/.gemini/antigravity-cli"
        mkdir -p "$profile_app_dir"/{log,crashes,presence}

        local global_shared_data="$AI_ORIGINAL_HOME/.local/share/ai/agy/shared-data"
        mkdir -p "$global_shared_data"/{brain,conversations,knowledge,annotations,scratch}

        if [ "$data_mode" = "isolated" ]; then
            local item
            for item in brain conversations knowledge annotations scratch; do
                if [ -L "$profile_app_dir/$item" ]; then
                    rm -f "$profile_app_dir/$item"
                fi
                mkdir -p "$profile_app_dir/$item"
            done

            if [ -L "$profile_app_dir/conversation_summaries.db" ]; then
                rm -f "$profile_app_dir/conversation_summaries.db"*
            fi

            if [ -L "$profile_app_dir/history.jsonl" ]; then
                rm -f "$profile_app_dir/history.jsonl"
                touch "$profile_app_dir/history.jsonl"
            else
                [ -f "$profile_app_dir/history.jsonl" ] || touch "$profile_app_dir/history.jsonl"
            fi

            if [ -L "$profile_app_dir/settings.json" ]; then
                local real_settings
                real_settings=$(portable_realpath "$profile_app_dir/settings.json")
                rm -f "$profile_app_dir/settings.json"
                if [ -f "$real_settings" ]; then
                    cp "$real_settings" "$profile_app_dir/settings.json" 2>/dev/null || true
                fi
            fi
            if [ ! -f "$profile_app_dir/settings.json" ] && [ -f "$global_shared_data/settings.json" ]; then
                cp "$global_shared_data/settings.json" "$profile_app_dir/settings.json" 2>/dev/null || true
            fi

            if [ ! -f "$profile_app_dir/jetski_state.pbtxt" ] && [ -f "$global_shared_data/jetski_state.pbtxt" ]; then
                cp "$global_shared_data/jetski_state.pbtxt" "$profile_app_dir/jetski_state.pbtxt" 2>/dev/null || true
            fi
            if [ ! -f "$profile_app_dir/installation_id" ] && [ -f "$global_shared_data/installation_id" ]; then
                cp "$global_shared_data/installation_id" "$profile_app_dir/installation_id" 2>/dev/null || true
            fi
        else
            local target_pool_dir
            if [ "$data_mode" = "shared" ]; then
                target_pool_dir="$global_shared_data"
            else
                target_pool_dir="$AI_ORIGINAL_HOME/.local/share/ai/agy/pools/${pool_name}"
            fi

            mkdir -p "$target_pool_dir"/{brain,conversations,knowledge,annotations,scratch}
            if [ ! -f "$target_pool_dir/settings.json" ] && [ -f "$global_shared_data/settings.json" ]; then
                cp "$global_shared_data/settings.json" "$target_pool_dir/settings.json" 2>/dev/null || true
            fi
            if [ ! -f "$target_pool_dir/jetski_state.pbtxt" ] && [ -f "$global_shared_data/jetski_state.pbtxt" ]; then
                cp "$global_shared_data/jetski_state.pbtxt" "$target_pool_dir/jetski_state.pbtxt" 2>/dev/null || true
            fi
            if [ ! -f "$target_pool_dir/installation_id" ] && [ -f "$global_shared_data/installation_id" ]; then
                cp "$global_shared_data/installation_id" "$target_pool_dir/installation_id" 2>/dev/null || true
            fi

            local item cur_link
            for item in brain conversations knowledge annotations scratch; do
                if [ -L "$profile_app_dir/$item" ]; then
                    cur_link=$(readlink "$profile_app_dir/$item" 2>/dev/null || true)
                    if [ "$cur_link" != "$target_pool_dir/$item" ]; then
                        rm -f "$profile_app_dir/$item"
                        ln -sfn "$target_pool_dir/$item" "$profile_app_dir/$item" 2>/dev/null || true
                    fi
                elif [ -d "$profile_app_dir/$item" ]; then
                    portable_copy_merge_dir "$profile_app_dir/$item" "$target_pool_dir/$item"
                    rm -rf "${profile_app_dir:?}/$item" 2>/dev/null
                    ln -sfn "$target_pool_dir/$item" "$profile_app_dir/$item" 2>/dev/null || true
                else
                    rm -f "$profile_app_dir/$item" 2>/dev/null || true
                    ln -sfn "$target_pool_dir/$item" "$profile_app_dir/$item" 2>/dev/null || true
                fi
            done

            python3 "$lib_dir/auth.py" agy-sync-db "$target_pool_dir/conversation_summaries.db" "$profile_app_dir/conversation_summaries.db" 2>/dev/null || true

            [ -f "$target_pool_dir/history.jsonl" ] || touch "$target_pool_dir/history.jsonl"
            if [ -L "$profile_app_dir/history.jsonl" ]; then
                local cur_hist_link
                cur_hist_link=$(readlink "$profile_app_dir/history.jsonl" 2>/dev/null || true)
                if [ "$cur_hist_link" != "$target_pool_dir/history.jsonl" ]; then
                    rm -f "$profile_app_dir/history.jsonl"
                    ln -sf "$target_pool_dir/history.jsonl" "$profile_app_dir/history.jsonl" 2>/dev/null || true
                fi
            elif [ -f "$profile_app_dir/history.jsonl" ]; then
                python3 "$lib_dir/auth.py" merge-jsonl "$profile_app_dir/history.jsonl" "$target_pool_dir/history.jsonl" 2>/dev/null || true
                rm -f "$profile_app_dir/history.jsonl" 2>/dev/null
                ln -sf "$target_pool_dir/history.jsonl" "$profile_app_dir/history.jsonl" 2>/dev/null || true
            else
                rm -f "$profile_app_dir/history.jsonl" 2>/dev/null
                ln -sf "$target_pool_dir/history.jsonl" "$profile_app_dir/history.jsonl" 2>/dev/null || true
            fi

            # Keep settings.json independent for every agy alias (OAuth and API Key)
            # so each account retains its own /model, modelProvider, and customModelsConfig,
            # while merging shared workspace fields (trustedWorkspaces) via agy-sync-settings.
            if [ -L "$profile_app_dir/settings.json" ]; then
                local real_set
                real_set=$(portable_realpath "$profile_app_dir/settings.json")
                rm -f "$profile_app_dir/settings.json"
                if [ -f "$real_set" ]; then
                    cp -f "$real_set" "$profile_app_dir/settings.json" 2>/dev/null || true
                    chmod 600 "$profile_app_dir/settings.json" 2>/dev/null || true
                fi
            elif [ ! -f "$profile_app_dir/settings.json" ] && [ "${AI_AUTH_MODE:-}" != "api-key" ] && [ -f "$target_pool_dir/settings.json" ]; then
                cp -f "$target_pool_dir/settings.json" "$profile_app_dir/settings.json" 2>/dev/null || true
                chmod 600 "$profile_app_dir/settings.json" 2>/dev/null || true
            fi
            python3 "$lib_dir/auth.py" agy-sync-settings "$target_pool_dir/settings.json" "$profile_app_dir/settings.json" 2>/dev/null || true

            if [ -f "$target_pool_dir/jetski_state.pbtxt" ] && [ ! -f "$profile_app_dir/jetski_state.pbtxt" ]; then
                cp "$target_pool_dir/jetski_state.pbtxt" "$profile_app_dir/jetski_state.pbtxt" 2>/dev/null || true
            fi
            if [ -f "$target_pool_dir/installation_id" ] && [ ! -f "$profile_app_dir/installation_id" ]; then
                cp "$target_pool_dir/installation_id" "$profile_app_dir/installation_id" 2>/dev/null || true
            fi
        fi
    fi

    # 针对 codex，根据 data_mode 控制会话记录、历史与状态共享
    if [ "$base_cli" = "codex" ]; then
        local global_shared_codex="$AI_ORIGINAL_HOME/.local/share/ai/codex/shared-data"
        mkdir -p "$global_shared_codex"/{rollouts,archived_rollouts,sessions,skills,thread-writer-locks,shell_snapshots}

        local target_pool_dir=""
        if [ "$data_mode" = "shared" ]; then
            target_pool_dir="$global_shared_codex"
        elif [ "$data_mode" = "group" ]; then
            target_pool_dir="$AI_ORIGINAL_HOME/.local/share/ai/codex/pools/${pool_name}"
            mkdir -p "$target_pool_dir"/{rollouts,archived_rollouts,sessions,skills,thread-writer-locks,shell_snapshots}
        fi

        if [ "$data_mode" = "isolated" ]; then
            local item file_item db
            for item in rollouts archived_rollouts sessions skills thread-writer-locks shell_snapshots; do
                [ -L "$CODEX_HOME/$item" ] && rm -f "$CODEX_HOME/$item"
                mkdir -p "$CODEX_HOME/$item"
            done
            for file_item in history.jsonl session_index.jsonl config.toml installation_id .sandbox_migration; do
                if [ -L "$CODEX_HOME/$file_item" ]; then
                    rm -f "$CODEX_HOME/$file_item"
                    touch "$CODEX_HOME/$file_item"
                else
                    [ -f "$CODEX_HOME/$file_item" ] || touch "$CODEX_HOME/$file_item"
                fi
            done
            for db in "$CODEX_HOME"/*.sqlite; do
                [ -L "$db" ] && rm -f "$db"
            done
        else
            local sync_script="$lib_dir/codex_sync.py"
            if [ -f "$sync_script" ]; then
                python3 "$sync_script" "$target_pool_dir" "$CODEX_HOME"
            fi
        fi
    fi

    # 针对 claude，根据 data_mode 控制项目、对话与会话共享
    if [ "$base_cli" = "claude" ]; then
        local global_shared_claude="$AI_ORIGINAL_HOME/.local/share/ai/claude/shared-data"
        mkdir -p "$global_shared_claude"/{projects,sessions,todos,file-history,shell-snapshots,backups}

        local target_pool_dir=""
        if [ "$data_mode" = "shared" ]; then
            target_pool_dir="$global_shared_claude"
        elif [ "$data_mode" = "group" ]; then
            target_pool_dir="$AI_ORIGINAL_HOME/.local/share/ai/claude/pools/${pool_name}"
            mkdir -p "$target_pool_dir"/{projects,sessions,todos,file-history,shell-snapshots,backups}
        fi

        if [ "$data_mode" = "isolated" ]; then
            local item
            for item in projects sessions todos file-history shell-snapshots backups; do
                [ -L "$CLAUDE_CONFIG_DIR/$item" ] && rm -f "$CLAUDE_CONFIG_DIR/$item"
                mkdir -p "$CLAUDE_CONFIG_DIR/$item"
            done
            if [ -L "$CLAUDE_CONFIG_DIR/history.jsonl" ]; then
                rm -f "$CLAUDE_CONFIG_DIR/history.jsonl"
                touch "$CLAUDE_CONFIG_DIR/history.jsonl"
            else
                [ -f "$CLAUDE_CONFIG_DIR/history.jsonl" ] || touch "$CLAUDE_CONFIG_DIR/history.jsonl"
            fi
        else
            local item cur_link
            for item in projects sessions todos file-history shell-snapshots backups; do
                if [ -L "$CLAUDE_CONFIG_DIR/$item" ]; then
                    cur_link=$(readlink "$CLAUDE_CONFIG_DIR/$item" 2>/dev/null || true)
                    if [ "$cur_link" != "$target_pool_dir/$item" ]; then
                        rm -f "$CLAUDE_CONFIG_DIR/$item"
                        ln -sfn "$target_pool_dir/$item" "$CLAUDE_CONFIG_DIR/$item" 2>/dev/null || true
                    fi
                elif [ -d "$CLAUDE_CONFIG_DIR/$item" ]; then
                    portable_copy_merge_dir "$CLAUDE_CONFIG_DIR/$item" "$target_pool_dir/$item"
                    rm -rf "${CLAUDE_CONFIG_DIR:?}/$item" 2>/dev/null
                    ln -sfn "$target_pool_dir/$item" "$CLAUDE_CONFIG_DIR/$item" 2>/dev/null || true
                else
                    rm -f "$CLAUDE_CONFIG_DIR/$item" 2>/dev/null || true
                    ln -sfn "$target_pool_dir/$item" "$CLAUDE_CONFIG_DIR/$item" 2>/dev/null || true
                fi
            done

            [ -f "$target_pool_dir/history.jsonl" ] || touch "$target_pool_dir/history.jsonl"
            if [ -L "$CLAUDE_CONFIG_DIR/history.jsonl" ]; then
                local cur_h_link
                cur_h_link=$(readlink "$CLAUDE_CONFIG_DIR/history.jsonl" 2>/dev/null || true)
                if [ "$cur_h_link" != "$target_pool_dir/history.jsonl" ]; then
                    rm -f "$CLAUDE_CONFIG_DIR/history.jsonl"
                    ln -sf "$target_pool_dir/history.jsonl" "$CLAUDE_CONFIG_DIR/history.jsonl" 2>/dev/null || true
                fi
            elif [ -f "$CLAUDE_CONFIG_DIR/history.jsonl" ]; then
                python3 "$lib_dir/auth.py" merge-jsonl "$CLAUDE_CONFIG_DIR/history.jsonl" "$target_pool_dir/history.jsonl" 2>/dev/null || true
                rm -f "$CLAUDE_CONFIG_DIR/history.jsonl" 2>/dev/null
                ln -sf "$target_pool_dir/history.jsonl" "$CLAUDE_CONFIG_DIR/history.jsonl" 2>/dev/null || true
            else
                rm -f "$CLAUDE_CONFIG_DIR/history.jsonl" 2>/dev/null
                ln -sf "$target_pool_dir/history.jsonl" "$CLAUDE_CONFIG_DIR/history.jsonl" 2>/dev/null || true
            fi
        fi
    fi

    # 共享常用开发工具链及 Git / SSH / GitHub CLI 配置
    if [ "$base_cli" = "agy" ] || [ "$base_cli" = "codex" ] || [ "$base_cli" = "claude" ]; then
        local dev_dir user_config
        for dev_dir in .cargo .rustup .npm; do
            if [ ! -e "$cli_home/$dev_dir" ]; then
                if [ -d "$AI_ORIGINAL_HOME/$dev_dir" ]; then
                    ln -s "$AI_ORIGINAL_HOME/$dev_dir" "$cli_home/$dev_dir" 2>/dev/null || true
                elif [ -d "$AI_ORIGINAL_HOME/.local/share/ai/agy/shared-team/$dev_dir" ]; then
                    ln -s "$AI_ORIGINAL_HOME/.local/share/ai/agy/shared-team/$dev_dir" "$cli_home/$dev_dir" 2>/dev/null || true
                fi
            fi
        done

        for user_config in .gitconfig .ssh; do
            if [ ! -e "$cli_home/$user_config" ] && [ -e "$AI_ORIGINAL_HOME/$user_config" ]; then
                ln -s "$AI_ORIGINAL_HOME/$user_config" "$cli_home/$user_config" 2>/dev/null || true
            fi
        done
        if [ -d "$AI_ORIGINAL_HOME/.config/gh" ] && [ ! -e "$cli_home/.config/gh" ]; then
            mkdir -p "$cli_home/.config"
            ln -s "$AI_ORIGINAL_HOME/.config/gh" "$cli_home/.config/gh" 2>/dev/null || true
        fi

        _install_cli_shims "$cli_home"
    fi
}

show_env() {
    local target="${1:-$(get_current_provider)}"
    load_environment "$target"
    local orig_home="${AI_ORIGINAL_HOME:-$HOME}"
    local lib_dir
    lib_dir="$(resolve_lib_dir)"

    local base_cli=""
    base_cli=$(resolve_base_cli "$target" || true)
    [ -z "$base_cli" ] && base_cli="$target"

    resolve_data_profile "$target" "${AI_HOME_PROFILE:-shared-team}" "${AI_SHARE_DATA:-}"

    echo -e "${BOLD}Target/Provider:${NC} $AI_ACTIVE_PROVIDER"
    echo -e "${BOLD}Auth Mode:${NC}       ${AI_AUTH_MODE:-api-key}"
    echo -e "${BOLD}HOME Profile:${NC}    ${AI_RESOLVED_PROFILE}"
    echo -e "${BOLD}Data Sharing:${NC}    ${AI_DATA_SHARING_DESC}"

    if [ "${AI_AUTH_MODE:-}" = "google-oauth" ]; then
        local auth_dir="$orig_home/.local/share/ai/agy/auth/${target}"
        local profile_token="$orig_home/.local/share/ai/agy/${target}/.gemini/antigravity-cli/antigravity-oauth-token"
        local token_file="$auth_dir/antigravity-oauth-token"
        [ ! -s "$token_file" ] && [ -s "$profile_token" ] && token_file="$profile_token"
        local email_file="$auth_dir/email.txt"
        local email=""
        if [ -s "$token_file" ]; then
            email=$(python3 "$lib_dir/auth.py" google-email "$token_file" 2>/dev/null || true)
            if [ -n "$email" ] && [ -d "$auth_dir" ]; then
                printf '%s\n' "$email" > "$email_file" 2>/dev/null || true
            fi
        fi
        [ -z "$email" ] && [ -s "$email_file" ] && email="$(cat "$email_file" 2>/dev/null)"
        if [ -s "$token_file" ]; then
            if [ -n "$email" ]; then
                echo -e "${BOLD}Google Account:${NC}  $email"
            else
                echo -e "${BOLD}Google Account:${NC}  (authenticated)"
            fi
        elif [ -f "$auth_dir/oauth_creds.json" ]; then
            echo -e "${BOLD}Google Account:${NC}  (authenticated via oauth_creds.json)"
        else
            echo -e "${BOLD}Google Account:${NC}  (not logged in - run: ai $target login)"
        fi
    elif [ "$base_cli" = "agy" ] && [ "${AI_AUTH_MODE:-}" = "api-key" ]; then
        echo -e "${BOLD}AGY Mode:${NC}        API Key"
    elif [ "$base_cli" = "codex" ]; then
        local auth_dir="$orig_home/.local/share/ai/codex/auth/${target}"
        local profile_auth="$orig_home/.local/share/ai/codex/${target}/.codex/auth.json"
        local auth_file="$auth_dir/auth.json"
        [ ! -s "$auth_file" ] && [ -s "$profile_auth" ] && auth_file="$profile_auth"
        local email_file="$auth_dir/email.txt"
        local email=""

        if [ -s "$auth_file" ]; then
            email=$(python3 "$lib_dir/auth.py" codex-email "$auth_file" 2>/dev/null || true)
            if [ -n "$email" ] && [ -d "$auth_dir" ]; then
                printf '%s\n' "$email" > "$email_file" 2>/dev/null || true
            fi
        fi
        [ -z "$email" ] && [ -s "$email_file" ] && email="$(cat "$email_file" 2>/dev/null)"

        local is_chatgpt=false
        if [ "${AI_AUTH_MODE:-}" = "chatgpt" ] || [ "${AI_AUTH_MODE:-}" = "oauth" ]; then
            is_chatgpt=true
        elif [ -s "$auth_file" ]; then
            local chk_mode
            chk_mode=$(python3 "$lib_dir/auth.py" codex-mode "$auth_file" 2>/dev/null || true)
            [ "$chk_mode" = "chatgpt" ] && is_chatgpt=true
        fi

        if [ "$is_chatgpt" = true ]; then
            if [ -n "$email" ]; then
                echo -e "${BOLD}ChatGPT Account:${NC} $email"
            elif [ -s "$auth_file" ]; then
                echo -e "${BOLD}ChatGPT Account:${NC} (authenticated)"
            else
                echo -e "${BOLD}ChatGPT Account:${NC} (not logged in - run: ai $target login)"
            fi
        else
            echo -e "${BOLD}Codex Mode:${NC}       API Key"
        fi
    elif [ "$base_cli" = "claude" ]; then
        local auth_dir="$orig_home/.local/share/ai/claude/auth/${target}"
        local profile_creds="$orig_home/.local/share/ai/claude/${target}/.claude/.credentials.json"
        local creds_file="$auth_dir/.credentials.json"
        [ ! -s "$creds_file" ] && [ -s "$profile_creds" ] && creds_file="$profile_creds"
        local profile_cfg="$orig_home/.local/share/ai/claude/${target}/.claude/.claude.json"
        local cfg_file="$auth_dir/.claude.json"
        [ ! -s "$cfg_file" ] && [ -s "$profile_cfg" ] && cfg_file="$profile_cfg"
        local email_file="$auth_dir/email.txt"
        local email=""

        if [ -s "$creds_file" ] || [ -s "$cfg_file" ]; then
            email=$(python3 "$lib_dir/auth.py" claude-email "$creds_file" "$cfg_file" 2>/dev/null || true)
            if [ -n "$email" ] && [ -d "$auth_dir" ]; then
                printf '%s\n' "$email" > "$email_file" 2>/dev/null || true
            fi
        fi
        [ -z "$email" ] && [ -s "$email_file" ] && email="$(cat "$email_file" 2>/dev/null)"

        if [ "${AI_AUTH_MODE:-}" = "oauth" ] || [ "${AI_AUTH_MODE:-}" = "claudeai" ] || { [ -z "${ANTHROPIC_API_KEY:-}" ] && [ -z "${ANTHROPIC_AUTH_TOKEN:-}" ] && [ -s "$creds_file" ]; }; then
            if [ -n "$email" ]; then
                echo -e "${BOLD}Claude Account:${NC}  $email"
            elif [ -s "$creds_file" ]; then
                echo -e "${BOLD}Claude Account:${NC}  (authenticated)"
            else
                echo -e "${BOLD}Claude Account:${NC}  (not logged in - run: ai $target login)"
            fi
        else
            echo -e "${BOLD}Claude Mode:${NC}      API Key"
        fi
    fi

    echo -e "${BOLD}Environment Variables:${NC}"
    echo "  OPENAI_BASE_URL:         ${OPENAI_BASE_URL:-(not set)}"
    echo "  OPENAI_MODEL:            ${OPENAI_MODEL:-(not set)}"
    echo "  OPENAI_REASONING_EFFORT: ${OPENAI_REASONING_EFFORT:-(not set)}"
    echo "  OPENAI_API_KEY:          ${OPENAI_API_KEY:+"*****"}"
    echo "  ANTHROPIC_BASE_URL:      ${ANTHROPIC_BASE_URL:-(not set)}"
    echo "  ANTHROPIC_MODEL:         ${ANTHROPIC_MODEL:-(not set)}"
    echo "  ANTHROPIC_API_KEY:       ${ANTHROPIC_API_KEY:+"*****"}"
    echo "  ANTHROPIC_AUTH_TOKEN:    ${ANTHROPIC_AUTH_TOKEN:+"*****"}"
    echo "  GEMINI_BASE_URL:         ${GEMINI_BASE_URL:-(not set)}"
    echo "  GOOGLE_GEMINI_BASE_URL:  ${GOOGLE_GEMINI_BASE_URL:-(not set)}"
    echo "  GEMINI_API_VERSION:      ${GEMINI_API_VERSION:-(not set)}"
    echo "  GEMINI_MODEL:            ${GEMINI_MODEL:-(not set)}"
    echo "  GEMINI_API_KEY:          ${GEMINI_API_KEY:+"*****"}"
}

export_env() {
    local target="${1:-$(get_current_provider)}"
    load_environment "$target"
    local var
    for var in OPENAI_BASE_URL OPENAI_MODEL OPENAI_REASONING_EFFORT OPENAI_API_KEY \
               ANTHROPIC_BASE_URL ANTHROPIC_MODEL ANTHROPIC_API_KEY ANTHROPIC_AUTH_TOKEN \
               ANTHROPIC_DEFAULT_OPUS_MODEL ANTHROPIC_DEFAULT_SONNET_MODEL ANTHROPIC_DEFAULT_HAIKU_MODEL \
               GEMINI_BASE_URL GOOGLE_GEMINI_BASE_URL GEMINI_API_VERSION GEMINI_MODEL GEMINI_API_KEY; do
        printf 'export %s=%q\n' "$var" "${!var:-}"
    done
}

reset_cli_home() {
    local target="${1:-claude}"
    local custom_profile="${2:-}"

    if [ -f "$AI_CONFIG_DIR/providers/${target}.sh" ]; then
        load_environment "$target" 2>/dev/null || true
    fi

    local base_cli=""
    base_cli=$(resolve_base_cli "$target" || true)
    [ -z "$base_cli" ] && base_cli="$target"

    local orig_home="${AI_ORIGINAL_HOME:-$HOME}"
    local cli_home
    if [ "$base_cli" = "agy" ] || [ "$base_cli" = "codex" ] || [ "$base_cli" = "claude" ]; then
        cli_home="$orig_home/.local/share/ai/${base_cli}/${target}"
    else
        local home_profile="${custom_profile:-${AI_HOME_PROFILE:-$target}}"
        cli_home="$orig_home/.local/share/ai/${base_cli}/${home_profile}"
    fi

    info "Resetting profile for '${base_cli}' (${target}) ..."
    if [ -d "$cli_home" ]; then
        rm -rf "$cli_home"
        success "Reset complete: Removed $cli_home"
    else
        warn "Profile directory does not exist: $cli_home"
    fi

    if [ "$base_cli" = "agy" ] || [ "$base_cli" = "codex" ] || [ "$base_cli" = "claude" ]; then
        local auth_dir="$orig_home/.local/share/ai/${base_cli}/auth/$target"
        if [ -d "$auth_dir" ]; then
            info "Resetting stored credentials for ${base_cli} alias '${target}' ..."
            rm -rf "$auth_dir"
            success "Stored credentials reset: Removed $auth_dir"
        fi
    fi
}

_warn_duplicate_cli_bins() {
    local pkgs=("$@")
    local pkg bin_name cand real_cand seen_real count
    for pkg in "${pkgs[@]}"; do
        case "$pkg" in
            @openai/codex|@openai/codex@*) bin_name="codex" ;;
            @anthropic-ai/claude-code|@anthropic-ai/claude-code@*) bin_name="claude" ;;
            *) continue ;;
        esac
        seen_real=""
        count=0
        local found=()
        while IFS= read -r cand; do
            [ -n "$cand" ] && [ -x "$cand" ] || continue
            if declare -F portable_realpath >/dev/null 2>&1; then
                real_cand=$(portable_realpath "$cand")
            elif command -v realpath >/dev/null 2>&1; then
                real_cand=$(realpath "$cand" 2>/dev/null || printf '%s' "$cand")
            else
                real_cand="$cand"
            fi
            case ":$seen_real:" in
                *":$real_cand:"*) continue ;;
            esac
            seen_real="${seen_real}:${real_cand}"
            found+=("$cand")
            count=$((count + 1))
        done < <(type -aP "$bin_name" 2>/dev/null || true)
        if [ "$count" -gt 1 ]; then
            echo "[WARN] Multiple '$bin_name' binaries found in PATH (${found[*]})." >&2
            echo "       Keep a single package manager (pnpm or npm) to prevent shadowed old versions." >&2
        fi
    done
}
export -f _warn_duplicate_cli_bins

install_global_cli_packages() {
    local real_home="${AI_ORIGINAL_HOME:-$HOME}"
    local pkgs=("$@")
    [ ${#pkgs[@]} -eq 0 ] && return 0
    local rc=1

    if command -v pnpm >/dev/null 2>&1; then
        local real_pnpm=""
        local _dir
        IFS=':' read -ra _path_dirs <<< "$PATH"
        for _dir in "${_path_dirs[@]}"; do
            [ -z "$_dir" ] && continue
            if [ -x "$_dir/pnpm" ] && [ ! -d "$_dir/pnpm" ]; then
                if ! grep -q "AI_CLI_HELPER_SHIM" "$_dir/pnpm" 2>/dev/null; then
                    real_pnpm="$_dir/pnpm"
                    break
                fi
            fi
        done
        for _cand in "$real_home/.local/share/pnpm/pnpm" "$real_home/.local/share/pnpm/bin/pnpm" "$real_home/.local/bin/pnpm"; do
            if [ -z "$real_pnpm" ] && [ -x "$_cand" ] && ! grep -q "AI_CLI_HELPER_SHIM" "$_cand" 2>/dev/null; then
                real_pnpm="$_cand"
                break
            fi
        done
        if [ -z "$real_pnpm" ]; then
            echo "[ERROR] Real 'pnpm' binary not found outside shim." >&2
            return 1
        fi

        local pnpm_opts=()
        if HOME="$real_home" COREPACK_ENABLE_DOWNLOAD_PROMPT=0 "$real_pnpm" help add </dev/null 2>/dev/null | grep -q -- '--allow-build'; then
            local pkg pkg_name
            for pkg in "${pkgs[@]}"; do
                pkg_name="$pkg"
                if [[ "$pkg_name" == @*/*@* ]] || [[ "$pkg_name" != @* && "$pkg_name" == *@* ]]; then
                    pkg_name="${pkg_name%@*}"
                fi
                pnpm_opts+=("--allow-build=${pkg_name}")
            done
        fi

        HOME="$real_home" COREPACK_ENABLE_DOWNLOAD_PROMPT=0 "$real_pnpm" add -g "${pnpm_opts[@]}" "${pkgs[@]}" </dev/null
        rc=$?
    elif command -v npm >/dev/null 2>&1; then
        HOME="$real_home" npm install -g "${pkgs[@]}" </dev/null
        rc=$?
    elif command -v bun >/dev/null 2>&1; then
        HOME="$real_home" bun install -g "${pkgs[@]}" </dev/null
        rc=$?
    else
        echo "[ERROR] Neither pnpm, npm, nor bun was found in PATH." >&2
        return 1
    fi

    if [ "$rc" -eq 0 ]; then
        _warn_duplicate_cli_bins "${pkgs[@]}"
    fi
    return "$rc"
}
export -f install_global_cli_packages
