#!/usr/bin/env bash
# Two independent access-control tests:
#   * the read-only kubeconfig humans get: can read, cannot mutate
#   * Argo CD RBAC: a developer can sync dev/stage, cannot sync prod
# Both are evaluated by the systems that enforce them, not by inspecting policy
# text.
set -euo pipefail
source "$(dirname "${BASH_SOURCE[0]}")/lib.sh"

CAPTURE="82-test-rbac"
: > "$CAPTURE_DIR/${CAPTURE}.txt"
require_cluster
mkdir -p "$AUDIT_DIR/rbac"

FAILURES=0
check() { # check <description> <expected: allowed|denied> <actual>
  local desc="$1" expected="$2" actual="$3"
  if [ "$expected" = "$actual" ]; then
    printf '  %-58s %s\n' "$desc" "$expected (as expected)"
  else
    printf '  %-58s %s (EXPECTED %s)\n' "$desc" "$actual" "$expected"
    FAILURES=$((FAILURES + 1))
  fi
}

info "read-only kubeconfig"
kube apply -f "$(winpath "$PROJECT_ROOT/infra/readonly-rbac.yaml")" >/dev/null
TOKEN="$(kube -n kube-system create token human-readonly --duration=8h)"
SERVER="$(kubectl config view --minify --context "$KUBE_CONTEXT" -o jsonpath='{.clusters[0].cluster.server}')"
CA_DATA="$(kubectl config view --minify --raw --context "$KUBE_CONTEXT" \
  -o jsonpath='{.clusters[0].cluster.certificate-authority-data}')"
[ -n "$TOKEN" ] && [ -n "$SERVER" ] && [ -n "$CA_DATA" ] || die "could not assemble the read-only kubeconfig"

KUBECONFIG_PATH="$ARTIFACT_DIR/readonly-kubeconfig.yaml"
cat > "$KUBECONFIG_PATH" <<EOF
# Read-only kubeconfig for humans. Bound to ServiceAccount kube-system/human-readonly.
# It cannot create, patch, delete or exec; it also cannot read Secrets.
apiVersion: v1
kind: Config
clusters:
  - name: ${CLUSTER_NAME}
    cluster:
      server: ${SERVER}
      certificate-authority-data: ${CA_DATA}
contexts:
  - name: readonly@${CLUSTER_NAME}
    context:
      cluster: ${CLUSTER_NAME}
      user: human-readonly
current-context: readonly@${CLUSTER_NAME}
users:
  - name: human-readonly
    user:
      token: ${TOKEN}
EOF
ok "wrote artifacts/readonly-kubeconfig.yaml"

ro() { kubectl --kubeconfig "$(winpath "$KUBECONFIG_PATH")" "$@"; }

READ_OK=false
if ro get pods -n delivery-dev >/dev/null 2>&1; then READ_OK=true; fi
DEPLOY_READ=false
if ro get deploy -n delivery-dev >/dev/null 2>&1; then DEPLOY_READ=true; fi
DELETE_DENIED=false
if ! ro -n delivery-dev delete pod --all --dry-run=server >/dev/null 2>&1; then DELETE_DENIED=true; fi
SCALE_DENIED=false
if ! ro -n delivery-dev scale deployment/"${APP_NAME}" --replicas=1 --dry-run=server >/dev/null 2>&1; then SCALE_DENIED=true; fi
SECRET_DENIED=false
if ! ro get secrets -n delivery-dev >/dev/null 2>&1; then SECRET_DENIED=true; fi

printf '\n  read-only kubeconfig\n'
check "get pods"                     allowed "$([ "$READ_OK" = true ] && echo allowed || echo denied)"
check "get deployments"              allowed "$([ "$DEPLOY_READ" = true ] && echo allowed || echo denied)"
check "delete pods"                  denied  "$([ "$DELETE_DENIED" = true ] && echo denied || echo allowed)"
check "scale deployments"            denied  "$([ "$SCALE_DENIED" = true ] && echo denied || echo allowed)"
check "get secrets (deliberately out)" denied "$([ "$SECRET_DENIED" = true ] && echo denied || echo allowed)"

info "Argo CD RBAC"
DEV_SYNC_DEV="$(argocd_as dev account can-i sync applications "dev/${APP_NAME}" 2>&1 | tr -d '\r' | tr '[:upper:]' '[:lower:]')"
DEV_SYNC_STAGE="$(argocd_as dev account can-i sync applications "stage/${APP_NAME}" 2>&1 | tr -d '\r' | tr '[:upper:]' '[:lower:]')"
DEV_SYNC_PROD="$(argocd_as dev account can-i sync applications "prod/${APP_NAME}" 2>&1 | tr -d '\r' | tr '[:upper:]' '[:lower:]')"
DEV_GET_PROD="$(argocd_as dev account can-i get applications "prod/${APP_NAME}" 2>&1 | tr -d '\r' | tr '[:upper:]' '[:lower:]')"
SRE_SYNC_PROD="$(argocd_as sre account can-i sync applications "prod/${APP_NAME}" 2>&1 | tr -d '\r' | tr '[:upper:]' '[:lower:]')"

verdict() { case "$1" in yes|true|allowed*) echo allowed ;; no|false|denied*) echo denied ;; *) echo "unknown:$1" ;; esac; }

printf '\n  argocd rbac (evaluated by the API server)\n'
check "dev  sync  dev/*"   allowed "$(verdict "$DEV_SYNC_DEV")"
check "dev  sync  stage/*" allowed "$(verdict "$DEV_SYNC_STAGE")"
check "dev  sync  prod/*"  denied  "$(verdict "$DEV_SYNC_PROD")"
check "dev  get   prod/*"  allowed "$(verdict "$DEV_GET_PROD")"
check "sre  sync  prod/*"  allowed "$(verdict "$SRE_SYNC_PROD")"

write_json "$AUDIT_DIR/rbac/rbac-matrix.json" "$(jq -n \
  --argjson read_ok "$READ_OK" --argjson deploy_read "$DEPLOY_READ" \
  --argjson delete_denied "$DELETE_DENIED" --argjson scale_denied "$SCALE_DENIED" \
  --argjson secret_denied "$SECRET_DENIED" \
  --arg dev_dev "$DEV_SYNC_DEV" --arg dev_stage "$DEV_SYNC_STAGE" \
  --arg dev_prod "$DEV_SYNC_PROD" --arg dev_get_prod "$DEV_GET_PROD" --arg sre_prod "$SRE_SYNC_PROD" \
  --argjson failures "$FAILURES" --arg at "$(now_iso)" \
  '{kind:"rbac-matrix", kubeconfig:{get_pods:$read_ok, get_deployments:$deploy_read,
     delete_pods_denied:$delete_denied, scale_denied:$scale_denied, secrets_denied:$secret_denied},
    argocd:{dev_sync_dev:$dev_dev, dev_sync_stage:$dev_stage, dev_sync_prod:$dev_prod,
     dev_get_prod:$dev_get_prod, sre_sync_prod:$sre_prod},
    failures:$failures, recorded_at:$at}')"

if [ "$FAILURES" -ne 0 ]; then
  die "${FAILURES} access-control check(s) did not match expectations"
fi
slack_notify rbac "🔐 access-control checks passed: read-only kubeconfig enforced; dev denied on prod; sre allowed"
ok "all access-control checks passed"
