defmodule AlterneraProxyWeb.Plugs.McpAssistantTest do
  @moduledoc """
  The proxy's MCP endpoint as the assistant's coding agent sees it (spec
  057): a conversation key loses the tools its tenant's
  `assistant_data_access` level does not allow, never sees the
  secret-returning tools, and is the only key offered the permission prompt
  `assistant_permission`, which blocks until the sidebar answers.
  """

  # async: false — sets the permission timeout in the application env and
  # writes tenant settings into the global SettingsCache.
  use AlterneraProxyWeb.ConnCase, async: false

  import AlterneraProxy.TestHelpers

  alias AlterneraProxy.Assistant.Conversation
  alias AlterneraProxy.Assistant.ConversationKey
  alias AlterneraProxy.Assistant.Conversations
  alias AlterneraProxy.Assistant.ConversationServer
  alias AlterneraProxy.Assistant.Permissions
  alias AlterneraProxy.Licensing
  alias AlterneraProxy.Mcp.AssistantTools

  setup %{conn: conn} do
    tenant = create_tenant()
    admin = create_user(%{is_super_admin: true})
    create_membership(admin, tenant, "tenant_admin")
    {:ok, conversation} = Conversation.start(%{tenant_id: tenant.id}, actor: admin)
    {:ok, key, plaintext} = ConversationKey.mint(conversation, admin)

    %{
      conn: authed(conn, plaintext),
      plain_conn: conn,
      tenant: tenant,
      admin: admin,
      conversation: conversation,
      key: key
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

  defp listed(conn) do
    %{"result" => %{"tools" => tools}} = rpc(conn, "tools/list", %{})
    Enum.map(tools, & &1["name"])
  end

  defp refused?(response),
    do: not (Map.has_key?(response, "result") and not response["result"]["isError"])

  describe "tool narrowing" do
    test "at config_only the traffic and secret tools are gone, configuration stays", ctx do
      set_level(ctx.tenant, :config_only)
      names = listed(ctx.conn)

      assert "list_pipelines" in names
      assert "join_editing_session" in names
      assert "assistant_permission" in names
      refute "search_http_proxy_logs" in names
      refute "get_http_exchange_body" in names
      refute "fetch_auth_profile_token" in names
      refute "regenerate_proxy_user" in names

      assert refused?(
               rpc(ctx.conn, "tools/call", %{
                 name: "search_http_proxy_logs",
                 arguments: %{input: %{hours: 1}}
               })
             )

      refute refused?(
               rpc(ctx.conn, "tools/call", %{name: "list_pipelines", arguments: %{input: %{}}})
             )
    end

    test "at masked the traffic tools are offered, the secret ones still not", ctx do
      set_level(ctx.tenant, :masked)
      names = listed(ctx.conn)

      assert "search_http_proxy_logs" in names
      refute "fetch_auth_profile_token" in names
      refute "export_all" in names
      # It could raise its own tenant's level without a card.
      refute "update_tenant_masking" in names
      refute "update_member_role" in names
    end

    test "an ordinary key is not offered the permission prompt", ctx do
      key = create_api_key(ctx.admin, ctx.tenant, %{role: :tenant_admin})
      names = listed(authed(ctx.plain_conn, key.__metadata__[:plaintext_api_key]))

      refute "assistant_permission" in names
      assert "search_http_proxy_logs" in names
    end

    test "without the :assistant licence the permission prompt is gone", ctx do
      Licensing.put_test_override(
        :features,
        Map.put(Map.new(Licensing.configured_features()), :assistant, false)
      )

      refute "assistant_permission" in listed(ctx.conn)
    end
  end

  describe "assistant_permission over HTTP" do
    test "the agent's call shows a card and returns the allow the sidebar gave", ctx do
      {:ok, _server} = Conversations.open(ctx.conversation.id)

      Phoenix.PubSub.subscribe(
        AlterneraProxy.PubSub,
        ConversationServer.topic(ctx.conversation.id)
      )

      input = %{"file_path" => "/tmp/x.txt", "content" => "hello\n"}

      # Exactly the shape the agent CLI sends (spike, contracts/agent-cli.md).
      call =
        Task.async(fn ->
          rpc(ctx.conn, "tools/call", %{
            name: "assistant_permission",
            arguments: %{tool_name: "Write", input: input, tool_use_id: "toolu_1"}
          })
        end)

      assert_receive {:assistant, _, {:permission_requested, card}}, 5_000
      assert card.tool == "Write"
      assert card.target == "/tmp/x.txt"
      assert card.change == %{content: "hello\n"}

      assert :ok = Permissions.answer(ctx.conversation.id, card.req_id, :allow, ctx.admin)

      # Exactly one text block and nothing else: the agent refuses an answer
      # that also carries structuredContent.
      %{"result" => %{"content" => [%{"type" => "text", "text" => text}]} = result} =
        Task.await(call, 5_000)

      refute Map.has_key?(result, "structuredContent")
      assert %{"behavior" => "allow", "updatedInput" => ^input} = Jason.decode!(text)

      assert_receive {:assistant, _, {:permission_resolved, _, :allowed, row}}
      assert row.outcome == :allowed
      assert row.kind == :permission
    end
  end

  describe "assistant_permission as an action" do
    setup ctx do
      {:ok, server} = Conversations.open(ctx.conversation.id)

      Phoenix.PubSub.subscribe(
        AlterneraProxy.PubSub,
        ConversationServer.topic(ctx.conversation.id)
      )

      actor = %{ctx.admin | __metadata__: %{api_key: ctx.key}}
      %{server: server, actor: actor}
    end

    defp ask(actor, tenant, tool \\ "Bash", input \\ %{"command" => "ls"}) do
      Task.async(fn ->
        AssistantTools
        |> Ash.ActionInput.for_action(
          :assistant_permission,
          %{tool_name: tool, tool_input: input, tool_use_id: "t"},
          actor: actor,
          tenant: tenant.id
        )
        |> Ash.run_action()
      end)
    end

    test "deny", ctx do
      call = ask(ctx.actor, ctx.tenant)
      assert_receive {:assistant, _, {:permission_requested, card}}, 5_000
      assert card.target == "ls"

      :ok = Permissions.answer(ctx.conversation.id, card.req_id, :deny, ctx.admin)
      assert {:ok, %{"behavior" => "deny", "message" => message}} = Task.await(call)
      assert message =~ "Denied"
    end

    test "only the conversation's user may answer", ctx do
      call = ask(ctx.actor, ctx.tenant)
      assert_receive {:assistant, _, {:permission_requested, card}}, 5_000

      other = create_user(%{is_super_admin: true})

      assert {:error, :not_owner} =
               Permissions.answer(ctx.conversation.id, card.req_id, :allow, other)

      :ok = Permissions.answer(ctx.conversation.id, card.req_id, :deny, ctx.admin)
      Task.await(call)
    end

    test "an unanswered card is denied when it times out", ctx do
      previous = Application.get_env(:alternera_proxy, :assistant_permission_timeout_ms)
      Application.put_env(:alternera_proxy, :assistant_permission_timeout_ms, 100)

      on_exit(fn ->
        if previous,
          do: Application.put_env(:alternera_proxy, :assistant_permission_timeout_ms, previous),
          else: Application.delete_env(:alternera_proxy, :assistant_permission_timeout_ms)
      end)

      call = ask(ctx.actor, ctx.tenant)
      assert {:ok, %{"behavior" => "deny", "message" => message}} = Task.await(call, 5_000)
      assert message =~ "No answer"
      assert_receive {:assistant, _, {:permission_resolved, _, :timed_out, row}}
      assert row.outcome == :timed_out
    end

    test "a second card while one is open is denied", ctx do
      first = ask(ctx.actor, ctx.tenant)
      assert_receive {:assistant, _, {:permission_requested, card}}, 5_000

      assert {:ok, %{"behavior" => "deny", "message" => message}} =
               Task.await(ask(ctx.actor, ctx.tenant))

      assert message =~ "pending"

      :ok = Permissions.answer(ctx.conversation.id, card.req_id, :deny, ctx.admin)
      Task.await(first)
    end

    test "an ordinary key may not call it", ctx do
      actor = with_api_key(ctx.admin, :tenant_admin)
      assert {:error, _} = Task.await(ask(actor, ctx.tenant))
    end

    test "a conversation without a running server is denied", ctx do
      DynamicSupervisor.terminate_child(
        AlterneraProxy.Assistant.ConversationSupervisor,
        ctx.server
      )

      assert {:ok, %{"behavior" => "deny"}} = Task.await(ask(ctx.actor, ctx.tenant))
    end
  end
end
