defmodule Alternera.Assistant.ApiBackendConversationTest do
  @moduledoc """
  Conversations on a model API backend (spec 059): the proxy runs the tool
  loop (`Assistant.Turn.Api`) against a fake provider
  (`Alternera.FakeModelApi`), and calls the proxy's real MCP endpoint,
  served on a test port, with the conversation key. Covers the Anthropic
  and the OpenAI-compatible adapter, the transcript rows, the history kept
  between turns (thinking blocks unchanged), a card for a tool that needs
  one, and a provider error.

  This file holds the drafts the agent joined, the suggested next message,
  attachments, telemetry, a member's own server, deleting a conversation
  and the OpenAI-compatible call pairing; split from
  `Alternera.Assistant.ApiBackendTest` so that ExUnit runs the parts side
  by side. The setup and helpers are `Alternera.ApiBackendHelpers`.
  """

  # Async: the endpoint is served on a port of the test's own, whose
  # requests take the test's `$callers` (`Alternera.SandboxedEndpoint`), and
  # the MCP url, the API keys, the assistant folder and the size limits are
  # the test's own (`Alternera.ScopedEnv`), which the conversation's server
  # and turn see through the same chain.
  use Alternera.DataCase, async: true

  import Alternera.TestHelpers
  import Alternera.ApiBackendHelpers

  alias Alternera.Accounts.User
  alias Alternera.Assistant.Attachment
  alias Alternera.Assistant.Attachments
  alias Alternera.Assistant.Conversation
  alias Alternera.Assistant.Conversations
  alias Alternera.Assistant.ConversationServer
  alias Alternera.Assistant.Paths
  alias Alternera.Assistant.Permissions
  alias Alternera.Assistant.TenantConfig
  alias Alternera.Assistant.Turn.Api
  alias Alternera.Editing.Session
  alias Alternera.Editing.Sessions
  alias Alternera.FakeModelApi
  alias Alternera.SystemSettings
  alias Ash.Resource.Info, as: ResourceInfo

  setup :setup_api_backend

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

  # The session's lease participants: an agent's joins, never a person's editor.
  defp agent_clients(key) do
    case Sessions.lookup(key) do
      nil ->
        []

      pid ->
        pid
        |> Session.snapshot()
        |> Map.fetch!(:participants)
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
    create_membership(member, ctx.tenant, "developer")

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

  test "the history is readable by the proxy's OS user only, an older folder included", ctx do
    {conversation, server, _fake} =
      open(ctx, "anthropic_api", [{:text, "Hello."}, {:text, "Again."}])

    :ok = ConversationServer.send_message(server, "hi", ctx.admin)
    await_turn()

    dir = Paths.history_dir(conversation.id)
    assert [file] = File.ls!(dir)
    assert Bitwise.band(File.stat!(dir).mode, 0o777) == 0o700
    assert Bitwise.band(File.stat!(Path.join(dir, file)).mode, 0o777) == 0o600

    # A folder and a file left open by an earlier version are closed by the
    # next save.
    File.chmod!(dir, 0o755)
    File.chmod!(Path.join(dir, file), 0o644)
    :ok = ConversationServer.send_message(server, "again", ctx.admin)
    await_turn()

    assert Bitwise.band(File.stat!(dir).mode, 0o777) == 0o700
    assert Bitwise.band(File.stat!(Path.join(dir, file)).mode, 0o777) == 0o600
  end

  # A tenant switch is a context boundary: the next tenant's model server
  # (its own backend, its recording) must not receive what the agent read in
  # the tenant before.
  test "a tenant switch drops the history: the next turn sends nothing from before it", ctx do
    {conversation, server, fake} =
      open(ctx, "openai_api", [{:text, "Read it."}, {:text, "Hello B."}])

    :ok = ConversationServer.send_message(server, "SECRET OF TENANT A", ctx.admin)
    assert %{outcome: :success} = await_turn()
    assert [_file] = File.ls!(Paths.history_dir(conversation.id))

    other = create_tenant()
    create_membership(ctx.admin, other, "tenant_admin")
    assert :ok = ConversationServer.switch_tenant(server, other.id, ctx.admin)

    refute File.exists?(Paths.history_dir(conversation.id))
    assert ConversationServer.conversation(server).agent_session_id == nil
    assert Enum.any?(rows(conversation), &(&1.kind == :context_cleared))

    :ok = ConversationServer.send_message(server, "hi", ctx.admin)
    assert %{outcome: :success} = await_turn()

    [_first, second] = FakeModelApi.requests(fake)
    refute Jason.encode!(second["messages"]) =~ "SECRET OF TENANT A"
    assert [%{"role" => "system"}, %{"role" => "user"}] = second["messages"]
  end

  test "deleting the conversation removes its history files", ctx do
    {conversation, server, _fake} = open(ctx, "anthropic_api", [{:text, "Hello."}])
    :ok = ConversationServer.send_message(server, "hi", ctx.admin)
    await_turn()

    dir = Paths.history_dir(conversation.id)
    assert [_file] = File.ls!(dir)
    stderr = Paths.stderr_path(conversation.id)
    # Only a turn of a CLI agent makes this folder; no such test may have run.
    File.mkdir_p!(Path.dirname(stderr))
    File.write!(stderr, "what the agent program printed")

    :ok = Conversations.delete(conversation.id, ctx.admin)
    refute File.exists?(dir)
    refute File.exists?(stderr)
  end

  test "a user's delete forgets their conversations: server stopped, history removed", ctx do
    {conversation, server, _fake} = open(ctx, "anthropic_api", [{:text, "Hello."}])
    :ok = ConversationServer.send_message(server, "hi", ctx.admin)
    await_turn()

    dir = Paths.history_dir(conversation.id)
    assert [_file] = File.ls!(dir)
    ref = Process.monitor(server)

    # The user's delete reads these ids first and forgets them once it has
    # committed (`Assistant.Changes.ForgetConversationsOnUserDestroy`).
    assert conversation.id in Conversations.ids_of_user(ctx.admin.id)
    :ok = Conversations.forget([conversation.id])

    assert_receive {:DOWN, ^ref, :process, ^server, _reason}
    refute File.exists?(dir)

    changes =
      for %{change: {module, _opts}} <- ResourceInfo.changes(User),
          do: module

    assert Alternera.Assistant.Changes.ForgetConversationsOnUserDestroy in changes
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
end
