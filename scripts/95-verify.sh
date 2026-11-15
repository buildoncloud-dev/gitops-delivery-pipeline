#!/usr/bin/env bash
# End-state verification. Every assertion is evaluated against the cluster, the
# GitOps repository or a recorded artifact -- never against intent.
set -uo pipefail
source "$(dirname "${BASH_SOURCE[0]}")/lib.sh"

CAPTURE="95-verify"
: > "$CAPTURE_DIR/${CAPTURE}.txt"
require_cluster

PASS=0
FAIL=0
declare -a FAILED_CHECKS=()

record() { # record <status> <description> <detail>
  local status="$1" desc="$2" detail="${3:-}"
  if [ "$status" = "PASS" ]; then
    PASS=$((PASS + 1))
    printf '  PASS  %-58s %s\n' "$desc" "$detail"
  else
    FAIL=$((FAIL + 1))
    FAILED_CHECKS+=("$desc")
    printf '  FAIL  %-58s %s\n' "$desc" "$detail"
  fi
  printf '%s|%s|%s\n' "$status" "$desc" "$detail" >> "$CAPTURE_DIR/${CAPTURE}.txt"
}

info "environment applications"
for env_name in dev stage prod; do
  app="${env_name}-${APP_NAME}"
  state="$(app_json "$app" 2>/dev/null | jq -r '[.status.sync.status // "Unknown", .status.health.status // "Unknown"] | join(":")')"
  if [ "$state" = "Synced:Healthy" ]; then
    record PASS "${app} is Synced/Healthy" "$state"
  else
    record FAIL "${app} is Synced/Healthy" "$state"
  fi
done

info "production guardrails"
PROD_AUTO="$(app_json "prod-${APP_NAME}" | jq -r 'if .spec.syncPolicy.automated then "enabled" else "absent" end')"
[ "$PROD_AUTO" = "absent" ] && record PASS "prod Application has no automated sync" "$PROD_AUTO" \
  || record FAIL "prod Application has no automated sync" "$PROD_AUTO"

DENIAL="$(jq -r '.result // "missing"' "$AUDIT_DIR/rbac/prod-sync-denied.json" 2>/dev/null || echo missing)"
[ "$DENIAL" = "denied" ] && record PASS "developer sync on prod was denied" "artifact: rbac/prod-sync-denied.json" \
  || record FAIL "developer sync on prod was denied" "$DENIAL"

APPROVAL_ACTOR="$(jq -r '.approved_by // "missing"' "$AUDIT_DIR/approval-prod.json" 2>/dev/null || echo missing)"
[ "$APPROVAL_ACTOR" != "missing" ] && record PASS "prod change carries an approval record" "approved_by=${APPROVAL_ACTOR}" \
  || record FAIL "prod change carries an approval record" "$APPROVAL_ACTOR"

info "deployed software matches git"
ensure_gitops_clone
for env_name in dev stage prod; do
  want="$(grep -E '^\s+tag:' "$GITOPS_CLONE/envs/${env_name}/${APP_NAME}.yaml" | awk '{print $2}')"
  have="$(kube -n "delivery-${env_name}" get deploy "$APP_NAME" \
    -o jsonpath='{.spec.template.spec.containers[0].image}' 2>/dev/null || echo 'none')"
  if [ "${have##*:}" = "$want" ]; then
    record PASS "${env_name} runs the git-declared tag" "${want}"
  else
    record FAIL "${env_name} runs the git-declared tag" "git=${want} cluster=${have}"
  fi
done

info "self-heal"
REVERTED="$(jq -r '.reverted // false' "$AUDIT_DIR/selfheal.json" 2>/dev/null || echo false)"
[ "$REVERTED" = "true" ] && record PASS "kubectl drift was reverted by self-heal" \
  "$(jq -r '"in \(.revert_seconds)s"' "$AUDIT_DIR/selfheal.json" 2>/dev/null)" \
  || record FAIL "kubectl drift was reverted by self-heal" "$REVERTED"

info "access control"
RBAC_FAILURES="$(jq -r '.failures // 99' "$AUDIT_DIR/rbac/rbac-matrix.json" 2>/dev/null || echo 99)"
[ "$RBAC_FAILURES" = "0" ] && record PASS "RBAC matrix has no unexpected results" "failures=0" \
  || record FAIL "RBAC matrix has no unexpected results" "failures=${RBAC_FAILURES}"
RO_DENIED="$(jq -r '.kubeconfig.delete_pods_denied // false' "$AUDIT_DIR/rbac/rbac-matrix.json" 2>/dev/null || echo false)"
[ "$RO_DENIED" = "true" ] && record PASS "read-only kubeconfig cannot delete pods" "denied" \
  || record FAIL "read-only kubeconfig cannot delete pods" "$RO_DENIED"

info "notifications"
NOTIFICATIONS="$(jq -r '.count // 0' "$AUDIT_DIR/slack-events.json" 2>/dev/null || echo 0)"
[ "$NOTIFICATIONS" -ge 3 ] 2>/dev/null && record PASS "mock-slack received the pipeline notifications" "count=${NOTIFICATIONS}" \
  || record FAIL "mock-slack received the pipeline notifications" "count=${NOTIFICATIONS}"

ARGOCD_SYNC_NOTES="$(jq -r '[.events[] | select(.source == "webhook")] | length' "$AUDIT_DIR/slack-events.json" 2>/dev/null || echo 0)"
[ "$ARGOCD_SYNC_NOTES" -ge 1 ] 2>/dev/null && record PASS "Argo CD notifications controller delivered events" "webhook events=${ARGOCD_SYNC_NOTES}" \
  || record FAIL "Argo CD notifications controller delivered events" "webhook events=${ARGOCD_SYNC_NOTES}"

info "git history"
GITOPS_COMMITS="$(git -C "$GITOPS_CLONE" rev-list --count HEAD 2>/dev/null || echo 0)"
[ "$GITOPS_COMMITS" -ge 4 ] 2>/dev/null && record PASS "gitops repository has real history" "commits=${GITOPS_COMMITS}" \
  || record FAIL "gitops repository has real history" "commits=${GITOPS_COMMITS}"

rule
if [ "$FAIL" -eq 0 ]; then
  printf '  %sverification passed%s (%s checks)\n' "$C_GREEN" "$C_RESET" "$PASS"
  ok "verified"
  exit 0
fi
printf '  %sverification failed%s (%s passed, %s failed)\n' "$C_RED" "$C_RESET" "$PASS" "$FAIL"
printf '  failed: %s\n' "${FAILED_CHECKS[*]}"
exit 1
