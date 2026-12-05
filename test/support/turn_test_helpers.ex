defmodule Alternera.TurnTestHelpers do
  @moduledoc """
  Starts a turn on the fake agent and collects its events, for
  `Alternera.Assistant.TurnTest` (async) and `TurnTimingTest` (serial).
  """

  # Test support reaches across the boundaries, so it is a boundary of its
  # own that checks nothing.
  use Boundary, top_level?: true, check: [in: false, out: false]

  import ExUnit.Assertions, only: [flunk: 1]

  alias Alternera.Assistant.Agent.Claude
  alias Alternera.Assistant.Turn
  alias Alternera.FakeAgent

  @doc "A turn's input for the fake agent, run in `dir`."
  def input(dir, overrides \\ %{}) do
    Map.merge(
      %{
        executable: FakeAgent.path(),
        session_id: "11111111-2222-4333-8444-555555555555",
        resume?: false,
        mcp_url: "http://127.0.0.1:1/mcp",
        key: "alternera_test_key",
        message: "hello",
        cwd: dir,
        stdin_path: Path.join(dir, "stdin.json"),
        stderr_path: Path.join(dir, "logs/conversation.stderr.log")
      },
      overrides
    )
  end

  @doc "Starts a turn of `fixture` owned by the caller; fake agent options split off."
  def start_turn(dir, fixture, opts \\ []) do
    {fake_opts, turn_opts} =
      Keyword.split(opts, [
        :sleep_before_result,
        :sleep_at_end,
        :argv_log,
        :input,
        :delay_ms,
        :int_no_result
      ])

    spec = Claude.spec(input(dir, Keyword.get(fake_opts, :input, %{})))

    spec = %{
      spec
      | env: spec.env ++ FakeAgent.fixture_env(fixture, Keyword.put_new(fake_opts, :delay_ms, 0))
    }

    {:ok, turn} = Turn.start(self(), spec, Keyword.put_new(turn_opts, :batch_ms, 20))
    turn
  end

  @doc "The turn's events until it is done or fails, with how it ended."
  def collect(turn, acc \\ []) do
    receive do
      {:turn_event, ^turn, event} -> collect(turn, [event | acc])
      {:turn_done, ^turn, info} -> {Enum.reverse(acc), {:done, info}}
      {:turn_error, ^turn, reason} -> {Enum.reverse(acc), {:error, reason}}
    after
      15_000 -> flunk("turn did not finish; got #{inspect(Enum.reverse(acc))}")
    end
  end

  @doc "A fresh folder for the test's turns, removed when it exits."
  def turn_dir(_context) do
    dir = Path.join(System.tmp_dir!(), "assistant_turn_#{System.unique_integer([:positive])}")
    File.mkdir_p!(dir)
    ExUnit.Callbacks.on_exit(fn -> File.rm_rf(dir) end)
    %{dir: dir}
  end
end
