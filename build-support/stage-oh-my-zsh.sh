#!/usr/bin/env bash
# Keep the userland staging entrypoint available for both architectures.
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "$0")" && pwd)"
exec "$SCRIPT_DIR/run-v-tool.sh" "$SCRIPT_DIR/stage-oh-my-zsh.v" "$@"
