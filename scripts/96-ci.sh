#!/usr/bin/env bash
# Local CI. Deliberately mirrors .github/workflows/pr-build.yml so that a green
# run here means something on a push. Everything that can be checked without a
# cluster is checked here.
set -euo pipefail
source "$(dirname "${BASH_SOURCE[0]}")/lib.sh"

CAPTURE="96-ci"
: > "$CAPTURE_DIR/${CAPTURE}.txt"
FAILED=0

step() { printf '\n%s==>%s %s\n' "$C_CYAN" "$C_RESET" "$*"; }
pass() { printf '%s  ok%s %s\n' "$C_GREEN" "$C_RESET" "$*"; }
fail() { printf '%sfail%s %s\n' "$C_RED" "$C_RESET" "$*" >&2; FAILED=$((FAILED + 1)); }

step "bash syntax"
for f in "$PROJECT_ROOT"/scripts/*.sh; do
  if bash -n "$f" 2>/dev/null; then :; else fail "bash -n $(basename "$f")"; fi
done
sh -n "$PROJECT_ROOT/infra/git-server/entrypoint.sh" || fail "sh -n infra/git-server/entrypoint.sh"
[ "$FAILED" -eq 0 ] && pass "all scripts parse"

step "python syntax"
python - "$PROJECT_ROOT/infra/mock-slack/server.py" <<'PY' || fail "mock-slack server.py does not compile"
import sys
path = sys.argv[1]
with open(path, encoding="utf-8") as fh:
    compile(fh.read(), path, "exec")
PY
pass "mock-slack server.py compiles"

step "go vet and go test"
if command -v go >/dev/null 2>&1; then
  ( cd "$PROJECT_ROOT/app" && go vet ./... && go test ./... ) 2>&1 | tee -a "$CAPTURE_DIR/${CAPTURE}.txt" | tail -5
  pass "go vet + go test"
else
  fail "go toolchain not installed"
fi

step "unit tests for the release logic"
bash "$PROJECT_ROOT/tests/test-commit-lint.sh" 2>&1 | tail -6 || fail "commit-lint fixtures"
bash "$PROJECT_ROOT/tests/test-semver.sh" 2>&1 | tail -10 || fail "semver fixtures"
pass "release logic fixtures"

step "helm lint and render"
helm lint "$PROJECT_ROOT/gitops/charts/delivery-app" 2>&1 | tail -3 | tee -a "$CAPTURE_DIR/${CAPTURE}.txt"
mkdir -p "$ARTIFACT_DIR/rendered"
for env_name in $ENVS; do
  helm template "${env_name}-${APP_NAME}" "$PROJECT_ROOT/gitops/charts/delivery-app" \
    -f "$PROJECT_ROOT/gitops/envs/${env_name}/${APP_NAME}.yaml" \
    > "$ARTIFACT_DIR/rendered/${env_name}.yaml"
done
pass "chart renders for every environment"

step "kubeconform"
if command -v kubeconform >/dev/null 2>&1; then
  kubeconform -strict -ignore-missing-schemas -summary \
    "$ARTIFACT_DIR/rendered"/*.yaml 2>&1 | tail -3 | tee -a "$CAPTURE_DIR/${CAPTURE}.txt" \
    || fail "rendered manifests are not valid"
  kubeconform -strict -ignore-missing-schemas -summary \
    "$PROJECT_ROOT"/infra/*.yaml "$PROJECT_ROOT"/gitops/bootstrap/*.yaml \
    "$PROJECT_ROOT/gitops/root-app.yaml" 2>&1 | tail -2 | tee -a "$CAPTURE_DIR/${CAPTURE}.txt" \
    || fail "repository manifests are not valid"
  pass "manifests validate"
else
  fail "kubeconform not installed"
fi

step "yamllint"
if command -v yamllint >/dev/null 2>&1; then
  if ( cd "$PROJECT_ROOT" && yamllint -c .yamllint . ) > "$ARTIFACT_DIR/yamllint.txt" 2>&1; then
    pass "yaml style"
  else
    tail -20 "$ARTIFACT_DIR/yamllint.txt" >&2
    fail "yaml style (see artifacts/yamllint.txt)"
  fi
else
  fail "yamllint not installed"
fi

step "guardrail invariants in the manifests"
if grep -q 'automated:' "$PROJECT_ROOT/gitops/bootstrap/appset-prod.yaml"; then
  fail "prod ApplicationSet contains an automated sync policy"
else
  pass "prod ApplicationSet has no automated sync policy"
fi
if grep -q 'manualSync: true' "$PROJECT_ROOT/gitops/bootstrap/project-prod.yaml"; then
  pass "prod project permits manual sync during the deny window"
else
  fail "prod project deny window would block even an approved manual sync"
fi
if grep -Eq '^\s*-\s*secrets\s*$' "$PROJECT_ROOT/infra/readonly-rbac.yaml"; then
  fail "read-only ClusterRole grants Secrets access"
else
  pass "read-only ClusterRole does not grant Secrets access"
fi

rule
if [ "$FAILED" -eq 0 ]; then
  printf '  %sci passed%s\n' "$C_GREEN" "$C_RESET"
  exit 0
fi
printf '  %sci failed%s: %s check(s) did not pass\n' "$C_RED" "$C_RESET" "$FAILED"
exit 1
