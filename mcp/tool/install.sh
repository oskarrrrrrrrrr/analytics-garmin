#!/usr/bin/env bash
# Compiles health_mcp to a native binary. Registers nothing and edits no
# settings file; it prints the commands to do that yourself.
#
#   ./tool/install.sh [TARGET_DIR]     (default: ~/.local/bin)
set -euo pipefail

cd "$(dirname "$0")/.."
target_dir="${1:-$HOME/.local/bin}"
mkdir -p "$target_dir"
bin="$target_dir/health_mcp"

dart pub get
dart compile exe bin/health_mcp.dart -o "$bin"

cat <<EOF

Installed: $bin

Next steps (run them yourself):
  $bin login                      # or: $bin import-tokens FILE | import-gdpr ZIP
  $bin sync
  claude mcp add --scope user health -- $bin serve

Claude Desktop (claude_desktop_config.json):
  "mcpServers": { "health": { "command": "$bin", "args": ["serve"] } }
EOF
