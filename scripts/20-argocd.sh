#!/usr/bin/env bash
# Installs Argo CD. This Helm release is the one thing in the cluster that Argo
# CD does not manage itself -- it is the bootstrap layer, and it is pinned.
set -euo pipefail
source "$(dirname "${BASH_SOURCE[0]}")/lib.sh"

CAPTURE="20-argocd"
: > "$CAPTURE_DIR/${CAPTURE}.txt"
require_cluster
require_cmd helm kubectl argocd curl

info "Argo CD chart ${ARGOCD_CHART_VERSION} into namespace ${ARGOCD_NS}"
# Argo CD writes account entries back into argocd-cm, which conflicts with
# Helm's server-side apply on the second run. Forcing the conflict keeps the
# release declarative and reproducible.

if ! helm repo list 2>/dev/null | grep -q '^argo'; then
  helm repo add argo https://argoproj.github.io/argo-helm >/dev/null
fi
helm repo update argo >/dev/null 2>&1 || true

helm upgrade --install argocd argo/argo-cd \
  --version "$ARGOCD_CHART_VERSION" \
  --namespace "$ARGOCD_NS" --create-namespace \
  --values "$(winpath "$PROJECT_ROOT/argocd/values.yaml")" \
  --force-conflicts --wait --timeout 12m 2>&1 | tee -a "$CAPTURE_DIR/${CAPTURE}.txt" | tail -5
ok "helm release applied"

info "waiting for control plane"
for deploy in argocd-server argocd-repo-server argocd-applicationset-controller argocd-redis argocd-notifications-controller; do
  if kube -n "$ARGOCD_NS" get deploy "$deploy" >/dev/null 2>&1; then
    kube -n "$ARGOCD_NS" rollout status "deploy/$deploy" --timeout=300s >/dev/null \
      || die "${deploy} did not become ready"
    log "${deploy} ready"
  fi
done
if kube -n "$ARGOCD_NS" get statefulset argocd-application-controller >/dev/null 2>&1; then
  kube -n "$ARGOCD_NS" rollout status statefulset/argocd-application-controller --timeout=300s >/dev/null \
    || die "argocd-application-controller did not become ready"
  log "argocd-application-controller ready"
fi
ok "Argo CD control plane is up"

login_admin

info "demo accounts and RBAC"
provision_accounts
kube apply -f "$(winpath "$PROJECT_ROOT/infra/readonly-rbac.yaml")" >/dev/null
ok "read-only human access published (ClusterRole human-readonly)"

argocd_as admin account list 2>/dev/null | sed 's/^/  /' | tee -a "$CAPTURE_DIR/${CAPTURE}.txt" || true
argocd_as admin proj list 2>/dev/null | sed 's/^/  /' || true

ok "Argo CD ready at http://localhost:${ARGOCD_PORT} (admin password: artifacts, see README)"
