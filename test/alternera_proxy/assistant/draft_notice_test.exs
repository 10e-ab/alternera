defmodule AlterneraProxy.Assistant.DraftNoticeTest do
  @moduledoc """
  The drafts to review a conversation's server keeps (spec 057, FR-023): a
  successful `apply_editing_ops` of the agent adds the draft its token
  names, a successful `commit_editing_session` takes it off, as do a
  dismiss and a tenant switch; a failed call changes nothing.

  The editing calls are fed to the server as turn events, the way
  `Assistant.Turn` reports the agent's tool calls, while a fake agent's
  turn holds the turn open; the calls themselves are not made (scenario 4
  with the real endpoint is in `conversation_server_test.exs`).
  """

  # async: false — spawns the fake agent's OS process and sets the
  # assistant storage folder in the application env.
  use AlterneraProxy.DataCase, async: false

  import AlterneraProxy.TestHelpers

  alias AlterneraProxy.Assistant.Conversation
  alias AlterneraProxy.Assistant.Conversations
  alias AlterneraProxy.Assistant.ConversationServer
  alias AlterneraProxy.FakeAgent
  alias AlterneraProxy.PipelineFactory

  @apply "mcp__alternera_proxy__apply_editing_ops"
  @commit "mcp__alternera_proxy__commit_editing_session"

  setup do
    dir = Path.join(System.tmp_dir!(), "assistant_drafts_#{System.unique_integer([:positive])}")
    previous = Application.get_env(:alternera_proxy, :storage_paths)

    Application.put_env(
      :alternera_proxy,
      :storage_paths,
      Keyword.put(previous, :assistant_dir, dir)
    )

    # The servers' turns go first: one still starting would `cd` into the
    # removed folder (`FakeAgent.stop_conversations/0`).
    on_exit(fn ->
      FakeAgent.stop_conversations()
      Application.put_env(:alternera_proxy, :storage_paths, previous)
      File.rm_rf(dir)
    end)

    tenant = create_tenant()
    admin = create_user(%{is_super_admin: true, name: "Ada"})
    create_membership(admin, tenant, "tenant_admin")
    pipeline = PipelineFactory.insert_pipeline(%{tenant_id: tenant.id, name: "Orders API"})
    {:ok, conversation} = Conversation.start(%{tenant_id: tenant.id}, actor: admin)
    Phoenix.PubSub.subscribe(AlterneraProxy.PubSub, ConversationServer.topic(conversation.id))

    {:ok, server} =
      Conversations.open(conversation.id,
        turn_opts: [batch_ms: 20, grace_ms: 500],
        extra_env: FakeAgent.fixture_env("simple_text", delay_ms: 0, sleep_before_result: 30)
      )

    # The server and its turn, which it does not stop for us.
    on_exit(fn -> FakeAgent.stop_conversations() end)

    :ok = ConversationServer.send_message(server, "edit the pipeline", admin)
    assert_receive {:assistant, _, {:turn_started, _, _}}, 5_000

    %{tenant: tenant, admin: admin, pipeline: pipeline, server: server}
  end

  defp token(tenant_id, kind, document_id),
    do: Base.url_encode64("#{tenant_id}|#{kind}|#{document_id}|mcp:test", padding: false)

  # An editing call of the agent and its result, as the turn reports them.
  defp call(server, tool, token, opts \\ []) do
    id = "toolu_" <> Integer.to_string(System.unique_integer([:positive]))
    %{turn: %{pid: turn}} = :sys.get_state(server)

    use = %{id: id, name: tool, input: %{"input" => %{"token" => token, "ops" => []}}}
    send(server, {:turn_event, turn, {:assistant, %{text: "", tool_uses: [use]}}})

    result = %{tool_use_id: id, content: "{}", is_error: Keyword.get(opts, :error?, false)}
    send(server, {:turn_event, turn, {:tool_results, [result]}})
    :sys.get_state(server)
  end

  test "an applied edit lists the draft once, with the pipeline's name", ctx do
    token = token(ctx.tenant.id, :pipeline, ctx.pipeline.id)
    call(ctx.server, @apply, token)

    assert_receive {:assistant, _, {:drafts_changed, [draft]}}
    assert %{kind: :pipeline, document_id: id, name: "Orders API"} = draft
    assert id == ctx.pipeline.id

    call(ctx.server, @apply, token)
    refute_receive {:assistant, _, {:drafts_changed, _}}, 100

    assert {:ok, %{drafts: [%{document_id: ^id}]}} =
             ConversationServer.attach(ctx.server, self())
  end

  test "a draft of a new pipeline has no name", ctx do
    call(ctx.server, @apply, token(ctx.tenant.id, :pipeline, "new:#{Ecto.UUID.generate()}"))
    assert_receive {:assistant, _, {:drafts_changed, [%{name: nil}]}}
  end

  test "a failed edit lists nothing", ctx do
    call(ctx.server, @apply, token(ctx.tenant.id, :pipeline, ctx.pipeline.id), error?: true)
    call(ctx.server, @apply, "not a token")
    refute_receive {:assistant, _, {:drafts_changed, _}}, 100
  end

  test "a save takes the draft off; a failed save does not", ctx do
    token = token(ctx.tenant.id, :pipeline, ctx.pipeline.id)
    call(ctx.server, @apply, token)
    assert_receive {:assistant, _, {:drafts_changed, [_]}}

    call(ctx.server, @commit, token, error?: true)
    refute_receive {:assistant, _, {:drafts_changed, _}}, 100

    call(ctx.server, @commit, token)
    assert_receive {:assistant, _, {:drafts_changed, []}}
  end

  test "a dismiss takes the draft off", ctx do
    call(ctx.server, @apply, token(ctx.tenant.id, :pipeline, ctx.pipeline.id))
    assert_receive {:assistant, _, {:drafts_changed, [_]}}

    :ok = ConversationServer.dismiss_draft(ctx.server, :pipeline, ctx.pipeline.id)
    assert_receive {:assistant, _, {:drafts_changed, []}}
  end

  test "a tenant switch clears the list", ctx do
    call(ctx.server, @apply, token(ctx.tenant.id, :pipeline, ctx.pipeline.id))
    assert_receive {:assistant, _, {:drafts_changed, [_]}}

    ConversationServer.stop_turn(ctx.server)
    assert_receive {:assistant, _, {:turn_finished, _, _}}, 10_000

    other = create_tenant()
    create_membership(ctx.admin, other, "tenant_admin")
    :ok = ConversationServer.switch_tenant(ctx.server, other.id, ctx.admin)
    assert_receive {:assistant, _, {:drafts_changed, []}}
  end
end
