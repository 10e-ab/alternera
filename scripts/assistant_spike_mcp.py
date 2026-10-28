#!/usr/bin/env python3
"""Throwaway MCP server for the spec 057 spike (scripts/assistant_spike.sh).

Answers MCP over streamable HTTP with plain JSON responses: initialize,
tools/list (one tool, assistant_permission) and tools/call. A tools/call
logs its full JSON-RPC params to $SPIKE_LOG, sleeps $SPIKE_SLEEP seconds,
then answers per $SPIKE_ANSWER:

  allow       {"behavior":"allow","updatedInput":<input>} as JSON text
  deny        {"behavior":"deny","message":"Denied by the spike"} as JSON text
  allow_obj   the allow map as structuredContent plus the JSON text

Not shipped behaviour: the production tool is AlterneraProxy.Mcp.AssistantTools.
"""
import json
import os
import sys
import time
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer

LOG = os.environ.get("SPIKE_LOG", "/tmp/a057/spike_mcp.log")
SLEEP = float(os.environ.get("SPIKE_SLEEP", "0"))
ANSWER = os.environ.get("SPIKE_ANSWER", "allow")


def log(entry):
    with open(LOG, "a") as f:
        f.write(json.dumps({"t": time.time(), **entry}) + "\n")


TOOL = {
    "name": "assistant_permission",
    "description": "Asks the user whether a tool call may run.",
    "inputSchema": {
        "type": "object",
        "properties": {
            "tool_name": {"type": "string"},
            "input": {"type": "object"},
            "tool_use_id": {"type": "string"},
        },
        "required": ["tool_name", "input"],
    },
}


# A stand-in for one ordinary proxy tool, so a recorded turn has a tool call.
LIST_PIPELINES = {
    "name": "list_pipelines",
    "description": "Lists the current tenant's pipelines.",
    "inputSchema": {"type": "object", "properties": {}},
}


class Handler(BaseHTTPRequestHandler):
    protocol_version = "HTTP/1.1"

    def log_message(self, fmt, *args):
        pass

    def reply(self, status, body=None):
        data = b"" if body is None else json.dumps(body).encode()
        self.send_response(status)
        if body is not None:
            self.send_header("Content-Type", "application/json")
        self.send_header("Content-Length", str(len(data)))
        self.end_headers()
        self.wfile.write(data)

    def do_GET(self):
        # No server-initiated stream.
        self.reply(405)

    def do_DELETE(self):
        self.reply(200, {})

    def do_POST(self):
        length = int(self.headers.get("Content-Length", "0"))
        msg = json.loads(self.rfile.read(length) or b"{}")
        method = msg.get("method")
        log({"method": method, "auth": bool(self.headers.get("Authorization")), "params": msg.get("params")})

        if "id" not in msg:
            self.reply(202)
            return

        rid = msg["id"]
        if method == "initialize":
            result = {
                "protocolVersion": msg["params"].get("protocolVersion", "2025-06-18"),
                "capabilities": {"tools": {}},
                "serverInfo": {"name": "spike", "version": "0.0.1"},
            }
        elif method == "tools/list":
            result = {"tools": [TOOL, LIST_PIPELINES]}
        elif method == "tools/call" and msg["params"].get("name") == "list_pipelines":
            body = {"pipelines": [{"id": "11111111-1111-4111-8111-111111111111", "name": "Orders API", "enabled": True}]}
            result = {"content": [{"type": "text", "text": json.dumps(body)}]}
        elif method == "tools/call":
            started = time.time()
            time.sleep(SLEEP)
            args = msg["params"].get("arguments", {})
            if ANSWER.startswith("deny"):
                answer = {"behavior": "deny", "message": "Denied by the spike"}
            else:
                answer = {"behavior": "allow", "updatedInput": args.get("input", {})}
            result = {"content": [{"type": "text", "text": json.dumps(answer)}]}
            if ANSWER == "allow_obj":
                result["structuredContent"] = answer
            log({"method": "tools/call answered", "after_s": time.time() - started, "answer": answer})
        else:
            self.reply(200, {"jsonrpc": "2.0", "id": rid, "error": {"code": -32601, "message": "unknown method"}})
            return

        self.reply(200, {"jsonrpc": "2.0", "id": rid, "result": result})


if __name__ == "__main__":
    port = int(sys.argv[1]) if len(sys.argv) > 1 else 18057
    ThreadingHTTPServer(("127.0.0.1", port), Handler).serve_forever()
