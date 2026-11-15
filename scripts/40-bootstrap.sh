#!/usr/bin/env bash
# Applies the app-of-apps root Application -- the last imperative action in the
# whole pipeline -- then waits for the ApplicationSets to generate the
# environment Applications and for dev/stage to converge.
#
# Production is expected to stay OutOfSync here. That is the control working.
set -euo pipefail
source "$(dirname "${BASH_SOURCE[0]}")/lib.sh"

CAPTURE="40-bootstrap"
: > "$CAPTURE_DIR/${CAPTURE}.txt"
require_cluster
require_cmd kubectl argocd curl

# Guard: the environment values reference an image that must already exist in
# the registry, otherwise every Application fails with ImagePullBackOff and the
# real cause (build not run) is buried.
ensure_gitops_clone
DEV_TAG="$(grep -E '^\s+tag:' "$GITOPS_CLONE/envs/dev/${APP_NAME}.yaml" | awk '{print $2}')"
TAGS_JSON="$(curl -fsS "http://localhost:${REGISTRY_PORT}/v2/${IMAGE_GROUP}/${APP_NAME}/tags/list" 2>/dev/null || echo '{}')"
if ! printf '%s' "$TAGS_JSON" | jq -e --arg t "$DEV_TAG" '.tags // [] | index($t)' >/dev/null 2>&1; then
  die "image tag '${DEV_TAG}' is not in the local registry -- run 'make images' first"
fi
ok "dev image tag ${DEV_TAG} is available in the registry"

info "applying the app of apps"
kube apply -f "$(winpath "$PROJECT_ROOT/gitops/root-app.yaml")" >/dev/null
ok "root Application applied (this is the only kubectl apply of application config)"

info "waiting for the root Application"
wait_app_synced root 300 || die "root Application did not converge"
ok "root Application Synced/Healthy"

info "waiting for ApplicationSets to generate Applications"
wait_for 180 "generated Applications" bash -c \
  "argocd --argocd-context admin --server localhost:${ARGOCD_PORT} --insecure --plaintext --grpc-web app list -o name | grep -q 'dev-${APP_NAME}'" \
  || die "ApplicationSet did not generate the dev Application"
for env_name in dev stage prod; do
  wait_for 120 "application ${env_name}-${APP_NAME}" bash -c \
    "argocd --argocd-context admin --server localhost:${ARGOCD_PORT} --insecure --plaintext --grpc-web app list -o name | grep -q '${env_name}-${APP_NAME}'" \
    || die "application ${env_name}-${APP_NAME} was not created"
done
ok "three environment Applications exist"

info "dev and stage converge automatically"
wait_app_synced "dev-${APP_NAME}" 420 || die "dev did not become Synced/Healthy"
ok "dev-${APP_NAME} Synced/Healthy"
wait_app_synced "stage-${APP_NAME}" 420 || die "stage did not become Synced/Healthy"
ok "stage-${APP_NAME} Synced/Healthy"

info "prod must never be moved by automation"
argocd_as admin app get "prod-${APP_NAME}" --refresh >/dev/null 2>&1 || true
PROD_STATE="$(app_json "prod-${APP_NAME}" | jq -r '.status.sync.status')"
PROD_HEALTH="$(app_json "prod-${APP_NAME}" | jq -r '.status.health.status // "Missing"')"
PROD_AUTO="$(app_json "prod-${APP_NAME}" | jq -r '.spec.syncPolicy.automated // "none"')"
# The durable invariant is structural plus historical, not "it looks out of sync
# right now": on a rerun prod can legitimately be at the revision git declares.
# What must never happen is an automated sync of prod, which Argo CD records in
# the application history.
PROD_AUTO_SYNCS="$(app_json "prod-${APP_NAME}" | jq -r '[.status.history[]? | select(.initiatedBy.automated == true)] | length')"
[ "$PROD_AUTO" = "none" ] || die "prod has an automated sync policy -- guardrail broken"
[ "$PROD_AUTO_SYNCS" = "0" ] || die "prod has ${PROD_AUTO_SYNCS} automated sync(s) in its history -- the manual gate is broken"
ok "prod-${APP_NAME} is ${PROD_STATE}/${PROD_HEALTH}, no automated sync policy, 0 automated syncs in history"

{
  printf 'root: %s\n' "$(app_json root | jq -r '.status.sync.status')"
  for env_name in dev stage prod; do
    printf '%-8s sync=%-10s health=%-10s revision=%s\n' "$env_name" \
      "$(app_json "${env_name}-${APP_NAME}" | jq -r '.status.sync.status')" \
      "$(app_json "${env_name}-${APP_NAME}" | jq -r '.status.health.status // "-"')" \
      "$(app_json "${env_name}-${APP_NAME}" | jq -r '.status.sync.revision // "-"' | cut -c1-8)"
  done
} | tee -a "$CAPTURE_DIR/${CAPTURE}.txt" | sed 's/^/  /'

slack_notify gitops "bootstrap complete: dev and stage synced; prod awaiting approval"
ok "bootstrap complete"
