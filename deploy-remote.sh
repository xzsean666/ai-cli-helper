#!/usr/bin/env bash
set -e

SRC_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"

# Optional local (gitignored) deployment configuration
if [ -f "$SRC_DIR/.deploy.env" ]; then
    # shellcheck source=/dev/null
    source "$SRC_DIR/.deploy.env"
fi

REMOTE_HOST="${1:-${REMOTE_HOST:-}}"
SSH_PORT="${SSH_PORT:-22}"
SSH_KEY="${SSH_KEY:-}"
REMOTE_DIR="${REMOTE_DIR:-/root/git/ai-cli-helper}"

if [ -z "$REMOTE_HOST" ]; then
    echo "[ERROR] REMOTE_HOST is required." >&2
    echo "Usage: REMOTE_HOST=user@host [SSH_KEY=~/.ssh/id_ed25519] [SSH_PORT=22] ./deploy-remote.sh [user@host]" >&2
    echo "   or: create a gitignored .deploy.env file with REMOTE_HOST, SSH_KEY, SSH_PORT, REMOTE_DIR." >&2
    exit 1
fi

SSH_OPTS=(-p "$SSH_PORT" -o BatchMode=yes -o ConnectTimeout=5 -o StrictHostKeyChecking=accept-new)
if [ -n "$SSH_KEY" ]; then
    ORIG_HOME="${AI_ORIGINAL_HOME:-$HOME}"
    SSH_KEY="${SSH_KEY/#\~/$ORIG_HOME}"
    SSH_OPTS+=(-i "$SSH_KEY")
fi

echo "=== Deploying AI CLI Helper to $REMOTE_HOST ==="
echo "[INFO] Testing SSH connection to $REMOTE_HOST (Port: $SSH_PORT) ..."
if ! ssh "${SSH_OPTS[@]}" "$REMOTE_HOST" "echo SSH_CONNECTED" >/dev/null 2>&1; then
    echo "[ERROR] Cannot connect to $REMOTE_HOST via SSH." >&2
    echo "[INFO] Diagnosis:" >&2
    [ -n "$SSH_KEY" ] && echo "  - SSH Key: $SSH_KEY (exists: $([ -f "$SSH_KEY" ] && echo 'yes' || echo 'no'))" >&2
    echo "  - Port: $SSH_PORT" >&2
    echo "  - Host: $REMOTE_HOST" >&2
    exit 1
fi

echo "[✓] SSH connection established."
echo "[INFO] Syncing repository files to $REMOTE_HOST:$REMOTE_DIR ..."
# shellcheck disable=SC2029
ssh "${SSH_OPTS[@]}" "$REMOTE_HOST" "mkdir -p '$REMOTE_DIR'"

RSYNC_SSH="ssh -p $SSH_PORT -o BatchMode=yes -o StrictHostKeyChecking=accept-new"
if [ -n "$SSH_KEY" ]; then
    printf -v _escaped_key '%q' "$SSH_KEY"
    RSYNC_SSH="$RSYNC_SSH -i $_escaped_key"
fi

rsync -avz -e "$RSYNC_SSH" \
    --exclude '.git' \
    --exclude 'secrets/' \
    --exclude '.deploy.env' \
    "$SRC_DIR/" "$REMOTE_HOST:$REMOTE_DIR/"

echo "[INFO] Running initialization on remote host..."
# shellcheck disable=SC2029
ssh "${SSH_OPTS[@]}" "$REMOTE_HOST" "
    cd '$REMOTE_DIR'
    chmod +x ai install.sh env.sh cli/*.sh lib/*.sh lib/*.py 2>/dev/null || true
    ./install.sh
    echo '=== Remote Deployment Verification ==='
    ~/.config/ai/bin/ai doctor || true
"

echo "[SUCCESS] Successfully deployed AI CLI Helper to $REMOTE_HOST!"
