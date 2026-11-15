"""
Mock Slack incoming-webhook receiver.

Purpose: the delivery pipeline must be able to show that notifications were
actually delivered, on a machine where posting to a real Slack workspace is not
appropriate. This service speaks the Slack incoming-webhook shape closely enough
that swapping `SLACK_WEBHOOK_URL` for a real one changes nothing else: it accepts
a JSON POST and stores it.

Endpoints:
  POST /webhook      accept a Slack-style payload, append it to events.jsonl
  GET  /api/events   return the stored events as JSON
  GET  /             human-readable audit page
  GET  /healthz      liveness
"""

import json
import os
import threading
from datetime import datetime, timezone
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer
from urllib.parse import parse_qs, urlparse

EVENTS_DIR = os.environ.get("EVENTS_DIR", "/srv/slack")
EVENTS_FILE = os.path.join(EVENTS_DIR, "events.jsonl")
PORT = int(os.environ.get("PORT", "8080"))
_LOCK = threading.Lock()


def _ensure_store() -> None:
    os.makedirs(EVENTS_DIR, exist_ok=True)
    if not os.path.exists(EVENTS_FILE):
        open(EVENTS_FILE, "a", encoding="utf-8").close()


def append_event(payload: dict, source: str) -> dict:
    event = {
        "received_at": datetime.now(timezone.utc).isoformat(timespec="milliseconds"),
        "source": source,
        "text": payload.get("text", ""),
        "payload": payload,
    }
    line = json.dumps(event, ensure_ascii=False)
    with _LOCK:
        with open(EVENTS_FILE, "a", encoding="utf-8") as fh:
            fh.write(line + "\n")
            fh.flush()
            os.fsync(fh.fileno())
    print(f"mock-slack: {event['received_at']} {source} {event['text'][:120]}", flush=True)
    return event


def read_events(limit: int | None = None) -> list[dict]:
    if not os.path.exists(EVENTS_FILE):
        return []
    events = []
    with open(EVENTS_FILE, encoding="utf-8") as fh:
        for line in fh:
            line = line.strip()
            if line:
                try:
                    events.append(json.loads(line))
                except json.JSONDecodeError:
                    continue
    return events[-limit:] if limit else events


class Handler(BaseHTTPRequestHandler):
    server_version = "mock-slack/1.0"

    def log_message(self, fmt: str, *args) -> None:  # quiet default logging
        return

    def _send(self, code: int, body: bytes, content_type: str) -> None:
        self.send_response(code)
        self.send_header("Content-Type", content_type)
        self.send_header("Content-Length", str(len(body)))
        self.end_headers()
        self.wfile.write(body)

    def _json(self, code: int, payload: dict | list) -> None:
        self._send(code, json.dumps(payload, ensure_ascii=False).encode(), "application/json")

    def do_GET(self) -> None:  # noqa: N802 - stdlib naming
        parsed = urlparse(self.path)
        if parsed.path == "/healthz":
            self._json(200, {"status": "ok"})
        elif parsed.path == "/api/events":
            limit_raw = parse_qs(parsed.query).get("limit", [None])[0]
            self._json(200, {"count": len(read_events()), "events": read_events(int(limit_raw) if limit_raw else None)})
        elif parsed.path in ("/", "/index.html"):
            self._html_page()
        else:
            self._json(404, {"error": "not found"})

    def do_POST(self) -> None:  # noqa: N802 - stdlib naming
        parsed = urlparse(self.path)
        if parsed.path not in ("/webhook", "/slack", "/"):
            self._json(404, {"error": "not found"})
            return
        length = int(self.headers.get("Content-Length") or 0)
        raw = self.rfile.read(length) if length else b"{}"
        try:
            payload = json.loads(raw or b"{}")
        except json.JSONDecodeError:
            payload = {"text": raw.decode("utf-8", "replace")}
        if not isinstance(payload, dict):
            payload = {"text": str(payload)}
        event = append_event(payload, self.headers.get("X-Source", "webhook"))
        self._json(200, {"ok": True, "received_at": event["received_at"]})

    def _html_page(self) -> None:
        rows = []
        for event in reversed(read_events(limit=200)):
            text = (event.get("text") or "").replace("<", "&lt;").replace(">", "&gt;")
            rows.append(
                f"<tr><td class='ts'>{event['received_at']}</td>"
                f"<td class='src'>{event['source']}</td><td>{text}</td></tr>"
            )
        body = f"""<!doctype html>
<html lang="en"><head><meta charset="utf-8"><title>mock-slack audit</title>
<style>
 body {{ font: 14px/1.5 -apple-system, Segoe UI, Roboto, sans-serif; margin: 32px; color: #1b1f24; }}
 h1 {{ font-size: 20px; margin-bottom: 4px; }}
 p.meta {{ color: #57606a; margin-top: 0; }}
 table {{ border-collapse: collapse; width: 100%; }}
 th, td {{ text-align: left; padding: 8px 10px; border-bottom: 1px solid #d8dee4; vertical-align: top; }}
 th {{ background: #f6f8fa; font-weight: 600; }}
 td.ts {{ white-space: nowrap; color: #57606a; font-variant-numeric: tabular-nums; }}
 td.src {{ white-space: nowrap; }}
 code {{ background: #f6f8fa; padding: 1px 4px; border-radius: 4px; }}
</style></head><body>
<h1>mock-slack — received notifications</h1>
<p class="meta">{len(read_events())} events stored in <code>{EVENTS_FILE}</code></p>
<table><thead><tr><th>received (UTC)</th><th>source</th><th>text</th></tr></thead>
<tbody>{''.join(rows) or '<tr><td colspan=3>no events yet</td></tr>'}</tbody></table>
</body></html>"""
        self._send(200, body.encode("utf-8"), "text/html; charset=utf-8")


def main() -> None:
    _ensure_store()
    print(f"mock-slack: listening on :{PORT}, writing to {EVENTS_FILE}", flush=True)
    ThreadingHTTPServer(("0.0.0.0", PORT), Handler).serve_forever()


if __name__ == "__main__":
    main()
