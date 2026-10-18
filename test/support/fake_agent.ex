defmodule ReactiveProxy.FakeAgent do
  @moduledoc """
  The fake coding agent the assistant tests spawn instead of the real CLI
  (`test/support/fake_agent/fake_agent.sh`, fixtures beside it). See the
  script's header for what it replays and which turns call the proxy's MCP
  endpoint for real.

  Fixtures: `simple_text`, `tool_call`, `permission_roundtrip`,
  `mcp_failed`, `no_result_exit_1`, `unknown_session`, `partial_text`
  (the start of `simple_text`: text streams, no message line, no result)
  `delete_call` (`tool_call` with the call made to `delete_pipeline`, a
  tool that needs a card) and `auto_mode` (`simple_text` from an agent
  whose init line reports permission mode "auto").
  """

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
  (seconds), `:argv_log` (file the script appends its argv and stdin to).
  """
  @spec fixture_env(String.t(), keyword()) :: [{charlist(), charlist()}]
  def fixture_env(name, opts \\ []) do
    [
      {"FAKE_AGENT_FIXTURE", name},
      {"FAKE_AGENT_DELAY_MS", opts[:delay_ms] && to_string(opts[:delay_ms])},
      {"FAKE_AGENT_SLEEP_BEFORE_RESULT",
       opts[:sleep_before_result] && to_string(opts[:sleep_before_result])},
      {"FAKE_AGENT_SLEEP_AT_END", opts[:sleep_at_end] && to_string(opts[:sleep_at_end])},
      {"FAKE_AGENT_ARGV_LOG", opts[:argv_log]}
    ]
    |> Enum.reject(fn {_key, value} -> is_nil(value) end)
    |> Enum.map(fn {key, value} -> {String.to_charlist(key), String.to_charlist(value)} end)
  end
end
