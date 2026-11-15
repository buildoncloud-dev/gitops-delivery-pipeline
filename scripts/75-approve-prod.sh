#!/usr/bin/env bash
# The approval itself. A human (the sre account) triggers the sync; the
# resulting revision, actor and time are written to the audit trail.
set -euo pipefail
source "$(dirname "${BASH_SOURCE[0]}")/lib.sh"

CAPTURE="75-approve-prod"
: > "$CAPTURE_DIR/${CAPTURE}.txt"
require_cluster
APP="prod-${APP_NAME}"
ACTOR="${APPROVER:-sre}"
REASON="${REASON:-manual production sync approved via argocd CLI}"

ensure_gitops_clone
REVISION="$(git -C "$GITOPS_CLONE" rev-parse HEAD)"
TAG="$(grep -E '^\s+tag:' "$GITOPS_CLONE/envs/prod/${APP_NAME}.yaml" | awk '{print $2}')"

info "approval: ${ACTOR} syncs ${APP} to ${TAG} (${REVISION:0:8})"
argocd_as "$ACTOR" app sync "$APP" --prune --yes --timeout 600 2>&1 \
  | tee -a "$CAPTURE_DIR/${CAPTURE}.txt" | tail -8

wait_app_revision "$APP" "$REVISION" 600 || die "prod did not reach revision ${REVISION:0:8}"
ok "prod ${APP} Synced/Healthy at ${REVISION:0:8}"

POD="$(kube -n delivery-prod get pod -l "app.kubernetes.io/name=${APP_NAME}" \
  -o jsonpath='{.items[0].metadata.name}')"
LIVE_VERSION="$(kube -n delivery-prod exec "$POD" -- wget -qO- http://127.0.0.1:8080/version)"
printf '%s\n' "$LIVE_VERSION" | tee -a "$CAPTURE_DIR/${CAPTURE}.txt" | sed 's/^/  /'

record_approval prod "$TAG" "$REVISION" "$ACTOR" "$REASON"
write_json "$AUDIT_DIR/deploy-prod.json" "$(jq -n \
  --arg env prod --arg app "$APP" --arg version "$TAG" --arg revision "$REVISION" \
  --arg actor "$ACTOR" --arg pod "$POD" --argjson live "$LIVE_VERSION" --arg at "$(now_iso)" \
  '{environment:$env, application:$app, version:$version, gitops_revision:$revision,
    approved_by:$actor, pod:$pod, live_version:$live, observed_at:$at}')"
printf '%s\n' "$(jq -c . "$AUDIT_DIR/deploy-prod.json")" >> "$AUDIT_DIR/changes.jsonl"

slack_notify approval "✅ ${ACTOR} approved prod ${APP_NAME} ${TAG} (${REVISION:0:8})"
ok "prod is running ${TAG}, approved by ${ACTOR}"
