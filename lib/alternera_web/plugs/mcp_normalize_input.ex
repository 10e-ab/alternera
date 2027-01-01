defmodule AlterneraWeb.Plugs.McpNormalizeInput do
  @moduledoc """
  Wraps `AshAi.Mcp.Router` to normalize MCP tool call arguments where `input`
  arrives as a JSON string instead of a decoded map.

  Works around a bug in ash_ai 0.5.0 where `AshAi.Tools.execute/3` assumes
  `arguments["input"]` is always a map, but some MCP clients (e.g. Claude Code
  HTTP transport) may send it as a JSON-encoded string.

  It also narrows the router's `:tools` allowlist per request to the tools
  whose feature flag is on (`Alternera.Features`): AshAi resolves both
  `tools/list` and `tools/call` through that list, so a flagged-off tool is
  neither advertised nor callable. The flag is read at request time, not
  compile time. A plugin's tools (`Pipelines.PluginTools`) are kept only
  while the plugin is installed, read the same way.

  A conversation's call that the person is asked about each time
  (`Assistant.RequestWork.always_asks?/3`) runs only when they allowed that
  very call, whatever the agent did about the question; the answer goes to
  the tool in Ash's context as `person_allowed: true`. A conversation key's
  JSON-RPC batch is refused, since these checks read one call.

  After the feature gates comes the assistant's narrowing
  (`Alternera.Assistant.ToolScope`): a conversation key loses the
  tools its tenant's `assistant_data_access` level does not allow, and any
  other key loses `assistant_permission` and `propose_form_values`, which
  only the assistant calls. Both are also gated on the `:assistant` feature.

  A `tools/list` answer is sent with each tool's description as the
  request's tenant edited it (`Alternera.Assistant.ContextOverrides`,
  `rewrite_tool_descriptions/2`), for every client but those of
  `Folders.shipped_context_only?/1`, and without the
  tools the tenant turned off (`Assistant.ContextSwitch`): those leave the
  allowlist, so they are neither listed nor callable.

  A tool that was renamed still answers a client's own key under its old name
  (`Assistant.RenamedTools`).

  While the database is away (`Proxy.DatabaseHealth`) a session is opened and
  kept, and every tool call and list is answered at once with an error that
  says so (`answer_offline/3`).

  `DELETE /mcp` ends a session: its entry in `Alternera.Mcp.SessionStore`
  is removed when it is the calling key's user's, and the answer is 200, or
  400 without an `Mcp-Session-Id`.
  AshAi, which keeps no session state, is not asked.
  """

  require Logger

  use Plug.Router, copy_opts_to_assign: :router_opts

  alias Alternera.Accounts.ApiKey
  alias Alternera.Assistant.ContextOverrides
  alias Alternera.Assistant.Folders
  alias Alternera.Assistant.RenamedTools
  alias Alternera.Assistant.RequestWork
  alias Alternera.Assistant.ToolScope
  alias Alternera.AssistantTraffic
  alias Alternera.Licensing
  alias Alternera.Mcp.ChoiceArguments
  alias Alternera.Mcp.ResourceSearchTools
  alias Alternera.Mcp.ResourceTools
  alias Alternera.Mcp.SessionStore
  alias Alternera.Pipelines.PluginRegistry
  alias Alternera.Pipelines.PluginTools
  alias Alternera.Proxy.DatabaseHealth
  alias Alternera.Proxy.Preparations.HideAssistantTraffic
  alias Alternera.Resources.Registry, as: ResourceRegistry
  alias Alternera.Settings
  alias AlterneraWeb.FeatureSurfaces
  alias AshAi.Mcp.Server

  plug(Plug.Parsers,
    parsers: [:json],
    pass: ["application/json"],
    json_decoder: Jason
  )

  plug(:match)
  plug(:dispatch)

  post "/" do
    if DatabaseHealth.offline?(),
      do: answer_offline(conn, conn.params, get_mcp_session_id(conn)),
      else: answer(conn)
  end

  @offline "The database is offline. No tool can read or change anything until it is back; " <>
             "traffic goes on through the proxy. Try again later."

  # What opens a session and keeps it needs no database.
  @session_methods ["initialize", "ping", "notifications/initialized", "notifications/cancelled"]

  defp answer_offline(conn, %{"method" => method} = params, session_id)
       when method in @session_methods do
    opts = Keyword.put(conn.assigns.router_opts, :tools, [])
    Server.handle_post(conn, params, session_id, opts)
  end

  defp answer_offline(conn, %{"method" => "tools/call"} = params, _session_id) do
    Logger.warning("[McpNormalizeInput] Refused a tool call: the database is offline")
    tool_error(conn, params, @offline)
  end

  defp answer_offline(conn, params, _session_id) do
    Logger.warning(
      "[McpNormalizeInput] Refused #{inspect(params["method"])}: the database is offline"
    )

    body = %{
      "jsonrpc" => "2.0",
      "id" => params["id"],
      "error" => %{"code" => -32_603, "message" => @offline}
    }

    conn
    |> put_resp_content_type("application/json")
    |> send_resp(200, Jason.encode!(body))
  end

  defp answer(conn) do
    session_id = get_mcp_session_id(conn)
    key = ApiKey.from_actor(Ash.PlugHelpers.get_actor(conn))
    params = conn.params |> normalize_params() |> current_name(key)

    tenant_id = Ash.PlugHelpers.get_tenant(conn)
    off = disabled_tools(tenant_id)
    closed = FeatureSurfaces.tools_off(tenant_id)

    opts =
      Keyword.update(conn.assigns.router_opts, :tools, [], fn tools ->
        tools
        |> with_plugin_tools()
        |> available_tools()
        |> Enum.reject(&MapSet.member?(closed, &1))
        |> narrow_for_key(key)
        |> without_disabled(off)
      end)

    log_refused_call(params, conn.assigns.router_opts[:tools])
    log_narrowed_call(params, opts[:tools], key)
    log_disabled_call(params, off, tenant_id)
    closed_call = closed_call(params, closed, tenant_id)
    conversation? = ToolScope.conversation_key?(key)

    cond do
      conversation? and is_list(params["_json"]) ->
        Logger.warning(
          "[McpNormalizeInput] Refused a batch of conversation #{key.conversation_id}"
        )

        tool_error(conn, params, "Send one call at a time: a batch is not taken.")

      own_model_call?(params, key) ->
        refuse_own_model_call(conn, params, key)

      closed_call ->
        tool_error(conn, params, closed_call)

      refusal = choice_refusal(params, opts[:tools]) ->
        tool_error(conn, params, refusal)

      true ->
        run_allowed(conn, params, key, session_id, opts)
    end
  end

  # A renamed tool called by its old name (`Assistant.RenamedTools`), before
  # anything is asked of the name. Not for a conversation: what a person
  # allowed there is kept by the name the call had.
  defp current_name(%{"method" => "tools/call", "params" => %{"name" => name}} = params, key)
       when is_binary(name) do
    case RenamedTools.current(name) do
      ^name ->
        params

      now ->
        if ToolScope.conversation_key?(key),
          do: params,
          else: params |> current_input(name) |> put_in(["params", "name"], now)
    end
  end

  defp current_name(%{"_json" => calls} = params, key) when is_list(calls),
    do: %{params | "_json" => Enum.map(calls, &current_name(&1, key))}

  defp current_name(params, _key), do: params

  defp current_input(%{"params" => %{"arguments" => %{"input" => input}}} = params, name),
    do: put_in(params, ["params", "arguments", "input"], RenamedTools.current_input(name, input))

  defp current_input(params, _name), do: params

  # Last, since it uses up what the person allowed.
  defp run_allowed(conn, params, key, session_id, opts) do
    case person_allowed(params, key, opts[:tools]) do
      {:error, message} ->
        tool_error(conn, params, message)

      allowed ->
        conn
        |> put_allowed(allowed)
        |> single_text_block_for_permission_answers(params)
        |> with_tenant_tool_descriptions(params)
        |> Server.handle_post(params, session_id, opts)
    end
  end

  defp put_allowed(conn, :allowed) do
    context = Ash.PlugHelpers.get_context(conn) || %{}
    Ash.PlugHelpers.set_context(conn, Map.put(context, :person_allowed, true))
  end

  defp put_allowed(conn, :not_asked), do: conn

  # Asked only of a tool the key may call: any other is answered below.
  defp person_allowed(
         %{"method" => "tools/call", "params" => %{"name" => name} = call},
         key,
         tools
       )
       when is_binary(name) and is_list(tools) do
    if ToolScope.conversation_key?(key) and Enum.any?(tools, &(to_string(&1) == name)),
      do: RequestWork.person_allowed(key.conversation_id, name, call_input(call)),
      else: :not_asked
  end

  defp person_allowed(_params, _key, _tools), do: :not_asked

  defp call_input(%{"arguments" => %{"input" => %{} = input}}), do: input
  defp call_input(_call), do: %{}

  # A tool of a feature the tenant turned off (`Alternera.TenantFeatures`)
  # is not listed, and a call to one says why rather than "tool not found".
  defp closed_call(
         %{"method" => "tools/call", "params" => %{"name" => name}},
         closed,
         tenant_id
       )
       when is_binary(name) do
    if Enum.any?(closed, &(Atom.to_string(&1) == name)) do
      Logger.warning(
        "[McpNormalizeInput] Refused MCP tool #{name} in tenant #{tenant_id}: the tenant " <>
          "turned its feature off"
      )

      "The feature #{name} belongs to is turned off for this tenant. A tenant admin can " <>
        "turn it on under Admin, Features."
    end
  end

  defp closed_call(_params, _closed, _tenant_id), do: nil

  # A choice argument given a word it does not take is refused here with
  # the values it takes (`Mcp.ChoiceArguments`): past this point Ash says
  # only "is invalid" for a word that is no atom. Asked only of a tool the
  # key may call, so a refusal names no argument of one it may not.
  defp choice_refusal(
         %{
           "method" => "tools/call",
           "params" => %{"name" => name, "arguments" => %{"input" => %{} = input}}
         },
         tools
       )
       when is_binary(name) and is_list(tools) do
    if Enum.any?(tools, &(to_string(&1) == name)) do
      case ChoiceArguments.refusal(name, input) do
        nil ->
          nil

        text ->
          Logger.warning("[McpNormalizeInput] Refused MCP tool #{name}: #{text}")
          text
      end
    end
  end

  defp choice_refusal(_params, _tools), do: nil

  # A `tools/list` answer carries each tool's description as the tenant
  # edited it (`Assistant.ContextOverrides`, parts `tool:<name>`): the
  # answer is rewritten before it is sent, whatever client asked, so the
  # hosted assistant, an external client and a local model read the same
  # list. The tenant is the request's (`McpSessionTenant`). AshAi answers
  # as JSON or as one SSE `data:` frame; both are rewritten in place, and
  # an answer that does not decode is sent as it was.
  #
  # Two lists are not rewritten (`Assistant.Folders.shipped_context_only?/1`):
  # that of a super admin's own key, and that of a super admin's conversation
  # whose agent holds the file and command tools on the proxy's machine. A
  # tenant's admins write these descriptions, and their text must not steer
  # tools they may never have.
  defp with_tenant_tool_descriptions(conn, params) do
    tenant_id = Ash.PlugHelpers.get_tenant(conn)

    if tools_list?(params) and is_binary(tenant_id) and
         not Folders.shipped_context_only?(Ash.PlugHelpers.get_actor(conn)),
       do: Plug.Conn.register_before_send(conn, &rewrite_tool_descriptions(&1, tenant_id)),
       else: conn
  end

  defp tools_list?(%{"method" => "tools/list"}), do: true
  defp tools_list?(params) when is_list(params), do: Enum.any?(params, &tools_list?/1)
  defp tools_list?(_params), do: false

  @doc false
  def rewrite_tool_descriptions(conn, tenant_id) do
    body = IO.iodata_to_binary(conn.resp_body || "")

    rewritten =
      cond do
        ContextOverrides.for_tenant(tenant_id) == %{} ->
          body

        # A chunked answer has no body here: the list would go out with
        # the shipped descriptions. AshAi answers a list whole today; the
        # log says so the day it does not.
        body == "" ->
          Logger.warning(
            "[McpNormalizeInput] tools/list for tenant #{tenant_id} was sent without a " <>
              "body to rewrite (chunked?); the tenant's tool descriptions did not apply"
          )

          body

        String.starts_with?(body, ["{", "["]) ->
          case Jason.decode(body) do
            {:ok, decoded} -> reencode(decoded, describe(decoded, tenant_id), body)
            {:error, error} -> undecoded(body, tenant_id, error)
          end

        true ->
          body
          |> String.split("\n")
          |> Enum.map_join("\n", fn
            "data: " <> json = line ->
              case Jason.decode(json) do
                {:ok, decoded} ->
                  "data: " <> reencode(decoded, describe(decoded, tenant_id), json)

                {:error, error} ->
                  undecoded(line, tenant_id, error)
              end

            line ->
              line
          end)
      end

    Plug.Conn.resp(conn, conn.status, rewritten)
  end

  # An answer that does not decode goes out as it was, logged: the
  # tenant's descriptions did not apply to it.
  defp undecoded(text, tenant_id, error) do
    Logger.warning(
      "[McpNormalizeInput] tools/list for tenant #{tenant_id} did not decode as JSON, sent " <>
        "as it was without the tenant's tool descriptions: #{inspect(error)}"
    )

    text
  end

  # The body as it was when no description changed: nothing to re-encode.
  defp reencode(decoded, decoded, body), do: body
  defp reencode(_decoded, described, _body), do: Jason.encode!(described)

  defp describe(%{"result" => %{"tools" => tools} = result} = message, tenant_id)
       when is_list(tools),
       do: %{
         message
         | "result" => %{result | "tools" => ContextOverrides.apply_to_tools(tenant_id, tools)}
       }

  defp describe(messages, tenant_id) when is_list(messages),
    do: Enum.map(messages, &describe(&1, tenant_id))

  defp describe(message, _tenant_id), do: message

  get "/" do
    session_id = get_mcp_session_id(conn)
    Server.handle_get(conn, session_id)
  end

  # AshAi keeps no session state and refuses every DELETE (405) since 1.5,
  # but the tenant a session switched to is state of ours, so the
  # termination is answered here.
  delete "/" do
    case get_mcp_session_id(conn) do
      nil ->
        send_resp(conn, 400, "Missing Mcp-Session-Id")

      # Only the user the session belongs to ends it: the id alone, which
      # another key's holder may have learned, removes nothing. The answer is
      # the same either way, so it does not say whose an id is.
      session_id ->
        case Ash.PlugHelpers.get_actor(conn) do
          %{id: owner} -> SessionStore.delete(session_id, owner)
          _no_actor -> :ok
        end

        send_resp(conn, 200, "")
    end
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
  unless `Alternera.Features.scenarios_enabled?/0`, the Observatory
  tools unless `Alternera.Features.observatory_enabled?/0`, and a
  plugin's tools (`Pipelines.PluginTools`) unless the plugin is installed.
  """
  @spec available_tools(list(atom()) | boolean()) :: list(atom()) | boolean()
  def available_tools(tools) when is_list(tools) do
    hidden = hidden_tools()
    Enum.reject(tools, &(&1 in hidden))
  end

  def available_tools(tools), do: tools

  @doc "`available_tools/1`, without those of the features `tenant_id` has off."
  @spec available_tools(list(atom()), String.t()) :: list(atom())
  def available_tools(tools, tenant_id) do
    closed = FeatureSurfaces.tools_off(tenant_id)
    tools |> available_tools() |> Enum.reject(&MapSet.member?(closed, &1))
  end

  # The router lists the proxy's own tools; a plugin's (`Pipelines.PluginTools`)
  # join here, those of the plugins installed now, so the router does not
  # recompile with every plugin.
  defp with_plugin_tools(tools) when is_list(tools),
    do: tools ++ PluginTools.installed_names(PluginRegistry.all())

  defp with_plugin_tools(tools), do: tools

  # `{why, enabled?, tools}` for each gate on MCP tools; `why` is what the
  # refusal log says when it is shut.
  defp gates do
    [
      {"the scenarios feature is disabled", Alternera.Features.scenarios_enabled?(),
       @scenario_tools},
      {"the observatory feature is disabled", Alternera.Features.observatory_enabled?(),
       @observatory_tools},
      {"the assistant feature is disabled", Licensing.feature_enabled?(:assistant),
       [:assistant_permission, :propose_form_values, :propose_picture]},
      {"the resources feature is disabled or no resource package is installed",
       Alternera.Resources.available?() and ResourceRegistry.all() != [],
       ResourceTools.tools() ++ ResourceSearchTools.tools()},
      # A plugin's tools while the plugin is not installed (an experimental
      # one without `:experimental_plugins`).
      {"its plugin is not installed", false,
       PluginTools.names() -- PluginTools.installed_names(PluginRegistry.all())}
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

  # The tools the request's tenant turned off (`Assistant.ContextSwitch`,
  # items `tool:<name>`), read once per request and taken away from every
  # key alike, as a tool's edited description reaches every client. The
  # assistant's own tools are never among them, since the cards and the form
  # proposals depend on them: a switch's key cannot name them
  # (`Assistant.ContextSwitch.Item`), and they are taken out here too.
  @never_disabled ["assistant_permission", "propose_form_values", "propose_picture"]

  defp disabled_tools(tenant_id) when is_binary(tenant_id) do
    tenant_id
    |> ContextOverrides.disabled_names("tool:")
    |> MapSet.difference(MapSet.new(@never_disabled))
  end

  defp disabled_tools(_tenant_id), do: MapSet.new()

  defp without_disabled(tools, off) when is_list(tools) do
    if MapSet.size(off) == 0,
      do: tools,
      else: Enum.reject(tools, &MapSet.member?(off, Atom.to_string(&1)))
  end

  defp without_disabled(tools, _off), do: tools

  defp log_disabled_call(
         %{"method" => "tools/call", "params" => %{"name" => name}},
         off,
         tenant_id
       )
       when is_binary(name) do
    if MapSet.member?(off, name) do
      Logger.warning(
        "[McpNormalizeInput] Refused MCP tool #{name} in tenant #{tenant_id}: the tenant " <>
          "turned it off on its Assistant context page"
      )
    end

    :ok
  end

  defp log_disabled_call(_params, _off, _tenant_id), do: :ok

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

  # The assistant never reads its own model calls
  # (`Alternera.AssistantTraffic`). A read leaves them out
  # (`HideAssistantTraffic`); a tool call that names one by id is refused
  # here, before the tool runs, with a message that says why: every
  # argument named `exchange_id` or ending in `_exchange_id`, at any depth
  # of the arguments, and the search's `request_id`.
  defp own_model_call?(
         %{"method" => "tools/call", "params" => %{"name" => name} = call},
         key
       )
       when is_binary(name) do
    if ToolScope.conversation_key?(key) do
      call
      |> Map.get("arguments", %{})
      |> exchange_ids(name)
      |> Enum.any?(&HideAssistantTraffic.assistant_exchange?(key.tenant_id, &1))
    else
      false
    end
  end

  defp own_model_call?(_params, _key), do: false

  defp exchange_ids(arguments, tool, depth \\ 0)

  defp exchange_ids(arguments, tool, depth) when is_map(arguments) and depth < 4 do
    Enum.flat_map(arguments, fn
      {name, id} when is_binary(name) and is_binary(id) ->
        if exchange_id_argument?(name, tool), do: [id], else: []

      {_name, nested} ->
        exchange_ids(nested, tool, depth + 1)
    end)
  end

  defp exchange_ids(arguments, tool, depth) when is_list(arguments) and depth < 4,
    do: Enum.flat_map(arguments, &exchange_ids(&1, tool, depth + 1))

  defp exchange_ids(_arguments, _tool, _depth), do: []

  defp exchange_id_argument?("exchange_id", _tool), do: true
  defp exchange_id_argument?("request_id", "search_http_proxy_logs"), do: true
  defp exchange_id_argument?(name, _tool), do: String.ends_with?(name, "_exchange_id")

  defp refuse_own_model_call(conn, %{"params" => %{"name" => name}} = params, key) do
    Logger.warning(
      "[McpNormalizeInput] Refused MCP tool #{name} for the assistant of conversation " <>
        "#{key.conversation_id}: it names one of the assistant's own model calls"
    )

    tool_error(conn, params, AssistantTraffic.refusal())
  end

  # The answer of a tool that failed: a JSON-RPC result with `isError`, as
  # AshAi answers a tool's `{:error, message}`.
  defp tool_error(conn, params, text) do
    body = %{
      "jsonrpc" => "2.0",
      "id" => params["id"],
      "result" => %{
        "isError" => true,
        "content" => [%{"type" => "text", "text" => text}]
      }
    }

    conn
    |> put_resp_content_type("application/json")
    |> send_resp(200, Jason.encode!(body))
  end

  defp hidden_tools do
    for {_feature, false, tools} <- gates(), tool <- tools, do: tool
  end

  # AshAi answers a call to a tool outside the allowlist with a generic
  # "tool not found"; log why, so a refused call is visible server-side.
  defp log_refused_call(%{"method" => "tools/call", "params" => %{"name" => name}}, tools)
       when is_binary(name) and is_list(tools) do
    for {why, false, gated} <- gates(),
        Enum.any?(gated, &(Atom.to_string(&1) == name)) do
      Logger.warning("[McpNormalizeInput] Refused MCP tool #{name}: #{why}")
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
