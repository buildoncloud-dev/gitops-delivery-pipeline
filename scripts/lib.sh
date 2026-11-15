#!/usr/bin/env bash
# Shared helpers. Source this file, never execute it.
#
# Conventions used throughout the repository:
#   * Every externally visible command is captured twice: a stable filename that
#     the README quotes, and a timestamped filename that keeps history. Evidence
#     that the next run overwrites is not evidence.
#   * Machine-readable results go to artifacts/ (JSON), human evidence goes to
#     reports/ (text). Both are gitignored; the pipeline regenerates them.
#   * Failures are never swallowed: callers get the real exit status.
#
# This library intentionally contains no destructive filesystem operations. The
# only state it resets is git working state (fetch + hard reset), which cannot
# touch anything outside the clone it is pointed at.

set -euo pipefail

# Note on Git Bash: it rewrites arguments that look like POSIX paths, which is
# required for git.exe but corrupts values such as jq expressions containing
# '/'. Disabling the conversion globally breaks git, so the affected expressions
# are written without bare slashes (jq join(":") instead of "a/b"). Keep that in
# mind when editing this file.

PROJECT_ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
export PROJECT_ROOT

ARTIFACT_DIR="${ARTIFACT_DIR:-$PROJECT_ROOT/artifacts}"
CAPTURE_DIR="${CAPTURE_DIR:-$PROJECT_ROOT/reports}"
AUDIT_DIR="$ARTIFACT_DIR/audit"
export ARTIFACT_DIR CAPTURE_DIR AUDIT_DIR
mkdir -p "$ARTIFACT_DIR" "$CAPTURE_DIR" "$AUDIT_DIR" "$ARTIFACT_DIR/work" "$ARTIFACT_DIR/tokens"

# Ports chosen by preflight are persisted so every later script agrees with the
# choice instead of silently falling back to a default that is already taken.
if [ -f "$ARTIFACT_DIR/ports.env" ]; then
  # shellcheck disable=SC1091
  . "$ARTIFACT_DIR/ports.env"
fi

# Tools installed per-user on this workstation are not always on PATH.
for extra in "$HOME/go/bin" "$HOME/bin"; do
  [ -d "$extra" ] || continue
  case ":$PATH:" in
    *":$extra:"*) ;;
    *) PATH="$extra:$PATH" ;;
  esac
done
export PATH

STAMP="$(date -u +%Y%m%dT%H%M%SZ)"
export STAMP

# --- identities -----------------------------------------------------------------
export CLUSTER_NAME="${CLUSTER_NAME:-gitops-delivery}"
export KUBE_CONTEXT="${KUBE_CONTEXT:-kind-${CLUSTER_NAME}}"
export REGISTRY_NAME="${REGISTRY_NAME:-gitops-registry}"
export REGISTRY_PORT="${REGISTRY_PORT:-5051}"
export REGISTRY_PREFIX="${REGISTRY_PREFIX:-localhost:${REGISTRY_PORT}}"
export IMAGE_GROUP="${IMAGE_GROUP:-gitops-demo}"
export APP_NAME="${APP_NAME:-delivery-app}"
export IMAGE_REPOSITORY="${IMAGE_REPOSITORY:-${REGISTRY_PREFIX}/${IMAGE_GROUP}/${APP_NAME}}"
export GITOPS_SYSTEM_NS="${GITOPS_SYSTEM_NS:-gitops-system}"
export ARGOCD_NS="${ARGOCD_NS:-argocd}"
export ARGOCD_CHART_VERSION="${ARGOCD_CHART_VERSION:-10.18.0}"
export ARGOCD_PORT="${ARGOCD_PORT:-8080}"
export SLACK_PORT="${SLACK_PORT:-8081}"
export GIT_SERVER_PORT="${GIT_SERVER_PORT:-9418}"
export GIT_SERVER_HOST="${GIT_SERVER_HOST:-git-server.${GITOPS_SYSTEM_NS}.svc.cluster.local}"
export GITOPS_BARE_REPO="${GITOPS_BARE_REPO:-$ARTIFACT_DIR/git-server/gitops.git}"
export GITOPS_URL="${GITOPS_URL:-git://${GIT_SERVER_HOST}:${GIT_SERVER_PORT}/gitops.git}"
export GITOPS_CLONE="${GITOPS_CLONE:-$ARTIFACT_DIR/work/gitops-clone}"
export ENVS="${ENVS:-dev stage prod}"
export KIND_NODE_IMAGE="${KIND_NODE_IMAGE:-kindest/node:v1.31.4}"
export GIT_AUTHOR_NAME="${GIT_AUTHOR_NAME:-gitops-automation}"
export GIT_AUTHOR_EMAIL="${GIT_AUTHOR_EMAIL:-automation@example.invalid}"
export ROBOT_ACCOUNT="${ROBOT_ACCOUNT:-sre}"

# --- output ---------------------------------------------------------------------
if [ -t 1 ]; then
  C_RESET=$'\033[0m'; C_DIM=$'\033[2m'; C_RED=$'\033[31m'
  C_GREEN=$'\033[32m'; C_YELLOW=$'\033[33m'; C_CYAN=$'\033[36m'
else
  C_RESET=''; C_DIM=''; C_RED=''; C_GREEN=''; C_YELLOW=''; C_CYAN=''
fi

info() { printf '%s==>%s %s\n' "$C_CYAN" "$C_RESET" "$*"; }
log()  { printf '%s    %s%s\n' "$C_DIM" "$*" "$C_RESET"; }
ok()   { printf '%s  ok%s %s\n' "$C_GREEN" "$C_RESET" "$*"; }
warn() { printf '%swarn%s %s\n' "$C_YELLOW" "$C_RESET" "$*" >&2; }
die()  { printf '%sfail%s %s\n' "$C_RED" "$C_RESET" "$*" >&2; exit 1; }
rule() { printf '%s%s%s\n' "$C_DIM" "$(printf '%.0s-' $(seq 1 78))" "$C_RESET"; }

require_cmd() {
  local missing=() c
  for c in "$@"; do
    command -v "$c" >/dev/null 2>&1 || missing+=("$c")
  done
  [ "${#missing[@]}" -eq 0 ] || die "missing required tool(s): ${missing[*]}"
}

# Native Windows binaries want Windows paths; git and bash want POSIX paths.
winpath() { cygpath -w "$1"; }

# --- capture ----------------------------------------------------------------------
run_capture() { # run_capture <stable-name> <cmd...>
  local name="$1"; shift
  local stable="$CAPTURE_DIR/${name%.txt}.txt"
  local dated="$CAPTURE_DIR/${name%.txt}-${STAMP}.txt"
  local rc=0
  mkdir -p "$CAPTURE_DIR"
  {
    printf '\n$ %s\n' "$*"
    set +e
    "$@" 2>&1
    rc=$?
    set -e
    printf '[exit %s]\n' "$rc"
  } | tee "$dated"
  cat "$dated" >> "$stable"
  return "$rc"
}

capture_note() { # capture_note <stable-name> <text>
  printf '%s\n' "$2" >> "$CAPTURE_DIR/${1%.txt}.txt"
}

# --- json -------------------------------------------------------------------------
write_json() { mkdir -p "$(dirname "$1")"; printf '%s\n' "$2" | jq . > "$1"; }
now_iso() { date -u +%Y-%m-%dT%H:%M:%SZ; }
now_epoch() { date +%s; }
# Self-heal can complete inside one second, so the evidence keeps milliseconds.
now_ms() { python -c 'import time; print(int(time.time() * 1000))'; }
now_iso_ms() { python -c 'import datetime; print(datetime.datetime.now(datetime.timezone.utc)
  .isoformat(timespec="milliseconds").replace("+00:00", "Z"))'; }

# --- kubernetes -------------------------------------------------------------------
kube() { kubectl --context "$KUBE_CONTEXT" "$@"; }

cluster_exists() { kind get clusters 2>/dev/null | grep -qx "$CLUSTER_NAME"; }

require_cluster() {
  cluster_exists || die "cluster ${CLUSTER_NAME} does not exist -- run 'make cluster'"
  # A freshly created kind cluster can answer a few seconds before the API
  # server settles, so retry. Note: this probes with a resources query, not
  # 'get --raw=/readyz' -- Git Bash rewrites a leading-slash argument into a
  # Windows path, which turns the request into a 404.
  wait_for 60 "the ${CLUSTER_NAME} API server to answer" \
    kube get nodes --request-timeout=5s || die "cluster ${CLUSTER_NAME} is not reachable"
}

wait_for() { # wait_for <timeout-s> <description> <command...>
  local timeout="$1" desc="$2"; shift 2
  local deadline=$(( $(now_epoch) + timeout ))
  while :; do
    "$@" >/dev/null 2>&1 && return 0
    if [ "$(now_epoch)" -ge "$deadline" ]; then
      warn "timed out waiting for ${desc}"
      return 1
    fi
    sleep 2
  done
}

# --- argocd -----------------------------------------------------------------------
argocd_forward_alive() {
  curl -fsS -o /dev/null "http://localhost:${ARGOCD_PORT}/healthz" 2>/dev/null
}

ensure_argocd_forward() {
  require_cluster
  argocd_forward_alive && return 0
  log "port-forwarding argocd-server to localhost:${ARGOCD_PORT}"
  kube -n "$ARGOCD_NS" port-forward svc/argocd-server "${ARGOCD_PORT}:80" \
    >"$ARTIFACT_DIR/argocd-port-forward.log" 2>&1 &
  echo $! > "$ARTIFACT_DIR/argocd-port-forward.pid"
  local i=0
  while [ "$i" -lt 90 ]; do
    argocd_forward_alive && return 0
    sleep 1; i=$(( i + 1 ))
  done
  die "argocd-server did not become reachable on :${ARGOCD_PORT}"
}

stop_argocd_forward() {
  local pidfile="$ARTIFACT_DIR/argocd-port-forward.pid"
  [ -f "$pidfile" ] || return 0
  kill "$(cat "$pidfile")" 2>/dev/null || true
  : > "$pidfile"
}

argocd_admin_password() {
  kube -n "$ARGOCD_NS" get secret argocd-initial-admin-secret \
    -o jsonpath='{.data.password}' 2>/dev/null | base64 -d
}

# Every CLI call names its context, so a test can never act as the wrong user.
argocd_as() {
  local ctx="$1"; shift
  argocd --argocd-context "$ctx" --server "localhost:${ARGOCD_PORT}" \
    --insecure --plaintext --grpc-web "$@"
}

login_admin() {
  ensure_argocd_forward
  local pw; pw="$(argocd_admin_password)"
  [ -n "$pw" ] || die "could not read argocd admin password from the initial-admin secret"
  argocd login "localhost:${ARGOCD_PORT}" --insecure --plaintext --grpc-web \
    --username admin --password "$pw" --name admin >/dev/null
  ok "argocd admin session ready"
}

accounts_file() { printf '%s' "$ARTIFACT_DIR/accounts.json"; }

# Creates dev/sre accounts with generated passwords and a CLI session per account.
provision_accounts() {
  local file; file="$(accounts_file)"
  login_admin

  if [ ! -f "$file" ]; then
    local dev_pw sre_pw
    dev_pw="dev-$(date +%s | sha256sum | cut -c1-10)"
    sre_pw="sre-$(date +%s | sha256sum | cut -c1-10)"
    jq -n --arg dev "$dev_pw" --arg sre "$sre_pw" '{dev:$dev, sre:$sre}' > "$file"
    chmod 600 "$file" 2>/dev/null || true
    ok "generated throwaway passwords for the demo accounts (artifacts/accounts.json)"
  fi

  local acct pw
  for acct in dev sre; do
    pw="$(jq -r --arg a "$acct" '.[$a]' "$file")"
    # As admin, setting another account's password needs no current password.
    if ! argocd_as admin account update-password --account "$acct" --new-password "$pw" >/dev/null 2>&1; then
      argocd_as admin account update-password --account "$acct" --new-password "$pw" \
        --current-password "$(argocd_admin_password)" >/dev/null 2>&1 || true
    fi
    argocd login "localhost:${ARGOCD_PORT}" --insecure --plaintext --grpc-web \
      --username "$acct" --password "$pw" --name "$acct" >/dev/null
    ok "account ${acct} can authenticate against argocd"
  done
}

wait_app_synced() { # wait_app_synced <app> [timeout]
  local app="$1" timeout="${2:-360}" state
  local deadline=$(( $(now_epoch) + timeout ))
  while :; do
    state="$(argocd_as admin app get "$app" -o json 2>/dev/null \
      | jq -r '[.status.sync.status // "Unknown", .status.health.status // "Unknown"] | join(":")')"
    [ "$state" = "Synced:Healthy" ] && return 0
    if [ "$(now_epoch)" -ge "$deadline" ]; then
      warn "application ${app} still at ${state}"
      return 1
    fi
    sleep 4
  done
}

app_json() { argocd_as admin app get "$1" -o json; }

wait_app_revision() { # wait_app_revision <app> <revision-prefix> [timeout]
  local app="$1" want="$2" timeout="${3:-360}" state rev
  local deadline=$(( $(now_epoch) + timeout ))
  while :; do
    state="$(app_json "$app" | jq -r '[.status.sync.status // "Unknown", .status.health.status // "Unknown"] | join(":")')"
    rev="$(app_json "$app" | jq -r '.status.sync.revision // ""')"
    if [ "$state" = "Synced:Healthy" ] && [ "${rev:0:${#want}}" = "$want" ]; then
      return 0
    fi
    if [ "$(now_epoch)" -ge "$deadline" ]; then
      warn "application ${app} did not reach ${want:0:8} (state=${state} rev=${rev:0:8})"
      return 1
    fi
    sleep 4
  done
}

# --- audit records ------------------------------------------------------------------
# One append-only line per change and per approval. The rendered audit trail in
# scripts/90-audit.sh is a view over these files plus Argo CD's own history.
record_change() { # record_change <env> <version> <revision> <note>
  local env_name="$1" version="$2" revision="$3" note="${4:-}"
  local file="$AUDIT_DIR/change-${env_name}.json"
  jq -n --arg env "$env_name" --arg version "$version" --arg revision "$revision" \
        --arg image "${IMAGE_REPOSITORY}:${version}" --arg actor "$GIT_AUTHOR_NAME" \
        --arg note "$note" --arg at "$(now_iso)" \
    '{kind:"change", environment:$env, version:$version, image:$image,
      gitops_revision:$revision, actor:$actor, note:$note, recorded_at:$at}' > "$file"
  jq -c . "$file" >> "$AUDIT_DIR/changes.jsonl"
}

record_approval() { # record_approval <env> <version> <revision> <actor> <reason>
  local env_name="$1" version="$2" revision="$3" actor="$4" reason="$5"
  local file="$AUDIT_DIR/approval-${env_name}.json"
  jq -n --arg env "$env_name" --arg version "$version" --arg revision "$revision" \
        --arg actor "$actor" --arg reason "$reason" --arg at "$(now_iso)" \
    '{kind:"approval", environment:$env, version:$version, gitops_revision:$revision,
      approved_by:$actor, reason:$reason, approved_at:$at}' > "$file"
  jq -c . "$file" >> "$AUDIT_DIR/approvals.jsonl"
}

# --- mock slack -------------------------------------------------------------------
ensure_slack_forward() {
  require_cluster
  curl -fsS -o /dev/null "http://localhost:${SLACK_PORT}/healthz" 2>/dev/null && return 0
  kube -n "$GITOPS_SYSTEM_NS" port-forward svc/mock-slack "${SLACK_PORT}:8080" \
    >"$ARTIFACT_DIR/slack-port-forward.log" 2>&1 &
  echo $! > "$ARTIFACT_DIR/slack-port-forward.pid"
  local i=0
  while [ "$i" -lt 45 ]; do
    curl -fsS -o /dev/null "http://localhost:${SLACK_PORT}/healthz" 2>/dev/null && return 0
    sleep 1; i=$(( i + 1 ))
  done
  return 1
}

stop_slack_forward() {
  local pidfile="$ARTIFACT_DIR/slack-port-forward.pid"
  [ -f "$pidfile" ] || return 0
  kill "$(cat "$pidfile")" 2>/dev/null || true
  : > "$pidfile"
}

slack_notify() { # slack_notify <source> <text>
  local source="$1" text="$2" payload
  ensure_slack_forward || { warn "mock-slack unreachable; notification not sent"; return 0; }
  payload="$(jq -n --arg t "$text" '{text:$t}')"
  curl -fsS -X POST "http://localhost:${SLACK_PORT}/webhook" \
    -H 'Content-Type: application/json' -H "X-Source: ${source}" \
    --data-binary "$payload" >/dev/null
  log "notified mock-slack [${source}]: ${text}"
}

# --- gitops repository --------------------------------------------------------------
git_identity() {
  git -c user.name="$GIT_AUTHOR_NAME" -c user.email="$GIT_AUTHOR_EMAIL" "$@"
}

# Refreshes the GitOps working clone. Uses git's own checkout/reset so it cannot
# reach outside the clone directory and never needs a recursive filesystem delete.
ensure_gitops_clone() {
  [ -d "$GITOPS_BARE_REPO" ] || die "gitops bare repository missing at $GITOPS_BARE_REPO"
  if [ ! -d "$GITOPS_CLONE/.git" ]; then
    git clone --quiet "$(winpath "$GITOPS_BARE_REPO")" "$(winpath "$GITOPS_CLONE")"
  fi
  git -C "$GITOPS_CLONE" fetch --quiet origin
  if git -C "$GITOPS_CLONE" rev-parse --verify --quiet origin/main >/dev/null; then
    git -C "$GITOPS_CLONE" checkout --quiet -f -B main origin/main
    git -C "$GITOPS_CLONE" reset --quiet --hard origin/main
  else
    git -C "$GITOPS_CLONE" checkout --quiet -B main
  fi
}

publish_gitops() { # publish_gitops <commit-message>
  local msg="$1"
  git -C "$GITOPS_CLONE" add -A
  if git -C "$GITOPS_CLONE" diff --cached --quiet; then
    log "gitops repository already up to date"
    return 0
  fi
  git_identity -C "$GITOPS_CLONE" commit -q -m "$msg"
  git -C "$GITOPS_CLONE" push --quiet origin main
  ok "gitops commit $(git -C "$GITOPS_CLONE" rev-parse --short HEAD): ${msg}"
}
