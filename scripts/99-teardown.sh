#!/usr/bin/env bash
# Removes the cluster and stops the registry container. Evidence in artifacts/
# and reports/ is kept on purpose: a teardown that deletes the audit trail is a
# bad teardown.
set -euo pipefail
source "$(dirname "${BASH_SOURCE[0]}")/lib.sh"

info "stopping port-forwards"
stop_argocd_forward
stop_slack_forward
ok "port-forwards stopped"

if cluster_exists; then
  info "deleting cluster ${CLUSTER_NAME}"
  kind delete cluster --name "$CLUSTER_NAME" 2>&1 | sed 's/^/  /'
  ok "cluster deleted"
else
  log "cluster ${CLUSTER_NAME} does not exist"
fi

if docker ps --format '{{.Names}}' | grep -qx "$REGISTRY_NAME"; then
  info "stopping registry container"
  docker stop "$REGISTRY_NAME" >/dev/null
  ok "registry container stopped (it is reused by the next run)"
fi

rule
printf '  kept: %s\n' "$ARTIFACT_DIR"
printf '  kept: %s\n' "$CAPTURE_DIR"
ok "teardown complete"
