#!/bin/sh
# Read-only git daemon over the bare repositories that are bind-mounted into the
# cluster node. Automation pushes to the same bare repositories from the host, so
# Argo CD sees genuine commits with genuine history.
set -eu
BASE="${GIT_BASE_PATH:-/srv/git}"
mkdir -p "$BASE"
echo "git-server: repositories under $BASE"
ls -1 "$BASE" 2>/dev/null || true
exec git daemon \
  --base-path="$BASE" \
  --export-all \
  --reuseaddr \
  --informative-errors \
  --verbose \
  --listen=0.0.0.0 \
  --port=9418
