#compdef ai
# zsh completion for AI CLI Helper (ai)

_ai_zsh_complete() {
    local cfg_dir="${AI_CONFIG_DIR:-${AI_ORIGINAL_HOME:-$HOME}/.config/ai}"
    local -a providers base_cmds
    base_cmds=(provider env doctor update reset init help codex claude agy gemini aider qwen openai)
    if [ -d "$cfg_dir/providers" ]; then
        local f
        for f in "$cfg_dir/providers/"*.sh(N); do
            providers+=("${f:t:r}")
        done
    fi

    if (( CURRENT == 2 )); then
        compadd -a base_cmds providers
        return
    fi

    case "${words[2]}" in
        provider)
            if (( CURRENT == 3 )); then
                compadd use current list add remove rm
            elif (( CURRENT == 4 )) && [[ "${words[3]}" == (use|remove|rm) ]]; then
                compadd -a providers
            fi
            ;;
        env)
            if (( CURRENT == 3 )); then
                compadd show export reset
                compadd -a providers
            elif (( CURRENT == 4 )) && [[ "${words[3]}" == "export" ]]; then
                compadd -a providers
            fi
            ;;
        doctor)
            compadd -- --all -a
            compadd -a providers
            ;;
        reset)
            if (( CURRENT == 3 )); then
                compadd -a providers
                compadd codex claude agy gemini aider qwen openai
            fi
            ;;
        update)
            compadd -- --all --cli --force-providers
            ;;
        init)
            compadd -- --force-providers
            ;;
        -p|--provider)
            if (( CURRENT == 3 )); then
                compadd -a providers
            elif (( CURRENT == 4 )); then
                compadd codex claude agy gemini aider qwen openai
            fi
            ;;
        codex*)
            (( CURRENT == 3 )) && compadd whoami status login logout models sync-models update resume exec
            ;;
        claude*)
            (( CURRENT == 3 )) && compadd whoami status login logout update
            ;;
        agy*)
            (( CURRENT == 3 )) && compadd whoami status login logout
            ;;
    esac
}

if (( $+functions[compdef] )); then
    compdef _ai_zsh_complete ai
fi
