#!/usr/bin/env bash
set -euo pipefail

REPO_ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
SANDBOX="$(mktemp -d)"
trap 'rm -rf "$SANDBOX"' EXIT

FAKE_HOME="$SANDBOX/home"
FAKE_BIN="$SANDBOX/fake_bin"
mkdir -p "$FAKE_HOME" "$FAKE_BIN"

# Create fake CLI binaries to test wrappers without hitting real external tools
cat << 'EOF' > "$FAKE_BIN/claude"
#!/usr/bin/env bash
printf 'CALLED:claude|MODEL=%s|KEY=%s|URL=%s|ARGS=%s\n' \
  "${ANTHROPIC_MODEL:-}" "${ANTHROPIC_API_KEY:-}" "${ANTHROPIC_BASE_URL:-}" "$*"
EOF

cat << 'EOF' > "$FAKE_BIN/codex"
#!/usr/bin/env bash
printf 'CALLED:codex|CODEX_HOME=%s|ARGS=%s\n' "${CODEX_HOME:-}" "$*"
EOF

cat << 'EOF' > "$FAKE_BIN/agy"
#!/usr/bin/env bash
printf 'CALLED:agy|HOME=%s|DBUS=%s|ARGS=%s\n' "${HOME:-}" "${DBUS_SESSION_BUS_ADDRESS:-}" "$*"
EOF

cat << 'EOF' > "$FAKE_BIN/gemini"
#!/usr/bin/env bash
printf 'CALLED:gemini|KEY=%s|ARGS=%s\n' "${GEMINI_API_KEY:-}" "$*"
EOF

cat << 'EOF' > "$FAKE_BIN/gh"
#!/usr/bin/env bash
printf 'CALLED:real_gh|HOME=%s|ARGS=%s\n' "${HOME:-}" "$*"
EOF

cat << 'EOF' > "$FAKE_BIN/pnpm"
#!/usr/bin/env bash
printf 'CALLED:real_pnpm|HOME=%s|ARGS=%s\n' "${HOME:-}" "$*"
EOF

chmod +x "$FAKE_BIN/"*

export HOME="$FAKE_HOME"
export AI_ORIGINAL_HOME="$FAKE_HOME"
export AI_CONFIG_DIR="$FAKE_HOME/.config/ai"
export PATH="$FAKE_BIN:$PATH"

assert_contains() {
    local haystack="$1"
    local needle="$2"
    local msg="$3"
    if [[ "$haystack" != *"$needle"* ]]; then
        echo "[FAIL] $msg (expected '$needle' in '$haystack')" >&2
        exit 1
    fi
}

assert_not_contains() {
    local haystack="$1"
    local needle="$2"
    local msg="$3"
    if [[ "$haystack" == *"$needle"* ]]; then
        echo "[FAIL] $msg (unexpected '$needle' in '$haystack')" >&2
        exit 1
    fi
}

echo "=== 1. Test ai init & preservation of customized provider configs ==="
"$REPO_ROOT/ai" init >/dev/null
echo '# user custom marker' >> "$AI_CONFIG_DIR/providers/codexa.sh"
"$REPO_ROOT/ai" init >/dev/null
grep -q '# user custom marker' "$AI_CONFIG_DIR/providers/codexa.sh"
echo "[PASS] ai init preserved customized provider file"

echo "=== 2. Test ai provider use + bare CLI resolution ==="
"$REPO_ROOT/ai" provider use openrouter >/dev/null
out_claude=$("$AI_CONFIG_DIR/bin/ai" claude hello)
assert_contains "$out_claude" "MODEL=anthropic/claude-3.5-sonnet" "claude should use active provider openrouter"
assert_contains "$out_claude" "--model anthropic/claude-3.5-sonnet" "claude wrapper should inject --model"
assert_contains "$out_claude" "--dangerously-skip-permissions" "claude chat should inject skip perms"

echo "=== 3. Test claude --version does not get chat flags ==="
out_ver=$("$AI_CONFIG_DIR/bin/ai" claude --version)
assert_not_contains "$out_ver" "--dangerously-skip-permissions" "claude --version must not inject skip perms"
assert_not_contains "$out_ver" "--no-chrome" "claude --version must not inject --no-chrome"
assert_not_contains "$out_ver" "--model" "claude --version must not inject --model"

echo "=== 4. Test agy --version does not get skip-perms & isolates DBUS ==="
out_agy_ver=$("$AI_CONFIG_DIR/bin/ai" agya --version)
assert_not_contains "$out_agy_ver" "--dangerously-skip-permissions" "agy --version must not inject skip perms"
assert_contains "$out_agy_ver" "DBUS=disabled" "agy must isolate DBUS"
assert_contains "$out_agy_ver" "HOME=$FAKE_HOME/.local/share/ai/agy/agya" "agya must isolate HOME"

echo "=== 5. Test -p/--provider explicit override ==="
out_override=$("$AI_CONFIG_DIR/bin/ai" -p claudeb claude hi)
assert_contains "$out_override" "MODEL=claude-sonnet-5" "-p claudeb must override active provider"

echo "=== 6. Test export_env safe quoting ==="
cat << 'EOF' > "$AI_CONFIG_DIR/secrets/openrouter.sh"
export OPENAI_API_KEY='sk-special "quote" $dollar'
export ANTHROPIC_API_KEY='ant-key'
export GEMINI_API_KEY='gem-key'
EOF
exported=$("$AI_CONFIG_DIR/bin/ai" env export openrouter)
eval "$exported"
# shellcheck disable=SC2016
if [ "$OPENAI_API_KEY" != 'sk-special "quote" $dollar' ]; then
    echo "[FAIL] export_env broke special characters: $OPENAI_API_KEY" >&2
    exit 1
fi
echo "[PASS] export_env handles special characters safely"

echo "=== 7. Test gh & pnpm shims do not infinitely recurse ==="
out_gh=$(HOME="$FAKE_HOME/.local/share/ai/agy/agya" PATH="$FAKE_HOME/.local/share/ai/agy/agya/.local/bin:$FAKE_BIN:$PATH" "$FAKE_HOME/.local/share/ai/agy/agya/.local/bin/gh" auth status)
assert_contains "$out_gh" "CALLED:real_gh|HOME=$FAKE_HOME" "gh shim should call real gh with AI_ORIGINAL_HOME"

out_pnpm=$(HOME="$FAKE_HOME/.local/share/ai/agy/agya" PATH="$FAKE_HOME/.local/share/ai/agy/agya/.local/bin:$FAKE_BIN:$PATH" "$FAKE_HOME/.local/share/ai/agy/agya/.local/bin/pnpm" add -g @openai/codex)
assert_contains "$out_pnpm" "CALLED:real_pnpm|HOME=$FAKE_HOME|ARGS=add -g @openai/codex@latest" "pnpm shim should rewrite @openai/codex to @latest"

# Missing real gh should fail cleanly (exit 127), not fork-bomb
set +e
PATH="$FAKE_HOME/.local/share/ai/agy/agya/.local/bin" "$FAKE_HOME/.local/share/ai/agy/agya/.local/bin/gh" status 2>/dev/null
rc=$?
set -e
if [ "$rc" -ne 127 ]; then
    echo "[FAIL] missing real gh should exit 127, got $rc" >&2
    exit 1
fi
echo "[PASS] shims non-recursive"

echo "=== 8. Test ai doctor --all ==="
doc_out=$("$AI_CONFIG_DIR/bin/ai" doctor --all)
assert_contains "$doc_out" "Scanning all configured providers" "doctor --all should scan all providers"
assert_contains "$doc_out" "codexa" "doctor --all should include codexa"
assert_contains "$doc_out" "agya" "doctor --all should include agya"

echo "=== 9. Test generic CLI whoami ==="
gem_whoami=$("$AI_CONFIG_DIR/bin/ai" gemini whoami)
assert_contains "$gem_whoami" "Profile / Alias: gemini" "gemini whoami should display profile info"

echo "=== 10. Test codex apikey catalog cache and subcommand ==="
out_codex_ver=$("$AI_CONFIG_DIR/bin/ai" -p codexa codex --version)
assert_not_contains "$out_codex_ver" "--yolo" "codex --version must not inject --yolo"
out_codex_run=$("$AI_CONFIG_DIR/bin/ai" -p codexa codex "hello")
assert_contains "$out_codex_run" "--yolo" "codex normal run should include --yolo"

echo "=== ALL INTEGRATION TESTS PASSED ==="
