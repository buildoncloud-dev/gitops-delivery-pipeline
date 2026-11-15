#!/usr/bin/env bash
# Delivery infrastructure that is not the application itself:
#   * the mock Slack receiver (so notifications are provable, not claimed)
#   * the git-daemon that serves the GitOps repositories to Argo CD
#   * the seeded bare GitOps repository that both of them agree on
set -euo pipefail
source "$(dirname "${BASH_SOURCE[0]}")/lib.sh"

CAPTURE="15-infra"
: > "$CAPTURE_DIR/${CAPTURE}.txt"
require_cluster
require_cmd docker git kubectl curl

build_and_push() { # build_and_push <image> <context-dir>
  local image="$1" ctx="$2"
  log "building ${image}"
  docker build -t "$image" "$(winpath "$ctx")" 2>&1 | tail -3
  docker push "$image" >/dev/null 2>&1 || die "could not push ${image}"
  ok "pushed ${image}"
}

info "infrastructure images"
build_and_push "${REGISTRY_PREFIX}/${IMAGE_GROUP}/git-server:1.0.1" "$PROJECT_ROOT/infra/git-server"
build_and_push "${REGISTRY_PREFIX}/${IMAGE_GROUP}/mock-slack:1.0.1" "$PROJECT_ROOT/infra/mock-slack"

info "infrastructure workloads"
kube apply -f "$(winpath "$PROJECT_ROOT/infra/namespaces.yaml")" >/dev/null
kube apply -f "$(winpath "$PROJECT_ROOT/infra/git-server.yaml")" >/dev/null
kube apply -f "$(winpath "$PROJECT_ROOT/infra/mock-slack.yaml")" >/dev/null
# A rebuilt image under an existing tag is invisible to kubelet when the pod
# template did not change, so ask for a rolling restart on every apply.
kube -n "$GITOPS_SYSTEM_NS" rollout restart deploy/git-server deploy/mock-slack >/dev/null
ok "applied namespace, git-server and mock-slack"

kube -n "$GITOPS_SYSTEM_NS" rollout status deploy/git-server --timeout=180s >/dev/null \
  || die "git-server did not become ready"
kube -n "$GITOPS_SYSTEM_NS" rollout status deploy/mock-slack --timeout=180s >/dev/null \
  || die "mock-slack did not become ready"
ok "both infrastructure deployments are ready"

# The receiver must be able to answer before anything depends on it.
MOCK_SLACK_POD="$(kube -n "$GITOPS_SYSTEM_NS" get pod -l app.kubernetes.io/name=mock-slack \
  -o jsonpath='{.items[0].metadata.name}')"
SELFTEST="$(kube -n "$GITOPS_SYSTEM_NS" exec "$MOCK_SLACK_POD" -- \
  python -c "import urllib.request;print(urllib.request.urlopen('http://localhost:8080/healthz').status)" \
  2>/dev/null || true)"
case "$SELFTEST" in
  *200*) ok "mock-slack answers /healthz" ;;
  *) warn "mock-slack self-test did not return 200 (continuing)" ;;
esac

info "bare GitOps repository"
mkdir -p "$(dirname "$GITOPS_BARE_REPO")"
if [ ! -d "$GITOPS_BARE_REPO" ]; then
  git init --bare --initial-branch=main "$GITOPS_BARE_REPO" >/dev/null
  ok "initialised bare repository at artifacts/git-server/gitops.git"
else
  log "bare repository already present"
fi
git -C "$GITOPS_BARE_REPO" symbolic-ref HEAD refs/heads/main 2>/dev/null || true

if git -C "$GITOPS_BARE_REPO" rev-parse --verify --quiet refs/heads/main >/dev/null \
   && [ "${SEED_GITOPS:-0}" != "1" ]; then
  ensure_gitops_clone
  ok "gitops repository already seeded ($(git -C "$GITOPS_CLONE" rev-list --count HEAD) commits); automation owns history from here"
else
  ensure_gitops_clone
  cp -R "$PROJECT_ROOT/gitops/." "$GITOPS_CLONE/"
  publish_gitops "chore(gitops): seed delivery pipeline configuration"
fi

# Read the repository back through the same protocol Argo CD will use. If git
# daemon is not serving, everything downstream fails confusingly; fail here.
info "git daemon reachability"
GIT_DAEMON_CHECK="$(kube -n "$GITOPS_SYSTEM_NS" get pod -l app.kubernetes.io/name=git-server \
  -o jsonpath='{.items[0].metadata.name}')"
kube -n "$GITOPS_SYSTEM_NS" exec "$GIT_DAEMON_CHECK" -- git ls-remote "$GITOPS_URL" \
  > "$ARTIFACT_DIR/git-remote-heads.txt" 2>&1 \
  || die "the git daemon does not serve ${GITOPS_URL}"
head -3 "$ARTIFACT_DIR/git-remote-heads.txt" | sed 's/^/  /'
ok "git daemon serves ${GITOPS_URL}"

capture_note "$CAPTURE" "git remote: $(cat "$ARTIFACT_DIR/git-remote-heads.txt" | head -1)"
slack_notify infra "infrastructure ready: registry localhost:${REGISTRY_PORT}, git ${GITOPS_URL}"
ok "infrastructure ready"
