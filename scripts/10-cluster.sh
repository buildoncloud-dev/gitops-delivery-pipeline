#!/usr/bin/env bash
# Creates the local delivery substrate:
#   * a local OCI registry on REGISTRY_PORT, reachable from the cluster by name
#   * a kind cluster wired to that registry through containerd
#   * bind mounts that carry the GitOps bare repository and the Slack inbox
#     between the host and the cluster
set -euo pipefail
source "$(dirname "${BASH_SOURCE[0]}")/lib.sh"

CAPTURE="10-cluster"
: > "$CAPTURE_DIR/${CAPTURE}.txt"
require_cmd docker kind kubectl curl

info "local registry (${REGISTRY_NAME} on localhost:${REGISTRY_PORT})"
if docker ps --format '{{.Names}}' | grep -qx "$REGISTRY_NAME"; then
  ok "registry container already running"
elif docker ps -a --format '{{.Names}}' | grep -qx "$REGISTRY_NAME"; then
  docker start "$REGISTRY_NAME" >/dev/null
  ok "restarted existing registry container"
else
  docker run -d --name "$REGISTRY_NAME" \
    -p "${REGISTRY_PORT}:5000" \
    --restart=always \
    registry:2 >/dev/null
  ok "started registry container"
fi

wait_for 60 "local registry to answer /v2/" \
  curl -fsS "http://localhost:${REGISTRY_PORT}/v2/" || die "registry did not answer on :${REGISTRY_PORT}"
ok "registry answers on localhost:${REGISTRY_PORT}"

# These directories are bind-mounted into the kind node, so they must exist
# before the cluster is created.
mkdir -p "$ARTIFACT_DIR/git-server" "$ARTIFACT_DIR/slack"

GIT_SERVER_MOUNT="$(cygpath -m "$ARTIFACT_DIR/git-server")"
SLACK_MOUNT="$(cygpath -m "$ARTIFACT_DIR/slack")"
KIND_CONFIG="$ARTIFACT_DIR/kind-config.yaml"

info "kind cluster (${CLUSTER_NAME})"
cat > "$KIND_CONFIG" <<EOF
kind: Cluster
apiVersion: kind.x-k8s.io/v1alpha4
name: ${CLUSTER_NAME}
nodes:
  - role: control-plane
    extraMounts:
      # Host-side bare git repositories, served read-only by git-daemon in the
      # cluster. Push on the host, Argo CD pulls over git://; no credential
      # plumbing and no fake "git server" in the demo.
      - hostPath: "${GIT_SERVER_MOUNT}"
        containerPath: /var/local/git-server
      # The mock Slack inbox. Written by the receiver pod, read by the audit
      # scripts from the host, and it survives pod restarts.
      - hostPath: "${SLACK_MOUNT}"
        containerPath: /var/local/slack
containerdConfigPatches:
  # Make 'localhost:${REGISTRY_PORT}' inside pods resolve to the registry
  # container on the kind network. This is what lets the cluster pull from the
  # local registry without a TLS setup or node-level registry configuration.
  - |-
    [plugins."io.containerd.grpc.v1.cri".registry.mirrors."localhost:${REGISTRY_PORT}"]
      endpoint = ["http://${REGISTRY_NAME}:5000"]
EOF
log "wrote $(basename "$KIND_CONFIG")"

if cluster_exists; then
  ok "cluster ${CLUSTER_NAME} already exists"
else
  kind create cluster --config "$(winpath "$KIND_CONFIG")" \
    --image "$KIND_NODE_IMAGE" --wait 240s 2>&1 | tee -a "$CAPTURE_DIR/${CAPTURE}.txt"
  ok "created cluster ${CLUSTER_NAME}"
fi

# The containerd mirror baked into the node points at this exact port; record it
# so later runs reuse the registry the cluster was actually built for.
printf '%s' "$REGISTRY_PORT" > "$ARTIFACT_DIR/cluster-registry-port"

KUBE_CONTEXT="kind-${CLUSTER_NAME}"

# Attach the registry to the cluster network so the containerd mirror endpoint
# resolves. Idempotent: 'already exists' is success.
docker network connect kind "$REGISTRY_NAME" >/dev/null 2>&1 || true
ok "registry attached to the kind network"

wait_for 120 "node to become Ready" \
  bash -c "kubectl --context '${KUBE_CONTEXT}' get nodes | grep -q ' Ready '" \
  || die "cluster node did not become Ready"
ok "cluster node is Ready"

# The registry must be resolvable from inside the node network for image pulls.
kube -n kube-system get pods -o wide >/dev/null
log "context: ${KUBE_CONTEXT}"
kube get nodes -o wide | sed 's/^/  /' | tee -a "$CAPTURE_DIR/${CAPTURE}.txt"

ok "cluster substrate ready"
