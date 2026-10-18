#!/usr/bin/env bash
# Spec 057 spike (T001): how the coding agent CLI behaves when the proxy
# drives it one turn at a time. Not shipped behaviour; the findings are
# written into the assistant chapter of the internals guide.
#
#   scripts/assistant_spike.sh <step>
#
# Steps:
#   stdin       one stream-json user line on stdin, stdin closed
#   positional  the prompt as the positional argument
#   permission  a Write through the permission tool (SPIKE_ANSWER=allow|deny|allow_obj)
#   idle        the permission tool sleeps SPIKE_SLEEP seconds (default 420);
#               SPIKE_IDLE_ENV=1 raises the CLI's MCP idle timeouts
#   sigint      SIGINT 4 s into a turn; prints the lines and the exit code
#   resume      --resume with an unknown session id
#   notools     --tools "": which tools the init line lists
#
# Output goes to $SPIKE_DIR (default /tmp/a057): <step>.ndjson, <step>.stderr,
# <step>.exit and spike_mcp.log (the MCP server's request log).
set -u

STEP=${1:?step}
SPIKE_DIR=${SPIKE_DIR:-/tmp/a057}
PORT=${SPIKE_PORT:-18057}
CLAUDE=${CLAUDE:-$(command -v claude)}
HERE=$(cd "$(dirname "$0")" && pwd)

mkdir -p "$SPIKE_DIR/work"
export SPIKE_LOG="$SPIKE_DIR/spike_mcp.log"

start_mcp() {
  SPIKE_SLEEP=${SPIKE_SLEEP:-0} SPIKE_ANSWER=${SPIKE_ANSWER:-allow} \
    python3 -I "$HERE/assistant_spike_mcp.py" "$PORT" &
  MCP_PID=$!
  trap 'kill $MCP_PID 2>/dev/null' EXIT
  sleep 0.5
}

# SPIKE_SERVER_TIMEOUT sets the server entry's own `timeout` (ms), the
# per-server tool-call limit the CLI otherwise caps at 60 s.
TIMEOUT_FIELD=""
[ -n "${SPIKE_SERVER_TIMEOUT:-}" ] && TIMEOUT_FIELD=",\"timeout\":$SPIKE_SERVER_TIMEOUT"
MCP_CONFIG="{\"mcpServers\":{\"spike\":{\"type\":\"http\",\"url\":\"http://127.0.0.1:$PORT/mcp\",\"headers\":{\"Authorization\":\"Bearer spike\"}$TIMEOUT_FIELD}}}"
BASE=(-p --output-format stream-json --verbose --input-format stream-json --mcp-config "$MCP_CONFIG")

# The environment a turn gets: no inherited model-provider credentials.
clean_env=(env -u ANTHROPIC_API_KEY -u ANTHROPIC_AUTH_TOKEN -u CLAUDE_CODE_OAUTH_TOKEN)

run() {
  local out="$SPIKE_DIR/$STEP"
  (cd "$SPIKE_DIR/work" && "${clean_env[@]}" "$@" >"$out.ndjson" 2>"$out.stderr")
  echo $? >"$out.exit"
  echo "exit $(cat "$out.exit"); $(wc -l <"$out.ndjson") lines in $out.ndjson"
}

user_line() {
  printf '{"type":"user","message":{"role":"user","content":%s}}\n' "$(printf '%s' "$1" | python3 -I -c 'import json,sys; print(json.dumps(sys.stdin.read()))')"
}

case "$STEP" in
  stdin)
    start_mcp
    user_line "Say hello in one short sentence." >"$SPIKE_DIR/stdin.in"
    run "$CLAUDE" "${BASE[@]}" --tools "" <"$SPIKE_DIR/stdin.in"
    ;;
  positional)
    start_mcp
    # The prompt goes first: --tools takes a variable number of values and
    # swallows a positional argument that follows it.
    run "$CLAUDE" "Say hello in one short sentence." -p --output-format stream-json --verbose \
      --mcp-config "$MCP_CONFIG" --tools "" </dev/null
    ;;
  permission | idle)
    [ "$STEP" = idle ] && export SPIKE_SLEEP=${SPIKE_SLEEP:-420}
    start_mcp
    rm -f "$SPIKE_DIR/work/x.txt"
    extra_env=()
    if [ "${SPIKE_IDLE_ENV:-0}" = 1 ]; then
      extra_env=(CLAUDE_CODE_MCP_TOOL_IDLE_TIMEOUT=660000 CLAUDE_CODE_MCP_AUTO_BACKGROUND_MS=660000)
    fi
    run env "${extra_env[@]+"${extra_env[@]}"}" "$CLAUDE" "${BASE[@]}" \
      --tools default --permission-mode "${SPIKE_MODE:-manual}" --permission-prompts host \
      --permission-prompt-tool mcp__spike__assistant_permission \
      <<<"$(user_line "Create the file x.txt in the current directory containing the single line: spike. Use the Write tool. Do nothing else.")"
    if [ -f "$SPIKE_DIR/work/x.txt" ]; then echo "x.txt written: $(cat "$SPIKE_DIR/work/x.txt")"; else echo "x.txt NOT written"; fi
    ;;
  sigint)
    start_mcp
    out="$SPIKE_DIR/sigint"
    (cd "$SPIKE_DIR/work" && exec "${clean_env[@]}" "$CLAUDE" "${BASE[@]}" --include-partial-messages --tools "" \
      <<<"$(user_line "Count from 1 to 200, one number per line, with a short word after each.")" \
      >"$out.ndjson" 2>"$out.stderr") &
    pid=$!
    sleep "${SPIKE_SIGINT_AFTER:-6}"
    kill -INT "$pid"
    wait "$pid"
    echo $? >"$out.exit"
    echo "exit $(cat "$out.exit"); last line type: $(tail -1 "$out.ndjson" | cut -c1-120)"
    ;;
  resume)
    start_mcp
    run "$CLAUDE" "${BASE[@]}" --tools "" --resume 00000000-0000-4000-8000-000000000057 <<<"$(user_line hello)"
    cat "$SPIKE_DIR/resume.stderr"
    ;;
  notools)
    start_mcp
    run "$CLAUDE" "${BASE[@]}" --tools "" <<<"$(user_line "Reply with the word ok.")"
    head -1 "$SPIKE_DIR/notools.ndjson" | python3 -I -c 'import json,sys; d=json.load(sys.stdin); print("tools:", d.get("tools")); print("mcp:", d.get("mcp_servers"))'
    ;;
  *)
    echo "unknown step $STEP" >&2
    exit 2
    ;;
esac
