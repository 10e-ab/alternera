defmodule AlterneraProxy.Workers.DataCleanupAssistantTest do
  @moduledoc """
  The hourly cleanup removes assistant conversations unused for the
  installation's retention period (spec 057, C4), with their messages and
  key, and stops a running conversation server first.
  """

  # async: false — the conversation registry and supervisor are global.
  use AlterneraProxy.DataCase, async: false

  import AlterneraProxy.TestHelpers

  alias AlterneraProxy.Accounts.ApiKey
  alias AlterneraProxy.Assistant.Conversation
  alias AlterneraProxy.Assistant.ConversationKey
  alias AlterneraProxy.Assistant.Conversations
  alias AlterneraProxy.Assistant.Message
  alias AlterneraProxy.Workers.DataCleanupWorker

  setup do
    tenant = create_tenant()
    admin = create_user(%{is_super_admin: true})
    %{tenant: tenant, admin: admin}
  end

  defp conversation(ctx, days_ago) do
    {:ok, conversation} = Conversation.start(%{tenant_id: ctx.tenant.id}, actor: ctx.admin)
    {:ok, _key, _plaintext} = ConversationKey.mint(conversation, ctx.admin)

    {:ok, _row} =
      Message.append(%{conversation_id: conversation.id, kind: :user, text: "hi"},
        authorize?: false
      )

    used_at = DateTime.add(DateTime.utc_now(), -days_ago * 24 * 3600, :second)

    AlterneraProxy.Repo.query!(
      "UPDATE assistant_conversations SET last_used_at = $1 WHERE id = $2",
      [used_at, Ecto.UUID.dump!(conversation.id)]
    )

    conversation
  end

  defp exists?(conversation),
    do: match?({:ok, _}, Ash.get(Conversation, conversation.id, authorize?: false))

  defp key_count(conversation) do
    ApiKey |> Ash.read!(authorize?: false) |> Enum.count(&(&1.conversation_id == conversation.id))
  end

  test "a conversation unused for longer than the retention goes with its key; a recent one stays",
       ctx do
    old = conversation(ctx, 40)
    recent = conversation(ctx, 10)
    {:ok, server} = Conversations.open(old.id)
    ref = Process.monitor(server)

    assert :ok = DataCleanupWorker.perform(%Oban.Job{args: %{}})

    refute exists?(old)
    assert key_count(old) == 0
    assert {:ok, []} = Message.for_conversation(old.id, authorize?: false)
    assert_receive {:DOWN, ^ref, :process, ^server, _reason}

    assert exists?(recent)
    assert key_count(recent) == 1
  end
end
