#!/usr/bin/env bash
# Promote the release that is already running in dev to stage. Same mechanism as
# dev: a commit. No kubectl, no image retag of a running deployment.
set -euo pipefail
source "$(dirname "${BASH_SOURCE[0]}")/lib.sh"

CAPTURE="60-promote-stage"
: > "$CAPTURE_DIR/${CAPTURE}.txt"
require_cluster
[ -f "$ARTIFACT_DIR/run.env" ] || die "no release recorded -- run 'make images' first"
# shellcheck disable=SC1091
. "$ARTIFACT_DIR/run.env"
APP="stage-${APP_NAME}"

info "stage: promote ${VERSION} (previously verified in dev)"
ensure_gitops_clone
REVISION_BEFORE="$(git -C "$GITOPS_CLONE" rev-parse HEAD)"
bash "$PROJECT_ROOT/scripts/gitops-bump.sh" stage "$VERSION" | tee -a "$CAPTURE_DIR/${CAPTURE}.txt"
publish_gitops "feat(promote): ${APP_NAME} ${VERSION} to stage" | tee -a "$CAPTURE_DIR/${CAPTURE}.txt"
REVISION="$(git -C "$GITOPS_CLONE" rev-parse HEAD)"
ok "gitops revision ${REVISION:0:8}"

record_change stage "$VERSION" "$REVISION" "promoted from dev"
slack_notify pipeline "stage: promoting ${APP_NAME} ${VERSION} (${REVISION:0:8})"

info "waiting for Argo CD to reconcile stage"
if [ "$REVISION_BEFORE" != "$REVISION" ]; then
  wait_app_revision "$APP" "$REVISION" 420 || die "stage did not reach revision ${REVISION:0:8}"
  ok "stage ${APP} Synced/Healthy at ${REVISION:0:8}"
else
  # Re-running against an unchanged values file must still be a no-op, not a
  # timeout: there is no new revision for the Application to move to.
  log "no gitops change was needed (already at ${VERSION}); refreshing the Application"
  argocd_as admin app get "$APP" --refresh >/dev/null 2>&1 || true
  wait_app_synced "$APP" 300 || die "stage is not Synced/Healthy"
  ok "stage ${APP} already serves ${VERSION}"
fi

POD="$(kube -n delivery-stage get pod -l "app.kubernetes.io/name=${APP_NAME}" \
  -o jsonpath='{.items[0].metadata.name}')"
LIVE_VERSION="$(kube -n delivery-stage exec "$POD" -- wget -qO- http://127.0.0.1:8080/version)"
printf '%s\n' "$LIVE_VERSION" | tee -a "$CAPTURE_DIR/${CAPTURE}.txt" | sed 's/^/  /'
LIVE_TAG="$(printf '%s' "$LIVE_VERSION" | jq -r '.version // empty')"
[ "$LIVE_TAG" = "$VERSION" ] || die "stage serves ${LIVE_TAG}, expected ${VERSION}"

write_json "$AUDIT_DIR/deploy-stage.json" "$(jq -n \
  --arg env stage --arg app "$APP" --arg version "$VERSION" \
  --arg revision "$REVISION" --arg image "$IMAGE" --arg pod "$POD" \
  --argjson live "$LIVE_VERSION" --arg at "$(now_iso)" \
  '{environment:$env, application:$app, version:$version, image:$image,
    gitops_revision:$revision, pod:$pod, live_version:$live, observed_at:$at}')"
printf '%s\n' "$(jq -c . "$AUDIT_DIR/deploy-stage.json")" >> "$AUDIT_DIR/changes.jsonl"

ok "stage is running ${VERSION}"
