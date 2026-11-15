#!/usr/bin/env bash
# Fixtures for the version derivation. Each case builds a throwaway repository
# in artifacts/work (no network, no cleanup needed beyond reuse of the path) and
# asserts what the shared script returns.
set -euo pipefail
ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
SEMVER="$ROOT/scripts/next-version.sh"
WORK="${ARTIFACT_DIR:-$ROOT/artifacts}/work/semver-fixtures"
mkdir -p "$WORK"
PASS=0
FAIL=0

fresh_repo() { # fresh_repo <name>
  local dir="$WORK/$1"
  mkdir -p "$dir"
  git -C "$dir" init --quiet --initial-branch=main 2>/dev/null || git -C "$dir" init --quiet
  git -C "$dir" config user.name "fixture"
  git -C "$dir" config user.email "fixture@example.invalid"
  printf '%s' "$dir"
}

commit() { # commit <dir> <message>
  local dir="$1" msg="$2"
  printf '%s\n' "$msg" > "$dir/README.md"
  git -C "$dir" add README.md
  git -C "$dir" commit -q -m "$msg"
}

expect() { # expect <description> <expected> <actual>
  if [ "$2" = "$3" ]; then
    PASS=$((PASS + 1))
    printf '  ok   %-52s %s\n' "$1" "$3"
  else
    FAIL=$((FAIL + 1))
    printf '  FAIL %-52s expected %s, got %s\n' "$1" "$2" "$3"
  fi
}

printf 'semver fixtures\n'

repo="$(fresh_repo first-release)"
commit "$repo" "feat: initial pipeline"
version="$(NEXT_VERSION_REPO="$repo" bash "$SEMVER")"
expect "no tags + feat -> first release" "0.1.0" "$version"

repo="$(fresh_repo patch-bump)"
commit "$repo" "feat: initial pipeline"
git -C "$repo" tag -a v1.2.3 -m "1.2.3"
commit "$repo" "fix(api): correct readiness path"
version="$(NEXT_VERSION_REPO="$repo" bash "$SEMVER")"
expect "tag 1.2.3 + fix -> patch" "1.2.4" "$version"

repo="$(fresh_repo minor-bump)"
commit "$repo" "feat: initial pipeline"
git -C "$repo" tag -a v1.2.3 -m "1.2.3"
commit "$repo" "feat: add metrics endpoint"
version="$(NEXT_VERSION_REPO="$repo" bash "$SEMVER")"
expect "tag 1.2.3 + feat -> minor" "1.3.0" "$version"

repo="$(fresh_repo breaking-bump)"
commit "$repo" "feat: initial pipeline"
git -C "$repo" tag -a v1.2.3 -m "1.2.3"
commit "$repo" "feat(api)!: remove the v1 endpoint"
version="$(NEXT_VERSION_REPO="$repo" bash "$SEMVER")"
expect "tag 1.2.3 + breaking -> major" "2.0.0" "$version"

repo="$(fresh_repo no-release)"
commit "$repo" "feat: initial pipeline"
git -C "$repo" tag -a v1.2.3 -m "1.2.3"
commit "$repo" "chore: refresh readme"
version="$(NEXT_VERSION_REPO="$repo" bash "$SEMVER")"
expect "tag 1.2.3 + chore only -> unchanged" "1.2.3" "$version"

repo="$(fresh_repo forced-bump)"
commit "$repo" "feat: initial pipeline"
git -C "$repo" tag -a v1.2.3 -m "1.2.3"
version="$(NEXT_VERSION_REPO="$repo" bash "$SEMVER" --bump minor)"
expect "forced minor from 1.2.3" "1.3.0" "$version"
version="$(NEXT_VERSION_REPO="$repo" bash "$SEMVER" --bump patch)"
expect "forced patch from 1.2.3" "1.2.4" "$version"

printf 'semver fixtures: %s passed, %s failed\n' "$PASS" "$FAIL"
[ "$FAIL" -eq 0 ]
