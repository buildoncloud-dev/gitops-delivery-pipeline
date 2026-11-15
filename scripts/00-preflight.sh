#!/usr/bin/env bash
# Verifies that this machine can run the whole pipeline, and records what it
# found. Failing here is much cheaper than failing halfway through a deploy.
set -euo pipefail
source "$(dirname "${BASH_SOURCE[0]}")/lib.sh"

CAPTURE="00-preflight"
: > "$CAPTURE_DIR/${CAPTURE}.txt"

info "preflight: tools"
require_cmd docker git kubectl helm kind argocd jq curl python base64 sha256sum
ok "all required tools are on PATH"

info "preflight: versions"
{
  printf '%-14s %s\n' docker "$(docker version --format '{{.Server.Version}}' 2>/dev/null || echo unknown)"
  printf '%-14s %s\n' kind "$(kind version 2>/dev/null | head -1)"
  printf '%-14s %s\n' kubectl "$(kubectl version --client -o json 2>/dev/null | jq -r '.clientVersion.gitVersion' || echo unknown)"
  printf '%-14s %s\n' helm "$(helm version --short 2>/dev/null)"
  printf '%-14s %s\n' argocd "$(argocd version --client 2>/dev/null | head -1)"
  printf '%-14s %s\n' make "$(make --version 2>/dev/null | head -1)"
  printf '%-14s %s\n' go "$(go version 2>/dev/null || echo 'not installed')"
} | tee -a "$CAPTURE_DIR/${CAPTURE}.txt"

docker info >/dev/null 2>&1 || die "docker daemon is not reachable"
ok "docker daemon reachable"

info "preflight: port availability"
port_is_free() { # port_is_free <port>  -> 0 when nothing is listening
  python - "$1" <<'PY'
import socket, sys
s = socket.socket()
s.settimeout(0.5)
code = s.connect_ex(("127.0.0.1", int(sys.argv[1])))
s.close()
sys.exit(0 if code != 0 else 1)
PY
}

DEADLINE_OK=1
PORT_REPORT=""
for pair in "registry:${REGISTRY_PORT}" "argocd:${ARGOCD_PORT}" "mock-slack:${SLACK_PORT}"; do
  name="${pair%%:*}"; port="${pair##*:}"
  if port_is_free "$port"; then
    PORT_REPORT+="$(printf '  %-12s port %s free' "$name" "$port")"$'\n'
  else
    # A stale port-forward from a previous run is expected and harmless; the
    # scripts replace it. A foreign listener is not.
    if [ "$name" = "argocd" ] && [ -f "$ARTIFACT_DIR/argocd-port-forward.pid" ]; then
      PORT_REPORT+="$(printf '  %-12s port %s held by the previous port-forward (will be replaced)' "$name" "$port")"$'\n'
    else
      PORT_REPORT+="$(printf '  %-12s port %s IN USE' "$name" "$port")"$'\n'
      DEADLINE_OK=0
    fi
  fi
done
printf '%s' "$PORT_REPORT" | tee -a "$CAPTURE_DIR/${CAPTURE}.txt"

if [ "$DEADLINE_OK" -ne 1 ]; then
  warn "one or more ports are in use; override with REGISTRY_PORT= / ARGOCD_PORT= / SLACK_PORT="
  die "resolve the port conflict above and re-run"
fi

# Persist the chosen ports so every later script agrees with preflight.
{
  printf 'export REGISTRY_PORT=%s\n' "$REGISTRY_PORT"
  printf 'export ARGOCD_PORT=%s\n' "$ARGOCD_PORT"
  printf 'export SLACK_PORT=%s\n' "$SLACK_PORT"
} > "$ARTIFACT_DIR/ports.env"

info "preflight: existing kind clusters"
kind get clusters 2>/dev/null | sed 's/^/  /' | tee -a "$CAPTURE_DIR/${CAPTURE}.txt" || true
if cluster_exists; then
  ok "cluster ${CLUSTER_NAME} already exists and will be reused"
else
  log "cluster ${CLUSTER_NAME} does not exist yet; 'make cluster' will create it"
fi

ok "preflight complete"
