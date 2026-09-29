defmodule ReactiveProxyWeb.Plugs.McpNormalizeInput do
  @moduledoc """
  Wraps `AshAi.Mcp.Router` to normalize MCP tool call arguments where `input`
  arrives as a JSON string instead of a decoded map.

  Works around a bug in ash_ai 0.5.0 where `AshAi.Tools.execute/3` assumes
  `arguments["input"]` is always a map, but some MCP clients (e.g. Claude Code
  HTTP transport) may send it as a JSON-encoded string.

  It also narrows the router's `:tools` allowlist per request to the tools
  whose feature flag is on (`ReactiveProxy.Features`): AshAi resolves both
  `tools/list` and `tools/call` through that list, so a flagged-off tool is
  neither advertised nor callable. The flag is read at request time, not
  compile time.

  `DELETE /mcp` ends a session: its entry in `ReactiveProxy.Mcp.SessionStore`
  is removed once AshAi accepts the termination.
  """

  require Logger

  use Plug.Router, copy_opts_to_assign: :router_opts

  alias AshAi.Mcp.Server
  alias ReactiveProxy.Mcp.SessionStore

  plug(Plug.Parsers,
    parsers: [:json],
    pass: ["application/json"],
    json_decoder: Jason
  )

  plug(:match)
  plug(:dispatch)

  post "/" do
    session_id = get_mcp_session_id(conn)
    params = normalize_params(conn.params)
    opts = Keyword.update(conn.assigns.router_opts, :tools, [], &available_tools/1)
    log_refused_call(params, conn.assigns.router_opts[:tools])
    Server.handle_post(conn, params, session_id, opts)
  end

  get "/" do
    session_id = get_mcp_session_id(conn)
    Server.handle_get(conn, session_id)
  end

  delete "/" do
    session_id = get_mcp_session_id(conn)
    conn = Server.handle_delete(conn, session_id)

    # AshAi answers 200 when it ends a session, and keeps no session state of
    # its own; the tenant this session had switched to is ours to forget.
    if conn.status == 200, do: SessionStore.delete(session_id)

    conn
  end

  match _ do
    send_resp(conn, 404, "Not found")
  end

  # Scenario tools, hidden while the unfinished Scenarios feature is off.
  @scenario_tools [
    :list_scenarios,
    :get_scenario,
    :create_scenario,
    :update_scenario,
    :delete_scenario,
    :run_scenario,
    :list_scenario_executions
  ]

  # Observatory tools, hidden while the Observatory is off — the same flag that
  # hides its tab and stops its workers, so a key cannot start a system, load
  # or conformance run on an installation that has the Observatory switched off.
  @observatory_tools [
    :list_system_test_files,
    :run_system_tests,
    :list_conformance_suites,
    :run_conformance_tests,
    :run_download_test,
    :list_load_test_options,
    :run_load_test,
    :list_observatory_targets,
    :list_observatory_schedules,
    :list_test_runs,
    :get_test_run,
    :get_test_run_failures,
    :get_test_run_metrics
  ]

  @doc """
  The subset of `tools` that is available right now: drops the scenario tools
  unless `ReactiveProxy.Features.scenarios_enabled?/0` and the Observatory
  tools unless `ReactiveProxy.Features.observatory_enabled?/0`.
  """
  @spec available_tools(list(atom()) | boolean()) :: list(atom()) | boolean()
  def available_tools(tools) when is_list(tools) do
    hidden = hidden_tools()
    Enum.reject(tools, &(&1 in hidden))
  end

  def available_tools(tools), do: tools

  # `{feature, enabled?, tools}` for each flag that gates MCP tools.
  defp gates do
    [
      {"scenarios", ReactiveProxy.Features.scenarios_enabled?(), @scenario_tools},
      {"observatory", ReactiveProxy.Features.observatory_enabled?(), @observatory_tools}
    ]
  end

  defp hidden_tools do
    for {_feature, false, tools} <- gates(), tool <- tools, do: tool
  end

  # AshAi answers a call to a tool outside the allowlist with a generic
  # "tool not found"; log why, so a refused call is visible server-side.
  defp log_refused_call(%{"method" => "tools/call", "params" => %{"name" => name}}, tools)
       when is_binary(name) and is_list(tools) do
    for {feature, false, gated} <- gates(),
        Enum.any?(gated, &(Atom.to_string(&1) == name)) do
      Logger.warning(
        "[McpNormalizeInput] Refused MCP tool #{name}: #{feature} feature is disabled"
      )
    end

    :ok
  end

  defp log_refused_call(_params, _tools), do: :ok

  defp get_mcp_session_id(conn) do
    case get_req_header(conn, "mcp-session-id") do
      [session_id | _] -> session_id
      [] -> nil
    end
  end

  defp normalize_params(
         %{
           "method" => "tools/call",
           "params" => %{"arguments" => %{"input" => input} = args}
         } = msg
       )
       when is_binary(input) do
    case Jason.decode(input) do
      {:ok, decoded} when is_map(decoded) ->
        put_in(msg, ["params", "arguments"], Map.put(args, "input", decoded))

      _ ->
        msg
    end
  end

  defp normalize_params(params), do: params
end
