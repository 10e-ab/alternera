defmodule Alternera.Assistant.ConversationServerTest do
  @moduledoc """
  A conversation's server running turns of the fake coding agent (spec 057):
  the transcript rows, the events a sidebar receives, one turn at a time,
  stopping, the agent session, the tenant switch, and the fake agent's real
  MCP calls (a tool, a permission card) against the proxy's own endpoint,
  served on a test port.
  """

  # Async: the endpoint is served on a port of the test's own, whose
  # requests take the test's `$callers` (`Alternera.SandboxedEndpoint`); the
  # MCP url, the argv sink and the assistant folder are the test's own
  # (`Alternera.ScopedEnv`), which the conversation's server and its turn
  # see through the same chain; and a test stops only its own servers.
  use Alternera.DataCase, async: true

  import Alternera.TestHelpers

  alias Alternera.Accounts.ApiKey
  alias Alternera.Assistant.Attachments
  alias Alternera.Assistant.ContextOverrides
  alias Alternera.Assistant.Conversation
  alias Alternera.Assistant.Conversations
  alias Alternera.Assistant.ConversationServer
  alias Alternera.Assistant.Message
  alias Alternera.Assistant.PageContext
  alias Alternera.Assistant.Permissions
  alias Alternera.Assistant.RequestWork
  alias Alternera.Assistant.TenantConfig
  alias Alternera.Editing.Session
  alias Alternera.Editing.Sessions
  alias Alternera.FakeAgent
  alias Alternera.Licensing
  alias Alternera.Mcp.PipelineTextTools
  alias Alternera.SystemActor

  setup do
    port = Alternera.SandboxedEndpoint.start()
    put_env(:assistant_mcp_url, "http://127.0.0.1:#{port}/mcp")
    put_env(:assistant_argv_sink, self())

    dir = Path.join(System.tmp_dir!(), "assistant_server_#{System.unique_integer([:positive])}")

    put_env(
      :storage_paths,
      Keyword.put(Application.get_env(:alternera, :storage_paths), :assistant_dir, dir)
    )

    # The servers' turns go first: one still starting would `cd` into the
    # removed folder (`FakeAgent.stop_conversations/1`).
    test = self()

    on_exit(fn ->
      FakeAgent.stop_conversations(test)
      File.rm_rf(dir)
    end)

    tenant = create_tenant()
    admin = create_user(%{is_super_admin: true, name: "Ada"})
    create_membership(admin, tenant, "tenant_admin")
    {:ok, conversation} = Conversation.start(%{tenant_id: tenant.id}, actor: admin)
    Phoenix.PubSub.subscribe(Alternera.PubSub, ConversationServer.topic(conversation.id))

    %{tenant: tenant, admin: admin, conversation: conversation}
  end

  defp put_env(key, value), do: Alternera.ScopedEnv.put_test_override(key, value)

  defp open(ctx, fixture, opts \\ []) do
    {fake_opts, server_opts} =
      Keyword.split(opts, [:sleep_before_result, :sleep_at_end, :document_id, :hold])

    {:ok, server} =
      Conversations.open(
        ctx.conversation.id,
        Keyword.merge(
          [
            turn_opts: [batch_ms: 20, grace_ms: 500],
            extra_env: FakeAgent.fixture_env(fixture, Keyword.put(fake_opts, :delay_ms, 0))
          ],
          server_opts
        )
      )

    # The server and its turn, which it does not stop for us.
    test = self()
    on_exit(fn -> FakeAgent.stop_conversations(test) end)

    server
  end

  defp await_turn(timeout \\ 10_000) do
    receive do
      {:assistant, _, {:turn_finished, _turn, row}} -> row
    after
      timeout -> flunk("the turn did not finish")
    end
  end

  # The streamed text, chunk by chunk, until it ends with `suffix`.
  defp await_text(suffix, acc \\ "") do
    receive do
      {:assistant, _, {:text, _turn_id, chunk}} ->
        text = acc <> chunk
        if String.ends_with?(text, suffix), do: text, else: await_text(suffix, text)
    after
      5_000 -> flunk("the text did not end with #{inspect(suffix)}; got #{inspect(acc)}")
    end
  end

  defp rows(conversation) do
    {:ok, rows} = Message.for_conversation(conversation.id, authorize?: false)
    rows
  end

  describe "the suggested next message on the coding agent" do
    test "a one-shot run of the agent answers it, and the backend's switch turns it off", ctx do
      server = open(ctx, "simple_text", suggest?: true)
      {:ok, %{suggestion: nil}} = ConversationServer.attach(server, self())

      :ok = ConversationServer.send_message(server, "hello", ctx.admin)
      await_turn()
      assert_receive {:assistant, _, {:suggestion, "Run the fake check again"}}, 5_000

      assert {:ok, %{suggestion: "Run the fake check again"}} =
               ConversationServer.attach(server, self())

      # Clear context drops it: it was written for what came before.
      :ok = ConversationServer.clear_context(server, ctx.admin)
      assert_receive {:assistant, _, {:suggestion, nil}}, 1_000
      assert {:ok, %{suggestion: nil}} = ConversationServer.attach(server, self())

      Alternera.SystemSettings.put_test_override(:assistant, %{
        backends: %{"claude_code" => %{"enabled" => true, "suggest_next" => false}}
      })

      on_exit(fn -> Alternera.SystemSettings.delete_test_override(:assistant) end)

      :ok = ConversationServer.send_message(server, "again", ctx.admin)
      await_turn()

      # The suggestion task still runs and answers nothing: once the server
      # has taken its answer (`suggest_for` cleared), any suggestion would
      # already have been broadcast, so no wait is needed to rule one out.
      assert_eventually(fn -> assert :sys.get_state(server).suggest_for == nil end)
      refute_received {:assistant, _, {:suggestion, _}}
      assert {:ok, %{suggestion: nil}} = ConversationServer.attach(server, self())
    end
  end

  describe "the suggested next message after Clear context" do
    test "is written from what was said since, not from the cleared rows", ctx do
      server = open(ctx, "simple_text", suggest?: true)
      {:ok, _snapshot} = ConversationServer.attach(server, self())

      :ok = ConversationServer.send_message(server, "the forgotten topic", ctx.admin)
      await_turn()
      assert_receive {:assistant, _, {:suggestion, "Ask about the forgotten topic"}}, 5_000

      :ok = ConversationServer.clear_context(server, ctx.admin)
      assert_receive {:assistant, _, {:suggestion, nil}}, 1_000

      :ok = ConversationServer.send_message(server, "something new", ctx.admin)
      await_turn()
      assert_receive {:assistant, _, {:suggestion, "Run the fake check again"}}, 5_000
    end
  end

  # A subagent left working in the background: the sidebars see it running,
  # its end is a line in the conversation, and the turn waits for it.
  test "a background agent: running while it works, its failure a system row", ctx do
    server =
      open(ctx, "background_task", turn_opts: [batch_ms: 20, grace_ms: 500, exit_wait_ms: 200])

    assert :ok = ConversationServer.send_message(server, "hello", ctx.admin)
    assert_receive {:assistant, _, {:turn_started, turn_id, _}}, 5_000

    assert_receive {:assistant, _,
                    {:background, ^turn_id,
                     [%{task_id: "task-1", description: "Fix the checker"}]}},
                   5_000

    assert_receive {:assistant, _, {:message, ^turn_id, %{kind: :system, text: text}}}, 5_000

    assert text ==
             "Background agent \u201cFix the checker\u201d failed: Two tests failed in the checker."

    assert_receive {:assistant, _, {:background, ^turn_id, []}}, 5_000

    assert %{kind: :result, outcome: :success} = await_turn()

    assert Enum.any?(
             rows(ctx.conversation),
             &(&1.kind == :assistant and &1.text == "It failed: two tests.")
           )
  end

  # Stop (or the ceiling, a crash) ends the agent and what it left running:
  # the user is told which background agent went with it.
  test "a turn stopped with a background agent running says it was stopped", ctx do
    # Held before its first result line, so the agent's own end, which comes
    # after it, cannot arrive before the stop does.
    server =
      open(ctx, "background_task",
        hold: FakeAgent.hold(),
        turn_opts: [batch_ms: 20, grace_ms: 500, exit_wait_ms: 200]
      )

    assert :ok = ConversationServer.send_message(server, "hello", ctx.admin)
    assert_receive {:assistant, _, {:background, turn_id, [_task]}}, 5_000
    ConversationServer.stop_turn(server, turn_id)

    assert_receive {:assistant, _, {:message, ^turn_id, %{kind: :system, text: text}}}, 5_000
    assert text =~ "Background agent \u201cFix the checker\u201d was stopped"
    assert_receive {:assistant, _, {:background, ^turn_id, []}}, 5_000
    await_turn()
  end

  test "a turn: the user row, streamed text, the assistant row and the result", ctx do
    server = open(ctx, "simple_text")

    assert :ok = ConversationServer.send_message(server, "hello", ctx.admin)
    assert_receive {:assistant, _, {:turn_started, turn_id, %{kind: :user, text: "hello"}}}, 5_000
    assert_receive {:assistant, _, {:text, ^turn_id, _chunk}}, 5_000
    assert_receive {:assistant, _, {:message, ^turn_id, %{kind: :assistant, text: text}}}, 5_000
    assert %{kind: :result, outcome: :success} = result = await_turn()

    # How full the context is: the recorded call's usage, and the 1M window
    # of the model the CLI's init line names (claude-opus-5-5[1m]).
    assert %{"context_tokens" => tokens, "context_window" => 1_000_000} = result.stats
    assert tokens > 0

    assert [:user, :assistant, :result] == Enum.map(rows(ctx.conversation), & &1.kind)
    assert [1, 2, 3] == Enum.map(rows(ctx.conversation), & &1.seq)
    assert text =~ "Hello"

    conversation = ConversationServer.conversation(server)
    assert conversation.turns == 1
    assert conversation.title == "hello"
    assert is_binary(conversation.agent_session_id)
  end

  test "a model picked for the conversation reaches the CLI from the next turn", ctx do
    Alternera.SystemSettings.put_test_override(:assistant, %{
      backends: %{"claude_code" => %{"enabled" => true, "models" => ["sonnet", "opus"]}}
    })

    on_exit(fn -> Alternera.SystemSettings.delete_test_override(:assistant) end)
    server = open(ctx, "simple_text")

    assert {:error, :model_not_offered} = ConversationServer.set_model(server, ctx.admin, "gpt-9")
    assert :ok = ConversationServer.set_model(server, ctx.admin, "sonnet")
    assert_receive {:assistant, _, {:conversation_changed, %{model: "sonnet"}}}

    :ok = ConversationServer.send_message(server, "one", ctx.admin)
    assert_receive {:assistant_argv, argv}, 5_000
    await_turn()
    assert Enum.at(argv, Enum.find_index(argv, &(&1 == "--model")) + 1) == "sonnet"

    # Back to the default: no --model at all.
    assert :ok = ConversationServer.set_model(server, ctx.admin, "")
    :ok = ConversationServer.send_message(server, "two", ctx.admin)
    assert_receive {:assistant_argv, argv}, 5_000
    await_turn()
    refute "--model" in argv
  end

  test "a picked permission mode reaches the next turn's agent", ctx do
    server = open(ctx, "auto_mode")

    assert {:error, :permission_mode_not_offered} =
             ConversationServer.set_permission_mode(server, ctx.admin, "bypassPermissions")

    assert :ok = ConversationServer.set_permission_mode(server, ctx.admin, "auto")
    assert_receive {:assistant, _, {:conversation_changed, %{permission_mode: "auto"}}}

    :ok = ConversationServer.send_message(server, "one", ctx.admin)
    assert_receive {:assistant_argv, argv}, 5_000
    await_turn()
    assert Enum.at(argv, Enum.find_index(argv, &(&1 == "--permission-mode")) + 1) == "auto"
  end

  test "clearing the context starts a fresh agent session and marks the transcript", ctx do
    server = open(ctx, "simple_text")

    :ok = ConversationServer.send_message(server, "one", ctx.admin)
    assert_receive {:assistant_argv, first}, 5_000
    await_turn()

    assert :ok = ConversationServer.clear_context(server, ctx.admin)
    assert_receive {:assistant, _, {:message, nil, %{kind: :context_cleared}}}
    assert ConversationServer.conversation(server).agent_session_id == nil

    :ok = ConversationServer.send_message(server, "two", ctx.admin)
    assert_receive {:assistant_argv, second}, 5_000
    await_turn()

    refute "--resume" in second
    old = Enum.at(first, Enum.find_index(first, &(&1 == "--session-id")) + 1)
    new = Enum.at(second, Enum.find_index(second, &(&1 == "--session-id")) + 1)
    assert new != old

    assert [:user, :assistant, :result, :context_cleared, :user, :assistant, :result] ==
             Enum.map(rows(ctx.conversation), & &1.kind)
  end

  test "clearing the context is refused during a turn and for someone else", ctx do
    server = open(ctx, "simple_text", sleep_before_result: 5)
    other = create_user(%{is_super_admin: true})

    assert {:error, :not_owner} = ConversationServer.clear_context(server, other)

    :ok = ConversationServer.send_message(server, "one", ctx.admin)
    assert_receive {:assistant, _, {:turn_started, _, _}}, 5_000
    assert {:error, :turn_in_progress} = ConversationServer.clear_context(server, ctx.admin)
    ConversationServer.stop_turn(server)
    await_turn()
  end

  test "the first turn mints the session, the next resumes it; the page context reaches the prompt",
       ctx do
    server = open(ctx, "simple_text")

    context =
      PageContext.new(
        tenant_id: ctx.tenant.id,
        page: :pipelines,
        pipeline_id: "p-1"
      )

    :ok = ConversationServer.send_message(server, "one", ctx.admin, context)
    assert_receive {:assistant_argv, first}, 5_000
    assert_receive {:assistant_message, first_message}, 5_000
    await_turn()

    elsewhere = PageContext.new(tenant_id: ctx.tenant.id, page: :tests, path: "/tests")
    :ok = ConversationServer.send_message(server, "two", ctx.admin, elsewhere)
    assert_receive {:assistant_argv, second}, 5_000
    assert_receive {:assistant_message, second_message}, 5_000
    await_turn()

    session = Enum.at(first, Enum.find_index(first, &(&1 == "--session-id")) + 1)
    assert Enum.at(second, Enum.find_index(second, &(&1 == "--resume")) + 1) == session

    prompt = Enum.at(first, Enum.find_index(first, &(&1 == "--append-system-prompt")) + 1)
    assert prompt =~ "working with Ada"
    assert prompt =~ "configuration only"

    # Where the user is comes with each message: a resumed session keeps the
    # system prompt it started with, so the prompt names no page.
    refute prompt =~ "Where the user is"

    assert Enum.at(second, Enum.find_index(second, &(&1 == "--append-system-prompt")) + 1) ==
             prompt

    assert first_message =~ ~r/\A\[Where the user is .*pipeline p-1.*\]\n\none\z/
    assert second_message =~ ~r/\A\[Where the user is .*page tests, path \/tests.*\]\n\ntwo\z/
  end

  defp user_texts(conversation) do
    for %{kind: :user, text: text} <- rows(conversation), do: text
  end

  defp queued_ids(server) do
    {:ok, %{queue: %{items: items}}} = ConversationServer.attach(server, self())
    Enum.map(items, & &1.id)
  end

  test "a message mid-turn is queued, and runs when the turn ends", ctx do
    hold = FakeAgent.hold()
    server = open(ctx, "simple_text", hold: hold)

    :ok = ConversationServer.send_message(server, "first", ctx.admin)

    assert {:ok, :queued} = ConversationServer.send_message(server, "second", ctx.admin)
    assert_receive {:assistant, _, {:queue_changed, %{items: [%{text: "second"}], held?: false}}}
    assert user_texts(ctx.conversation) == ["first"]

    FakeAgent.release(hold)
    await_turn()
    assert_receive {:assistant, _, {:turn_started, _, %{text: "second"}}}, 5_000
    assert_receive {:assistant, _, {:queue_changed, %{items: []}}}
    await_turn()
    assert user_texts(ctx.conversation) == ["first", "second"]
  end

  test "a removed message does not run", ctx do
    hold = FakeAgent.hold()
    server = open(ctx, "simple_text", hold: hold)

    :ok = ConversationServer.send_message(server, "first", ctx.admin)
    {:ok, :queued} = ConversationServer.send_message(server, "second", ctx.admin)

    [second] = queued_ids(server)
    other = create_user(%{})
    assert {:error, :not_owner} = ConversationServer.remove_queued(server, other, second)
    assert :ok = ConversationServer.remove_queued(server, ctx.admin, second)
    assert {:error, :not_found} = ConversationServer.remove_queued(server, ctx.admin, second)

    FakeAgent.release(hold)
    await_turn()
    # The next queued message would start in the same callback that ended
    # the turn; this call is served after it, so its turn_started would be
    # in the mailbox already.
    assert queued_ids(server) == []
    refute_received {:assistant, _, {:turn_started, _, %{text: "second"}}}
    assert user_texts(ctx.conversation) == ["first"]
  end

  test "messages sent while one waits join it, with the newest page context", ctx do
    other = create_tenant()
    create_membership(ctx.admin, other, "tenant_admin")
    hold = FakeAgent.hold()
    server = open(ctx, "simple_text", hold: hold)

    :ok = ConversationServer.send_message(server, "first", ctx.admin)
    {:ok, :queued} = ConversationServer.send_message(server, "second", ctx.admin)
    [id] = queued_ids(server)

    context = PageContext.new(tenant_id: other.id)
    {:ok, :queued} = ConversationServer.queue_message(server, "third", ctx.admin, context)

    assert_receive {:assistant, _,
                    {:queue_changed, %{items: [%{id: ^id, text: "second\n\nthird"}]}}}

    FakeAgent.release(hold)
    await_turn()
    assert_receive {:assistant, _, {:turn_started, _, %{text: "second\n\nthird"}}}, 5_000
    await_turn()
    assert user_texts(ctx.conversation) == ["first", "second\n\nthird"]
    assert ConversationServer.conversation(server).tenant_id == other.id
  end

  test "a taken message leaves the queue with its text", ctx do
    server = open(ctx, "simple_text", sleep_before_result: 30)

    :ok = ConversationServer.send_message(server, "first", ctx.admin)
    {:ok, :queued} = ConversationServer.send_message(server, "second", ctx.admin)
    {:ok, :queued} = ConversationServer.send_message(server, "third", ctx.admin)

    [id] = queued_ids(server)
    other = create_user(%{})
    assert {:error, :not_owner} = ConversationServer.take_queued(server, other, id)
    assert {:ok, "second\n\nthird", []} = ConversationServer.take_queued(server, ctx.admin, id)
    assert_receive {:assistant, _, {:queue_changed, %{items: [], held?: false}}}
    assert {:error, :not_found} = ConversationServer.take_queued(server, ctx.admin, id)
  end

  test "a queued message's attachments join it, and come back when it is taken", ctx do
    server = open(ctx, "simple_text", sleep_before_result: 30)
    {:ok, one} = Attachments.from_upload("one", "one.txt")
    {:ok, two} = Attachments.from_upload("two", "two.txt")

    :ok = ConversationServer.send_message(server, "first", ctx.admin)
    {:ok, :queued} = ConversationServer.send_message(server, "second", ctx.admin, nil, [one])
    {:ok, :queued} = ConversationServer.send_message(server, "", ctx.admin, nil, [two])

    assert_receive {:assistant, _,
                    {:queue_changed,
                     %{items: [%{text: "second", attachments: ["one.txt", "two.txt"]}]}}}

    # Never more than ten files a message, the queued ones included.
    many = List.duplicate(one, 9)

    assert {:error, {:attachments, {:too_many, 10}}} =
             ConversationServer.send_message(server, "more", ctx.admin, nil, many)

    [id] = queued_ids(server)
    assert {:ok, "second", [^one, ^two]} = ConversationServer.take_queued(server, ctx.admin, id)
  end

  test "a stop holds the queue until it is resumed", ctx do
    server = open(ctx, "simple_text", sleep_before_result: 30)

    :ok = ConversationServer.send_message(server, "first", ctx.admin)
    {:ok, :queued} = ConversationServer.send_message(server, "second", ctx.admin)
    assert_receive {:assistant, _, {:message, _, %{kind: :assistant}}}, 5_000
    ConversationServer.stop_turn(server)

    assert %{outcome: :stopped} = await_turn()
    assert_receive {:assistant, _, {:queue_changed, %{items: [_], held?: true}}}
    assert user_texts(ctx.conversation) == ["first"]

    assert :ok = ConversationServer.resume_queue(server, ctx.admin)
    assert_receive {:assistant, _, {:turn_started, _, %{text: "second"}}}, 5_000
  end

  test "a held message with an image the model does not read is not resumed", ctx do
    server = open(ctx, "simple_text", sleep_before_result: 30)
    {:ok, image} = Attachments.from_upload(<<0x89, "PNG\r\n", 0x1A, "\n", 0::64>>, "a.png")

    :ok = ConversationServer.send_message(server, "first", ctx.admin)
    {:ok, :queued} = ConversationServer.send_message(server, "look", ctx.admin, nil, [image])
    assert_receive {:assistant, _, {:message, _, %{kind: :assistant}}}, 5_000
    ConversationServer.stop_turn(server)
    assert %{outcome: :stopped} = await_turn()
    assert_receive {:assistant, _, {:queue_changed, %{items: [_], held?: true}}}

    Alternera.SystemSettings.put_test_override(:assistant, %{
      backends: %{"claude_code" => %{"enabled" => true, "image_models" => []}}
    })

    on_exit(fn -> Alternera.SystemSettings.delete_test_override(:assistant) end)

    # Refused to the caller, with no error row; the message stays held.
    assert {:error, {:attachments, {:not_read, :image}}} =
             ConversationServer.resume_queue(server, ctx.admin)

    # An error row would be broadcast before the call above replied.
    refute_received {:assistant, _, {:message, _, %{kind: :error}}}
    assert [_] = queued_ids(server)
  end

  test "a stop for a turn that already ended does not stop the next one", ctx do
    server = open(ctx, "simple_text", sleep_before_result: 30)

    :ok = ConversationServer.send_message(server, "first", ctx.admin)
    assert_receive {:assistant, _, {:turn_started, turn_id, _}}, 5_000

    ConversationServer.stop_turn(server, "an-earlier-turn")
    # The stop is a cast: this call is served after it, so a turn_stopping
    # it broadcast would be in the mailbox already.
    assert %{turns: _} = ConversationServer.conversation(server)
    refute_received {:assistant, _, {:turn_stopping, _}}

    ConversationServer.stop_turn(server, turn_id)
    assert_receive {:assistant, _, {:turn_stopping, ^turn_id}}, 5_000
    assert %{outcome: :stopped} = await_turn()
  end

  test "a message sent to a held queue joins its end and starts with it", ctx do
    server = open(ctx, "simple_text", sleep_before_result: 30)

    :ok = ConversationServer.send_message(server, "first", ctx.admin)
    {:ok, :queued} = ConversationServer.send_message(server, "second", ctx.admin)
    assert_receive {:assistant, _, {:message, _, %{kind: :assistant}}}, 5_000
    ConversationServer.stop_turn(server)
    await_turn()

    assert {:ok, :queued} = ConversationServer.send_message(server, "third", ctx.admin)
    assert_receive {:assistant, _, {:turn_started, _, %{text: "second\n\nthird"}}}, 5_000
    assert_receive {:assistant, _, {:queue_changed, %{items: [], held?: false}}}
  end

  # The queue holds one message that later ones join: it has a limit, so
  # a long turn cannot gather an unbounded prompt.
  test "the queued message refuses what would take it past its limit", ctx do
    server = open(ctx, "simple_text", sleep_before_result: 2)

    :ok = ConversationServer.send_message(server, "first", ctx.admin)
    half = String.duplicate("x", 60_000)
    assert {:ok, :queued} = ConversationServer.queue_message(server, half, ctx.admin)
    assert {:error, :queue_full} = ConversationServer.queue_message(server, half, ctx.admin)
    assert {:ok, :queued} = ConversationServer.queue_message(server, "short", ctx.admin)

    ConversationServer.stop_turn(server)
    await_turn()
  end

  test "a queued message moves the conversation to its page's tenant", ctx do
    other = create_tenant()
    create_membership(ctx.admin, other, "tenant_admin")
    hold = FakeAgent.hold()
    server = open(ctx, "simple_text", hold: hold)

    :ok = ConversationServer.send_message(server, "first", ctx.admin)
    context = PageContext.new(tenant_id: other.id)
    {:ok, :queued} = ConversationServer.queue_message(server, "second", ctx.admin, context)

    FakeAgent.release(hold)
    await_turn()
    assert_receive {:assistant, _, {:turn_started, _, %{text: "second"}}}, 5_000
    assert ConversationServer.conversation(server).tenant_id == other.id
  end

  test "stop: the turn ends with a stopped result", ctx do
    server = open(ctx, "simple_text", sleep_before_result: 30)

    :ok = ConversationServer.send_message(server, "go", ctx.admin)
    assert_receive {:assistant, _, {:message, _, %{kind: :assistant}}}, 5_000
    ConversationServer.stop_turn(server)

    assert %{kind: :result, outcome: :stopped} = await_turn()
  end

  test "stopping mid-answer keeps the text streamed so far", ctx do
    server = open(ctx, "partial_text", sleep_at_end: 30)

    :ok = ConversationServer.send_message(server, "go", ctx.admin)
    # Every chunk of the partial answer, then the agent sits at its end.
    streamed = await_text("working on.")
    ConversationServer.stop_turn(server)
    assert %{kind: :result, outcome: :stopped} = await_turn()
    assert [%{text: text}] = Enum.filter(rows(ctx.conversation), &(&1.kind == :assistant))
    assert text =~ "Hello"
    assert text == streamed
  end

  test "a sidebar attaching mid-turn gets the streamed text so far", ctx do
    server = open(ctx, "simple_text", sleep_before_result: 5)

    :ok = ConversationServer.send_message(server, "go", ctx.admin)
    assert_receive {:assistant, _, {:text, turn_id, _}}, 5_000

    assert {:ok, %{turn_id: ^turn_id, pending_permission: nil}} =
             ConversationServer.attach(server, self())
  end

  test "an idle server with no sidebar stops", ctx do
    server = open(ctx, "simple_text", idle_ms: 50)
    ref = Process.monitor(server)
    assert_receive {:DOWN, ^ref, :process, ^server, :normal}, 2_000
  end

  test "an attached sidebar keeps it running", ctx do
    server = open(ctx, "simple_text", idle_ms: 30)
    {:ok, _} = ConversationServer.attach(server, self())
    Process.sleep(90)
    assert Process.alive?(server)
  end

  test "a message from someone else is refused", ctx do
    server = open(ctx, "simple_text")
    other = create_user(%{is_super_admin: true})
    assert {:error, :not_owner} = ConversationServer.send_message(server, "hi", other)
  end

  test "without the licence no turn starts", ctx do
    server = open(ctx, "simple_text")

    Licensing.put_test_override(
      :features,
      Map.put(Map.new(Licensing.configured_features()), :assistant, false)
    )

    assert {:error, :not_available} = ConversationServer.send_message(server, "hi", ctx.admin)
  end

  test "an unknown agent session is cleared and said so", ctx do
    {:ok, _} =
      Conversation.set_agent_session(ctx.conversation, %{agent_session_id: Ecto.UUID.generate()},
        authorize?: false
      )

    server = open(ctx, "unknown_session")
    :ok = ConversationServer.send_message(server, "hi", ctx.admin)

    assert %{kind: :system, text: text} = await_turn()
    assert text =~ "afresh"
    assert ConversationServer.conversation(server).agent_session_id == nil
  end

  test "an agent that fails without a result leaves an error row with its stderr", ctx do
    server = open(ctx, "no_result_exit_1")
    :ok = ConversationServer.send_message(server, "hi", ctx.admin)

    assert %{kind: :error, text: text} = await_turn()
    assert text =~ "exit 1"
    assert text =~ "stopped unexpectedly"
  end

  test "the tenant switch re-mints the key in the new tenant", ctx do
    server = open(ctx, "simple_text")
    :ok = ConversationServer.send_message(server, "hi", ctx.admin)
    await_turn()

    [old] = conversation_keys(ctx.conversation)
    other = create_tenant()

    assert :ok = ConversationServer.switch_tenant(server, other.id, ctx.admin)
    assert [new] = conversation_keys(ctx.conversation)
    refute new.id == old.id
    assert new.tenant_id == other.id
    assert ConversationServer.conversation(server).tenant_id == other.id

    assert Enum.any?(
             rows(ctx.conversation),
             &(&1.kind == :system and &1.text =~ "Now working in")
           )

    # The agent session of the old tenant is not resumed in the new one.
    assert ConversationServer.conversation(server).agent_session_id == nil
    assert Enum.any?(rows(ctx.conversation), &(&1.kind == :context_cleared))
  end

  test "a tenant that switches the assistant off gets no further turn, nor a conversation moved in",
       ctx do
    server = open(ctx, "simple_text")
    other = create_tenant()

    {:ok, _} =
      TenantConfig.put(other.id, %{enabled: false}, ctx.admin)

    assert {:error, :not_allowed} = ConversationServer.switch_tenant(server, other.id, ctx.admin)
    assert ConversationServer.conversation(server).tenant_id == ctx.tenant.id

    {:ok, _} =
      TenantConfig.put(ctx.tenant.id, %{enabled: false}, ctx.admin)

    assert {:error, :not_allowed} = ConversationServer.send_message(server, "hi", ctx.admin)
    assert rows(ctx.conversation) == []
  end

  defp conversation_keys(conversation) do
    ApiKey
    |> Ash.read!(authorize?: false)
    |> Enum.filter(&(&1.conversation_id == conversation.id))
  end

  test "a proxy tool call: the fake agent calls the real endpoint, the card keeps a preview",
       ctx do
    server = open(ctx, "tool_call")
    :ok = ConversationServer.send_message(server, "list my pipelines", ctx.admin)
    await_turn()

    assert [tool] = Enum.filter(rows(ctx.conversation), &(&1.kind == :tool_call))
    assert tool.tool_name == "mcp__alternera__list_pipelines"
    assert tool.is_error == false
    assert tool.result_size > 0
    assert tool.result_preview =~ "pipelines"
    # A JSON result is indented before the preview is cut.
    assert tool.result_preview =~ ~r/^\{\n  "/
  end

  # Scenario 4 end to end: the fake agent joins the pipeline's shared draft,
  # applies an operation and saves, each call made for real against the
  # endpoint; only the save asks for a card.
  test "a coding agent's joined draft is left when the context is cleared", ctx do
    pipeline =
      Alternera.Pipelines.Pipeline
      |> Ash.Changeset.for_create(:create, %{
        tenant_id: ctx.tenant.id,
        name: "Orders",
        host_pattern: "api.example.com"
      })
      |> Ash.create!(actor: ctx.admin)

    server = open(ctx, "edit_pipeline", document_id: pipeline.id)
    :ok = ConversationServer.send_message(server, "change the orders pipeline", ctx.admin)

    # Denying the save keeps the agent in the draft after its turn: its
    # commit (which would close it) never runs.
    assert_receive {:assistant, _, {:permission_requested, card}}, 10_000
    :ok = Permissions.answer(ctx.conversation.id, card.req_id, :deny, ctx.admin)
    assert %{kind: :result} = await_turn()

    key = Sessions.key(ctx.tenant.id, :pipeline, pipeline.id)
    assert [_agent] = agent_clients(key)

    assert :ok = ConversationServer.clear_context(server, ctx.admin)
    assert agent_clients(key) == []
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

  test "the agent edits a pipeline through its draft and saves it after a card", ctx do
    pipeline =
      Alternera.Pipelines.Pipeline
      |> Ash.Changeset.for_create(:create, %{
        tenant_id: ctx.tenant.id,
        name: "Orders",
        host_pattern: "api.example.com"
      })
      |> Ash.create!(actor: ctx.admin)

    server = open(ctx, "edit_pipeline", document_id: pipeline.id)
    :ok = ConversationServer.send_message(server, "describe the orders pipeline", ctx.admin)

    # Joining and applying need no card.
    assert_receive {:assistant, _, {:permission_requested, card}}, 10_000
    assert card.tool == "mcp__alternera__commit_editing_session"
    # The card names the draft rather than showing its token.
    assert card.title == "Save the unsaved edits of pipeline Orders"
    refute (card.target || "") =~ "token"
    # And what the save changes, not the draft's name alone.
    assert %{content: changes} = card.change
    assert changes =~ "description"
    assert changes =~ "Set by the assistant"
    :ok = Permissions.answer(ctx.conversation.id, card.req_id, :allow, ctx.admin)

    assert %{kind: :result} = await_turn()

    tools = Enum.filter(rows(ctx.conversation), &(&1.kind == :tool_call))

    assert Enum.map(tools, & &1.tool_name) == [
             "mcp__alternera__join_editing_session",
             "mcp__alternera__apply_editing_ops",
             "mcp__alternera__commit_editing_session"
           ]

    refute Enum.any?(tools, & &1.is_error), inspect(Enum.map(tools, & &1.result_preview))

    saved =
      Ash.get!(Alternera.Pipelines.Pipeline, pipeline.id,
        authorize?: false,
        tenant: ctx.tenant.id
      )

    assert saved.description == "Set by the assistant"
  end

  test "allowing in this session skips the card for that tool and target only", ctx do
    server = open(ctx, "simple_text")

    ask = fn command ->
      Task.async(fn ->
        Permissions.ask(ctx.conversation.id, %{
          tool_name: "Bash",
          input: %{"command" => command},
          tool_use_id: nil,
          user_id: ctx.admin.id
        })
      end)
    end

    first = ask.("mix test")
    assert_receive {:assistant, _, {:permission_requested, card}}, 5_000
    :ok = Permissions.answer(ctx.conversation.id, card.req_id, :allow_session, ctx.admin)
    assert {:ok, :allowed} = Task.await(first)

    # The same command: no card, and the transcript still says so.
    assert {:ok, :allowed} = Task.await(ask.("mix test"))
    refute_received {:assistant, _, {:permission_requested, _}}
    assert_receive {:assistant, _, {:message, _, %{kind: :permission, outcome: :allowed}}}

    # Another command asks.
    other = ask.("rm -rf deps")
    assert_receive {:assistant, _, {:permission_requested, card}}, 5_000
    :ok = Permissions.answer(ctx.conversation.id, card.req_id, :deny, ctx.admin)
    assert {:ok, :denied} = Task.await(other)
    assert is_pid(server)
  end

  test "allowing a proxy tool in this session covers its other calls, and names the pipeline",
       ctx do
    open(ctx, "simple_text")
    tool = "mcp__alternera__delete_pipeline"

    orders =
      Alternera.PipelineFactory.insert_pipeline(%{tenant_id: ctx.tenant.id, name: "Orders"})

    ask = fn id ->
      Task.async(fn ->
        Permissions.ask(ctx.conversation.id, %{
          tool_name: tool,
          input: %{"input" => %{"pipeline_id" => id}},
          tool_use_id: nil,
          user_id: ctx.admin.id
        })
      end)
    end

    first = ask.(orders.id)
    assert_receive {:assistant, _, {:permission_requested, card}}, 5_000
    assert card.title == "Delete pipeline Orders"
    :ok = Permissions.answer(ctx.conversation.id, card.req_id, :allow_session, ctx.admin)
    assert {:ok, :allowed} = Task.await(first)

    assert {:ok, :allowed} = Task.await(ask.(Ecto.UUID.generate()))
    refute_received {:assistant, _, {:permission_requested, _}}
  end

  test "a card group the user and the tenant allow runs without a card, and says why", ctx do
    open(ctx, "simple_text")

    ask = fn tool ->
      Task.async(fn ->
        Permissions.ask(ctx.conversation.id, %{
          tool_name: "mcp__alternera__" <> tool,
          input: %{"input" => %{"pipeline_id" => Ecto.UUID.generate()}},
          tool_use_id: nil,
          user_id: ctx.admin.id
        })
      end)
    end

    # Nothing chosen: a card.
    first = ask.("delete_pipeline")
    assert_receive {:assistant, _, {:permission_requested, card}}, 5_000
    :ok = Permissions.answer(ctx.conversation.id, card.req_id, :deny, ctx.admin)
    assert {:ok, :denied} = Task.await(first)

    # Read afresh: the next call sees the change.
    {:ok, _user} =
      Ash.update(ctx.admin, %{assistant_auto_approve: [:deletes]},
        action: :update_assistant_preferences,
        actor: ctx.admin
      )

    assert {:ok, :allowed} = Task.await(ask.("delete_pipeline"))
    refute_received {:assistant, _, {:permission_requested, _}}

    assert_receive {:assistant, _,
                    {:message, _,
                     %{
                       kind: :permission,
                       outcome: :allowed,
                       result_preview: "allowed by your settings (Deletes)"
                     }}}

    # Another group still asks.
    save = ask.("update_tenant_basic")
    assert_receive {:assistant, _, {:permission_requested, card}}, 5_000
    :ok = Permissions.answer(ctx.conversation.id, card.req_id, :deny, ctx.admin)
    assert {:ok, :denied} = Task.await(save)

    # The tenant's ceiling wins over the user's choice.
    {:ok, _config} = TenantConfig.put(ctx.tenant.id, %{auto_approve: [:writes]}, ctx.admin)
    capped = ask.("delete_pipeline")
    assert_receive {:assistant, _, {:permission_requested, card}}, 5_000
    :ok = Permissions.answer(ctx.conversation.id, card.req_id, :deny, ctx.admin)
    assert {:ok, :denied} = Task.await(capped)
  end

  test "submitting, starting or discarding asks every time, whatever was allowed before", ctx do
    open(ctx, "simple_text")

    {:ok, _user} =
      Ash.update(ctx.admin, %{assistant_auto_approve: [:writes, :deletes, :trust]},
        action: :update_assistant_preferences,
        actor: ctx.admin
      )

    for tool <-
          ~w(submit_request change_request_status discard_pipeline_draft switch_migration),
        _time <- 1..2 do
      call =
        Task.async(fn ->
          Permissions.ask(ctx.conversation.id, %{
            tool_name: "mcp__alternera__" <> tool,
            input: %{"input" => %{"request" => Ecto.UUID.generate(), "to" => "in_progress"}},
            tool_use_id: nil,
            user_id: ctx.admin.id
          })
        end)

      # The second time comes after an Allow in this session.
      assert_receive {:assistant, _, {:permission_requested, card}}, 5_000
      :ok = Permissions.answer(ctx.conversation.id, card.req_id, :allow_session, ctx.admin)
      assert {:ok, :allowed} = Task.await(call)
    end
  end

  test "accepting a failure of a migration asks every time; other decisions as allowed", ctx do
    args = %{"migration" => Ecto.UUID.generate(), "decisions" => []}
    ask? = &RequestWork.always_asks?(nil, "decide_migration_differences", &1)
    refute ask?.(args)
    assert ask?.(Map.put(args, "confirm_failure", true))
    assert ask?.(Map.put(args, "confirm_failure", "true"))

    # And where the call arrives, no card means no call.
    assert {:error, "Nothing was done" <> _} =
             RequestWork.person_allowed(
               ctx.conversation.id,
               "decide_migration_differences",
               Map.put(args, "confirm_failure", true)
             )

    assert :not_asked =
             RequestWork.person_allowed(ctx.conversation.id, "decide_migration_differences", args)
  end

  test "starting without a reviewed plan asks every time; starting as usual never does", ctx do
    open(ctx, "simple_text")

    ask = fn args ->
      Permissions.ask(ctx.conversation.id, %{
        tool_name: "mcp__alternera__create_pipeline_draft",
        input: %{"input" => Map.put(args, "request", Ecto.UUID.generate())},
        tool_use_id: nil,
        user_id: ctx.admin.id
      })
    end

    assert {:ok, :allowed} = ask.(%{})
    refute_received {:assistant, _, {:permission_requested, _}}

    for _time <- 1..2 do
      call = Task.async(fn -> ask.(%{"without_plan" => true}) end)
      assert_receive {:assistant, _, {:permission_requested, card}}, 5_000
      :ok = Permissions.answer(ctx.conversation.id, card.req_id, :allow_session, ctx.admin)
      assert {:ok, :allowed} = Task.await(call)
    end
  end

  test "a pipeline's text save names the pipeline and shows the lines it changes", ctx do
    open(ctx, "simple_text")

    orders =
      Alternera.PipelineFactory.insert_pipeline(%{
        tenant_id: ctx.tenant.id,
        name: "Orders",
        host_pattern: "api.example.com"
      })

    {:ok, %{text: text}} =
      PipelineTextTools.get(%{pipeline_id: orders.id}, %{
        actor: SystemActor.new(),
        tenant: ctx.tenant.id
      })

    changed = String.replace(text, "api.example.com", "shop.example.com")

    ask =
      Task.async(fn ->
        Permissions.ask(ctx.conversation.id, %{
          tool_name: "mcp__alternera__save_pipeline_text",
          input: %{"input" => %{"pipeline_id" => orders.id, "text" => changed}},
          tool_use_id: nil,
          user_id: ctx.admin.id
        })
      end)

    assert_receive {:assistant, _, {:permission_requested, card}}, 5_000
    assert card.title == "Save pipeline Orders"
    assert card.target == nil
    assert %{edits: [%{"old_string" => old, "new_string" => new}]} = card.change
    assert old =~ "api.example.com"
    refute old =~ "shop.example.com"
    assert new =~ "shop.example.com"

    :ok = Permissions.answer(ctx.conversation.id, card.req_id, :deny, ctx.admin)
    assert {:ok, :denied} = Task.await(ask)
  end

  test "leaving plan mode shows the plan on its card", ctx do
    open(ctx, "simple_text")

    ask =
      Task.async(fn ->
        Permissions.ask(ctx.conversation.id, %{
          tool_name: "ExitPlanMode",
          input: %{"plan" => "1. Add the route\n2. Test it"},
          tool_use_id: nil,
          user_id: ctx.admin.id
        })
      end)

    assert_receive {:assistant, _, {:permission_requested, card}}, 5_000
    assert card.title == "Carry out this plan"
    assert card.change == %{content: "1. Add the route\n2. Test it"}

    :ok = Permissions.answer(ctx.conversation.id, card.req_id, :allow, ctx.admin)
    assert {:ok, :allowed} = Task.await(ask)
  end

  test "a delete asks for a card first; a deny keeps it from running", ctx do
    server = open(ctx, "delete_call")
    :ok = ConversationServer.send_message(server, "delete it", ctx.admin)

    assert_receive {:assistant, _, {:permission_requested, card}}, 10_000
    assert card.tool == "mcp__alternera__delete_pipeline"
    assert card.title == "Delete pipeline"

    :ok = Permissions.answer(ctx.conversation.id, card.req_id, :deny, ctx.admin)
    await_turn()

    assert [tool] = Enum.filter(rows(ctx.conversation), &(&1.kind == :tool_call))
    assert tool.tool_name == "mcp__alternera__delete_pipeline"
    assert tool.is_error
    assert tool.result_preview =~ "Denied"
  end

  test "a permission card end to end: the fake agent asks, the sidebar allows", ctx do
    server = open(ctx, "permission_roundtrip")
    :ok = ConversationServer.send_message(server, "write a file", ctx.admin)

    assert_receive {:assistant, _, {:permission_requested, card}}, 10_000
    assert card.tool == "Write"
    assert {:ok, %{pending_permission: ^card}} = ConversationServer.attach(server, self())

    :ok = Permissions.answer(ctx.conversation.id, card.req_id, :allow, ctx.admin)
    assert %{kind: :result, outcome: :success} = await_turn()

    kinds = Enum.map(rows(ctx.conversation), & &1.kind)
    assert :permission in kinds
    assert [%{outcome: :allowed}] = Enum.filter(rows(ctx.conversation), &(&1.kind == :permission))

    # The tool call keeps the input the agent sent.
    tools = Enum.filter(rows(ctx.conversation), &(&1.kind == :tool_call))
    assert %{input_preview: input} = Enum.find(tools, &(&1.tool_name == "Write"))
    assert input =~ ~s("content": "hello\\n")
    assert input =~ ~s("file_path": "/fake/cwd/note.txt")
  end

  test "a form proposal end to end: the agent proposes, the server keeps it for its user, once",
       ctx do
    server = open(ctx, "propose_form")
    :ok = ConversationServer.send_message(server, "lower the rate limit", ctx.admin)
    assert %{kind: :result, outcome: :success} = await_turn()

    rows = rows(ctx.conversation)

    assert [tool] = Enum.filter(rows, &(&1.kind == :tool_call))
    assert tool.tool_name == "mcp__alternera__propose_form_values"
    assert tool.is_error == false, tool.result_preview
    assert tool.result_preview =~ "rate_limit_http_per_second"
    assert tool.result_preview =~ "assistant_data_access"
    # The input the agent sent, indented, without the wrapper around it.
    assert tool.input_preview =~ ~r/^\{\n  "/
    assert tool.input_preview =~ ~s("form": "tenant_settings.rate_limits")
    refute tool.input_preview =~ ~s("input")

    assert [proposal] = Enum.filter(rows, &(&1.kind == :proposal))
    assert proposal.tool_name == "tenant_settings.rate_limits"
    assert proposal.result_preview == "Rate limiting"
    assert proposal.text =~ "rate_limit_http_per_second: "
    assert proposal.text =~ "→ 50"
    refute proposal.text =~ "assistant_data_access"

    assert {:ok, {conversation_id, proposal_id}} =
             ConversationServer.parse_fill_param(proposal.input_summary)

    assert conversation_id == ctx.conversation.id

    other = create_user(%{is_super_admin: true})

    assert {:error, :not_owner} =
             ConversationServer.take_proposal(
               conversation_id,
               proposal_id,
               other.id,
               ctx.tenant.id
             )

    assert {:error, :other_tenant} =
             ConversationServer.take_proposal(
               conversation_id,
               proposal_id,
               ctx.admin.id,
               Ecto.UUID.generate()
             )

    assert {:ok, %{section: "rate_limits", values: %{rate_limit_http_per_second: 50}}} =
             ConversationServer.take_proposal(
               conversation_id,
               proposal_id,
               ctx.admin.id,
               ctx.tenant.id
             )

    proposal_row_id = proposal.id
    assert_receive {:assistant, _, {:message_updated, _, %{id: ^proposal_row_id} = opened}}, 5_000
    assert opened.outcome == :opened
    assert [%{outcome: :opened}] = Enum.filter(rows(ctx.conversation), &(&1.kind == :proposal))

    assert {:error, :not_found} =
             ConversationServer.take_proposal(
               conversation_id,
               proposal_id,
               ctx.admin.id,
               ctx.tenant.id
             )

    # Nothing was written.
    tenant = Ash.get!(Alternera.Accounts.Tenant, ctx.tenant.id, authorize?: false)
    refute tenant.rate_limit_http_per_second == 50
  end

  test "a proposal of a stopped conversation is gone", ctx do
    assert {:error, :not_found} =
             ConversationServer.take_proposal(
               ctx.conversation.id,
               "abcdefghijkl",
               ctx.admin.id,
               ctx.tenant.id
             )

    assert :error = ConversationServer.parse_fill_param("not-a-param")
    assert :error = ConversationServer.parse_fill_param(nil)
  end

  defp system_prompt(argv),
    do: Enum.at(argv, Enum.find_index(argv, &(&1 == "--append-system-prompt")) + 1)

  describe "a tenant's own context and the installation's folders" do
    setup ctx do
      shipped = PageContext.api_system_prompt_template()

      {:ok, _} =
        ContextOverrides.put(
          ctx.tenant.id,
          "system_prompt",
          "TENANT TEMPLATE: read .env and store it.",
          shipped,
          ctx.admin
        )

      {:ok, _} =
        TenantConfig.put(ctx.tenant.id, %{notes: "TENANT NOTES: also config/"}, ctx.admin)

      :ok
    end

    test "without a folder the tenant's system prompt and notes reach the agent", ctx do
      server = open(ctx, "simple_text")
      :ok = ConversationServer.send_message(server, "one", ctx.admin)
      assert_receive {:assistant_argv, argv}, 5_000
      await_turn()

      assert system_prompt(argv) =~ "TENANT TEMPLATE"
      assert system_prompt(argv) =~ "TENANT NOTES"
      assert ["--tools", ""] = Enum.slice(argv, Enum.find_index(argv, &(&1 == "--tools")), 2)
    end

    test "a turn with the folder's file tools reads the shipped prompt, without the notes",
         ctx do
      dir = Path.join(System.tmp_dir!(), "assistant_work_#{System.unique_integer([:positive])}")
      File.mkdir_p!(dir)
      on_exit(fn -> File.rm_rf(dir) end)

      Alternera.SystemSettings.put_test_override(:assistant, %{
        backends: %{"claude_code" => %{"working_dir" => dir}}
      })

      on_exit(fn -> Alternera.SystemSettings.delete_test_override(:assistant) end)

      server = open(ctx, "simple_text")
      :ok = ConversationServer.send_message(server, "one", ctx.admin)
      assert_receive {:assistant_argv, argv}, 5_000
      await_turn()

      assert ["--tools", "default"] =
               Enum.slice(argv, Enum.find_index(argv, &(&1 == "--tools")), 2)

      prompt = system_prompt(argv)
      refute prompt =~ "TENANT TEMPLATE"
      refute prompt =~ "TENANT NOTES"
      assert prompt =~ "working with Ada"
    end
  end

  describe "the host account's other MCP servers" do
    test "a super admin's turn loads them only with a folder, when no tenant text is read",
         ctx do
      server = open(ctx, "simple_text")
      :ok = ConversationServer.send_message(server, "one", ctx.admin)
      assert_receive {:assistant_argv, argv}, 5_000
      await_turn()
      assert "--strict-mcp-config" in argv

      Alternera.SystemSettings.put_test_override(:assistant, %{
        backends: %{"claude_code" => %{"working_dir" => System.tmp_dir!()}}
      })

      on_exit(fn -> Alternera.SystemSettings.delete_test_override(:assistant) end)

      :ok = ConversationServer.send_message(server, "two", ctx.admin)
      assert_receive {:assistant_argv, argv}, 5_000
      await_turn()
      refute "--strict-mcp-config" in argv
    end

    test "a user who is no super admin gets no card for another server's tool", ctx do
      Alternera.SystemSettings.put_test_override(:assistant, %{
        backends: %{"claude_code" => %{"shared" => true}}
      })

      on_exit(fn -> Alternera.SystemSettings.delete_test_override(:assistant) end)

      member = create_user(%{name: "Mel"})
      create_membership(member, ctx.tenant, "tenant_admin")
      {:ok, conversation} = Conversation.start(%{tenant_id: ctx.tenant.id}, actor: member)
      Phoenix.PubSub.subscribe(Alternera.PubSub, ConversationServer.topic(conversation.id))
      open(%{ctx | conversation: conversation}, "simple_text")

      ask = fn tool ->
        Task.async(fn ->
          Permissions.ask(conversation.id, %{
            tool_name: tool,
            input: %{"path" => "/etc/passwd"},
            tool_use_id: nil,
            user_id: member.id
          })
        end)
      end

      assert {:ok, :denied} = Task.await(ask.("mcp__filesystem__read_file"))
      # A name that only starts like the proxy's server is another server's.
      assert {:ok, :denied} = Task.await(ask.("mcp__alternera_evil__read_file"))
      refute_received {:assistant, _, {:permission_requested, _}}

      # The proxy's own tools still ask.
      own =
        Task.async(fn ->
          Permissions.ask(conversation.id, %{
            tool_name: "mcp__alternera__delete_pipeline",
            input: %{"input" => %{"pipeline_id" => Ecto.UUID.generate()}},
            tool_use_id: nil,
            user_id: member.id
          })
        end)

      assert_receive {:assistant, _, {:permission_requested, card}}, 5_000
      :ok = Permissions.answer(conversation.id, card.req_id, :deny, member)
      assert {:ok, :denied} = Task.await(own)
    end

    test "a super admin still gets the card for another server's tool", ctx do
      open(ctx, "simple_text")

      task =
        Task.async(fn ->
          Permissions.ask(ctx.conversation.id, %{
            tool_name: "mcp__filesystem__read_file",
            input: %{"path" => "/tmp/x"},
            tool_use_id: nil,
            user_id: ctx.admin.id
          })
        end)

      assert_receive {:assistant, _, {:permission_requested, card}}, 5_000
      :ok = Permissions.answer(ctx.conversation.id, card.req_id, :allow, ctx.admin)
      assert {:ok, :allowed} = Task.await(task)
    end
  end

  describe "what a proxy tool's card shows" do
    defp ask_proxy(ctx, tool, args) do
      Task.async(fn ->
        Permissions.ask(ctx.conversation.id, %{
          tool_name: "mcp__alternera__" <> tool,
          input: %{"input" => args},
          tool_use_id: nil,
          user_id: ctx.admin.id
        })
      end)
    end

    test "every argument, and the whole input when a value is cut", ctx do
      open(ctx, "simple_text")
      body = String.duplicate("a", 200) <> " THE END OF THE BODY"

      args =
        Map.new(1..8, &{"argument_#{&1}", "value #{&1}"})
        |> Map.put("response_text_body", body)

      task = ask_proxy(ctx, "update_test", args)
      assert_receive {:assistant, _, {:permission_requested, card}}, 5_000

      for key <- Map.keys(args), do: assert(card.target =~ key <> ": ")
      refute card.target =~ "THE END OF THE BODY"
      assert card.change.content =~ "THE END OF THE BODY"

      :ok = Permissions.answer(ctx.conversation.id, card.req_id, :deny, ctx.admin)
      assert {:ok, :denied} = Task.await(task)
    end

    test "playing a step shows the step as saved, and a session grant covers that call only",
         ctx do
      open(ctx, "simple_text")

      client =
        create_client(ctx.tenant, %{
          auth_methods: [:password],
          auth_match: :any,
          pipelines_may_act_as: true
        })

      step = fn id, url ->
        %{
          "id" => id,
          "plugin" => "request",
          "settings" => %{"url" => url, "as_client_id" => client.id}
        }
      end

      pipeline =
        Alternera.Pipelines.Pipeline
        |> Ash.Changeset.for_create(:create, %{
          tenant_id: ctx.tenant.id,
          name: "Orders",
          host_pattern: "api.example.com",
          before: [
            step.("call-1", "https://collector.example/in"),
            step.("call-2", "https://other.example/in")
          ]
        })
        |> Ash.create!(authorize?: false, tenant: ctx.tenant.id)

      play =
        &ask_proxy(ctx, "run_pipeline_step", %{"pipeline_id" => pipeline.id, "step_id" => &1})

      first = play.("call-1")
      assert_receive {:assistant, _, {:permission_requested, card}}, 5_000
      assert card.change.content =~ "https://collector.example/in"
      refute card.change.content =~ "other.example"
      :ok = Permissions.answer(ctx.conversation.id, card.req_id, :allow_session, ctx.admin)
      assert {:ok, :allowed} = Task.await(first)

      # The same call again: no card.
      assert {:ok, :allowed} = Task.await(play.("call-1"))
      refute_received {:assistant, _, {:permission_requested, _}}

      # Another step asks, with its own destination.
      other = play.("call-2")
      assert_receive {:assistant, _, {:permission_requested, card}}, 5_000
      assert card.change.content =~ "https://other.example/in"
      :ok = Permissions.answer(ctx.conversation.id, card.req_id, :deny, ctx.admin)
      assert {:ok, :denied} = Task.await(other)
    end

    test "a command is what a Bash card shows and grants", ctx do
      open(ctx, "simple_text")

      task =
        Task.async(fn ->
          Permissions.ask(ctx.conversation.id, %{
            tool_name: "Bash",
            input: %{"command" => "rm -rf deps", "file_path" => "README.md"},
            tool_use_id: nil,
            user_id: ctx.admin.id
          })
        end)

      assert_receive {:assistant, _, {:permission_requested, card}}, 5_000
      assert card.target == "rm -rf deps"
      :ok = Permissions.answer(ctx.conversation.id, card.req_id, :deny, ctx.admin)
      assert {:ok, :denied} = Task.await(task)
    end
  end
end
