#!/usr/bin/env bash
set -euo pipefail

RUN_NUMBER="${1:-}"

if [ -z "$RUN_NUMBER" ]; then
  echo "Usage: $0 <run-number>"
  echo "  e.g. $0 12345"
  exit 1
fi

DEST="/tmp/playwright-html-${RUN_NUMBER}"

echo "Downloading artifact playwright-html from run $RUN_NUMBER"
gh run download "$RUN_NUMBER"  --name playwright-html --dir "$DEST"

echo "Opening report..."
yarn playwright show-report "$DEST"
