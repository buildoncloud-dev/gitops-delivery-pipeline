#!/usr/bin/env bash
# Consolidates every piece of evidence the pipeline produced into one audit
# trail: what changed, who approved it, what the cluster actually ran, and what
# was notified. Two outputs: a machine-readable jsonl and a markdown table.
set -euo pipefail
source "$(dirname "${BASH_SOURCE[0]}")/lib.sh"

CAPTURE="90-audit"
: > "$CAPTURE_DIR/${CAPTURE}.txt"
require_cluster
mkdir -p "$AUDIT_DIR"

info "collecting state"
ensure_gitops_clone

for app in root "dev-${APP_NAME}" "stage-${APP_NAME}" "prod-${APP_NAME}"; do
  app_json "$app" > "$AUDIT_DIR/app-${app}.json" 2>/dev/null || warn "no state for ${app}"
done

git -C "$GITOPS_CLONE" --no-pager log --pretty=format:'%h|%ad|%an|%s' --date=iso \
  > "$AUDIT_DIR/gitops-history.txt"
git -C "$PROJECT_ROOT" --no-pager log --pretty=format:'%h|%ad|%an|%s' --date=iso \
  > "$AUDIT_DIR/app-history.txt" 2>/dev/null || : > "$AUDIT_DIR/app-history.txt"

if ensure_slack_forward; then
  curl -fsS "http://localhost:${SLACK_PORT}/api/events" > "$AUDIT_DIR/slack-events.json" 2>/dev/null \
    || printf '{"count":0,"events":[]}' > "$AUDIT_DIR/slack-events.json"
else
  printf '{"count":0,"events":[]}' > "$AUDIT_DIR/slack-events.json"
fi
ok "collected Argo CD state, git history and notification inbox"

info "rendering the audit trail"
python - "$AUDIT_DIR" <<'PY'
import json
import os
import sys
from datetime import datetime

# The trail contains emoji taken from notification text. On a Windows console
# the default encoding is cp1252, which raises UnicodeEncodeError on print.
if hasattr(sys.stdout, "reconfigure"):
    sys.stdout.reconfigure(encoding="utf-8", errors="replace")

audit_dir = sys.argv[1]


def load(name, default=None):
    path = os.path.join(audit_dir, name)
    if not os.path.exists(path):
        return default
    try:
        with open(path, encoding="utf-8") as fh:
            return json.load(fh)
    except (json.JSONDecodeError, OSError):
        return default


def load_lines(name):
    path = os.path.join(audit_dir, name)
    if not os.path.exists(path):
        return []
    out = []
    with open(path, encoding="utf-8") as fh:
        for line in fh:
            line = line.strip()
            if not line:
                continue
            try:
                out.append(json.loads(line))
            except json.JSONDecodeError:
                continue
    return out


rows = []  # (timestamp, type, environment, detail, source)


def add(ts, kind, env, detail, source):
    rows.append({
        "recorded_at": ts or "",
        "event": kind,
        "environment": env or "-",
        "detail": detail or "",
        "source": source,
    })


for rec in load_lines("changes.jsonl"):
    add(rec.get("recorded_at"), "change", rec.get("environment"),
        f"version {rec.get('version')} @ {str(rec.get('gitops_revision'))[:8]} by {rec.get('actor')}", "artifacts")

for rec in load_lines("approvals.jsonl"):
    add(rec.get("approved_at"), "approval", rec.get("environment"),
        f"{rec.get('approved_by')} approved {rec.get('version')} @ {str(rec.get('gitops_revision'))[:8]}", "artifacts")

for env in ("dev", "stage", "prod"):
    rec = load(f"deploy-{env}.json")
    if rec:
        live = rec.get("live_version") or {}
        add(rec.get("observed_at"), "live-state", env,
            f"running {live.get('version', rec.get('version'))} commit {live.get('commit', '?')} "
            f"({rec.get('pod', '?')})", "artifacts")

selfheal = load("selfheal.json")
if selfheal:
    add(selfheal.get("reverted_at"), "self-heal", "dev",
        f"kubectl set {selfheal.get('drifted_replicas')} replicas, controller restored "
        f"{selfheal.get('final_replicas')} in {selfheal.get('revert_seconds')}s", "artifacts")

denial = load(os.path.join("rbac", "prod-sync-denied.json"))
if denial:
    add(denial.get("recorded_at"), "rbac-denial", "prod",
        f"{denial.get('actor')} attempted sync of {denial.get('attempted_version')}: denied", "artifacts")

matrix = load(os.path.join("rbac", "rbac-matrix.json"))
if matrix:
    add(matrix.get("recorded_at"), "rbac-matrix", "all",
        f"failures={matrix.get('failures')} dev_sync_prod={matrix.get('argocd', {}).get('dev_sync_prod')}", "artifacts")

slack = load("slack-events.json", {"events": []})
for event in slack.get("events", []):
    add(event.get("received_at"), "notification", "-",
        f"[{event.get('source')}] {event.get('text', '')[:110]}", "mock-slack")

rows.sort(key=lambda r: r["recorded_at"] or "")

app_states = []
for app in ("root", "dev-delivery-app", "stage-delivery-app", "prod-delivery-app"):
    state = load(f"app-{app}.json")
    if not state:
        continue
    status = state.get("status", {})
    app_states.append({
        "application": app,
        "sync": status.get("sync", {}).get("status", "Unknown"),
        "health": status.get("health", {}).get("status", "Unknown"),
        "revision": str(status.get("sync", {}).get("revision", ""))[:8],
        "project": state.get("spec", {}).get("project", ""),
        "namespace": state.get("spec", {}).get("destination", {}).get("namespace", ""),
        "automated": bool(state.get("spec", {}).get("syncPolicy", {}).get("automated")),
    })

with open(os.path.join(audit_dir, "trail.jsonl"), "w", encoding="utf-8") as fh:
    for row in rows:
        fh.write(json.dumps(row, ensure_ascii=False) + "\n")

lines = ["# Delivery audit trail", ""]
lines.append(f"Generated {datetime.now().astimezone().isoformat(timespec='seconds')}")
lines.append("")
lines.append("## Application state")
lines.append("")
lines.append("| application | project | namespace | sync | health | revision | automated sync |")
lines.append("|---|---|---|---|---|---|---|")
for state in app_states:
    lines.append(
        f"| {state['application']} | {state['project']} | {state['namespace']} | {state['sync']} "
        f"| {state['health']} | {state['revision'] or '-'} | {'yes' if state['automated'] else 'no'} |"
    )
lines.append("")
lines.append("## Events")
lines.append("")
lines.append("| time (UTC) | event | environment | detail |")
lines.append("|---|---|---|---|")
for row in rows:
    lines.append(
        f"| {row['recorded_at'] or '-'} | {row['event']} | {row['environment']} | "
        f"{row['detail'].replace('|', '/')} |"
    )
lines.append("")

history_path = os.path.join(audit_dir, "gitops-history.txt")
if os.path.exists(history_path):
    lines.append("## GitOps repository history")
    lines.append("")
    lines.append("```")
    with open(history_path, encoding="utf-8") as fh:
        lines.extend(line.rstrip("\n") for line in fh)
    lines.append("```")
    lines.append("")

with open(os.path.join(audit_dir, "trail.md"), "w", encoding="utf-8") as fh:
    fh.write("\n".join(lines) + "\n")

print(f"  events collected : {len(rows)}")
for row in rows[-12:]:
    print(f"  {row['recorded_at'][:19]:19}  {row['event']:12}  {row['environment']:6}  {row['detail'][:90]}")
print("")
print("  tables:", os.path.join(audit_dir, "trail.md"))
print("  jsonl :", os.path.join(audit_dir, "trail.jsonl"))
PY

{
  printf '\naudit trail events: %s\n' "$(wc -l < "$AUDIT_DIR/trail.jsonl" 2>/dev/null || echo 0)"
  printf 'notifications stored: %s\n' "$(jq -r '.count // 0' "$AUDIT_DIR/slack-events.json" 2>/dev/null || echo 0)"
} | tee -a "$CAPTURE_DIR/${CAPTURE}.txt" | sed 's/^/  /'

ok "audit trail written to artifacts/audit/"
