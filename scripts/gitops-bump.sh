#!/usr/bin/env bash
# Updates the image tag for one environment inside the GitOps working clone.
# This is the only file mutation the automation is allowed to make: a single
# image tag in a single values file.
#
#   gitops-bump.sh <dev|stage|prod> <version>
set -euo pipefail
source "$(dirname "${BASH_SOURCE[0]}")/lib.sh"

env_name="${1:?usage: gitops-bump.sh <env> <version>}"
version="${2:?usage: gitops-bump.sh <env> <version>}"

case " $ENVS " in
  *" $env_name "*) ;;
  *) die "unknown environment '${env_name}' (expected one of: ${ENVS})" ;;
esac

file="$GITOPS_CLONE/envs/${env_name}/${APP_NAME}.yaml"
[ -f "$file" ] || die "values file not found: ${file#"$GITOPS_CLONE"/}"

python - "$file" "$version" <<'PY'
import re
import sys

path, version = sys.argv[1], sys.argv[2]
with open(path, encoding="utf-8", newline="") as fh:
    text = fh.read()

# Exactly one tag line per values file; matching more than one means the file
# shape changed and the automation must not guess.
pattern = re.compile(r"(?m)^(\s*tag:\s*)(\S+)(\s*)$")
matches = pattern.findall(text)
if len(matches) != 1:
    sys.exit(f"expected exactly one 'tag:' line in {path}, found {len(matches)}")

new_text = pattern.sub(lambda m: f"{m.group(1)}{version}{m.group(3)}", text)
if new_text == text:
    print(f"unchanged: {path} already at {version}")
    sys.exit(0)

with open(path, "w", encoding="utf-8", newline="") as fh:
    fh.write(new_text)
print(f"updated: {path} -> {version}")
PY

git -C "$GITOPS_CLONE" --no-pager diff --stat
