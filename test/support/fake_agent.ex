defmodule Alternera.FakeAgent do
  @moduledoc """
  The fake coding agent the assistant tests spawn instead of the real CLI
  (`test/support/fake_agent/fake_agent.sh`, fixtures beside it). See the
  script's header for what it replays and which turns call the proxy's MCP
  endpoint for real.

  Fixtures: `simple_text`, `tool_call`, `permission_roundtrip`,
  `mcp_failed`, `no_result_exit_1`, `unknown_session`, `partial_text`
  (the start of `simple_text`: text streams, no message line, no result)
  `delete_call` (`tool_call` with the call made to `delete_pipeline`, a
  tool that needs a card), `auto_mode` (`simple_text` from an agent
  whose init line reports permission mode "auto") and `propose_form`
  (`delete_call` made to `propose_form_values` for the rate-limit form,
  with one field the assistant may not fill, answered with `app:` links;
  spec 058) and `edit_pipeline` (joins the draft of the pipeline in the
  `:document_id` option, sets its description, saves it: scenario 4).
  The real agent wraps a proxy tool's arguments as `{"input": {...}}`,
  and so do the fixtures.
  """

  alias Alternera.FakeAgent.Server

  @dir Path.expand("fake_agent", __DIR__)

  @doc "Absolute path of the fake agent script."
  @spec path() :: String.t()
  def path, do: Path.join(@dir, "fake_agent.sh")

  @doc "Absolute path of a fixture's NDJSON file."
  @spec fixture_path(String.t()) :: String.t()
  def fixture_path(name), do: Path.join([@dir, "fixtures", name <> ".ndjson"])

  @doc "The fixture's lines, without newlines."
  @spec fixture_lines(String.t()) :: [String.t()]
  def fixture_lines(name) do
    name |> fixture_path() |> File.read!() |> String.split("\n", trim: true)
  end

  @doc """
  The environment entries that make the script replay `name`, as
  `{charlist, charlist}` pairs for `Port.open/2`'s `:env`. `opts`:
  `:delay_ms` (pause between stream events), `:sleep_before_result`
  (seconds), `:argv_log` (file the script appends its argv and stdin to),
  `:document_id` (what `${DOCUMENT_ID}` in a fixture becomes),
  `:int_no_result` (true: SIGINT exits 130 with no result line),
  `:hold` (a path from `hold/0`: every result line waits until
  `release/1` writes it), `:replay` (`:server`, the default: the replay
  runs in this VM, `Alternera.FakeAgent.Server`; `:escript`: in a BEAM of
  its own, as outside the tests).
  """
  @spec fixture_env(String.t(), keyword()) :: [{charlist(), charlist()}]
  def fixture_env(name, opts \\ []) do
    [
      {"FAKE_AGENT_FIXTURE", name},
      {"FAKE_AGENT_DELAY_MS", opts[:delay_ms] && to_string(opts[:delay_ms])},
      {"FAKE_AGENT_SLEEP_BEFORE_RESULT",
       opts[:sleep_before_result] && to_string(opts[:sleep_before_result])},
      {"FAKE_AGENT_SLEEP_AT_END", opts[:sleep_at_end] && to_string(opts[:sleep_at_end])},
      {"FAKE_AGENT_ARGV_LOG", opts[:argv_log]},
      {"FAKE_AGENT_DOCUMENT_ID", opts[:document_id]},
      {"FAKE_AGENT_INT_NO_RESULT", opts[:int_no_result] && "1"},
      {"FAKE_AGENT_HOLD_FILE", opts[:hold]},
      {"FAKE_AGENT_REPLAY_PORT",
       Keyword.get(opts, :replay, :server) == :server &&
         to_string(Server.port())}
    ]
    |> Enum.reject(fn {_key, value} -> value in [nil, false] end)
    |> Enum.map(fn {key, value} -> {String.to_charlist(key), String.to_charlist(value)} end)
  end

  @doc """
  A fresh path for `fixture_env/2`'s `:hold`, removed when the test ends.
  A turn holds before its result line until `release/1`: the test waits
  on what it needs to see mid-turn, not on a fixed sleep. Call it from the
  test process.
  """
  @spec hold() :: String.t()
  def hold do
    path =
      Path.join(System.tmp_dir!(), "fake_agent_hold_#{System.unique_integer([:positive])}")

    ExUnit.Callbacks.on_exit(fn -> File.rm(path) end)
    path
  end

  @doc "Lets every turn held on `path` (and every later one) write its result."
  @spec release(String.t()) :: :ok
  def release(path), do: File.write!(path, "")

  @doc """
  Stops the conversation servers `owner` started, directly or through a
  process that lists it in `$callers` (a LiveView, a task), and waits for
  the turn each was running to exit. Call it
  before removing the assistant folder a test set: a turn is not linked to
  its server and may open its agent's port after the server is gone, and a
  `cd` into a removed folder takes the VM down. An async test passes its
  own pid (captured in the test: `on_exit` runs in another process), so it
  leaves the servers of the tests beside it alone.
  """
  @spec stop_conversations(pid()) :: :ok
  def stop_conversations(owner) when is_pid(owner) do
    supervisor = Alternera.Assistant.ConversationSupervisor

    for {_id, server, _type, _modules} <- DynamicSupervisor.which_children(supervisor),
        is_pid(server),
        owner in Alternera.ScopedEnv.callers_of(server) do
      turn =
        try do
          case :sys.get_state(server) do
            %{turn: %{pid: pid}} when is_pid(pid) -> pid
            _no_turn -> nil
          end
        catch
          :exit, _gone -> nil
        end

      ref = turn && Process.monitor(turn)
      DynamicSupervisor.terminate_child(supervisor, server)

      if ref do
        receive do
          {:DOWN, ^ref, :process, _pid, _reason} -> :ok
        after
          10_000 -> :ok
        end
      end
    end

    :ok
  end
end
