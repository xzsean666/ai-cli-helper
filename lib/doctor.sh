#!/usr/bin/env bash

AI_CONFIG_DIR="${AI_CONFIG_DIR:-${AI_ORIGINAL_HOME:-$HOME}/.config/ai}"

_diagnose_provider_auth() {
    local target="$1"
    local orig_home="${AI_ORIGINAL_HOME:-$HOME}"
    local lib_dir
    lib_dir="$(resolve_lib_dir)"

    local base_cli=""
    base_cli=$(resolve_base_cli "$target" || true)
    [ -z "$base_cli" ] && base_cli="$target"

    local provider_file="$AI_CONFIG_DIR/providers/${target}.sh"
    local secret_file="$AI_CONFIG_DIR/secrets/${target}.sh"

    if [ ! -f "$provider_file" ]; then
        error "[✗] Provider config file missing: $provider_file"
        return 1
    fi

    # Load in subshell? No, load_environment cleanly resets env vars
    load_environment "$target"

    if [ "${AI_AUTH_MODE:-}" = "chatgpt" ]; then
        local auth_dir="$orig_home/.local/share/ai/codex/auth/${target}"
        local profile_auth="$orig_home/.local/share/ai/codex/${target}/.codex/auth.json"
        local auth_file="$auth_dir/auth.json"
        [ ! -s "$auth_file" ] && [ -s "$profile_auth" ] && auth_file="$profile_auth"
        local email_file="$auth_dir/email.txt"
        local email=""

        if [ -s "$auth_file" ]; then
            email=$(python3 "$lib_dir/auth.py" codex-email "$auth_file" 2>/dev/null || true)
            [ -n "$email" ] && [ -d "$auth_dir" ] && printf '%s\n' "$email" > "$email_file" 2>/dev/null || true
        fi
        [ -z "$email" ] && [ -s "$email_file" ] && email=$(cat "$email_file" 2>/dev/null || true)

        if [ -s "$auth_file" ]; then
            success "[✓] $target (chatgpt-oauth): logged in${email:+ ($email)}"
        else
            warn "[!] $target (chatgpt-oauth): not logged in (run: ai $target login)"
        fi
    elif [ "${AI_AUTH_MODE:-}" = "oauth" ] || [ "${AI_AUTH_MODE:-}" = "claudeai" ]; then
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
            [ -n "$email" ] && [ -d "$auth_dir" ] && printf '%s\n' "$email" > "$email_file" 2>/dev/null || true
        fi
        [ -z "$email" ] && [ -s "$email_file" ] && email=$(cat "$email_file" 2>/dev/null || true)

        if [ -s "$creds_file" ]; then
            success "[✓] $target (claude-oauth): logged in${email:+ ($email)}"
        else
            warn "[!] $target (claude-oauth): not logged in (run: ai $target login)"
        fi
    elif [ "${AI_AUTH_MODE:-}" = "google-oauth" ]; then
        local auth_dir="$orig_home/.local/share/ai/agy/auth/${target}"
        local profile_token="$orig_home/.local/share/ai/agy/${target}/.gemini/antigravity-cli/antigravity-oauth-token"
        local token_file="$auth_dir/antigravity-oauth-token"
        [ ! -s "$token_file" ] && [ -s "$profile_token" ] && token_file="$profile_token"
        local email_file="$auth_dir/email.txt"
        local email=""

        if [ -s "$token_file" ]; then
            if [ -s "$email_file" ] && [ ! "$token_file" -nt "$email_file" ]; then
                email=$(cat "$email_file" 2>/dev/null || true)
            else
                email=$(python3 "$lib_dir/auth.py" google-email "$token_file" 2>/dev/null || true)
                if [ -n "$email" ] && [ -d "$auth_dir" ]; then
                    printf '%s\n' "$email" > "$email_file" 2>/dev/null || true
                elif [ -s "$email_file" ]; then
                    email=$(cat "$email_file" 2>/dev/null || true)
                fi
            fi
        fi

        if [ -s "$token_file" ]; then
            success "[✓] $target (google-oauth): logged in${email:+ ($email)}"
        elif [ -f "$auth_dir/oauth_creds.json" ]; then
            success "[✓] $target (google-oauth): credentials found"
        else
            warn "[!] $target (google-oauth): not logged in (run: ai $target login)"
        fi
    else
        local has_key=false
        if [ -n "${OPENAI_API_KEY:-}" ] || [ -n "${ANTHROPIC_API_KEY:-}" ] || [ -n "${ANTHROPIC_AUTH_TOKEN:-}" ] || [ -n "${GEMINI_API_KEY:-}" ]; then
            has_key=true
        fi
        if [ ! -f "$secret_file" ]; then
            warn "[!] $target (api-key): secret file missing ($secret_file)"
        elif [ "$has_key" = true ]; then
            local endpoint="${OPENAI_BASE_URL:-${ANTHROPIC_BASE_URL:-${GEMINI_BASE_URL:-default}}}"
            success "[✓] $target (api-key): configured ($endpoint)"
        else
            warn "[!] $target (api-key): secret file exists but API key is empty ($secret_file)"
        fi
    fi
}

run_doctor() {
    local check_all=false
    local target_provider=""
    local arg
    for arg in "$@"; do
        case "$arg" in
            --all|-a)
                check_all=true
                ;;
            *)
                [ -z "$target_provider" ] && target_provider="$arg"
                ;;
        esac
    done

    info "Running Doctor Diagnostic Check..."

    # Check PATH integration
    case ":$PATH:" in
        *":$AI_CONFIG_DIR/bin:"*)
            success "[✓] $AI_CONFIG_DIR/bin is in PATH"
            ;;
        *)
            warn "[!] $AI_CONFIG_DIR/bin is not in PATH (run 'source $AI_CONFIG_DIR/env.sh' or check shell rc)"
            ;;
    esac

    # Check Python 3.11+ runtime (required by codex_sync.py tomllib)
    if command -v python3 >/dev/null 2>&1; then
        local py_ver
        py_ver=$(python3 -c 'import sys; print(f"{sys.version_info.major}.{sys.version_info.minor}.{sys.version_info.micro}")' 2>/dev/null || echo "unknown")
        if python3 -c 'import sys; raise SystemExit(0 if sys.version_info >= (3, 11) else 1)' 2>/dev/null; then
            success "[✓] python3 ($py_ver >= 3.11)"
        else
            warn "[!] python3 is $py_ver (< 3.11); Codex workspace TOML sync requires Python 3.11+"
        fi
    else
        warn "[!] python3 not found in PATH (required for auth, catalog, and sync helpers)"
    fi

    local current_provider
    current_provider=$(get_current_provider)
    echo -e "Current active provider: ${BOLD}${current_provider}${NC}"

    if [ "$check_all" = true ]; then
        echo ""
        info "Scanning all configured providers and aliases:"
        local p_file p_name
        for p_file in "$AI_CONFIG_DIR/providers/"*.sh; do
            [ -e "$p_file" ] || continue
            p_name=$(basename "$p_file" .sh)
            _diagnose_provider_auth "$p_name" || true
        done
    else
        local check_target="${target_provider:-$current_provider}"
        _diagnose_provider_auth "$check_target" || true
    fi

    echo ""
    info "Checking CLI tools availability and versions in PATH:"
    local tool ver
    for tool in codex claude gemini aider qwen agy; do
        local all_paths=()
        local seen_real=""
        local cand real_cand
        while IFS= read -r cand; do
            [ -n "$cand" ] || continue
            [ -x "$cand" ] || continue
            real_cand=$(portable_realpath "$cand")
            case ":$seen_real:" in
                *":$real_cand:"*) continue ;;
            esac
            seen_real="${seen_real}:${real_cand}"
            all_paths+=("$cand")
        done < <(type -aP "$tool" 2>/dev/null || true)

        if [ "${#all_paths[@]}" -gt 0 ]; then
            local primary="${all_paths[0]}"
            ver=$("$primary" --version 2>/dev/null | head -n 1 || true)
            if [ -n "$ver" ]; then
                success "  [✓] $tool is installed (${ver}, path: $primary)"
            else
                success "  [✓] $tool is installed ($primary)"
            fi

            if [ "${#all_paths[@]}" -gt 1 ]; then
                local extra extra_ver has_mismatch=false
                warn "  [!] Duplicate '$tool' binaries detected in PATH (${#all_paths[@]} copies):"
                for extra in "${all_paths[@]}"; do
                    extra_ver=$("$extra" --version 2>/dev/null | head -n 1 || true)
                    echo "      - $extra${extra_ver:+ ($extra_ver)}"
                    if [ -n "$ver" ] && [ -n "$extra_ver" ] && [ "$extra_ver" != "$ver" ]; then
                        has_mismatch=true
                    fi
                done
                if [ "$has_mismatch" = true ]; then
                    warn "      Version mismatch! Auto-updates may hit a shadowed copy. Keep one package manager (pnpm or npm) or run 'ai $tool update'."
                else
                    warn "      Consider removing duplicate installs to avoid version drift on auto-update."
                fi
            fi
        else
            warn "  [!] $tool is not installed in PATH"
        fi
    done

    echo ""
    info "Upgrade & diagnostic commands cheat-sheet:"
    echo "  • Check All Aliases:   ai doctor --all"
    echo "  • Update Codex CLI:    ai codex update (or ai <alias> update)"
    echo "  • Update All AI CLIs:  ai update --all"
    echo "  • Sync Model Catalog:  ai <alias> sync-models"
    echo "  • Update Helper Repo:  ai update"
}
