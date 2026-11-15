#!/usr/bin/env bash
# Derives the next semantic version from conventional commits.
#
# Used by CI (release.yml) and by the local demo, so the tag a human sees is
# produced by the same rules in both places.
#
#   next-version.sh                 derive from commits since the last vX.Y.Z tag
#   next-version.sh --bump patch    force a bump from the last tag
#   next-version.sh --current       print the latest tag only
set -euo pipefail

BUMP=""
MODE="next"
while [ $# -gt 0 ]; do
  case "$1" in
    --bump) BUMP="${2:?--bump needs major|minor|patch}"; shift 2 ;;
    --current) MODE="current"; shift ;;
    -h|--help) sed -n '2,12p' "$0"; exit 0 ;;
    *) echo "unknown argument: $1" >&2; exit 2 ;;
  esac
done

# NEXT_VERSION_REPO exists so the fixtures can run this script against a
# throwaway repository instead of the project's own history.
REPO_ROOT="${NEXT_VERSION_REPO:-$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)}"

if ! git -C "$REPO_ROOT" rev-parse --git-dir >/dev/null 2>&1; then
  # No history to inspect (for example an exported tarball): a predictable
  # development version beats an empty string.
  echo "0.1.0-dev"
  exit 0
fi

latest_tag="$(git -C "$REPO_ROOT" tag --list 'v[0-9]*' --sort=-v:refname | head -1 || true)"

bump_component() { # bump_component <base> <major|minor|patch>
  local base="$1" kind="$2"
  local major minor patch
  IFS='.' read -r major minor patch <<< "$base"
  case "$kind" in
    major) major=$((major + 1)); minor=0; patch=0 ;;
    minor) minor=$((minor + 1)); patch=0 ;;
    patch) patch=$((patch + 1)) ;;
    *) echo "unknown bump kind: $kind" >&2; exit 2 ;;
  esac
  printf '%s.%s.%s' "$major" "$minor" "$patch"
}

if [ "$MODE" = "current" ]; then
  printf '%s\n' "${latest_tag:-v0.0.0}"
  exit 0
fi

base="0.0.0"
[ -n "$latest_tag" ] && base="${latest_tag#v}"

if [ -n "$BUMP" ]; then
  bump_component "$base" "$BUMP"
  exit 0
fi

if [ -n "$latest_tag" ]; then
  range="${latest_tag}..HEAD"
else
  range="HEAD"
fi

log_output="$(git -C "$REPO_ROOT" log --format='%B' "$range" 2>/dev/null || true)"

kind=""
if printf '%s' "$log_output" | grep -qE 'BREAKING[ -]CHANGE|^[a-zA-Z]+(\([^)]*\))?!:'; then
  kind="major"
elif printf '%s' "$log_output" | grep -qE '^feat(\([^)]*\))?!?:'; then
  kind="minor"
elif printf '%s' "$log_output" | grep -qE '^(fix|perf|refactor)(\([^)]*\))?:'; then
  kind="patch"
fi

if [ -z "$kind" ]; then
  if [ -z "$latest_tag" ]; then
    # Nothing recognisable in history yet: start at the first useful version.
    printf '0.1.0\n'
  else
    # No releasable commits since the tag: the current version stays current.
    printf '%s\n' "$base"
  fi
  exit 0
fi

bump_component "$base" "$kind"
