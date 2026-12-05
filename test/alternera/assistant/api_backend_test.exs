defmodule Alternera.Assistant.ApiBackendTest do
  @moduledoc """
  Conversations on a model API backend (spec 059): the proxy runs the tool
  loop (`Assistant.Turn.Api`) against a fake provider
  (`Alternera.FakeModelApi`), and calls the proxy's real MCP endpoint,
  served on a test port, with the conversation key. Covers the Anthropic
  and the OpenAI-compatible adapter, the transcript rows, the history kept
  between turns (thinking blocks unchanged), a card for a tool that needs
  one, and a provider error.
  """

  # Async: the endpoint is served on a port of the test's own, whose
  # requests take the test's `$callers` (`Alternera.SandboxedEndpoint`), and
  # the MCP url, the API keys, the assistant folder and the size limits are
  # the test's own (`Alternera.ScopedEnv`), which the conversation's server
  # and turn see through the same chain.
  use Alternera.DataCase, async: true

  import Alternera.TestHelpers

  alias Alternera.Assistant.Agent.AnthropicApi
  alias Alternera.Assistant.Attachment
  alias Alternera.Assistant.Attachments
  alias Alternera.Assistant.Conversation
  alias Alternera.Assistant.Conversations
  alias Alternera.Assistant.ConversationServer
  alias Alternera.Assistant.Message
  alias Alternera.Assistant.PageContext
  alias Alternera.Assistant.Paths
  alias Alternera.Assistant.Permissions
  alias Alternera.Assistant.TenantConfig
  alias Alternera.Assistant.Turn.Api
  alias Alternera.Assistant.Turn.Compaction
  alias Alternera.Assistant.Turn.ToolProfile
  alias Alternera.Editing.Session
  alias Alternera.Editing.Sessions
  alias Alternera.FakeModelApi
  alias Alternera.SystemSettings

  setup do
    port = Alternera.SandboxedEndpoint.start()
    put_env(:assistant_mcp_url, "http://127.0.0.1:#{port}/mcp")
    put_env(:assistant_api_keys, anthropic: "test-anthropic-key", openai: "test-openai-key")

    dir = Path.join(System.tmp_dir!(), "assistant_api_#{System.unique_integer([:positive])}")

    put_env(
      :storage_paths,
      Keyword.put(Application.get_env(:alternera, :storage_paths), :assistant_dir, dir)
    )

    on_exit(fn -> File.rm_rf(dir) end)

    SystemSettings.put_test_override(:assistant, %{
      backends: %{
        "anthropic_api" => %{"enabled" => true},
        "openai_api" => %{"enabled" => true, "model" => "test-model"}
      },
      anthropic_api_key_set?: true,
      openai_api_key_set?: true
    })

    on_exit(fn -> SystemSettings.delete_test_override(:assistant) end)

    tenant = create_tenant()
    admin = create_user(%{is_super_admin: true, name: "Ada"})
    create_membership(admin, tenant, "tenant_admin")

    %{tenant: tenant, admin: admin}
  end

  defp put_env(key, value), do: Alternera.ScopedEnv.put_test_override(key, value)

  defp open(ctx, backend, script, config \\ %{}, server_opts \\ []) do
    fake = FakeModelApi.start(script)

    {:ok, conversation} =
      Conversation.start(%{tenant_id: ctx.tenant.id, backend: backend}, actor: ctx.admin)

    Phoenix.PubSub.subscribe(Alternera.PubSub, ConversationServer.topic(conversation.id))

    {:ok, server} =
      Conversations.open(
        conversation.id,
        [turn_opts: [batch_ms: 20], api_config: Map.put(config, :base_url, fake.url)] ++
          server_opts
      )

    on_exit(fn ->
      if Process.alive?(server),
        do:
          DynamicSupervisor.terminate_child(
            Alternera.Assistant.ConversationSupervisor,
            server
          )
    end)

    {conversation, server, fake}
  end

  test "past the size, old large tool results are cleared and the cleared history is kept", ctx do
    put_env(:assistant_clear_at_bytes, 1)
    calls = for _i <- 1..5, do: {:tool, "get_pipeline_guide", %{}}

    {conversation, server, fake} = open(ctx, "openai_api", calls ++ [{:text, "Done."}])

    :ok = ConversationServer.send_message(server, "tell me about pipelines", ctx.admin)
    assert %{outcome: :success} = await_turn()

    requests = FakeModelApi.requests(fake)

    results = fn request ->
      for %{"role" => "tool", "content" => c} <- request["messages"], do: c
    end

    # Five results by the last request; the oldest gave way, the last four stay.
    [first | rest] = results.(List.last(requests))
    assert first =~ "[Cleared to make room: the result of get_pipeline_guide"
    assert length(rest) == 4
    refute Enum.any?(rest, &(&1 =~ "[Cleared"))

    # The sidebar still shows what the tool returned.
    assert [row | _] = Enum.filter(rows(conversation), &(&1.kind == :tool_call))
    refute row.result_preview =~ "[Cleared"
  end

  describe "the compact tool profile" do
    test "offers the core and two tools of its own; call_tool runs the tool it names", ctx do
      {conversation, server, fake} =
        open(
          ctx,
          "openai_api",
          [
            {:tool, "find_tools", %{"query" => "pipeline plugins"}},
            {:tool, "call_tool", %{"name" => "list_pipeline_plugins", "arguments" => %{}}},
            {:text, "Done."}
          ],
          %{tools: "compact"}
        )

      :ok = ConversationServer.send_message(server, "which plugins are there?", ctx.admin)
      assert %{outcome: :success} = await_turn()

      [first, second, third] = FakeModelApi.requests(fake)
      offered = Enum.map(first["tools"], & &1["function"]["name"])
      assert "find_tools" in offered and "call_tool" in offered
      refute "list_pipeline_plugins" in offered
      assert (offered -- ["find_tools", "call_tool"]) -- ToolProfile.core() == []

      # The list stays the same from request to request: the prompt cache
      # keeps serving it.
      assert second["tools"] == first["tools"] and third["tools"] == first["tools"]

      found = List.last(second["messages"])["content"]
      assert found =~ "- list_pipeline_plugins:"
      assert found =~ "input:"

      # The card, the sidebar and the MCP call see the tool call_tool named.
      assert [tool] =
               Enum.filter(
                 rows(conversation),
                 &(&1.kind == :tool_call and &1.tool_name =~ "plugins")
               )

      assert tool.tool_name == "mcp__alternera__list_pipeline_plugins"
      assert tool.is_error == false
      assert List.last(third["messages"])["content"] =~ "rewrite"
    end

    test "a call_tool call that fails gets the tool's schema; an unknown name, a pointer", ctx do
      {_conversation, server, fake} =
        open(
          ctx,
          "openai_api",
          [
            {:tool, "call_tool", %{"name" => "get_pipeline_text", "arguments" => %{}}},
            {:tool, "call_tool", %{"name" => "no_such_tool", "arguments" => %{}}},
            {:text, "Done."}
          ],
          %{tools: "compact"}
        )

      :ok = ConversationServer.send_message(server, "show a pipeline", ctx.admin)
      assert %{outcome: :success} = await_turn()

      [_first, second, third] = FakeModelApi.requests(fake)
      assert List.last(second["messages"])["content"] =~ "Its input schema:"
      assert List.last(third["messages"])["content"] =~ "find_tools lists the tools"
    end

    test "is not offered without the setting", ctx do
      {_conversation, server, fake} = open(ctx, "openai_api", [{:text, "Hi."}])
      :ok = ConversationServer.send_message(server, "hi", ctx.admin)
      assert %{outcome: :success} = await_turn()
      [first] = FakeModelApi.requests(fake)
      refute "find_tools" in Enum.map(first["tools"], & &1["function"]["name"])
    end
  end

  describe "the deferred tool profile (Anthropic)" do
    test "loads the core, defers the rest behind the API's search; a found tool runs",
         ctx do
      {conversation, server, fake} =
        open(
          ctx,
          "anthropic_api",
          [
            {:search, "pipeline plugins", ["list_pipeline_plugins"]},
            {:tool, "list_pipeline_plugins", %{}},
            {:text, "Done."}
          ],
          %{tools: "deferred"}
        )

      :ok = ConversationServer.send_message(server, "which plugins are there?", ctx.admin)
      assert %{outcome: :success} = await_turn()

      [first, second, third] = FakeModelApi.requests(fake)
      {deferred, loaded} = Enum.split_with(first["tools"], &(&1["defer_loading"] == true))
      loaded_names = Enum.map(loaded, & &1["name"])

      assert "tool_search_tool_bm25" in loaded_names
      assert (loaded_names -- ["tool_search_tool_bm25"]) -- ToolProfile.core() == []
      assert "list_pipeline_plugins" in Enum.map(deferred, & &1["name"])
      refute Enum.any?(deferred, &Map.has_key?(&1, "cache_control"))
      assert first["system"] |> hd() |> Map.fetch!("text") =~ "tool_search_tool_bm25"

      # The same list on every request, so the cached prefix holds.
      assert second["tools"] == first["tools"] and third["tools"] == first["tools"]

      # The pause is asked again with the search blocks as they came, the
      # query parsed and no result sent for the server's call.
      assert [_user, %{"role" => "assistant", "content" => [search, found]}] =
               second["messages"]

      assert %{"type" => "server_tool_use", "input" => %{"query" => "pipeline plugins"}} =
               search

      refute Map.has_key?(search, "partial_json")
      assert found["type"] == "tool_search_tool_result"

      assert [tool] = Enum.filter(rows(conversation), &(&1.kind == :tool_call))
      assert tool.tool_name == "mcp__alternera__list_pipeline_plugins"
      assert tool.is_error == false
    end
  end

  defp await_turn(timeout \\ 10_000) do
    receive do
      {:assistant, _, {:turn_finished, _turn, row}} -> row
    after
      timeout -> flunk("the turn did not finish")
    end
  end

  defp rows(conversation) do
    {:ok, rows} = Message.for_conversation(conversation.id, authorize?: false)
    rows
  end

  test "Anthropic: a tool call runs on the real endpoint, then the answer", ctx do
    {conversation, server, fake} =
      open(ctx, "anthropic_api", [
        {:tool, "list_pipelines", %{}},
        {:text, "You have no pipelines yet."}
      ])

    :ok = ConversationServer.send_message(server, "list my pipelines", ctx.admin)
    assert %{kind: :result, outcome: :success} = await_turn()

    rows = rows(conversation)
    assert [tool] = Enum.filter(rows, &(&1.kind == :tool_call))
    assert tool.tool_name == "mcp__alternera__list_pipelines"
    assert tool.is_error == false
    assert tool.result_preview =~ "pipelines"
    assert Enum.any?(rows, &(&1.kind == :assistant and &1.text == "You have no pipelines yet."))

    [first, second] = FakeModelApi.requests(fake)
    assert first["model"] == "claude-opus-5-5"

    # The last call's usage (10 in, 5 out, from the fake) and the model's window.
    result = Enum.find(rows, &(&1.kind == :result))
    assert %{"context_tokens" => 15, "context_window" => 1_000_000} = result.stats
    assert first["stream"] == true
    assert first["fallbacks"] == "default"
    # The system prompt is one block marked for caching (it caches the
    # tools too); the tool loop's history is cached automatically.
    assert [%{"type" => "text", "text" => system, "cache_control" => %{"type" => "ephemeral"}}] =
             first["system"]

    assert system =~ "assistant"
    assert first["cache_control"] == %{"type" => "ephemeral"}
    names = Enum.map(first["tools"], & &1["name"])
    assert "list_pipelines" in names
    refute "assistant_permission" in names
    assert Enum.all?(first["tools"], &(&1["eager_input_streaming"] == true))

    # The second request carries the call and its result.
    assert [%{"role" => "user"}, %{"role" => "assistant", "content" => [call]}, results] =
             second["messages"]

    assert call["type"] == "tool_use"
    assert [%{"type" => "tool_result", "is_error" => false}] = results["content"]
  end

  test "Anthropic: the next turn resumes the history, thinking blocks unchanged", ctx do
    {_conversation, server, fake} =
      open(ctx, "anthropic_api", [{:text, "Hello."}, {:text, "Still here."}])

    :ok = ConversationServer.send_message(server, "hi", ctx.admin)
    await_turn()
    :ok = ConversationServer.send_message(server, "again", ctx.admin)
    assert %{outcome: :success} = await_turn()

    [_first, second] = FakeModelApi.requests(fake)

    assert [
             %{"role" => "user", "content" => "[" <> _ = hi},
             %{"role" => "assistant", "content" => [thinking, text]},
             %{"role" => "user", "content" => again}
           ] = second["messages"]

    assert String.ends_with?(hi, "]\n\nhi")
    assert String.ends_with?(again, "]\n\nagain")

    assert thinking == %{"type" => "thinking", "thinking" => "", "signature" => "sig-1"}
    assert text == %{"type" => "text", "text" => "Hello."}
  end

  for backend <- ["anthropic_api", "openai_api"] do
    test "#{backend}: turns from different pages keep the system prompt and tools identical",
         ctx do
      {_conversation, server, fake} =
        open(ctx, unquote(backend), [{:text, "Hello."}, {:text, "Still here."}])

      on_pipeline =
        PageContext.new(tenant_id: ctx.tenant.id, page: :pipelines, pipeline_id: "p-1")

      on_monitor = PageContext.new(tenant_id: ctx.tenant.id, page: :monitor, tab: "http")

      :ok = ConversationServer.send_message(server, "hi", ctx.admin, on_pipeline)
      await_turn()
      :ok = ConversationServer.send_message(server, "again", ctx.admin, on_monitor)
      assert %{outcome: :success} = await_turn()

      [first, second] = FakeModelApi.requests(fake)
      assert system(first) == system(second)
      refute system(first) =~ "pipeline p-1"
      assert first["tools"] == second["tools"]

      # Where the user was rides on each message, and the history keeps it.
      [hi, again] = second |> user_messages() |> Enum.map(& &1["content"])
      assert hi =~ ~r/\A\[Where the user is in the proxy's web UI: .*pipeline p-1.*\]\n\nhi\z/
      assert again =~ ~r/\A\[.*page monitor, tab http.*\]\n\nagain\z/
      assert [hi] == first |> user_messages() |> Enum.map(& &1["content"])
    end
  end

  defp system(%{"system" => [%{"text" => system}]}), do: system
  defp system(%{"system" => system}), do: system
  defp system(%{"messages" => [%{"role" => "system", "content" => system} | _]}), do: system

  defp user_messages(request), do: Enum.filter(request["messages"], &(&1["role"] == "user"))

  describe "compaction" do
    setup do
      put_env(:assistant_compact_at_bytes, 1)
    end

    test "a history past the size gives way to the model's note before the next turn", ctx do
      {conversation, server, fake} =
        open(ctx, "openai_api", [
          {:text, "Hello."},
          {:text, "The user said hi; nothing was changed."},
          {:text, "Still here."}
        ])

      # The first turn has no history: nothing to compact.
      :ok = ConversationServer.send_message(server, "hi", ctx.admin)
      await_turn()
      :ok = ConversationServer.send_message(server, "again", ctx.admin)
      assert %{outcome: :success} = await_turn()

      [first, note, third] = FakeModelApi.requests(fake)

      # The note is asked for with the turn's prompt, tools and history.
      assert system(note) == system(first)
      assert note["tools"] == first["tools"]
      assert List.last(note["messages"])["content"] == Compaction.request()
      assert Enum.any?(note["messages"], &(&1["content"] == "Hello."))

      # The turn goes on from the note and the new message alone.
      assert [from_note, again] = third |> user_messages() |> Enum.map(& &1["content"])

      assert from_note =~
               ~r/\A\[The earlier messages .*\]\n\nThe user said hi; nothing was changed\.\z/s

      assert again =~ ~r/again\z/
      refute Enum.any?(third["messages"], &(&1["content"] == "Hello."))

      # The transcript keeps every message and says what happened.
      rows = rows(conversation)
      assert Enum.any?(rows, &(&1.kind == :assistant and &1.text == "Hello."))
      assert Enum.any?(rows, &(&1.kind == :system and &1.text =~ "summarised them"))
      refute Enum.any?(rows, &(&1.text == "The user said hi; nothing was changed."))
    end

    test "an answer that calls a tool instead keeps the history", ctx do
      {conversation, server, fake} =
        open(ctx, "openai_api", [
          {:text, "Hello."},
          {:tool, "list_pipelines", %{}},
          {:text, "Still here."}
        ])

      :ok = ConversationServer.send_message(server, "hi", ctx.admin)
      await_turn()
      :ok = ConversationServer.send_message(server, "again", ctx.admin)
      assert %{outcome: :success} = await_turn()

      [_first, _note, third] = FakeModelApi.requests(fake)
      assert Enum.any?(third["messages"], &(&1["content"] == "Hello."))
      refute Enum.any?(third["messages"], &(&1["content"] == Compaction.request()))
      refute Enum.any?(rows(conversation), &(&1.kind == :tool_call))
      refute Enum.any?(rows(conversation), &(&1.kind == :system))
    end
  end

  test "a tool that needs a card waits for it; a deny keeps it from running", ctx do
    id = Ecto.UUID.generate()

    {conversation, server, _fake} =
      open(ctx, "anthropic_api", [
        {:tool, "delete_pipeline", %{"input" => %{"id" => id}}},
        {:text, "Not deleted."}
      ])

    :ok = ConversationServer.send_message(server, "delete it", ctx.admin)

    assert_receive {:assistant, _, {:permission_requested, card}}, 10_000
    assert card.tool == "mcp__alternera__delete_pipeline"
    :ok = Permissions.answer(conversation.id, card.req_id, :deny, ctx.admin)
    await_turn()

    assert [tool] = Enum.filter(rows(conversation), &(&1.kind == :tool_call))
    assert tool.is_error
    assert tool.result_preview =~ "Denied"
  end

  test "a tool is offered without its input wrapper, and a flat call runs as before", ctx do
    {conversation, server, fake} =
      open(ctx, "openai_api", [
        {:tool, "list_pipelines", %{"limit" => 1}},
        {:text, "None yet."}
      ])

    :ok = ConversationServer.send_message(server, "list one pipeline", ctx.admin)
    assert %{outcome: :success} = await_turn()

    [first, second] = FakeModelApi.requests(fake)

    params =
      Enum.find_value(first["tools"], fn tool ->
        tool["function"]["name"] == "list_pipelines" && tool["function"]["parameters"]
      end)

    assert %{"type" => "object", "properties" => %{"limit" => _}} = params
    refute Map.has_key?(params["properties"], "input")

    # The history keeps the call as the model made it.
    assert [_system, _user, %{"tool_calls" => [call]}, _result] = second["messages"]
    assert Jason.decode!(call["function"]["arguments"]) == %{"limit" => 1}

    assert [tool] = Enum.filter(rows(conversation), &(&1.kind == :tool_call))
    refute tool.is_error
    assert tool.result_preview =~ "pipelines"
  end

  test "OpenAI-compatible: reasoning_effort only when the backend sets it", ctx do
    {_conversation, server, fake} = open(ctx, "openai_api", [{:text, "Hi."}])
    :ok = ConversationServer.send_message(server, "hi", ctx.admin)
    await_turn()
    assert [first] = FakeModelApi.requests(fake)
    refute Map.has_key?(first, "reasoning_effort")

    SystemSettings.put_test_override(:assistant, %{
      backends: %{
        "openai_api" => %{"enabled" => true, "model" => "test-model", "effort" => "none"}
      },
      openai_api_key_set?: true
    })

    {_conversation, server, fake} = open(ctx, "openai_api", [{:text, "Hi."}])
    :ok = ConversationServer.send_message(server, "hi", ctx.admin)
    await_turn()
    assert [%{"reasoning_effort" => "none"}] = FakeModelApi.requests(fake)
  end

  test "a conversation's reasoning level overrides the installation's default", ctx do
    SystemSettings.put_test_override(:assistant, %{
      backends: %{
        "openai_api" => %{"enabled" => true, "model" => "test-model", "effort" => "none"}
      },
      openai_api_key_set?: true
    })

    {_conversation, server, fake} = open(ctx, "openai_api", [{:text, "Hi."}])

    assert {:error, :effort_not_offered} = ConversationServer.set_effort(server, ctx.admin, "max")
    assert :ok = ConversationServer.set_effort(server, ctx.admin, "high")
    :ok = ConversationServer.send_message(server, "hi", ctx.admin)
    await_turn()
    assert [%{"reasoning_effort" => "high"}] = FakeModelApi.requests(fake)
  end

  describe "drafts the agent joined" do
    setup ctx do
      pipeline =
        Alternera.Pipelines.Pipeline
        |> Ash.Changeset.for_create(:create, %{
          tenant_id: ctx.tenant.id,
          name: "Forecast",
          host_pattern: "api.example.com"
        })
        |> Ash.create!(actor: ctx.admin)

      {_conversation, server, _fake} =
        open(ctx, "openai_api", [
          {:tool, "join_editing_session", %{"document_id" => pipeline.id}},
          {:text, "Joined."}
        ])

      :ok = ConversationServer.send_message(server, "join it", ctx.admin)
      assert %{outcome: :success} = await_turn()

      key = Sessions.key(ctx.tenant.id, :pipeline, pipeline.id)
      assert [_agent] = agent_clients(key)
      %{server: server, key: key}
    end

    test "are left when the context is cleared", ctx do
      assert :ok = ConversationServer.clear_context(ctx.server, ctx.admin)
      assert agent_clients(ctx.key) == []
    end

    test "are left on New conversation", ctx do
      :ok = ConversationServer.leave_drafts(ctx.server)
      # The cast is handled before this call returns.
      _ = :sys.get_state(ctx.server)
      assert agent_clients(ctx.key) == []
    end
  end

  # The session's lease clients: an agent's joins, never a person's editor.
  defp agent_clients(key) do
    case Sessions.lookup(key) do
      nil ->
        []

      pid ->
        pid
        |> Session.snapshot()
        |> Map.fetch!(:clients)
        |> Enum.filter(&String.starts_with?(&1.id, "mcp:"))
    end
  end

  test "flatten_tools/1: the input wrapper, a tool with its own input argument, and no wrapper" do
    obj = fn props -> %{"type" => "object", "properties" => props} end
    tool = fn name, schema -> %{name: name, description: "", input_schema: schema} end

    tools = [
      tool.("plain", obj.(%{"input" => obj.(%{"id" => %{"type" => "string"}})})),
      tool.("own", obj.(%{"input" => obj.(%{"input" => %{"type" => "string"}})})),
      tool.("bare", obj.(%{"limit" => %{"type" => "integer"}}))
    ]

    {flat, wrapped} = Api.flatten_tools(tools)

    assert wrapped == %{"plain" => :plain, "own" => :own_input}
    assert [plain, own, bare] = flat
    assert plain.input_schema == obj.(%{"id" => %{"type" => "string"}})
    assert own.input_schema == obj.(%{"input" => %{"type" => "string"}})
    assert bare.input_schema == obj.(%{"limit" => %{"type" => "integer"}})
  end

  test "a flat call that needs a card shows its arguments on the card", ctx do
    id = Ecto.UUID.generate()

    {conversation, server, _fake} =
      open(ctx, "openai_api", [
        {:tool, "delete_pipeline", %{"id" => id}},
        {:text, "Not deleted."}
      ])

    :ok = ConversationServer.send_message(server, "delete it", ctx.admin)

    assert_receive {:assistant, _, {:permission_requested, card}}, 10_000
    assert card.target =~ id
    :ok = Permissions.answer(conversation.id, card.req_id, :deny, ctx.admin)
    await_turn()
  end

  describe "the suggested next message" do
    # The suggestion asks the installation's backend settings, not the
    # server's test `api_config`: the fake's address goes in both.
    defp suggest_on(fake, extra \\ %{}) do
      SystemSettings.put_test_override(:assistant, %{
        backends: %{
          "openai_api" =>
            Map.merge(%{"enabled" => true, "model" => "m", "base_url" => fake.url}, extra)
        },
        anthropic_api_key_set?: true,
        openai_api_key_set?: true
      })
    end

    defp open_suggesting(ctx, script),
      do: open(ctx, "openai_api", script, %{}, suggest?: true)

    # Waits until the server has handled the answer of the suggestion task it
    # started for the last turn (`suggest_for` goes back to nil). The server
    # broadcasts a suggestion while handling it, and a local broadcast is a
    # send, so one would be in this mailbox by then.
    defp await_suggestion_settled(server) do
      assert_eventually(fn -> assert :sys.get_state(server).suggest_for == nil end)
    end

    test "after an answer, with a sidebar attached, one request; the snapshot keeps it", ctx do
      {_conversation, server, fake} =
        open_suggesting(ctx, [{:text, "Done. Shall I add a spy?"}, {:text, "Yes, add a spy"}])

      suggest_on(fake)
      {:ok, %{suggestion: nil}} = ConversationServer.attach(server, self())

      :ok = ConversationServer.send_message(server, "add a header", ctx.admin)
      assert %{outcome: :success} = await_turn()
      assert_receive {:assistant, _, {:suggestion, "Yes, add a spy"}}, 5_000

      [_turn, suggestion] = FakeModelApi.requests(fake)
      refute Map.has_key?(suggestion, "tools")
      [system, user] = suggestion["messages"]
      assert system["content"] =~ "would type"
      assert user["content"] =~ "<assistant>\nDone. Shall I add a spy?\n</assistant>"

      # A page change attaches again and shows it.
      assert {:ok, %{suggestion: "Yes, add a spy"}} = ConversationServer.attach(server, self())
    end

    test "it runs on the conversation's picked model", ctx do
      {_conversation, server, fake} =
        open_suggesting(ctx, [{:text, "Done."}, {:text, "Thanks"}])

      suggest_on(fake, %{"models" => ["m", "picked"]})
      :ok = ConversationServer.set_model(server, ctx.admin, "picked")
      {:ok, _snapshot} = ConversationServer.attach(server, self())

      :ok = ConversationServer.send_message(server, "hi", ctx.admin)
      await_turn()
      assert_receive {:assistant, _, {:suggestion, "Thanks"}}, 5_000
      assert [_turn, %{"model" => "picked"}] = FakeModelApi.requests(fake)
    end

    test "the next turn drops it", ctx do
      {_conversation, server, fake} =
        open_suggesting(ctx, [{:text, "One."}, {:text, "Next"}, {:text, "Two."}, {:text, ""}])

      suggest_on(fake)
      {:ok, _snapshot} = ConversationServer.attach(server, self())

      :ok = ConversationServer.send_message(server, "first", ctx.admin)
      await_turn()
      assert_receive {:assistant, _, {:suggestion, "Next"}}, 5_000

      :ok = ConversationServer.send_message(server, "second", ctx.admin)
      await_turn()

      # An empty answer is no suggestion; the first one is gone.
      assert_eventually(fn -> assert length(FakeModelApi.requests(fake)) == 4 end)
      await_suggestion_settled(server)
      refute_received {:assistant, _, {:suggestion, _}}
      assert {:ok, %{suggestion: nil}} = ConversationServer.attach(server, self())
    end

    test "with no sidebar attached, or the backend's switch off, nothing is asked", ctx do
      {_conversation, server, fake} = open_suggesting(ctx, [{:text, "One."}, {:text, "Two."}])
      suggest_on(fake)

      :ok = ConversationServer.send_message(server, "first", ctx.admin)
      await_turn()

      suggest_on(fake, %{"suggest_next" => false})
      {:ok, _snapshot} = ConversationServer.attach(server, self())
      :ok = ConversationServer.send_message(server, "second", ctx.admin)
      await_turn()

      # The task runs (it reads the switch itself) and answers with nothing.
      await_suggestion_settled(server)
      refute_received {:assistant, _, {:suggestion, _}}
      assert length(FakeModelApi.requests(fake)) == 2
    end
  end

  test "OpenAI-compatible: the same loop, with its own message format", ctx do
    {conversation, server, fake} =
      open(ctx, "openai_api", [
        {:tool, "list_pipelines", %{}},
        {:text, "None yet."}
      ])

    :ok = ConversationServer.send_message(server, "list my pipelines", ctx.admin)
    assert %{outcome: :success} = await_turn()

    assert [tool] = Enum.filter(rows(conversation), &(&1.kind == :tool_call))
    assert tool.tool_name == "mcp__alternera__list_pipelines"
    refute tool.is_error

    [first, second] = FakeModelApi.requests(fake)
    assert first["model"] == "test-model"
    assert [%{"role" => "system"}, %{"role" => "user"}] = first["messages"]
    assert Enum.any?(first["tools"], &(&1["function"]["name"] == "list_pipelines"))

    assert [_system, _user, %{"role" => "assistant", "tool_calls" => [call]}, result] =
             second["messages"]

    assert result["role"] == "tool"
    assert result["tool_call_id"] == call["id"]
  end

  describe "attachments" do
    setup do
      png = <<0x89, "PNG\r\n", 0x1A, "\n", 0::64>>
      {:ok, image} = Attachments.from_upload(png, "shot.png")
      {:ok, pdf} = Attachments.from_upload("%PDF-1.7\n<< /Type /Page >>", "spec.pdf")
      {:ok, text} = Attachments.from_upload(~s({"status": 502}), "error.json")
      %{image: image, pdf: pdf, text: text}
    end

    test "Anthropic: an image, a PDF and a text file reach the model; the transcript keeps them",
         ctx do
      {conversation, server, fake} = open(ctx, "anthropic_api", [{:text, "Seen."}])

      :ok =
        ConversationServer.send_message(server, "what went wrong?", ctx.admin, nil, [
          ctx.image,
          ctx.pdf,
          ctx.text
        ])

      assert %{outcome: :success} = await_turn()

      [request] = FakeModelApi.requests(fake)
      %{"role" => "user", "content" => content} = List.last(request["messages"])
      assert ["image", "document", "text"] = Enum.map(content, & &1["type"])
      text = List.last(content)["text"]
      assert text =~ "what went wrong?"
      assert text =~ ~s(<attachment name="error.json">\n{"status": 502}\n</attachment>)

      [user_row] = Enum.filter(rows(conversation), &(&1.kind == :user))
      assert user_row.text == "what went wrong?"

      assert [
               %{"kind" => "image", "name" => "shot.png", "id" => image_id},
               %{"kind" => "pdf", "name" => "spec.pdf"},
               %{"kind" => "text", "name" => "error.json", "media_type" => "text/plain"}
             ] = user_row.attachments

      # The bytes are kept apart, for the conversation's user alone.
      assert {:ok, stored} = Ash.get(Attachment, image_id, actor: ctx.admin)
      assert stored.data == ctx.image.data and stored.size == byte_size(ctx.image.data)

      other = create_user()
      assert {:error, _} = Ash.get(Attachment, image_id, actor: other)
    end

    test "a message of attachments alone is sent, and titles the conversation", ctx do
      {conversation, server, _fake} = open(ctx, "anthropic_api", [{:text, "A screenshot."}])

      :ok = ConversationServer.send_message(server, "  ", ctx.admin, nil, [ctx.image])
      assert %{outcome: :success} = await_turn()

      {:ok, conversation} = Ash.get(Conversation, conversation.id, authorize?: false)
      assert conversation.title == "shot.png"
    end

    test "OpenAI-compatible: refused for a model not set to read images, sent once it is",
         ctx do
      {conversation, server, fake} = open(ctx, "openai_api", [{:text, "A cat."}])

      assert {:error, {:attachments, {:not_read, :image}}} =
               ConversationServer.send_message(server, "what is it?", ctx.admin, nil, [ctx.image])

      assert [] == Enum.filter(rows(conversation), &(&1.kind == :user))

      SystemSettings.put_test_override(:assistant, %{
        backends: %{
          "openai_api" => %{
            "enabled" => true,
            "model" => "test-model",
            "image_models" => ["test-*"]
          }
        },
        openai_api_key_set?: true
      })

      :ok =
        ConversationServer.send_message(server, "what is it?", ctx.admin, nil, [
          ctx.image,
          ctx.text
        ])

      assert %{outcome: :success} = await_turn()

      [request] = FakeModelApi.requests(fake)
      %{"content" => [image, text]} = List.last(request["messages"])

      assert %{"type" => "image_url", "image_url" => %{"url" => "data:image/png;base64," <> _}} =
               image

      assert %{"type" => "text", "text" => text} = text
      assert text =~ "what is it?\n\n<attachment name=\"error.json\">"

      # Still no PDFs for it.
      assert {:error, {:attachments, {:not_read, :pdf}}} =
               ConversationServer.send_message(server, "and this?", ctx.admin, nil, [ctx.pdf])
    end

    test "the history keeps the picture for the next turn", ctx do
      {conversation, server, fake} =
        open(ctx, "anthropic_api", [{:text, "A chart."}, {:text, "Blue."}])

      :ok = ConversationServer.send_message(server, "what is it?", ctx.admin, nil, [ctx.image])
      assert %{outcome: :success} = await_turn()
      :ok = ConversationServer.send_message(server, "which colour?", ctx.admin)
      assert %{outcome: :success} = await_turn()

      [_first, second] = FakeModelApi.requests(fake)
      [first_user | _rest] = Enum.filter(second["messages"], &(&1["role"] == "user"))

      assert [%{"type" => "image", "source" => source}, %{"type" => "text"}] =
               first_user["content"]

      assert source["data"] == Base.encode64(ctx.image.data)
      assert List.last(second["messages"])["content"] =~ "which colour?"

      # The history file refers to the stored picture; its bytes are not in it.
      [path] = Path.wildcard(Path.join(Paths.history_dir(conversation.id), "*.json"))
      history = File.read!(path)
      assert history =~ ~s("alternera_attachment")
      refute history =~ Base.encode64(ctx.image.data)
    end
  end

  test "a turn reports its prefix, each model call and each tool call as telemetry", ctx do
    test_pid = self()
    handler = "api-backend-test-#{System.unique_integer([:positive])}"

    :telemetry.attach_many(
      handler,
      for(
        event <- [[:turn, :start], [:model_request, :stop], [:tool_call, :stop], [:turn, :stop]],
        do: [:alternera, :assistant | event]
      ),
      # Only this test's turn: the server and its turn list the test in
      # `$callers`, the turns of the tests beside it do not.
      fn event, measurements, metadata, _config ->
        if test_pid in [self() | Process.get(:"$callers", [])],
          do: send(test_pid, {:telemetry, Enum.drop(event, 2), measurements, metadata})
      end,
      nil
    )

    on_exit(fn -> :telemetry.detach(handler) end)

    # A proxy tool's arguments come under "input"; the event names those
    # inside it.
    {conversation, server, _fake} =
      open(ctx, "openai_api", [
        {:tool, "list_pipelines", %{"input" => %{"limit" => 5, "enabled" => true}}},
        {:text, "None yet."}
      ])

    :ok = ConversationServer.send_message(server, "list my pipelines", ctx.admin)
    assert %{outcome: :success} = await_turn()

    assert_received {:telemetry, [:turn, :start], start, %{conversation_id: id}}
    assert id == conversation.id
    assert start.tool_count > 100
    assert start.tools_bytes > start.system_bytes

    assert_received {:telemetry, [:model_request, :stop], first,
                     %{step: 1, stop: :tool_use, tool_calls: ["list_pipelines"]}}

    assert first.duration > 0
    # The fake's OpenAI-compatible stream reports no usage: nil, not 0.
    assert %{input_tokens: nil, output_tokens: nil, first_text: nil} = first
    assert first.messages_bytes > 0

    assert_received {:telemetry, [:tool_call, :stop], call,
                     %{
                       tool: "list_pipelines",
                       offered?: true,
                       is_error: false,
                       cut?: false,
                       arguments: ["enabled", "limit"]
                     }}

    assert call.result_bytes > 0
    assert_received {:telemetry, [:model_request, :stop], _second, %{step: 2, stop: :end_turn}}
    assert_received {:telemetry, [:turn, :stop], %{steps: 2}, %{result: "success"}}
  end

  test "a member runs on the tenant's own OpenAI-compatible server and model", ctx do
    fake = FakeModelApi.start([{:text, "Hello from the tenant's model."}])
    member = create_user(%{name: "Mia"})
    create_membership(member, ctx.tenant, "test_admin")

    # The installation's backends are not shared, so only the tenant's own
    # runs for a member; 127.0.0.1 is on the test configuration's allowlist.
    {:ok, _} =
      TenantConfig.put(
        ctx.tenant.id,
        %{
          backends: %{
            "openai_api" => %{
              "enabled" => true,
              "base_url" => fake.url,
              "model" => "tenant-model"
            }
          },
          openai_api_key: "tenant-key"
        },
        ctx.admin
      )

    {:ok, conversation} = Conversations.start(member, ctx.tenant.id)
    assert conversation.backend == "openai_api"

    Phoenix.PubSub.subscribe(Alternera.PubSub, ConversationServer.topic(conversation.id))
    {:ok, server} = Conversations.open(conversation.id, turn_opts: [batch_ms: 20])

    on_exit(fn ->
      if Process.alive?(server),
        do:
          DynamicSupervisor.terminate_child(
            Alternera.Assistant.ConversationSupervisor,
            server
          )
    end)

    :ok = ConversationServer.send_message(server, "hi", member)
    assert %{outcome: :success} = await_turn()

    assert [request] = FakeModelApi.requests(fake)
    assert request["model"] == "tenant-model"
  end

  test "deleting the conversation removes its history files", ctx do
    {conversation, server, _fake} = open(ctx, "anthropic_api", [{:text, "Hello."}])
    :ok = ConversationServer.send_message(server, "hi", ctx.admin)
    await_turn()

    dir = Paths.history_dir(conversation.id)
    assert [_file] = File.ls!(dir)

    :ok = Conversations.delete(conversation.id, ctx.admin)
    refute File.exists?(dir)
  end

  test "OpenAI-compatible: a call sent without an id still pairs with its result", ctx do
    {_conversation, server, fake} =
      open(ctx, "openai_api", [
        {:tool_without_id, "list_pipelines", %{}},
        {:text, "None yet."}
      ])

    :ok = ConversationServer.send_message(server, "list my pipelines", ctx.admin)
    assert %{outcome: :success} = await_turn()

    [_first, second] = FakeModelApi.requests(fake)

    assert [_system, _user, %{"tool_calls" => [%{"id" => "call_0"}]}, result] =
             second["messages"]

    assert result["tool_call_id"] == "call_0"
  end

  test "OpenAI-compatible: a call cut off at the length limit is not run", ctx do
    {conversation, server, fake} =
      open(ctx, "openai_api", [
        {:tool_cut_off, "list_pipelines", ~s({"input": {"filter)},
        {:text, "Sorry."}
      ])

    :ok = ConversationServer.send_message(server, "list my pipelines", ctx.admin)
    row = await_turn()
    assert row.kind == :result
    assert row.text =~ "cut off"

    assert [tool] = Enum.filter(rows(conversation), &(&1.kind == :tool_call))
    assert tool.is_error
    assert tool.result_preview =~ "Not run"

    # The stored call carries arguments a strict server accepts.
    :ok = ConversationServer.send_message(server, "again", ctx.admin)
    await_turn()
    [_first, second] = FakeModelApi.requests(fake)

    assert [_system, _user, %{"tool_calls" => [call]}, %{"role" => "tool"}, _again] =
             second["messages"]

    assert call["function"]["arguments"] == "{}"
  end

  for backend <- ["anthropic_api", "openai_api"] do
    test "#{backend}: a stream cut off twice running is an error, not an answer", ctx do
      {_conversation, server, fake} =
        open(ctx, unquote(backend), [{:truncated, "Half an"}, {:truncated, "Half an"}])

      :ok = ConversationServer.send_message(server, "hi", ctx.admin)
      row = await_turn()
      assert row.kind == :error
      assert row.text =~ "ended before it was complete"
      assert length(FakeModelApi.requests(fake)) == 2
    end

    test "#{backend}: a stream cut off once is asked again, with a note not kept", ctx do
      {_conversation, server, fake} =
        open(ctx, unquote(backend), [
          {:truncated, "Half an"},
          {:tool, "list_pipelines", %{}},
          {:text, "Done."}
        ])

      :ok = ConversationServer.send_message(server, "list my pipelines", ctx.admin)
      assert %{outcome: :success} = await_turn()

      [first, retry, after_tool] = FakeModelApi.requests(fake)
      note = List.last(retry["messages"])
      assert note["role"] == "user"
      assert inspect(note["content"]) =~ "broke off before it was complete"
      assert retry["messages"] |> Enum.drop(-1) == first["messages"]
      refute inspect(after_tool["messages"]) =~ "broke off"
    end
  end

  test "the Anthropic adapter refuses a call without a key instead of sending it" do
    assert {:error, :no_key} =
             AnthropicApi.answer(
               %{api_key: nil, model: nil, base_url: "http://127.0.0.1:1"},
               %{system: "", messages: [], tools: []},
               fn _ -> :ok end
             )
  end

  test "a large tool result is cut before it goes to the model", ctx do
    put_env(:assistant_max_result_bytes, 20)

    {conversation, server, fake} =
      open(ctx, "anthropic_api", [{:tool, "list_pipelines", %{}}, {:text, "Done."}])

    :ok = ConversationServer.send_message(server, "list my pipelines", ctx.admin)
    assert %{outcome: :success} = await_turn()

    [_first, second] = FakeModelApi.requests(fake)
    [%{"content" => [result]}] = Enum.take(second["messages"], -1)
    assert result["content"] =~ ~r/^.{1,20}\n\[Result cut at 20 of \d+ bytes/s

    assert [tool] = Enum.filter(rows(conversation), &(&1.kind == :tool_call))
    assert tool.result_preview =~ "Result cut at 20"
  end

  test "a backend's context window sets the result cap and the window the turn reports", ctx do
    {conversation, server, fake} =
      open(
        ctx,
        "openai_api",
        [{:tool, "get_pipeline_guide", %{"topic" => "all"}}, {:text, "Done."}],
        %{context_window: 8_192}
      )

    :ok = ConversationServer.send_message(server, "read the guide", ctx.admin)
    assert %{outcome: :success} = await_turn()

    # A sixteenth of 8,192 tokens is 2,048 bytes, under the floor of 16,000.
    [_first, second] = FakeModelApi.requests(fake)
    %{"content" => result} = List.last(second["messages"])
    assert result =~ ~r/\n\[Result cut at 16000 of \d+ bytes/

    result_row = Enum.find(rows(conversation), &(&1.kind == :result))
    assert %{"context_window" => 8_192} = result_row.stats
  end

  test "Anthropic: prompt caching switched off sends no cache fields", ctx do
    {_conversation, server, fake} =
      open(ctx, "anthropic_api", [{:text, "Hi."}], %{prompt_caching: false})

    :ok = ConversationServer.send_message(server, "hi", ctx.admin)
    assert %{outcome: :success} = await_turn()

    [request] = FakeModelApi.requests(fake)
    assert is_binary(request["system"])
    refute Map.has_key?(request, "cache_control")
  end

  test "Anthropic: a Claude model's window keeps clearing off where the default would fire",
       ctx do
    # Five results past the 160,000-byte default with the full tool list,
    # well under 60% of the model's 1,000,000 tokens.
    calls = for _i <- 1..5, do: {:tool, "get_pipeline_guide", %{}}
    {_conversation, server, fake} = open(ctx, "anthropic_api", calls ++ [{:text, "Done."}])

    :ok = ConversationServer.send_message(server, "tell me about pipelines", ctx.admin)
    assert %{outcome: :success} = await_turn()

    last = List.last(FakeModelApi.requests(fake))
    refute Jason.encode!(last["messages"]) =~ "Cleared to make room"
  end

  test "the result cap is a sixteenth of the window, from 16,000 bytes up to 100,000" do
    assert Api.max_result_bytes(nil) == 100_000
    assert Api.max_result_bytes(32_768) == 16_000
    assert Api.max_result_bytes(65_536) == 16_384
    assert Api.max_result_bytes(131_072) == 32_768
    assert Api.max_result_bytes(1_000_000) == 100_000
  end

  test "a history that cannot be written ends the turn with an error that says so", ctx do
    blocker =
      Path.join(System.tmp_dir!(), "assistant_blocker_#{System.unique_integer([:positive])}")

    File.write!(blocker, "a file where the assistant folder should be")
    on_exit(fn -> File.rm(blocker) end)

    put_env(
      :storage_paths,
      Keyword.put(Application.get_env(:alternera, :storage_paths), :assistant_dir, blocker)
    )

    {_conversation, server, _fake} = open(ctx, "anthropic_api", [{:text, "Hello."}])

    :ok = ConversationServer.send_message(server, "hi", ctx.admin)
    row = await_turn()
    assert row.kind == :error
    assert row.text =~ "history could not be written"
  end

  test "a model picked for the conversation is the one the request names", ctx do
    SystemSettings.put_test_override(:assistant, %{
      backends: %{"anthropic_api" => %{"enabled" => true, "models" => ["claude-sonnet-5-5"]}},
      anthropic_api_key_set?: true
    })

    {_conversation, server, fake} = open(ctx, "anthropic_api", [{:text, "Hi."}])
    :ok = ConversationServer.set_model(server, ctx.admin, "claude-sonnet-5-5")
    :ok = ConversationServer.send_message(server, "hi", ctx.admin)
    await_turn()

    assert [%{"model" => "claude-sonnet-5-5"}] = FakeModelApi.requests(fake)
  end

  test "a provider error ends the turn with its message", ctx do
    {_conversation, server, _fake} =
      open(ctx, "anthropic_api", [
        {:http, 401,
         ~s({"type":"error","error":{"type":"authentication_error","message":"invalid x-api-key"}})}
      ])

    :ok = ConversationServer.send_message(server, "hi", ctx.admin)
    row = await_turn()
    assert row.kind == :error
    assert row.text =~ "invalid x-api-key"
  end

  test "a backend switched off since the conversation started refuses the turn", ctx do
    {_conversation, server, _fake} = open(ctx, "anthropic_api", [])

    SystemSettings.put_test_override(:assistant, %{
      backends: %{"anthropic_api" => %{"enabled" => false}}
    })

    assert {:error, _reason} = ConversationServer.send_message(server, "hi", ctx.admin)
    row = await_turn()
    assert row.text =~ "Anthropic API"
  end
end
