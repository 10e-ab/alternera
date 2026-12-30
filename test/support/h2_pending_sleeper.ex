defmodule Alternera.H2PendingSleeper do
  @moduledoc """
  A step for the tests of the HTTP/2 codec's pending phases
  (`Proxy.Streaming.H2PendingDecisionTest`): it tells the test it is
  running (`{:sleeping, pid}`) and waits for its `:release`, or
  `sleep_ms/0` when no release comes. A test waits on the event, not on a
  guess at how long the step takes. The wait is long enough that a loaded
  machine does not run it out before the test has let the step go.

  The test it reports to is the one that set `:h2_pending_decision_gate`
  with `ScopedEnv.put_test_override/2`: the step runs in a task whose
  `$callers` lead back to that test, so concurrent tests each get their own
  steps' reports.
  """

  use Alternera.Plugin,
    id: "h2_pending_sleeper",
    name: "Sleeper",
    description: "Sleeps in the request phase.",
    directional: true

  alias Alternera.Plugin.Location

  @sleep_ms 10_000

  @doc "How long the step waits when the test does not release it first."
  def sleep_ms, do: @sleep_ms

  def init(settings), do: {:ok, settings}

  # The side comes from the section (`directional: true`); a body side
  # reads the side's own body, so the step runs in that body phase.
  def signature(%{"side" => side}, derived) when side in ["request_body", "response_body"] do
    own = %{in: Location.own_body(derived.direction), path: nil}
    %{derived | reads: derived.reads ++ [%{location: own, at: []}]}
  end

  def signature(_settings, derived), do: derived

  def call(_inputs, _opts, _context) do
    case Alternera.ScopedEnv.get(:h2_pending_decision_gate) do
      nil ->
        Process.sleep(@sleep_ms)

      test ->
        send(test, {:sleeping, self()})

        receive do
          :release -> :ok
        after
          @sleep_ms -> :ok
        end
    end

    {:ok, []}
  end

  def editor, do: __MODULE__
  def describe(_settings), do: "sleeper"
end
