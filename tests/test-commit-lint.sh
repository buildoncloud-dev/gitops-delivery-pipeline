#!/usr/bin/env bash
# Fixtures for the commit message rule. The rule is the thing CI enforces on
# every PR, so it is tested rather than trusted.
set -euo pipefail
ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
LINT="$ROOT/scripts/lint-commit-message.sh"
PASS=0
FAIL=0

ok_case() {
  if bash "$LINT" "$1" >/dev/null 2>&1; then
    PASS=$((PASS + 1))
  else
    printf 'expected VALID but was rejected: %s\n' "$1"
    FAIL=$((FAIL + 1))
  fi
}

bad_case() {
  if bash "$LINT" "$1" >/dev/null 2>&1; then
    printf 'expected INVALID but was accepted: %s\n' "$1"
    FAIL=$((FAIL + 1))
  else
    PASS=$((PASS + 1))
  fi
}

ok_case "feat: add version endpoint"
ok_case "fix(api): handle empty body"
ok_case "feat(pipeline)!: drop legacy trigger"
ok_case "chore(gitops): seed delivery pipeline configuration"
ok_case "docs: explain the prod gate"
ok_case "revert: revert the image bump"
ok_case "Merge branch 'main' into fix/something"

bad_case "Add version endpoint"
bad_case "feat add version endpoint"
bad_case "feature: unsupported type"
bad_case "feat: "
bad_case "FEAT: shouting"
bad_case "feat(Scope): uppercase scope"
bad_case "fix: trailing whitespace inside the subject $(printf 'x%.0s' $(seq 1 90))"

printf 'commit-lint fixtures: %s passed, %s failed\n' "$PASS" "$FAIL"
[ "$FAIL" -eq 0 ]
