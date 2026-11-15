#!/usr/bin/env bash
# The whole story, in order, on one command. Each phase is a script that can be
# run on its own; this file only sequences them and prints the trail.
#
#   commit -> build -> tag -> deploy dev -> promote stage -> prod blocked
#   -> approval -> prod deployed -> drift reverted -> access control -> audit
set -euo pipefail
source "$(dirname "${BASH_SOURCE[0]}")/lib.sh"

banner() {
  printf '\n%s%s%s\n' "$C_CYAN" "$(printf '#%.0s' $(seq 1 78))" "$C_RESET"
  printf '%s# %s%s\n' "$C_CYAN" "$*" "$C_RESET"
  printf '%s%s%s\n' "$C_CYAN" "$(printf '#%.0s' $(seq 1 78))" "$C_RESET"
}

run_step() { # run_step <script> <title>
  banner "$2"
  bash "$PROJECT_ROOT/scripts/$1"
}

START_EPOCH="$(now_epoch)"

run_step 00-preflight.sh    "1/12 preflight"
run_step 10-cluster.sh      "2/12 cluster and local registry"
run_step 15-infra.sh        "3/12 git server, mock slack, gitops repository"
run_step 20-argocd.sh       "4/12 Argo CD installation and RBAC accounts"
run_step 30-images.sh       "5/12 commit -> build -> semantic tag -> registry"
run_step 40-bootstrap.sh    "6/12 app of apps (dev+stage sync, prod held)"
run_step 75-approve-prod.sh "7/12 initial production approval (baseline)"

banner "8/12 a new change enters the pipeline (patch bump)"
BUMP=patch bash "$PROJECT_ROOT/scripts/30-images.sh"

run_step 50-deploy-dev.sh   "9/12 deploy to dev by commit"
run_step 60-promote-stage.sh "10/12 promote the same artifact to stage"

banner "11/12 production is blocked until approval"
bash "$PROJECT_ROOT/scripts/70-prod-gate.sh"
bash "$PROJECT_ROOT/scripts/75-approve-prod.sh"

banner "12/12 guardrails and audit"
bash "$PROJECT_ROOT/scripts/80-test-selfheal.sh"
bash "$PROJECT_ROOT/scripts/82-test-rbac.sh"
bash "$PROJECT_ROOT/scripts/90-audit.sh"
bash "$PROJECT_ROOT/scripts/95-verify.sh"

ELAPSED=$(( $(now_epoch) - START_EPOCH ))
banner "demo complete in ${ELAPSED}s"
printf '  audit trail : %s\n' "$AUDIT_DIR/trail.md"
printf '  events      : %s\n' "$AUDIT_DIR/trail.jsonl"
printf '  evidence    : %s\n' "$CAPTURE_DIR"
printf '  notifications: http://localhost:%s (port-forward mock-slack) or %s\n' "$SLACK_PORT" "$AUDIT_DIR/slack-events.json"
printf '  argocd      : http://localhost:%s\n' "$ARGOCD_PORT"
