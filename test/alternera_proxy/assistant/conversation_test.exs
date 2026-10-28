defmodule AlterneraProxy.Assistant.ConversationTest do
  @moduledoc """
  `Assistant.Conversation` and `Assistant.Message` (spec 057): who may start
  a conversation (a user the tenant lets use the assistant, on a backend
  offered to them, while the assistant is licensed and switched on), that
  conversations are personal, that rows get consecutive
  `seq` numbers, and that destroying a conversation takes its messages along.
  """
  use AlterneraProxy.DataCase, async: true

  import AlterneraProxy.TestHelpers,
    only: [create_user: 1, create_tenant: 0, create_membership: 3]

  alias AlterneraProxy.Assistant.{Availability, Conversation, Message}
  alias AlterneraProxy.Licensing
  alias AlterneraProxy.SystemActor
  alias AlterneraProxy.SystemSettings

  setup do
    %{tenant: create_tenant(), admin: create_user(%{is_super_admin: true})}
  end

  defp start(user, tenant), do: Conversation.start(%{tenant_id: tenant.id}, actor: user)

  defp start!(user, tenant) do
    {:ok, conversation} = start(user, tenant)
    conversation
  end

  defp append!(conversation, attrs) do
    Message.append!(Map.merge(%{conversation_id: conversation.id, kind: :user}, attrs),
      actor: SystemActor.new()
    )
  end

  describe "start" do
    test "forces user_id from the actor", %{admin: admin, tenant: tenant} do
      assert {:ok, conversation} = start(admin, tenant)
      assert conversation.user_id == admin.id
      assert conversation.tenant_id == tenant.id
      assert conversation.turns == 0
      assert conversation.title == nil
      assert %DateTime{} = conversation.last_used_at
    end

    test "user_id is not an input", %{admin: admin, tenant: tenant} do
      other = create_user(%{is_super_admin: true})

      assert {:error, %Ash.Error.Invalid{}} =
               Conversation.start(%{tenant_id: tenant.id, user_id: other.id}, actor: admin)
    end

    test "a member may start one once the installation shares a backend", %{tenant: tenant} do
      member = create_user(%{})
      create_membership(member, tenant, "tenant_admin")
      assert Licensing.feature_enabled?(:multi_user)

      assert {:error, %Ash.Error.Invalid{} = error} = start(member, tenant)
      assert Exception.message(error) =~ "not available in this tenant"

      SystemSettings.put_test_override(:assistant, %{
        backends: %{"claude_code" => %{"shared" => true}}
      })

      assert {:ok, conversation} = start(member, tenant)
      assert conversation.user_id == member.id
    end

    test "someone the tenant does not let use it is forbidden", %{tenant: tenant} do
      SystemSettings.put_test_override(:assistant, %{
        backends: %{"claude_code" => %{"shared" => true}}
      })

      assert {:error, %Ash.Error.Forbidden{}} = start(create_user(%{}), tenant)
    end

    test "a super admin may start one without the multi-user licence", %{
      admin: admin,
      tenant: tenant
    } do
      # The Free edition's single user is the super admin; the policy checks
      # the flag, not the licensed `SuperAdminCheck`. The assistant is a free
      # feature, so no override turns it on.
      Licensing.put_test_override(:pro, false)
      Licensing.put_test_override(:features, %{multi_user: false})

      assert {:ok, _} = start(admin, tenant)
    end

    test "is refused when no coding agent was found", %{admin: admin, tenant: tenant} do
      Availability.put_test_override(:detection, %{found?: false, reason: :not_on_path})

      assert {:error, %Ash.Error.Invalid{}} = start(admin, tenant)
    end

    test "is refused when the installation is not licensed for the assistant", %{
      admin: admin,
      tenant: tenant
    } do
      Licensing.put_test_override(:features, %{assistant: false})

      assert {:error, %Ash.Error.Invalid{}} = start(admin, tenant)
    end

    test "is refused when the installation switch is off", %{admin: admin, tenant: tenant} do
      SystemSettings.put_test_override(:assistant, %{enabled: false})

      assert {:error, %Ash.Error.Invalid{}} = start(admin, tenant)
    end
  end

  describe "reading" do
    test ":mine lists only the actor's conversations, newest use first", %{
      admin: admin,
      tenant: tenant
    } do
      older = start!(admin, tenant)
      newer = start!(admin, tenant)
      _theirs = start!(create_user(%{is_super_admin: true}), tenant)

      Process.sleep(5)
      older = Conversation.touch!(older, actor: admin)

      assert Enum.map(Conversation.mine!(actor: admin), & &1.id) == [older.id, newer.id]
    end

    test "another super admin cannot read it", %{admin: admin, tenant: tenant} do
      conversation = start!(admin, tenant)
      append!(conversation, %{text: "hello"})
      other = create_user(%{is_super_admin: true})

      assert Conversation.mine!(actor: other) == []
      assert Ash.read!(Conversation, actor: other) == []
      assert Message.for_conversation!(conversation.id, actor: other) == []

      assert {:error, _} = Conversation.touch(conversation, actor: other)
      assert {:error, _} = Conversation.destroy(conversation, actor: other)
    end

    test "the owner reads the messages in order", %{admin: admin, tenant: tenant} do
      conversation = start!(admin, tenant)
      append!(conversation, %{text: "one"})
      append!(conversation, %{text: "two", kind: :assistant})

      assert ["one", "two"] ==
               conversation.id
               |> Message.for_conversation!(actor: admin)
               |> Enum.map(& &1.text)
    end
  end

  describe "Message.append" do
    test "assigns seq 1, 2, 3", %{admin: admin, tenant: tenant} do
      conversation = start!(admin, tenant)
      other_conversation = start!(admin, tenant)

      seqs = for text <- ~w(a b c), do: append!(conversation, %{text: text}).seq
      assert seqs == [1, 2, 3]

      # Each conversation counts its own rows.
      assert append!(other_conversation, %{text: "x"}).seq == 1
    end

    test "a duplicate seq in one conversation is refused", %{admin: admin, tenant: tenant} do
      conversation = start!(admin, tenant)
      append!(conversation, %{text: "a"})

      assert {:error, _} =
               Message.append(%{conversation_id: conversation.id, kind: :user, seq: 1},
                 actor: SystemActor.new()
               )
    end

    test "keeps leading and trailing whitespace of the text", %{admin: admin, tenant: tenant} do
      conversation = start!(admin, tenant)

      assert append!(conversation, %{text: "  indented\n", kind: :assistant}).text ==
               "  indented\n"
    end

    test "a user cannot write messages", %{admin: admin, tenant: tenant} do
      conversation = start!(admin, tenant)

      assert {:error, %Ash.Error.Forbidden{}} =
               Message.append(%{conversation_id: conversation.id, kind: :user, text: "x"},
                 actor: admin
               )
    end

    test "finish_tool and resolve_permission update the row", %{admin: admin, tenant: tenant} do
      conversation = start!(admin, tenant)

      call = append!(conversation, %{kind: :tool_call, tool_name: "list_pipelines"})

      done =
        Message.finish_tool!(call, %{result_preview: "[]", result_size: 2},
          actor: SystemActor.new()
        )

      assert {done.result_preview, done.result_size} == {"[]", 2}

      card = append!(conversation, %{kind: :permission, outcome: :pending})
      answered = Message.resolve_permission!(card, %{outcome: :allowed}, actor: SystemActor.new())
      assert answered.outcome == :allowed
    end
  end

  describe "maintenance" do
    test "updates, the turn counter and the stale read", %{admin: admin, tenant: tenant} do
      system = SystemActor.new()
      conversation = start!(admin, tenant)

      conversation = Conversation.count_turn!(conversation, actor: system)
      conversation = Conversation.count_turn!(conversation, actor: system)
      assert conversation.turns == 2

      conversation = Conversation.set_title!(conversation, %{title: "Why a 401?"}, actor: system)
      assert conversation.title == "Why a 401?"

      conversation =
        Conversation.set_agent_session!(conversation, %{agent_session_id: "abc"}, actor: system)

      assert conversation.agent_session_id == "abc"

      other_tenant = create_tenant()

      conversation =
        Conversation.switch_tenant!(conversation, %{tenant_id: other_tenant.id}, actor: system)

      assert conversation.tenant_id == other_tenant.id

      past = DateTime.add(DateTime.utc_now(), -3600)
      future = DateTime.add(DateTime.utc_now(), 3600)

      assert Conversation.stale!(past, actor: system) == []
      assert Enum.map(Conversation.stale!(future, actor: system), & &1.id) == [conversation.id]
    end

    test "destroy cascades the messages", %{admin: admin, tenant: tenant} do
      conversation = start!(admin, tenant)
      append!(conversation, %{text: "a"})
      append!(conversation, %{text: "b"})

      assert :ok = Conversation.destroy!(conversation, actor: admin)

      assert Message.for_conversation!(conversation.id, actor: SystemActor.new()) == []
    end
  end
end
