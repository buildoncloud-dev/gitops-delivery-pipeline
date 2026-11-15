#!/usr/bin/env bash
# Deploy to dev by changing git, not the cluster. The only thing this script
# writes is an image tag in the GitOps repository; everything after that is
# Argo CD reacting to a commit.
set -euo pipefail
source "$(dirname "${BASH_SOURCE[0]}")/lib.sh"

CAPTURE="50-deploy-dev"
: > "$CAPTURE_DIR/${CAPTURE}.txt"
require_cluster
[ -f "$ARTIFACT_DIR/run.env" ] || die "no release recorded -- run 'make images' first"
# shellcheck disable=SC1091
. "$ARTIFACT_DIR/run.env"
APP="dev-${APP_NAME}"

info "dev: point the GitOps repository at ${VERSION}"
ensure_gitops_clone
REVISION_BEFORE="$(git -C "$GITOPS_CLONE" rev-parse HEAD)"
bash "$PROJECT_ROOT/scripts/gitops-bump.sh" dev "$VERSION" | tee -a "$CAPTURE_DIR/${CAPTURE}.txt"
publish_gitops "feat(deploy): ${APP_NAME} ${VERSION} to dev" | tee -a "$CAPTURE_DIR/${CAPTURE}.txt"
REVISION="$(git -C "$GITOPS_CLONE" rev-parse HEAD)"
ok "gitops revision ${REVISION:0:8}"

record_change dev "$VERSION" "$REVISION" "image tag bump committed and pushed"
slack_notify pipeline "dev: ${APP_NAME} ${VERSION} committed to gitops (${REVISION:0:8})"

info "waiting for Argo CD to reconcile dev"
if [ "$REVISION_BEFORE" != "$REVISION" ]; then
  wait_app_revision "$APP" "$REVISION" 420 || die "dev did not reach revision ${REVISION:0:8}"
  ok "dev ${APP} Synced/Healthy at ${REVISION:0:8}"
else
  # Re-running against an unchanged values file must still be a no-op, not a
  # timeout: there is no new revision for the Application to move to.
  log "no gitops change was needed (already at ${VERSION}); refreshing the Application"
  argocd_as admin app get "$APP" --refresh >/dev/null 2>&1 || true
  wait_app_synced "$APP" 300 || die "dev is not Synced/Healthy"
  ok "dev ${APP} already serves ${VERSION}"
fi

POD="$(kube -n delivery-dev get pod -l "app.kubernetes.io/name=${APP_NAME}" \
  -o jsonpath='{.items[0].metadata.name}')"
LIVE_VERSION="$(kube -n delivery-dev exec "$POD" -- wget -qO- http://127.0.0.1:8080/version)"
printf '%s\n' "$LIVE_VERSION" | tee -a "$CAPTURE_DIR/${CAPTURE}.txt" | sed 's/^/  /'
LIVE_TAG="$(printf '%s' "$LIVE_VERSION" | jq -r '.version // empty')"
[ "$LIVE_TAG" = "$VERSION" ] || die "dev serves ${LIVE_TAG}, expected ${VERSION}"

write_json "$AUDIT_DIR/deploy-dev.json" "$(jq -n \
  --arg env dev --arg app "$APP" --arg version "$VERSION" \
  --arg revision "$REVISION" --arg image "$IMAGE" --arg pod "$POD" \
  --argjson live "$LIVE_VERSION" --arg at "$(now_iso)" \
  '{environment:$env, application:$app, version:$version, image:$image,
    gitops_revision:$revision, pod:$pod, live_version:$live, observed_at:$at}')"

printf '%s\n' "$(jq -c . "$AUDIT_DIR/deploy-dev.json")" >> "$AUDIT_DIR/changes.jsonl"

ok "dev is running ${VERSION}"
