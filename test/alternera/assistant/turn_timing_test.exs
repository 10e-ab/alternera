defmodule Alternera.Assistant.TurnTimingTest do
  @moduledoc """
  The turn's timers: the exit wait after a result line, the ceiling on
  silence, the hard limit and Stop, each proved against the fake agent's
  pauses. The rest of the turn is tested async in `TurnTest`.
  """
  # async: false — each test races a timer of a few hundred ms against the
  # fake agent's pauses and signals; a loaded async phase stretches those
  # and makes the timings flaky.
  use ExUnit.Case, async: false

  import Alternera.TurnTestHelpers

  alias Alternera.Assistant.Turn

  setup :turn_dir

  # A subagent left working in the background: the agent's first result
  # line is not its last, and ending it 10 s after that line killed the
  # subagent. The quiet stretch (400 ms) is past the exit wait (200 ms).
  test "a background task keeps the turn alive past a result line; its end is an event", %{
    dir: dir
  } do
    turn = start_turn(dir, "background_task", exit_wait_ms: 200)
    {events, {:done, info}} = collect(turn)

    assert {:task_started,
            %{task_id: "task-1", backgrounded?: true, description: "Fix the checker"}} =
             Enum.find(events, &match?({:task_started, _}, &1))

    assert {:task_ended, %{task_id: "task-1", status: "failed", summary: summary}} =
             Enum.find(events, &match?({:task_ended, _}, &1))

    assert summary =~ "Two tests failed"

    assert {:assistant, %{text: "It failed: two tests."}} =
             Enum.find(events, &match?({:assistant, %{text: "It failed" <> _}}, &1))

    assert info.exit_status == 0
    assert info.result.num_turns == 3
  end

  # A resumed session first answers a task's notification left from before
  # (the CLI's own "No response requested.", model <synthetic>), then the
  # user's message after a model call that writes nothing for a while: the
  # notification's result line ended the turn, and the user's answer with it.
  test "the CLI's answer to a task notification is skipped, and the user's answer kept", %{
    dir: dir
  } do
    turn = start_turn(dir, "notification_then_message", exit_wait_ms: 200)
    {events, {:done, info}} = collect(turn)

    refute Enum.any?(events, &match?({:assistant, %{text: "No response requested."}}, &1))
    assert Enum.any?(events, &match?({:assistant, %{text: "Here is the real answer."}}, &1))
    assert info.exit_status == 0
    assert info.result.num_turns == 1
    assert info.result.text == "Here is the real answer."
  end

  # A leftover child holds stdout open: with no task running and nothing
  # written, the agent is still ended once the wait after its result is over.
  test "an agent that does not exit after its result is ended", %{dir: dir} do
    turn = start_turn(dir, "simple_text", sleep_at_end: 5, exit_wait_ms: 100, grace_ms: 200)
    started = System.monotonic_time(:millisecond)
    {_events, {:done, info}} = collect(turn)

    assert info.result.subtype == "success"
    assert info.exit_status != 0
    assert System.monotonic_time(:millisecond) - started < 4_000
  end

  # The same notification closed by a bare result line (no synthetic text,
  # nothing queued, 0 agent turns): the user's queued message after it was
  # lost when the model thought longer than the exit wait.
  test "a result with no agent turns does not end the turn", %{dir: dir} do
    turn = start_turn(dir, "bare_notification_result", exit_wait_ms: 200)
    {events, {:done, info}} = collect(turn)

    assert Enum.any?(events, &match?({:assistant, %{text: "Here is the real answer."}}, &1))
    assert info.exit_status == 0
    assert info.result.num_turns == 1
  end

  # A background task reports only when it ends: the silence while it works
  # (400 ms) is past the ceiling (300 ms, well above the fake agent's
  # start-up), and the turn goes on.
  test "silence does not count against the ceiling while a background task runs", %{dir: dir} do
    turn = start_turn(dir, "background_task", exit_wait_ms: 200, ceiling_ms: 300)
    assert {_events, {:done, info}} = collect(turn)
    assert info.result.num_turns == 3
  end

  # A foreground task ends with its tool call, maybe without a notification:
  # it does not hold the exit wait after the agent's last result.
  test "a foreground task does not keep a hung agent alive", %{dir: dir} do
    turn = start_turn(dir, "foreground_task", sleep_at_end: 5, exit_wait_ms: 100, grace_ms: 200)
    started = System.monotonic_time(:millisecond)
    assert {_events, {:done, info}} = collect(turn)
    assert info.exit_status != 0
    assert System.monotonic_time(:millisecond) - started < 4_000
  end

  test "stop: SIGINT, the agent writes a stopped result and the turn is done", %{dir: dir} do
    turn = start_turn(dir, "simple_text", sleep_before_result: 30)
    assert_receive {:turn_event, ^turn, {:assistant, _}}, 5_000

    started = System.monotonic_time(:millisecond)
    Turn.stop(turn)
    {_events, {:done, info}} = collect(turn)

    assert info.stopped?
    assert info.result.terminal_reason == "aborted_streaming"
    assert System.monotonic_time(:millisecond) - started < 6_000
  end

  # A Stop while the agent is still starting: it exits 130 with no result
  # line. That is the user's Stop, not a failure with an exit status.
  test "stop before the agent wrote a result is a stopped turn, not a failure", %{dir: dir} do
    turn = start_turn(dir, "simple_text", sleep_before_result: 30, int_no_result: true)
    assert_receive {:turn_event, ^turn, {:assistant, _}}, 5_000

    Turn.stop(turn)
    {_events, {:done, info}} = collect(turn)

    assert info.stopped?
    assert info.exit_status == 130
    assert %{is_error: false, num_turns: 0, terminal_reason: "aborted_streaming"} = info.result
  end

  # The ceiling is silence, not age: an agent that keeps writing (a long
  # subagent in the foreground, a test run) is not cut off mid-work.
  test "an agent that keeps writing runs past the ceiling", %{dir: dir} do
    # Ten stream lines 50 ms apart run 500 ms, past the 400 ms ceiling,
    # while each gap stays an eighth of it, the ratio that held on a busy
    # CI runner (which once stretched a 60 ms gap past 300 ms).
    turn = start_turn(dir, "simple_text", delay_ms: 50, ceiling_ms: 400)
    assert {_events, {:done, info}} = collect(turn)
    refute info.stopped?
  end

  # ...up to the turn's hard limit, which stops even a busy agent.
  test "the hard limit stops an agent that keeps writing", %{dir: dir} do
    # The limit is checked when the ceiling's timer fires (150 ms): ten
    # lines 30 ms apart are still being written then, past the 100 ms limit.
    turn = start_turn(dir, "simple_text", delay_ms: 30, ceiling_ms: 150, max_ms: 100)
    assert {_events, {:error, :ceiling}} = collect(turn)
  end

  test "the ceiling stops a turn that runs too long", %{dir: dir} do
    turn = start_turn(dir, "simple_text", sleep_before_result: 30, ceiling_ms: 150)
    assert {_events, {:error, :ceiling}} = collect(turn)
  end
end
