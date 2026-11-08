defmodule AlterneraProxyWeb.Plugs.McpAssistantTrafficTest do
  @moduledoc """
  The assistant never reads its own recorded model calls
  (`AlterneraProxy.AssistantTraffic`): through the proxy's MCP endpoint, with
  a real conversation key, every tool that lists exchanges leaves them out
  and every tool that takes an exchange by id refuses one, saying why. A
  person's key still reads them.
  """

  # async: false — writes tenant settings into the global SettingsCache.
  use AlterneraProxyWeb.ConnCase, async: false

  import AlterneraProxy.TestHelpers

  alias AlterneraProxy.Assistant.Conversation
  alias AlterneraProxy.Assistant.ConversationKey
  alias AlterneraProxy.Assistant.PageContext
  alias AlterneraProxy.AssistantTraffic
  alias AlterneraProxy.ListFixtures
  alias AlterneraProxy.Mcp.SavedSearchTools

  setup %{conn: conn} do
    tenant = create_tenant()
    admin = create_user(%{is_super_admin: true})
    create_membership(admin, tenant, "tenant_admin")
    set_level(tenant, :unmasked)

    {:ok, conversation} = Conversation.start(%{tenant_id: tenant.id}, actor: admin)
    {:ok, _key, plaintext} = ConversationKey.mint(conversation, admin)
    person_key = create_api_key(admin, tenant, %{role: :tenant_admin})

    own =
      ListFixtures.create_http_exchange(tenant, %{
        method: "POST",
        url: "https://model.example.test/v1/messages",
        request_headers: %{
          AssistantTraffic.header() => "1",
          "x-api-key" => "[REDACTED]",
          "content-type" => "application/json"
        }
      })

    other =
      ListFixtures.create_http_exchange(tenant, %{
        method: "POST",
        url: "https://shop.example.test/v1/messages"
      })

    %{
      conn: authed(conn, plaintext),
      person_conn: authed(conn, person_key.__metadata__[:plaintext_api_key]),
      tenant: tenant,
      admin: admin,
      own: own,
      other: other
    }
  end

  defp authed(conn, plaintext) do
    conn
    |> put_req_header("authorization", "Bearer #{plaintext}")
    |> put_req_header("content-type", "application/json")
    |> put_req_header("accept", "application/json, text/event-stream")
  end

  defp set_level(tenant, level) do
    {:ok, tenant} =
      tenant
      |> Ash.Changeset.for_update(:update_masking, %{assistant_data_access: level})
      |> Ash.update(authorize?: false)

    AlterneraProxy.SettingsCache.update_tenant_settings_sync(tenant.id, tenant)
  end

  defp rpc(conn, method, params) do
    body = Jason.encode!(%{jsonrpc: "2.0", id: 1, method: method, params: params})
    conn |> post("/mcp", body) |> Map.fetch!(:resp_body) |> decode()
  end

  defp decode(body) do
    case Jason.decode(body) do
      {:ok, decoded} ->
        decoded

      {:error, _} ->
        body
        |> String.split("\n")
        |> Enum.find_value(fn
          "data: " <> json -> Jason.decode!(json)
          _ -> nil
        end)
    end
  end

  defp call(conn, name, input),
    do: rpc(conn, "tools/call", %{name: name, arguments: %{input: input}})

  # The tool's answer, decoded from its text block.
  defp answer(%{"result" => %{"isError" => false, "content" => [%{"text" => text} | _]}}),
    do: Jason.decode!(text)

  defp answer(response), do: flunk("tool failed: #{inspect(response)}")

  defp refusal?(%{"result" => %{"isError" => true, "content" => [%{"text" => text}]}}),
    do: text == AssistantTraffic.refusal()

  defp refusal?(_response), do: false

  defp ids(%{"logs" => logs}), do: Enum.map(logs, & &1["id"])

  describe "lists and searches" do
    test "search_http_proxy_logs leaves the assistant's model calls out", ctx do
      ids = ids(answer(call(ctx.conn, "search_http_proxy_logs", %{hours: 1})))

      assert ctx.other.id in ids
      refute ctx.own.id in ids
    end

    test "a person's key still finds them", ctx do
      ids = ids(answer(call(ctx.person_conn, "search_http_proxy_logs", %{hours: 1})))

      assert ctx.own.id in ids
      assert ctx.other.id in ids
    end

    test "a search on the marker header finds none", ctx do
      response =
        call(ctx.conn, "search_http_proxy_logs", %{
          hours: 1,
          headers_contain: AssistantTraffic.header()
        })

      assert ids(answer(response)) == []
    end

    test "get_http_traffic_timeline does not count them", ctx do
      assert %{"total" => 1} = answer(call(ctx.conn, "get_http_traffic_timeline", %{hours: 1}))

      assert %{"total" => 2} =
               answer(call(ctx.person_conn, "get_http_traffic_timeline", %{hours: 1}))
    end

    test "run_saved_search leaves them out", ctx do
      {:ok, saved} =
        SavedSearchTools
        |> Ash.ActionInput.for_action(
          :create_saved_search,
          %{
            name: "Messages",
            search_type: "http",
            query: %{
              "combinator" => "and",
              "conditions" => [
                %{"field" => "url", "operator" => "contains", "value" => "/v1/messages"}
              ]
            }
          },
          actor: with_api_key(ctx.admin, :tenant_admin),
          tenant: ctx.tenant.id
        )
        |> Ash.run_action()

      ids = ids(answer(call(ctx.conn, "run_saved_search", %{id: saved.id, hours: 1})))

      assert ctx.other.id in ids
      refute ctx.own.id in ids
    end
  end

  describe "by id" do
    test "search_http_proxy_logs by request_id is refused, saying why", ctx do
      assert refusal?(
               call(ctx.conn, "search_http_proxy_logs", %{hours: 1, request_id: ctx.own.id})
             )

      assert [_] =
               ids(
                 answer(
                   call(ctx.conn, "search_http_proxy_logs", %{
                     hours: 1,
                     request_id: ctx.other.id
                   })
                 )
               )
    end

    test "get_http_exchange_body refuses one, a person's key reads it", ctx do
      input = %{exchange_id: ctx.own.id, body_type: "request"}

      assert refusal?(call(ctx.conn, "get_http_exchange_body", input))
      refute refusal?(call(ctx.person_conn, "get_http_exchange_body", input))
    end

    test "every offered tool that takes an exchange id refuses one", ctx do
      %{"result" => %{"tools" => tools}} = rpc(ctx.conn, "tools/list", %{})

      taking_an_exchange =
        for tool <- tools,
            argument <- exchange_arguments(tool["inputSchema"]),
            do: {tool["name"], argument}

      names = Enum.map(taking_an_exchange, &elem(&1, 0))

      # The tools the guard is written for are among them.
      for name <- ~w(get_http_exchange_body create_test_from_exchange
                     create_pipeline_from_exchange preview_pipeline use_recorded_pipeline_call) do
        assert name in names, "#{name} is not offered or takes no exchange id"
      end

      for {name, argument} <- taking_an_exchange do
        assert refusal?(call(ctx.conn, name, %{argument => ctx.own.id})),
               "#{name}(#{argument}) did not refuse the assistant's own model call"
      end
    end
  end

  describe "a pipeline linked to one" do
    test "previewing it without an exchange_id refuses the copy, a person's key previews", ctx do
      pipeline =
        AlterneraProxy.Pipelines.Pipeline
        |> Ash.Changeset.for_create(
          :create,
          %{
            tenant_id: ctx.tenant.id,
            name: "From the model call",
            host_pattern: "model.example.test",
            source_exchange_id: ctx.own.id
          },
          authorize?: false,
          tenant: ctx.tenant.id
        )
        |> Ash.create!()

      input = %{pipeline_id: pipeline.id}

      assert %{"result" => %{"isError" => true, "content" => [%{"text" => text} | _]}} =
               call(ctx.conn, "preview_pipeline", input)

      assert text =~ "the assistant's own model calls"
      refute text =~ "model.example.test/v1/messages"

      assert %{"exchange" => %{"id" => id}} =
               answer(call(ctx.person_conn, "preview_pipeline", input))

      assert id == ctx.own.id
    end
  end

  describe "page context" do
    test "drops a selected exchange or an open modal that is one", ctx do
      context =
        PageContext.new(
          tenant_id: ctx.tenant.id,
          page: :monitor,
          exchange_id: ctx.own.id,
          modal: :trace,
          modal_id: ctx.own.id
        )

      cleaned = PageContext.without_assistant_traffic(context)
      assert cleaned.exchange_id == nil
      assert cleaned.modal == nil
      assert cleaned.modal_id == nil
      refute PageContext.system_prompt(cleaned) =~ ctx.own.id
    end

    test "keeps any other exchange", ctx do
      context =
        PageContext.new(
          tenant_id: ctx.tenant.id,
          page: :monitor,
          exchange_id: ctx.other.id,
          modal: :pipeline_executions,
          modal_id: ctx.other.id
        )

      assert PageContext.without_assistant_traffic(context) == context
    end

    test "drops a Workbench tab of one, Replay's included, and keeps the others", ctx do
      own_replay = "replay:copy:#{ctx.own.id}?pipeline=#{Ecto.UUID.generate()}"
      other_trace = "trace:#{ctx.other.id}"

      context =
        PageContext.new(
          tenant_id: ctx.tenant.id,
          page: :monitor,
          workbench_tab: "replay:#{ctx.own.id}",
          workbench_shown: [own_replay, other_trace, "trace:#{ctx.own.id}"]
        )

      cleaned = PageContext.without_assistant_traffic(context)
      assert cleaned.workbench_tab == nil
      assert cleaned.workbench_shown == [other_trace]
      refute PageContext.system_prompt(cleaned) =~ ctx.own.id
    end
  end

  # The names of a tool's arguments that hold an exchange id, under the
  # generic action's `input` or at the top.
  defp exchange_arguments(%{"properties" => properties}) do
    Enum.flat_map(properties, fn
      {"input", nested} ->
        exchange_arguments(nested)

      {name, _schema} ->
        if name == "exchange_id" or String.ends_with?(name, "_exchange_id"), do: [name], else: []
    end)
  end

  defp exchange_arguments(_schema), do: []
end
