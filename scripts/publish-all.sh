#!/usr/bin/env bash
# Publish the five @eswap/* packages in dependency order.
# Run after `npm login` (or with NODE_AUTH_TOKEN set).
set -e

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
cd "$ROOT"

PACKAGES=(
  "agent-integrations/core"
  "agent-integrations/mcp-server"
  "agent-integrations/game-plugin"
  "agent-integrations/agentkit-eswap"
  "agent-integrations/plugin-eswap"
)

for pkg in "${PACKAGES[@]}"; do
  echo "==> Publishing $pkg"
  if ! (cd "$pkg" && npm run build && npm publish --access public); then
    echo "ERROR: failed to publish $pkg" >&2
    exit 1
  fi
done

echo "SUCCESS: all 5 @eswap/* packages published"
