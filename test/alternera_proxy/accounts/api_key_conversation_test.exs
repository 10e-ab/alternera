defmodule AlterneraProxy.Accounts.ApiKeyConversationTest do
  @moduledoc """
  The assistant's conversation keys (spec 057, R5, FR-017): what
  `Assistant.ConversationKey.mint/2` creates, that users cannot see or change
  it, that it carries its conversation into the authenticated actor, and that
  revoking it takes effect on the very next request.
  """

  # async: false — CachedApiKeyAuth keeps its authentications in one global,
  # lazily created ETS table that a concurrent test's exit can delete mid-test.
  use AlterneraProxy.DataCase, async: false

  import Plug.Conn, only: [put_req_header: 3]
  import Plug.Test, only: [conn: 2]

  import AlterneraProxy.TestHelpers,
    only: [create_user: 1, create_tenant: 0, create_membership: 3]

  alias AlterneraProxy.Accounts.{ApiKey, User}
  alias AlterneraProxy.Assistant.{Conversation, ConversationKey}
  alias AlterneraProxy.Licensing
  alias AlterneraProxyWeb.Plugs.CachedApiKeyAuth

  @table :mcp_api_key_cache

  setup do
    if :ets.whereis(@table) == :undefined do
      :ets.new(@table, [:set, :public, :named_table, read_concurrency: true])
    end

    on_exit(fn -> if :ets.whereis(@table) != :undefined, do: :ets.delete_all_objects(@table) end)

    tenant = create_tenant()
    admin = create_user(%{is_super_admin: true})
    {:ok, conversation} = Conversation.start(%{tenant_id: tenant.id}, actor: admin)

    %{tenant: tenant, admin: admin, conversation: conversation}
  end

  defp mint!(conversation, user) do
    {:ok, key, plaintext} = ConversationKey.mint(conversation, user)
    {key, plaintext}
  end

  defp authenticate(plaintext) do
    conn(:post, "/mcp")
    |> put_req_header("authorization", "Bearer #{plaintext}")
    |> CachedApiKeyAuth.call(
      CachedApiKeyAuth.init(resource: User, strategy: :api_key, required?: true)
    )
  end

  describe "mint/2" do
    test "a super admin without a membership gets a pinned tenant_admin key", ctx do
      {key, plaintext} = mint!(ctx.conversation, ctx.admin)

      assert key.role == :tenant_admin
      assert key.tenant_id == ctx.tenant.id
      assert key.conversation_id == ctx.conversation.id
      assert key.user_id == ctx.admin.id
      assert key.view_unmasked == false
      assert key.name == "assistant:#{ctx.conversation.id}"
      assert String.starts_with?(plaintext, "apikey_")

      seconds_left = DateTime.diff(key.expires_at, DateTime.utc_now())
      assert_in_delta seconds_left, ConversationKey.lifetime_seconds(), 60
    end

    test "with a test_admin membership the key is test_admin", ctx do
      create_membership(ctx.admin, ctx.tenant, "test_admin")

      {key, _plaintext} = mint!(ctx.conversation, ctx.admin)

      assert key.role == :test_admin
    end

    test "minting again replaces the conversation's key", ctx do
      {first, first_plaintext} = mint!(ctx.conversation, ctx.admin)
      {second, _plaintext} = mint!(ctx.conversation, ctx.admin)

      refute first.id == second.id
      assert [only] = Ash.read!(ApiKey, authorize?: false) |> Enum.filter(& &1.conversation_id)
      assert only.id == second.id
      assert authenticate(first_plaintext).halted
    end

    test "is refused without the :assistant licence", ctx do
      Licensing.put_test_override(:features, %{assistant: false})

      assert {:error, :not_licensed} = ConversationKey.mint(ctx.conversation, ctx.admin)
    end

    test "is refused for a user who does not own the conversation", ctx do
      other = create_user(%{is_super_admin: true})

      assert {:error, :not_owner} = ConversationKey.mint(ctx.conversation, other)
    end
  end

  describe "authentication" do
    test "the signed-in actor's key carries the conversation", ctx do
      {_key, plaintext} = mint!(ctx.conversation, ctx.admin)

      conn = authenticate(plaintext)

      refute conn.halted
      actor = Ash.PlugHelpers.get_actor(conn)
      assert actor.id == ctx.admin.id
      assert ApiKey.from_actor(actor).conversation_id == ctx.conversation.id
    end

    test "revoke/1 ends the key at once, cached or not", ctx do
      {_key, plaintext} = mint!(ctx.conversation, ctx.admin)

      refute authenticate(plaintext).halted
      # The second request is served from the cache.
      refute authenticate(plaintext).halted

      assert :ok = ConversationKey.revoke(ctx.conversation.id)

      assert authenticate(plaintext).halted
    end

    test "revoke/1 is fine when there is no key", ctx do
      assert :ok = ConversationKey.revoke(ctx.conversation.id)
    end

    test "destroying the conversation removes the key", ctx do
      {key, _plaintext} = mint!(ctx.conversation, ctx.admin)

      :ok = Conversation.destroy!(ctx.conversation, actor: ctx.admin)

      assert {:error, _} = Ash.get(ApiKey, key.id, authorize?: false)
    end

    test "renew/1 moves the expiry forward", ctx do
      {key, _plaintext} = mint!(ctx.conversation, ctx.admin)
      soon = DateTime.add(DateTime.utc_now(), 3600, :second)

      {:ok, near} = Ash.update(key, %{expires_at: soon}, action: :renew, authorize?: false)
      assert DateTime.diff(near.expires_at, DateTime.utc_now()) < 3700

      assert {:ok, renewed} = ConversationKey.renew(near)
      assert DateTime.diff(renewed.expires_at, DateTime.utc_now()) > 86_000
    end
  end

  describe "hidden from users" do
    test "a User actor, super admin or not, cannot read, update or destroy it", ctx do
      {key, _plaintext} = mint!(ctx.conversation, ctx.admin)
      plain_owner = create_user(%{})

      for actor <- [ctx.admin, plain_owner] do
        assert Ash.read!(ApiKey, actor: actor) |> Enum.filter(&(&1.id == key.id)) == []
        assert {:error, _} = Ash.update(key, %{disabled: true}, action: :update, actor: actor)
        assert {:error, _} = Ash.destroy(key, actor: actor)
      end

      assert {:ok, _} = Ash.get(ApiKey, key.id, authorize?: false)
    end

    test "a user cannot mint, tag or renew a key through the ordinary actions", ctx do
      assert {:error, %Ash.Error.Forbidden{}} =
               ApiKey.create_for_conversation(
                 %{
                   tenant_id: ctx.tenant.id,
                   user_id: ctx.admin.id,
                   conversation_id: ctx.conversation.id,
                   role: :tenant_admin,
                   expires_at: DateTime.add(DateTime.utc_now(), 3600)
                 },
                 actor: ctx.admin
               )

      assert {:error, %Ash.Error.Invalid{}} =
               ApiKey.create(
                 %{
                   tenant_id: ctx.tenant.id,
                   conversation_id: ctx.conversation.id,
                   role: :tenant_admin,
                   expires_at: DateTime.add(DateTime.utc_now(), 3600)
                 },
                 actor: ctx.admin
               )
    end

    test "the key listings leave it out", ctx do
      create_membership(ctx.admin, ctx.tenant, "tenant_admin")
      {key, _plaintext} = mint!(ctx.conversation, ctx.admin)

      own =
        ApiKey.create!(
          %{
            tenant_id: ctx.tenant.id,
            name: "mine",
            role: :tenant_admin,
            expires_at: DateTime.add(DateTime.utc_now(), 3600)
          },
          actor: ctx.admin
        )

      require Ash.Query

      # The three queries of the API key tabs (tenant_show/api_tab.ex twice,
      # tenant_show/user_api_tab.ex), as they are written there.
      tenant_keys =
        ApiKey
        |> Ash.Query.filter(tenant_id == ^ctx.tenant.id and is_nil(conversation_id))
        |> Ash.read!(authorize?: false)

      super_admin_keys =
        ApiKey
        |> Ash.Query.filter(
          is_nil(tenant_id) and role == :super_admin and user_id in ^[ctx.admin.id] and
            is_nil(conversation_id)
        )
        |> Ash.read!(authorize?: false)

      user_keys =
        ApiKey
        |> Ash.Query.filter(user_id == ^ctx.admin.id and is_nil(conversation_id))
        |> Ash.read!(authorize?: false)

      assert Enum.map(tenant_keys, & &1.id) == [own.id]
      assert super_admin_keys == []
      assert Enum.map(user_keys, & &1.id) == [own.id]
      refute key.id in Enum.map(tenant_keys ++ user_keys, & &1.id)
    end
  end
end
