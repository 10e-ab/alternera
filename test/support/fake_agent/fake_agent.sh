#!/usr/bin/env bash
# Fake coding agent for the assistant tests (spec 057). It stands in for the
# agent's CLI: the proxy spawns it with the same argv and stdin as the real
# one, and it replays a recorded turn from fixtures/<FAKE_AGENT_FIXTURE>.ndjson
# (recorded by scripts/assistant_record_fixture.sh).
#
# This script keeps what needs a shell: `--version` ("fake-agent 0.0.1"),
# reading the stdin line to EOF as the real CLI does, the argv log, and the
# answer to SIGINT. The replay itself, the JSON and the real MCP calls are
# fake_agent.escript (see its header), so the suite needs nothing the BEAM
# does not bring: no jq or curl on the CI image.
#
# Env: FAKE_AGENT_FIXTURE (required unless --version), FAKE_AGENT_DELAY_MS,
# FAKE_AGENT_SLEEP_BEFORE_RESULT, FAKE_AGENT_SLEEP_AT_END (read by the
# escript), FAKE_AGENT_ARGV_LOG (file the argv, one value per line, and the
# stdin line are appended to), FAKE_AGENT_INT_NO_RESULT (set: SIGINT exits
# 130 with no result line, as the real CLI does while it is starting).
set -u

HERE=$(cd "$(dirname "$0")" && pwd)

for arg in "$@"; do
  if [ "$arg" = "--version" ]; then
    echo "fake-agent 0.0.1"
    exit 0
  fi
done

# The one-shot run for a suggested next message (`Agent.Claude.suggest/5`):
# the prompt comes on stdin; the answer is fixed, and only given when the
# conversation (its `<user>` tag) arrived there. A conversation that still
# holds the word "forgotten" gets an answer that says so.
for arg in "$@"; do
  if [ "$arg" = "--no-session-persistence" ]; then
    input=$(cat)
    case "$input" in
      *forgotten*) echo "Ask about the forgotten topic" ;;
      *"<user>"*) echo "Run the fake check again" ;;
    esac
    exit 0
  fi
done

SESSION=""
prev=""
for arg in "$@"; do
  case "$prev" in
    --session-id | --resume) SESSION=$arg ;;
  esac
  prev=$arg
done

STDIN_LINE=$(cat)

if [ -n "${FAKE_AGENT_ARGV_LOG:-}" ]; then
  {
    printf '%s\n' "$@"
    printf 'STDIN %s\n' "$STDIN_LINE"
  } >>"$FAKE_AGENT_ARGV_LOG"
fi

: "${FAKE_AGENT_FIXTURE:?FAKE_AGENT_FIXTURE is not set}"

# SIGINT as the real CLI answers it: a result line for a stopped turn, exit 0.
on_int() {
  kill -KILL "$REPLAY" 2>/dev/null
  wait "$REPLAY" 2>/dev/null
  if [ -n "${FAKE_AGENT_INT_NO_RESULT:-}" ]; then
    exit 130
  fi
  printf '{"type":"result","subtype":"error_during_execution","is_error":true,"terminal_reason":"aborted_streaming","num_turns":1,"errors":[],"session_id":"%s"}\n' "$SESSION"
  exit 0
}
trap on_int INT

# In the background, so `wait` returns at once when SIGINT arrives.
escript "$HERE/fake_agent.escript" "$@" </dev/null &
REPLAY=$!
wait "$REPLAY"
