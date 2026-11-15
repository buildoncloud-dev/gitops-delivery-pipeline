#!/usr/bin/env bash
# Production gate. Commits the prod image bump, then proves three things:
#   1. Argo CD does not apply it (no automated sync on the prod Application);
#   2. the running prod workload is unchanged;
#   3. a developer account cannot force it (RBAC denial from the real API server).
set -euo pipefail
source "$(dirname "${BASH_SOURCE[0]}")/lib.sh"

CAPTURE="70-prod-gate"
: > "$CAPTURE_DIR/${CAPTURE}.txt"
require_cluster
[ -f "$ARTIFACT_DIR/run.env" ] || die "no release recorded -- run 'make images' first"
# shellcheck disable=SC1091
. "$ARTIFACT_DIR/run.env"
APP="prod-${APP_NAME}"

info "prod: current state before the change"
ensure_gitops_clone
TAG_BEFORE="$(grep -E '^\s+tag:' "$GITOPS_CLONE/envs/prod/${APP_NAME}.yaml" | awk '{print $2}')"
LIVE_BEFORE="$(kube -n delivery-prod get deploy "$APP_NAME" \
  -o jsonpath='{.spec.template.spec.containers[0].image}' 2>/dev/null || echo 'not-deployed')"
log "git tag before       : ${TAG_BEFORE}"
log "live image before    : ${LIVE_BEFORE}"

info "commit the prod promotion (this is the request for approval)"
REVISION_BEFORE="$(git -C "$GITOPS_CLONE" rev-parse HEAD)"
bash "$PROJECT_ROOT/scripts/gitops-bump.sh" prod "$VERSION" | tee -a "$CAPTURE_DIR/${CAPTURE}.txt"
publish_gitops "feat(promote): ${APP_NAME} ${VERSION} to prod (requires approval)" \
  | tee -a "$CAPTURE_DIR/${CAPTURE}.txt"
REVISION_AFTER="$(git -C "$GITOPS_CLONE" rev-parse HEAD)"
if [ "$REVISION_BEFORE" = "$REVISION_AFTER" ]; then
  LIVE_TAG_NOW="$(kube -n delivery-prod get deploy "$APP_NAME" -o jsonpath='{.spec.template.spec.containers[0].image}' 2>/dev/null || echo none)"
  case "$LIVE_TAG_NOW" in
    *":${VERSION}")
      warn "prod already runs ${VERSION} and git has no newer change; nothing to gate"
      exit 0 ;;
  esac
fi
REVISION="$(git -C "$GITOPS_CLONE" rev-parse HEAD)"
record_change prod "$VERSION" "$REVISION" "promotion requested; awaiting manual approval"
ok "gitops revision ${REVISION:0:8} carries the prod change"

info "prove nothing happens automatically (force a refresh, then wait for the verdict)"
argocd_as admin app get "$APP" --refresh >/dev/null 2>&1 || true
GATE_DEADLINE=$(( $(now_epoch) + 180 ))
while :; do
  SYNC_STATE="$(app_json "$APP" | jq -r '.status.sync.status')"
  [ "$SYNC_STATE" = "OutOfSync" ] && break
  if [ "$(now_epoch)" -ge "$GATE_DEADLINE" ]; then
    break
  fi
  sleep 5
done
HEALTH_STATE="$(app_json "$APP" | jq -r '.status.health.status // "-"')"
AUTO_SYNC="$(app_json "$APP" | jq -r 'if .spec.syncPolicy.automated then "enabled" else "absent" end')"
LIVE_NOW="$(kube -n delivery-prod get deploy "$APP_NAME" \
  -o jsonpath='{.spec.template.spec.containers[0].image}' 2>/dev/null || echo 'not-deployed')"

printf 'application : %s\nsync        : %s\nhealth      : %s\nautomated   : %s\nlive image  : %s\n' \
  "$APP" "$SYNC_STATE" "$HEALTH_STATE" "$AUTO_SYNC" "$LIVE_NOW" \
  | tee -a "$CAPTURE_DIR/${CAPTURE}.txt" | sed 's/^/  /'

[ "$AUTO_SYNC" = "absent" ] || die "prod has an automated sync policy -- the gate is broken"
[ "$SYNC_STATE" = "OutOfSync" ] || die "expected prod to be OutOfSync after the commit, got ${SYNC_STATE}"
case "$LIVE_NOW" in
  *":${VERSION}"*) die "prod is already running ${VERSION} without approval -- the gate is broken" ;;
esac
ok "prod did not move: still ${LIVE_NOW}"

info "attempt the change as a developer (expected: denied)"
set +e
DENY_OUTPUT="$(argocd_as dev app sync "$APP" --prune --timeout 30 2>&1)"
DENY_RC=$?
set -e
printf '%s\n' "$DENY_OUTPUT" | tee -a "$CAPTURE_DIR/${CAPTURE}.txt" | sed 's/^/  /'

DENIED=false
if [ "$DENY_RC" -ne 0 ] && printf '%s' "$DENY_OUTPUT" | grep -qiE 'permission denied|forbidden'; then
  DENIED=true
fi
[ "$DENIED" = true ] || die "developer account was NOT denied on prod -- RBAC is broken"

mkdir -p "$AUDIT_DIR/rbac"
write_json "$AUDIT_DIR/rbac/prod-sync-denied.json" "$(jq -n \
  --arg app "$APP" --arg actor dev --arg revision "$REVISION" --arg version "$VERSION" \
  --arg output "$DENY_OUTPUT" --argjson rc "$DENY_RC" --arg at "$(now_iso)" \
  '{kind:"rbac-denial", action:"applications/sync", application:$app, actor:$actor,
    attempted_version:$version, gitops_revision:$revision, exit_code:$rc,
    result:"denied", api_message:$output, recorded_at:$at}')"
ok "RBAC denied the developer sync attempt"

slack_notify approval "🔒 prod ${APP_NAME} ${VERSION} is blocked pending approval (dev sync denied at ${REVISION:0:8})"
ok "prod gate demonstrated: change committed, nothing applied, developer denied"
