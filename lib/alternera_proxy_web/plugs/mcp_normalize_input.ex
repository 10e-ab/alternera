defmodule AlterneraProxyWeb.Plugs.McpNormalizeInput do
  @moduledoc """
  Wraps `AshAi.Mcp.Router` to normalize MCP tool call arguments where `input`
  arrives as a JSON string instead of a decoded map.

  Works around a bug in ash_ai 0.5.0 where `AshAi.Tools.execute/3` assumes
  `arguments["input"]` is always a map, but some MCP clients (e.g. Claude Code
  HTTP transport) may send it as a JSON-encoded string.

  It also narrows the router's `:tools` allowlist per request to the tools
  whose feature flag is on (`AlterneraProxy.Features`): AshAi resolves both
  `tools/list` and `tools/call` through that list, so a flagged-off tool is
  neither advertised nor callable. The flag is read at request time, not
  compile time.

  After the feature gates comes the assistant's narrowing
  (`AlterneraProxy.Assistant.ToolScope`): a conversation key loses the
  tools its tenant's `assistant_data_access` level does not allow, and any
  other key loses `assistant_permission` and `propose_form_values`, which
  only the assistant calls. Both are also gated on the `:assistant` feature.

  `DELETE /mcp` ends a session: its entry in `AlterneraProxy.Mcp.SessionStore`
  is removed once AshAi accepts the termination.
  """

  require Logger

  use Plug.Router, copy_opts_to_assign: :router_opts

  alias AlterneraProxy.Accounts.ApiKey
  alias AlterneraProxy.Assistant.ToolScope
  alias AlterneraProxy.Licensing
  alias AlterneraProxy.Mcp.SessionStore
  alias AlterneraProxy.Settings
  alias AshAi.Mcp.Server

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
    key = ApiKey.from_actor(Ash.PlugHelpers.get_actor(conn))

    opts =
      Keyword.update(conn.assigns.router_opts, :tools, [], fn tools ->
        tools |> available_tools() |> narrow_for_key(key)
      end)

    log_refused_call(params, conn.assigns.router_opts[:tools])
    log_narrowed_call(params, opts[:tools], key)

    conn
    |> single_text_block_for_permission_answers(params)
    |> Server.handle_post(params, session_id, opts)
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
  unless `AlterneraProxy.Features.scenarios_enabled?/0` and the Observatory
  tools unless `AlterneraProxy.Features.observatory_enabled?/0`.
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
      {"scenarios", AlterneraProxy.Features.scenarios_enabled?(), @scenario_tools},
      {"observatory", AlterneraProxy.Features.observatory_enabled?(), @observatory_tools},
      {"assistant", Licensing.feature_enabled?(:assistant),
       [:assistant_permission, :propose_form_values]}
    ]
  end

  # The assistant's narrowing, after the feature gates (ToolScope). The
  # tenant's level is read per request, so a lowered level applies from the
  # assistant's next tool call.
  defp narrow_for_key(tools, key) when is_list(tools) do
    if ToolScope.conversation_key?(key) do
      ToolScope.narrow(tools, key, Settings.get_assistant_data_access(key.tenant_id))
    else
      ToolScope.narrow(tools, key, nil)
    end
  end

  defp narrow_for_key(tools, _key), do: tools

  defp log_narrowed_call(%{"method" => "tools/call", "params" => %{"name" => name}}, tools, key)
       when is_binary(name) and is_list(tools) do
    if ToolScope.conversation_key?(key) and not Enum.any?(tools, &(Atom.to_string(&1) == name)) do
      Logger.warning(
        "[McpNormalizeInput] Refused MCP tool #{name} for the assistant of conversation " <>
          "#{key.conversation_id}: not allowed at the tenant's assistant data-access level"
      )
    end

    :ok
  end

  defp log_narrowed_call(_params, _tools, _key), do: :ok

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

  # The coding agent accepts a permission-prompt answer only as exactly one
  # text block ("Expected a single text block param"); AshAi adds the map
  # again as `structuredContent`, which makes the agent refuse the answer and
  # fail the tool it asked about. Dropped from that one tool's response.
  defp single_text_block_for_permission_answers(
         conn,
         %{"method" => "tools/call", "params" => %{"name" => "assistant_permission"}}
       ) do
    register_before_send(conn, fn
      %{resp_body: nil} = conn ->
        conn

      conn ->
        %{
          conn
          | resp_body: conn.resp_body |> IO.iodata_to_binary() |> without_structured_content()
        }
    end)
  end

  defp single_text_block_for_permission_answers(conn, _params), do: conn

  # A JSON body, or an event stream whose `data:` lines are JSON; anything
  # else passes through.
  defp without_structured_content(body) do
    case Jason.decode(body) do
      {:ok, response} ->
        response |> drop_structured_content() |> Jason.encode!()

      {:error, _not_json} ->
        body
        |> String.split("\n")
        |> Enum.map_join("\n", fn
          "data: " <> json = line ->
            case Jason.decode(json) do
              {:ok, response} -> "data: " <> Jason.encode!(drop_structured_content(response))
              {:error, _} -> line
            end

          line ->
            line
        end)
    end
  end

  defp drop_structured_content(%{"result" => %{} = result} = response),
    do: %{response | "result" => Map.delete(result, "structuredContent")}

  defp drop_structured_content(response), do: response

  # The coding agent calls its permission-prompt tool with a fixed shape of
  # its own, `{tool_name, input, tool_use_id}` at the top level, where AshAi
  # expects a generic action's arguments under `"input"`. Its `input` is the
  # agent's tool input, not ours: it moves to `tool_input`. A call already
  # in AshAi's shape (no top-level `tool_name`) passes through.
  defp normalize_params(
         %{
           "method" => "tools/call",
           "params" => %{
             "name" => "assistant_permission",
             "arguments" => %{"tool_name" => _} = args
           }
         } = msg
       ) do
    tool_input =
      case args["input"] do
        input when is_binary(input) ->
          case Jason.decode(input) do
            {:ok, decoded} when is_map(decoded) -> decoded
            _ -> %{"raw" => input}
          end

        input ->
          input
      end

    wrapped = %{
      "input" => %{
        "tool_name" => args["tool_name"],
        "tool_input" => tool_input || %{},
        "tool_use_id" => args["tool_use_id"]
      }
    }

    put_in(msg, ["params", "arguments"], wrapped)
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
