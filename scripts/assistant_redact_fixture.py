#!/usr/bin/env python3
"""Redacts a recorded coding-agent turn for the fake agent (spec 057, T002).

  assistant_redact_fixture.py <work dir> [--text] < raw > redacted

NDJSON mode keeps every line's shape but:
  * replaces the session id with SESSION_ID (the fake agent substitutes the
    --session-id / --resume value it is given) and the work dir with /fake/cwd;
  * cuts the system/init line down to the keys the proxy reads, with the tool
    and server lists narrowed to built-ins and `alternera_proxy`;
  * drops hook_* lines' payloads (one hook_started line is kept, emptied, so
    the parser still sees an unknown system subtype);
  * replaces uuids, request ids and any Bearer value.
--text mode only replaces the work dir and Bearer values.
"""
import json
import re
import sys

WORK = sys.argv[1]
TEXT = "--text" in sys.argv
SESSION = "SESSION_ID"
UUID = re.compile(r"[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}")
BEARER = re.compile(r"Bearer [A-Za-z0-9._~+/=-]+")
INIT_KEYS = ["type", "subtype", "cwd", "session_id", "tools", "mcp_servers", "model",
             "permissionMode", "claude_code_version", "uuid"]


def scrub(s):
    for w in ("/private" + WORK, WORK):
        s = s.replace(w, "/fake/cwd")
    return BEARER.sub("Bearer REDACTED", s)


if TEXT:
    sys.stdout.write(scrub(sys.stdin.read()))
    sys.exit(0)

session = None
kept_hook = False
for raw in sys.stdin:
    raw = raw.strip()
    if not raw:
        continue
    d = json.loads(raw)
    t, sub = d.get("type"), d.get("subtype")
    if t == "system" and sub and sub.startswith("hook_"):
        if kept_hook:
            continue
        kept_hook = True
        d = {"type": "system", "subtype": sub}
    elif t == "system" and sub == "init":
        session = d.get("session_id")
        d = {k: d[k] for k in INIT_KEYS if k in d}
        d["tools"] = [x for x in d.get("tools", []) if not x.startswith("mcp__") or x.startswith("mcp__alternera_proxy__")]
        d["mcp_servers"] = [m for m in d.get("mcp_servers", []) if m.get("name") == "alternera_proxy"]
    elif t == "rate_limit_event":
        d = {"type": t, "rate_limit_info": {"status": d.get("rate_limit_info", {}).get("status")}}
    elif t == "system" and sub == "post_turn_summary":
        d = {"type": "system", "subtype": sub}
    elif t == "result":
        for k in ("modelUsage", "subagent_stats"):
            d.pop(k, None)
    session = session or d.get("session_id")
    line = json.dumps(d, separators=(",", ":"))
    if session:
        line = line.replace(session, SESSION)
    line = UUID.sub("00000000-0000-4000-8000-000000000000", line)
    line = re.sub(r'"(req|msg)_[A-Za-z0-9]+"', r'"\1_REDACTED"', line)
    print(scrub(line))
