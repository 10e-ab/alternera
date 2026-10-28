#!/usr/bin/env bash
# Records a fake-agent fixture (spec 057, T002) from one real turn of the
# coding agent CLI:
#
#   scripts/assistant_record_fixture.sh <name> <prompt> [extra CLI args…]
#
# The turn runs with --include-partial-messages --verbose --output-format
# stream-json in an empty scratch folder, with the spike MCP server
# (scripts/assistant_spike_mcp.py) registered as `alternera_proxy` unless
# RECORD_MCP_CONFIG gives another config. The output is redacted by
# scripts/assistant_redact_fixture.py and written to
# test/support/fake_agent/fixtures/<name>.ndjson; stderr and the exit code go
# beside it as <name>.stderr and <name>.exit when they are not empty / 0.
set -u

NAME=${1:?fixture name}
PROMPT=${2:?prompt}
shift 2

HERE=$(cd "$(dirname "$0")" && pwd)
ROOT=$(cd "$HERE/.." && pwd)
OUT_DIR="$ROOT/test/support/fake_agent/fixtures"
WORK=$(mktemp -d)
PORT=${RECORD_PORT:-18057}
CLAUDE=${CLAUDE:-$(command -v claude)}

mkdir -p "$OUT_DIR"
export SPIKE_LOG="$WORK/mcp.log"
SPIKE_ANSWER=${SPIKE_ANSWER:-allow} python3 -I "$HERE/assistant_spike_mcp.py" "$PORT" &
MCP_PID=$!
trap 'kill $MCP_PID 2>/dev/null; rm -rf "$WORK"' EXIT
sleep 0.5

MCP_CONFIG=${RECORD_MCP_CONFIG:-"{\"mcpServers\":{\"alternera_proxy\":{\"type\":\"http\",\"url\":\"http://127.0.0.1:$PORT/mcp\",\"headers\":{\"Authorization\":\"Bearer recording\"}}}}"}
LINE=$(printf '%s' "$PROMPT" | python3 -I -c 'import json,sys; print(json.dumps({"type":"user","message":{"role":"user","content":sys.stdin.read()}}))')

(cd "$WORK" && env -u ANTHROPIC_API_KEY -u ANTHROPIC_AUTH_TOKEN -u CLAUDE_CODE_OAUTH_TOKEN \
  "$CLAUDE" -p --output-format stream-json --include-partial-messages --verbose \
  --input-format stream-json --permission-mode manual --mcp-config "$MCP_CONFIG" \
  "$@" <<<"$LINE" >"$WORK/raw.ndjson" 2>"$WORK/raw.stderr")
STATUS=$?

python3 -I "$HERE/assistant_redact_fixture.py" "$WORK" <"$WORK/raw.ndjson" >"$OUT_DIR/$NAME.ndjson"
if [ -s "$WORK/raw.stderr" ]; then
  python3 -I "$HERE/assistant_redact_fixture.py" "$WORK" --text <"$WORK/raw.stderr" >"$OUT_DIR/$NAME.stderr"
fi
if [ "$STATUS" != 0 ]; then echo "$STATUS" >"$OUT_DIR/$NAME.exit"; fi
echo "$NAME: exit $STATUS, $(wc -l <"$OUT_DIR/$NAME.ndjson" | tr -d ' ') lines"
