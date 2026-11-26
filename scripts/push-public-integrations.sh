#!/usr/bin/env bash
# Push the independent public integration repository.
# Run after creating the GitHub repo.
set -e

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
cd "$ROOT/eswap-public-integrations"

if git remote get-url origin >/dev/null 2>&1; then
  git remote set-url origin https://github.com/EAbdelilah/eswap-public-integrations.git
else
  git remote add origin https://github.com/EAbdelilah/eswap-public-integrations.git
fi

git push -u origin main
echo "Public URL: https://github.com/EAbdelilah/eswap-public-integrations"
