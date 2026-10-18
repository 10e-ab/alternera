#!/usr/bin/env bash
# Fake coding agent for the assistant tests (spec 057). It stands in for the
# agent's CLI: the proxy spawns it with the same argv and stdin as the real
# one, and it replays a recorded turn from fixtures/<FAKE_AGENT_FIXTURE>.ndjson
# (recorded by scripts/assistant_record_fixture.sh).
#
# * `--version` prints "fake-agent 0.0.1".
# * SESSION_ID in the fixture becomes the --session-id / --resume value.
# * The stdin line is read to EOF, as the real CLI does.
# * A `tool_use` of an `mcp__reactive_proxy__*` tool is called for real
#   against the server in the --mcp-config argument (with its bearer
#   header), and the following `tool_result` carries the real answer.
# * A `tool_use` of a built-in tool, when --permission-prompt-tool is given,
#   first calls that tool for real; a deny turns the recorded `tool_result`
#   into the denial the CLI would report.
# * fixtures/<name>.stderr is written to stderr; fixtures/<name>.exit is
#   the exit status (default 0).
#
# Env: FAKE_AGENT_FIXTURE (required unless --version), FAKE_AGENT_DELAY_MS
# (pause between stream_event lines, default 5), FAKE_AGENT_SLEEP_BEFORE_RESULT
# (seconds to wait before the result line, for ceiling/stop tests),
# FAKE_AGENT_SLEEP_AT_END (seconds to wait after the last line),
# FAKE_AGENT_ARGV_LOG (file the argv, one value per line, and the stdin line
# are appended to).
set -u

HERE=$(cd "$(dirname "$0")" && pwd)

for arg in "$@"; do
  if [ "$arg" = "--version" ]; then
    echo "fake-agent 0.0.1"
    exit 0
  fi
done

SESSION=""
MCP_CONFIG=""
PROMPT_TOOL=""
prev=""
for arg in "$@"; do
  case "$prev" in
    --session-id | --resume) SESSION=$arg ;;
    --mcp-config) MCP_CONFIG=$arg ;;
    --permission-prompt-tool) PROMPT_TOOL=$arg ;;
  esac
  prev=$arg
done

STDIN_LINE=$(cat)

# SIGINT as the real CLI answers it: a result line for a stopped turn, exit 0.
# Waits below run as `sleep & wait` so the trap fires at once.
on_int() {
  printf '{"type":"result","subtype":"error_during_execution","is_error":true,"terminal_reason":"aborted_streaming","num_turns":1,"errors":[],"session_id":"%s"}\n' "$SESSION"
  exit 0
}
trap on_int INT

if [ -n "${FAKE_AGENT_ARGV_LOG:-}" ]; then
  {
    printf '%s\n' "$@"
    printf 'STDIN %s\n' "$STDIN_LINE"
  } >>"$FAKE_AGENT_ARGV_LOG"
fi

NAME=${FAKE_AGENT_FIXTURE:?FAKE_AGENT_FIXTURE is not set}
FIXTURE="$HERE/fixtures/$NAME.ndjson"
[ -f "$FIXTURE" ] || { echo "fake agent: no fixture $FIXTURE" >&2; exit 2; }
DELAY=$(awk "BEGIN { print ${FAKE_AGENT_DELAY_MS:-5} / 1000 }")

URL=""
AUTH=""
# --mcp-config takes a file (as the proxy passes it) or the JSON itself.
if [ -n "$MCP_CONFIG" ] && [ -f "$MCP_CONFIG" ]; then
  MCP_CONFIG=$(cat "$MCP_CONFIG")
fi
if [ -n "$MCP_CONFIG" ]; then
  URL=$(jq -r '.mcpServers.reactive_proxy.url // empty' <<<"$MCP_CONFIG")
  AUTH=$(jq -r '.mcpServers.reactive_proxy.headers.Authorization // empty' <<<"$MCP_CONFIG")
fi

MCP_SESSION=""

# The JSON-RPC result body of a POST, whether the server answered JSON or SSE.
mcp_post() {
  local body=$1 session_header=()
  [ -n "$MCP_SESSION" ] && session_header=(-H "Mcp-Session-Id: $MCP_SESSION")
  curl -s -m 900 -D "$WORK/headers" -X POST "$URL" \
    -H "Authorization: $AUTH" -H "Content-Type: application/json" \
    -H "Accept: application/json, text/event-stream" \
    "${session_header[@]+"${session_header[@]}"}" \
    --data "$body" | sed -n 's/^data: //p; /^{/p'
}

mcp_connect() {
  [ -n "$MCP_SESSION" ] && return
  mcp_post '{"jsonrpc":"2.0","id":0,"method":"initialize","params":{"protocolVersion":"2025-06-18","capabilities":{},"clientInfo":{"name":"fake-agent","version":"0.0.1"}}}' >/dev/null
  MCP_SESSION=$(tr -d '\r' <"$WORK/headers" | awk -F': ' 'tolower($1)=="mcp-session-id" {print $2}')
  mcp_post '{"jsonrpc":"2.0","method":"notifications/initialized"}' >/dev/null
}

# Calls tool $1 with arguments $2 (JSON); prints the first text content item
# and sets CALL_IS_ERROR.
mcp_call() {
  mcp_connect
  local req resp
  req=$(jq -cn --arg name "$1" --argjson args "$2" '{jsonrpc:"2.0",id:1,method:"tools/call",params:{name:$name,arguments:$args}}')
  resp=$(mcp_post "$req")
  CALL_IS_ERROR=$(jq -r 'if .error then "true" else (.result.isError // false | tostring) end' <<<"$resp")
  jq -r '.error.message // .result.content[0].text // ""' <<<"$resp"
}

WORK=$(mktemp -d)
trap 'rm -rf "$WORK"' EXIT

# Real answers keyed by tool_use_id, written when the tool_use is seen:
# $WORK/answer.<id> (text) and $WORK/error.<id> (true/false). Files, not an
# associative array: macOS ships bash 3.2.
mkdir -p "$WORK"

handle_tool_uses() {
  local line=$1 uses id name input text
  uses=$(jq -c '.message.content[]? | select(.type == "tool_use")' <<<"$line")
  [ -z "$uses" ] && return
  while IFS= read -r use; do
    id=$(jq -r .id <<<"$use")
    name=$(jq -r .name <<<"$use")
    input=$(jq -c .input <<<"$use")
    if [[ "$name" == mcp__reactive_proxy__* ]] && [ -n "$URL" ]; then
      mcp_call "${name#mcp__reactive_proxy__}" "$input" >"$WORK/answer.$id"
      echo "$CALL_IS_ERROR" >"$WORK/error.$id"
    elif [[ "$name" != mcp__* ]] && [ -n "$PROMPT_TOOL" ] && [ -n "$URL" ]; then
      text=$(mcp_call "${PROMPT_TOOL#mcp__reactive_proxy__}" \
        "$(jq -cn --arg t "$name" --argjson i "$input" --arg u "$id" '{tool_name:$t,input:$i,tool_use_id:$u}')")
      if [ "$(jq -r '.behavior // empty' <<<"$text" 2>/dev/null)" != "allow" ]; then
        (jq -r '.message // "Denied"' <<<"$text" 2>/dev/null || echo "$text") >"$WORK/answer.$id"
        echo true >"$WORK/error.$id"
      fi
    fi
  done <<<"$uses"
}

splice_tool_results() {
  local line=$1 id
  for id in $(jq -r '.message.content[]? | select(.type == "tool_result") | .tool_use_id' <<<"$line"); do
    if [ -f "$WORK/answer.$id" ]; then
      line=$(jq -c --arg id "$id" --arg text "$(cat "$WORK/answer.$id")" --argjson err "$(cat "$WORK/error.$id")" \
        '(.message.content[] | select(.type == "tool_result" and .tool_use_id == $id)) |= (.content = $text | .is_error = $err)' <<<"$line")
    fi
  done
  printf '%s\n' "$line"
}

while IFS= read -r raw || [ -n "$raw" ]; do
  line=${raw//SESSION_ID/$SESSION}
  type=$(jq -r '.type // empty' <<<"$line" 2>/dev/null)
  case "$type" in
    stream_event)
      printf '%s\n' "$line"
      sleep "$DELAY" &
      wait $!
      ;;
    assistant)
      printf '%s\n' "$line"
      handle_tool_uses "$line"
      ;;
    user)
      splice_tool_results "$line"
      ;;
    result)
      if [ -n "${FAKE_AGENT_SLEEP_BEFORE_RESULT:-}" ]; then
        sleep "$FAKE_AGENT_SLEEP_BEFORE_RESULT" &
        wait $!
      fi
      printf '%s\n' "$line"
      ;;
    *)
      printf '%s\n' "$line"
      ;;
  esac
done <"$FIXTURE"

# A turn that hangs after its last line (partial_text): until a signal.
if [ -n "${FAKE_AGENT_SLEEP_AT_END:-}" ]; then
  sleep "$FAKE_AGENT_SLEEP_AT_END" &
  wait $!
fi

[ -f "$HERE/fixtures/$NAME.stderr" ] && cat "$HERE/fixtures/$NAME.stderr" >&2
exit "$(cat "$HERE/fixtures/$NAME.exit" 2>/dev/null || echo 0)"
