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

pick_free_port() { # pick_free_port <start> <attempts>
  local base="$1" attempts="${2:-20}" candidate
  for offset in $(seq 0 "$attempts"); do
    candidate=$(( base + offset ))
    if port_is_free "$candidate"; then
      printf '%s' "$candidate"
      return 0
    fi
  done
  return 1
}

# The registry port is not free to choose after the cluster exists: the
# containerd mirror baked into the node at creation time points at one specific
# localhost port. Adopt whatever that cluster was built with.
if [ -f "$ARTIFACT_DIR/cluster-registry-port" ]; then
  RECORDED_REGISTRY_PORT="$(cat "$ARTIFACT_DIR/cluster-registry-port")"
  if [ -n "$RECORDED_REGISTRY_PORT" ] && [ "$RECORDED_REGISTRY_PORT" != "$REGISTRY_PORT" ]; then
    log "registry port adopted from the existing cluster: ${RECORDED_REGISTRY_PORT}"
    REGISTRY_PORT="$RECORDED_REGISTRY_PORT"
    export REGISTRY_PORT
    REGISTRY_PREFIX="localhost:${REGISTRY_PORT}"
    export REGISTRY_PREFIX
    IMAGE_REPOSITORY="${REGISTRY_PREFIX}/${IMAGE_GROUP}/${APP_NAME}"
    export IMAGE_REPOSITORY
  fi
fi

# An already-running registry container publishes a port; use it rather than
# starting a second registry on a different port.
if docker ps --format '{{.Names}}' 2>/dev/null | grep -qx "$REGISTRY_NAME"; then
  PUBLISHED_REGISTRY_PORT="$(docker port "$REGISTRY_NAME" 5000/tcp 2>/dev/null | head -1 | sed 's/.*://')"
  if [ -n "$PUBLISHED_REGISTRY_PORT" ] && [ "$PUBLISHED_REGISTRY_PORT" != "$REGISTRY_PORT" ]; then
    log "registry port adopted from the running container: ${PUBLISHED_REGISTRY_PORT}"
    REGISTRY_PORT="$PUBLISHED_REGISTRY_PORT"
    export REGISTRY_PORT
    REGISTRY_PREFIX="localhost:${REGISTRY_PORT}"
    export REGISTRY_PREFIX
    IMAGE_REPOSITORY="${REGISTRY_PREFIX}/${IMAGE_GROUP}/${APP_NAME}"
    export IMAGE_REPOSITORY
  fi
fi

# A port-forward left over from an earlier run is ours; clearing it is part of
# starting cleanly. A foreign listener cannot be moved, so the port is changed.
stop_argocd_forward
stop_slack_forward

USED_PORTS=""
port_claimed() { case " $USED_PORTS " in *" $1 "*) return 0 ;; *) return 1 ;; esac; }

for entry in "registry:REGISTRY_PORT" "argocd:ARGOCD_PORT" "mock-slack:SLACK_PORT"; do
  label="${entry%%:*}"; varname="${entry##*:}"
  eval "current=\${$varname}"
  if [ "$label" = "registry" ] && docker ps --format '{{.Names}}' 2>/dev/null | grep -qx "$REGISTRY_NAME"; then
    printf '  %-12s port %s (served by container %s)\n' "$label" "$current" "$REGISTRY_NAME"
    USED_PORTS="$USED_PORTS $current"
    continue
  fi
  if port_is_free "$current" && ! port_claimed "$current"; then
    printf '  %-12s port %s free\n' "$label" "$current"
  else
    reason="in use"
    port_claimed "$current" && reason="already claimed earlier in this check"
    replacement="$(pick_free_port $(( current + 1 )) 20)" \
      || die "no free port near ${current} for ${label}"
    while port_claimed "$replacement"; do
      replacement=$(( replacement + 1 ))
      port_is_free "$replacement" || replacement="$(pick_free_port $(( replacement + 1 )) 20)" \
        || die "no free port for ${label}"
    done
    warn "${label} port ${current} is ${reason}; using ${replacement} instead"
    eval "$varname=$replacement"
    export "$varname"
    current="$replacement"
    printf '  %-12s port %s (auto-selected)\n' "$label" "$current"
  fi
  USED_PORTS="$USED_PORTS $current"
done

# Persist the chosen ports so every later script agrees with preflight.
{
  printf 'export REGISTRY_PORT=%s\n' "$REGISTRY_PORT"
  printf 'export ARGOCD_PORT=%s\n' "$ARGOCD_PORT"
  printf 'export SLACK_PORT=%s\n' "$SLACK_PORT"
} > "$ARTIFACT_DIR/ports.env"
printf '\n' >> "$CAPTURE_DIR/${CAPTURE}.txt"
printf 'registry=%s argocd=%s slack=%s\n' "$REGISTRY_PORT" "$ARGOCD_PORT" "$SLACK_PORT" \
  | tee -a "$CAPTURE_DIR/${CAPTURE}.txt"

info "preflight: existing kind clusters"
kind get clusters 2>/dev/null | sed 's/^/  /' | tee -a "$CAPTURE_DIR/${CAPTURE}.txt" || true
if cluster_exists; then
  ok "cluster ${CLUSTER_NAME} already exists and will be reused"
else
  log "cluster ${CLUSTER_NAME} does not exist yet; 'make cluster' will create it"
fi

ok "preflight complete"
