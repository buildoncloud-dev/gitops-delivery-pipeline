#!/usr/bin/env bash
# Proves that a direct kubectl change to a GitOps-managed workload does not
# survive. This is the difference between "declarative by convention" and
# "declarative because the controller enforces it".
set -euo pipefail
source "$(dirname "${BASH_SOURCE[0]}")/lib.sh"

CAPTURE="80-test-selfheal"
: > "$CAPTURE_DIR/${CAPTURE}.txt"
require_cluster
NS="delivery-dev"
APP="dev-${APP_NAME}"

SELF_HEAL="$(app_json "$APP" | jq -r '.spec.syncPolicy.automated.selfHeal // false')"
[ "$SELF_HEAL" = "true" ] || die "dev Application does not have selfHeal enabled -- nothing to prove"
ok "dev Application has automated.selfHeal=true"

DESIRED="$(kube -n "$NS" get deploy "$APP_NAME" -o jsonpath='{.spec.replicas}')"
[ -n "$DESIRED" ] || die "could not read the Git-declared replica count"
DRIFT=$(( DESIRED + 3 ))

info "drift: kubectl scale ${APP_NAME} from ${DESIRED} to ${DRIFT} in ${NS}"
DRIFTED_AT="$(now_iso)"
START_EPOCH="$(now_epoch)"
DRIFT_CMD="kubectl --context ${KUBE_CONTEXT} -n ${NS} scale deployment/${APP_NAME} --replicas=${DRIFT}"
kube -n "$NS" scale "deployment/${APP_NAME}" --replicas="$DRIFT" 2>&1 \
  | tee -a "$CAPTURE_DIR/${CAPTURE}.txt" | sed 's/^/  /'

IMMEDIATE="$(kube -n "$NS" get deploy "$APP_NAME" -o jsonpath='{.spec.replicas}')"
log "replicas immediately after the manual change: ${IMMEDIATE}"
if [ "$IMMEDIATE" != "$DRIFT" ]; then
  warn "the drift was reverted before it could be observed at all"
fi

info "waiting for Argo CD self-heal (reconciliation interval is 15s)"
REVERTED=false
DEADLINE=$(( $(now_epoch) + 240 ))
while [ "$(now_epoch)" -lt "$DEADLINE" ]; do
  CURRENT="$(kube -n "$NS" get deploy "$APP_NAME" -o jsonpath='{.spec.replicas}')"
  if [ "$CURRENT" = "$DESIRED" ]; then
    REVERTED=true
    break
  fi
  sleep 3
done
ELAPSED=$(( $(now_epoch) - START_EPOCH ))
REVERTED_AT="$(now_iso)"
AFTER="$(kube -n "$NS" get deploy "$APP_NAME" -o jsonpath='{.spec.replicas}')"

[ "$REVERTED" = true ] || die "self-heal did not restore replicas to ${DESIRED} (currently ${AFTER})"
ok "reverted to ${AFTER} in ${ELAPSED}s"

SYNC_STATE="$(app_json "$APP" | jq -r '.status.sync.status')"
HEALTH_STATE="$(app_json "$APP" | jq -r '.status.health.status')"

write_json "$AUDIT_DIR/selfheal.json" "$(jq -n \
  --arg app "$APP" --arg ns "$NS" --arg cmd "$DRIFT_CMD" \
  --argjson desired "$DESIRED" --argjson drifted "$DRIFT" --argjson immediate "$IMMEDIATE" \
  --argjson after "$AFTER" --argjson reverted "$REVERTED" --argjson elapsed "$ELAPSED" \
  --arg drifted_at "$DRIFTED_AT" --arg reverted_at "$REVERTED_AT" \
  --arg sync "$SYNC_STATE" --arg health "$HEALTH_STATE" --arg selfheal "$SELF_HEAL" \
  '{kind:"self-heal", application:$app, namespace:$ns, manual_command:$cmd,
    git_declared_replicas:$desired, drifted_replicas:$drifted, observed_drifted_replicas:$immediate,
    final_replicas:$after, reverted:$reverted, revert_seconds:$elapsed,
    drifted_at:$drifted_at, reverted_at:$reverted_at,
    argocd_sync:$sync, argocd_health:$health, selfheal_enabled:$selfheal}')"

{
  printf '\nself-heal evidence\n'
  printf '  git-declared replicas : %s\n' "$DESIRED"
  printf '  manual kubectl value  : %s (at %s)\n' "$DRIFT" "$DRIFTED_AT"
  printf '  observed after revert : %s (at %s, %ss)\n' "$AFTER" "$REVERTED_AT" "$ELAPSED"
  printf '  application state     : %s/%s\n' "$SYNC_STATE" "$HEALTH_STATE"
} | tee -a "$CAPTURE_DIR/${CAPTURE}.txt" | sed 's/^/  /'

slack_notify selfheal "🩹 kubectl drift on ${APP_NAME} (${DRIFT} replicas) reverted to git (${DESIRED}) in ${ELAPSED}s"
ok "self-heal proven in ${ELAPSED}s"
