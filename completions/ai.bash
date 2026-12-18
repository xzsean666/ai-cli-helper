# bash completion for AI CLI Helper (ai)

_ai_complete() {
    local cur prev
    cur="${COMP_WORDS[COMP_CWORD]}"
    prev=""
    if [ "$COMP_CWORD" -ge 1 ]; then
        prev="${COMP_WORDS[COMP_CWORD - 1]}"
    fi

    local cfg_dir="${AI_CONFIG_DIR:-${AI_ORIGINAL_HOME:-$HOME}/.config/ai}"
    local providers=""
    if [ -d "$cfg_dir/providers" ]; then
        local f
        for f in "$cfg_dir/providers/"*.sh; do
            [ -e "$f" ] || continue
            providers="$providers $(basename "$f" .sh)"
        done
    fi

    local base_cmds="provider env doctor update reset init help codex claude agy gemini aider qwen openai"

    if [ "$COMP_CWORD" -eq 1 ]; then
        mapfile -t COMPREPLY < <(compgen -W "$base_cmds $providers" -- "$cur")
        return 0
    fi

    case "${COMP_WORDS[1]}" in
        provider)
            if [ "$COMP_CWORD" -eq 2 ]; then
                mapfile -t COMPREPLY < <(compgen -W "use current list add remove rm" -- "$cur")
            elif [ "$COMP_CWORD" -eq 3 ]; then
                case "$prev" in
                    use|remove|rm)
                        mapfile -t COMPREPLY < <(compgen -W "$providers" -- "$cur")
                        ;;
                esac
            fi
            ;;
        env)
            if [ "$COMP_CWORD" -eq 2 ]; then
                mapfile -t COMPREPLY < <(compgen -W "show export reset $providers" -- "$cur")
            elif [ "$COMP_CWORD" -eq 3 ] && [ "$prev" = "export" ]; then
                mapfile -t COMPREPLY < <(compgen -W "$providers" -- "$cur")
            fi
            ;;
        doctor)
            mapfile -t COMPREPLY < <(compgen -W "--all -a $providers" -- "$cur")
            ;;
        reset)
            if [ "$COMP_CWORD" -eq 2 ]; then
                mapfile -t COMPREPLY < <(compgen -W "$providers codex claude agy gemini aider qwen openai" -- "$cur")
            fi
            ;;
        update)
            mapfile -t COMPREPLY < <(compgen -W "--all --cli --force-providers" -- "$cur")
            ;;
        init)
            mapfile -t COMPREPLY < <(compgen -W "--force-providers" -- "$cur")
            ;;
        -p|--provider)
            if [ "$COMP_CWORD" -eq 2 ]; then
                mapfile -t COMPREPLY < <(compgen -W "$providers" -- "$cur")
            elif [ "$COMP_CWORD" -eq 3 ]; then
                mapfile -t COMPREPLY < <(compgen -W "codex claude agy gemini aider qwen openai" -- "$cur")
            fi
            ;;
        codex*)
            if [ "$COMP_CWORD" -eq 2 ]; then
                mapfile -t COMPREPLY < <(compgen -W "whoami status login logout models sync-models update resume exec" -- "$cur")
            fi
            ;;
        claude*)
            if [ "$COMP_CWORD" -eq 2 ]; then
                mapfile -t COMPREPLY < <(compgen -W "whoami status login logout update" -- "$cur")
            fi
            ;;
        agy*)
            if [ "$COMP_CWORD" -eq 2 ]; then
                mapfile -t COMPREPLY < <(compgen -W "whoami status login logout" -- "$cur")
            fi
            ;;
    esac
}

complete -F _ai_complete ai
