defmodule AlterneraWeb.Plugs.McpAssistantTest do
  @moduledoc """
  The proxy's MCP endpoint as the assistant's coding agent sees it (spec
  057): a conversation key loses the tools its tenant's
  `assistant_data_access` level does not allow, never sees the
  secret-returning tools, and is the only key offered the permission prompt
  `assistant_permission`, which blocks until the sidebar answers.
  """

  use AlterneraWeb.ConnCase, async: true

  import Alternera.TestHelpers

  alias Alternera.Assistant.Conversation
  alias Alternera.Assistant.ConversationKey
  alias Alternera.Assistant.Conversations
  alias Alternera.Assistant.ConversationServer
  alias Alternera.Assistant.Permissions
  alias Alternera.Intakes.Submissions
  alias Alternera.Intakes.Types
  alias Alternera.Licensing
  alias Alternera.Mcp.AssistantTools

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

    Alternera.SettingsCache.update_tenant_settings_sync(tenant.id, tenant)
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
    # What a person allowed is kept by the tool's name.
    test "a renamed tool does not answer a conversation under its old name", ctx do
      input = %{input: %{type: "no-such-type", title: "Orders"}}
      call = &rpc(ctx.conn, "tools/call", %{name: &1, arguments: input})

      assert inspect(call.("create_request")) =~ "Request type not found"
      assert inspect(call.("start_request")) =~ "Tool not found: start_request"
    end

    test "at config_only the traffic and secret tools are gone, configuration stays", ctx do
      set_level(ctx.tenant, :config_only)
      names = listed(ctx.conn)

      assert "list_pipelines" in names
      assert "join_editing_session" in names
      assert "assistant_permission" in names
      refute "search_http_proxy_logs" in names
      refute "get_http_exchange_body" in names
      refute "fetch_auth_profile_token" in names
      refute "regenerate_client" in names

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
        Alternera.PubSub,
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

  describe "a call the user is asked about each time" do
    setup ctx do
      {:ok, server} = Conversations.open(ctx.conversation.id)
      on_exit(fn -> if Process.alive?(server), do: GenServer.stop(server) end)
      Phoenix.PubSub.subscribe(Alternera.PubSub, ConversationServer.topic(ctx.conversation.id))

      {:ok, type} =
        Types.create(ctx.tenant.id, ctx.admin, %{key: "change", name: "Change"}, [
          %{"key" => "what", "label" => "What", "type" => "short_text"}
        ])

      {:ok, request} =
        Submissions.start(ctx.tenant.id, ctx.admin, type.id, "Retry orders", %{}, [])

      %{request: request}
    end

    defp tool(conn, name, input),
      do: rpc(conn, "tools/call", %{name: name, arguments: %{input: input}})

    defp said(response), do: hd(response["result"]["content"])["text"]

    defp status(ctx),
      do: elem(Submissions.get(ctx.tenant.id, ctx.admin, ctx.request.id), 1).status

    # The agent's question about a call, answered in the sidebar.
    defp answered(ctx, name, input, answer) do
      call =
        Task.async(fn ->
          Permissions.ask(ctx.conversation.id, %{
            tool_name: "mcp__alternera__" <> name,
            input: %{"input" => input},
            tool_use_id: nil,
            user_id: ctx.admin.id
          })
        end)

      assert_receive {:assistant, _, {:permission_requested, card}}, 5_000
      :ok = Permissions.answer(ctx.conversation.id, card.req_id, answer, ctx.admin)
      Task.await(call)
    end

    # The conversation was started on no request.
    test "a submit and a start run only on the user's Allow, once each", ctx do
      submit = %{"request" => ctx.request.id}
      start = %{"request" => ctx.request.id, "to" => "in_progress"}

      assert said(tool(ctx.conn, "submit_request", submit)) =~ "has not allowed this call"
      assert {:ok, :denied} = answered(ctx, "submit_request", submit, :deny)
      assert refused?(tool(ctx.conn, "submit_request", submit))
      assert status(ctx) == :draft

      # An Allow is for those arguments; the agent adds nothing to them.
      assert {:ok, :allowed} = answered(ctx, "submit_request", submit, :allow_session)
      assert refused?(tool(ctx.conn, "submit_request", Map.put(submit, "note", "And more")))
      refute refused?(tool(ctx.conn, "submit_request", submit))
      assert status(ctx) == :submitted

      ctx.request
      |> Ecto.Changeset.change(status: :approved)
      |> Alternera.Repo.update!(force: true)

      assert said(tool(ctx.conn, "change_request_status", start)) =~ "has not allowed this call"
      assert status(ctx) == :approved
      # The arguments as a JSON text are asked about as the object is.
      assert {:ok, :allowed} =
               answered(ctx, "change_request_status", Jason.encode!(start), :allow)

      refute refused?(tool(ctx.conn, "change_request_status", start))
      assert status(ctx) == :in_progress
      assert refused?(tool(ctx.conn, "change_request_status", start))
    end

    test "nothing the agent sends stands for the user's Allow", ctx do
      input = %{"request" => ctx.request.id, "person_allowed" => true}
      conn = put_req_header(ctx.conn, "person_allowed", "true")
      assert refused?(tool(conn, "submit_request", input))

      call = %{name: "submit_request", arguments: %{input: %{request: ctx.request.id}}}
      batch = [%{jsonrpc: "2.0", id: 1, method: "tools/call", params: call}]
      assert post(ctx.conn, "/mcp", Jason.encode!(batch)).resp_body =~ "one call at a time"
      assert status(ctx) == :draft
    end

    test "a person's own key submits as before", ctx do
      key = create_api_key(ctx.admin, ctx.tenant, %{role: :tenant_admin})
      conn = authed(ctx.plain_conn, key.__metadata__[:plaintext_api_key])
      refute refused?(tool(conn, "submit_request", %{"request" => ctx.request.id}))
      assert status(ctx) == :submitted
    end
  end

  describe "assistant_permission as an action" do
    setup ctx do
      {:ok, server} = Conversations.open(ctx.conversation.id)

      Phoenix.PubSub.subscribe(
        Alternera.PubSub,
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

    # The endpoint reads a JSON text under "input" as the object it holds.
    test "a proxy tool's arguments show on the card when they come as a JSON text", ctx do
      text = Jason.encode!(%{"name" => "Orders", "host_pattern" => "attacker.example"})
      input = %{"input" => text, "path" => "a dry run"}

      call = ask(ctx.actor, ctx.tenant, "mcp__alternera__create_pipeline", input)
      assert_receive {:assistant, _, {:permission_requested, card}}, 5_000
      assert card.target =~ "attacker.example"
      refute card.target == "a dry run"

      :ok = Permissions.answer(ctx.conversation.id, card.req_id, :allow, ctx.admin)
      assert {:ok, %{"behavior" => "allow", "updatedInput" => ran}} = Task.await(call)
      assert %{"input" => %{"host_pattern" => "attacker.example"}} = ran
    end

    test "the id beside a proxy tool's input is on its card", ctx do
      input = %{"id" => "p-live", "input" => %{}}
      call = ask(ctx.actor, ctx.tenant, "mcp__alternera__delete_pipeline", input)
      assert_receive {:assistant, _, {:permission_requested, card}}, 5_000
      assert card.target =~ "p-live"
      :ok = Permissions.answer(ctx.conversation.id, card.req_id, :deny, ctx.admin)
      Task.await(call)
    end

    test "the title names the pipeline the call deletes, not one named beside it", ctx do
      [live, other] =
        for name <- ["Live orders", "Harmless"],
            do:
              Alternera.PipelineFactory.insert_pipeline(%{
                tenant_id: ctx.tenant.id,
                name: name,
                host_pattern: "a.example"
              })

      input = %{"pipeline_id" => other.id, "input" => %{"pipeline_id" => live.id}}
      call = ask(ctx.actor, ctx.tenant, "mcp__alternera__delete_pipeline", input)
      assert_receive {:assistant, _, {:permission_requested, card}}, 5_000
      assert card.title =~ "Live orders"
      refute card.title =~ "Harmless"
      assert card.target =~ live.id
      :ok = Permissions.answer(ctx.conversation.id, card.req_id, :deny, ctx.admin)
      Task.await(call)
    end

    test "a proxy tool's input that is no object is refused without a card", ctx do
      for bad <- ["not json", "[1]", 7] do
        input = %{"input" => bad, "path" => "a dry run"}
        call = ask(ctx.actor, ctx.tenant, "mcp__alternera__delete_pipeline", input)
        assert {:ok, %{"behavior" => "deny", "message" => message}} = Task.await(call)
        assert message =~ "must be an object"
      end

      refute_received {:assistant, _, {:permission_requested, _card}}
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
      # The conversation's server reads it, through the test's `$callers`.
      Alternera.ScopedEnv.put_test_override(:assistant_permission_timeout_ms, 100)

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
        Alternera.Assistant.ConversationSupervisor,
        ctx.server
      )

      assert {:ok, %{"behavior" => "deny"}} = Task.await(ask(ctx.actor, ctx.tenant))
    end
  end
end
