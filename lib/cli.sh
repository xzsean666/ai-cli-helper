#!/usr/bin/env bash

if [ -z "${AI_CONFIG_DIR:-}" ]; then
    if [ -n "${AI_ORIGINAL_HOME:-}" ] && [ -d "$AI_ORIGINAL_HOME/.config/ai" ]; then
        AI_CONFIG_DIR="$AI_ORIGINAL_HOME/.config/ai"
    else
        AI_CONFIG_DIR="$HOME/.config/ai"
    fi
fi

run_cli() {
    local target_cmd="$1"
    shift

    # 1. 查找是否存在精准匹配的 cli wrapper（例如 cli/codexa.sh）
    local cli_script="$AI_CONFIG_DIR/cli/${target_cmd}.sh"

    if [ ! -f "$cli_script" ]; then
        # 2. 匹配底层真实的 CLI 类型（例如 codexa -> codex）
        local matched_cli=""
        matched_cli=$(resolve_base_cli "$target_cmd" || true)

        if [ -n "$matched_cli" ] && [ -f "$AI_CONFIG_DIR/cli/${matched_cli}.sh" ]; then
            cli_script="$AI_CONFIG_DIR/cli/${matched_cli}.sh"
        elif [ -f "$AI_CONFIG_DIR/providers/${target_cmd}.sh" ]; then
            die "'$target_cmd' is a provider config, not a CLI name. Use 'ai -p $target_cmd <cli>' or 'ai provider use $target_cmd && ai claude'."
        else
            die "No suitable CLI wrapper found for '$target_cmd'"
        fi
    fi

    # 记录当前调用的具体别名，供底层 CLI wrapper 识别
    export AI_ACTIVE_ALIAS="$target_cmd"

    # 加载对应环境（支持 -p/--provider 显式覆盖、别名专属配置、以及 current_provider）
    load_environment "$target_cmd"

    # 为该别名创建独立隔离的 HOME
    setup_cli_home "$target_cmd"

    # 执行对应 CLI
    bash "$cli_script" "$@"
}
