defmodule Alternera.Assistant.ConversationKey do
  @moduledoc """
  The API key a conversation's coding agent uses to call the proxy's MCP
  endpoint (spec 057, R5). One per conversation, held in plaintext only by the
  conversation's server and handed to the agent in its `--mcp-config`.

    * **Pinned** to the conversation's tenant, so `switch_tenant` is refused
      for it; a tenant switch re-mints instead (`mint/2` first revokes the
      conversation's current key).
    * **Role**: the user's role in that tenant from their enabled membership.
      A super admin without one gets `:tenant_admin`, as they work in
      tenants they are not a member of; anyone else without one gets no key.
    * **`view_unmasked` false**; what the agent may see beyond that is decided
      per request by `MaskingAccess` and the tenant's `assistant_data_access`.
    * **Expires** a day after minting; the server `renew/1`s it while the
      conversation is active.
    * Hidden from every key listing and untouchable by users: see
      `Alternera.Accounts.ApiKey`.

  Minting needs the `:assistant` feature (free, so on unless the
  configuration turns it off) and is refused without it (logged), not only
  hidden. Keys are written with no actor and
  `authorize?: false`, as the system, via `ApiKey`'s `:create_for_conversation`.
  """

  require Ash.Query
  require Logger

  alias Alternera.Accounts.{ApiKey, User, UserTenantMembership}
  alias Alternera.Assistant.{Access, Availability, Conversation}

  @lifetime_seconds 24 * 60 * 60

  @doc "How long a minted or renewed key lives, in seconds."
  @spec lifetime_seconds() :: pos_integer()
  def lifetime_seconds, do: @lifetime_seconds

  @doc """
  Mints the key for `conversation`, acting for `user` (its owner). Any key the
  conversation already has is revoked first, so it never has two. Returns
  `{:ok, key, plaintext}`; the plaintext exists only in this result.

  Refuses with `{:error, :not_licensed}` while the `:assistant` feature is off,
  `{:error, :not_owner}` when `user` is not the conversation's user, and
  `{:error, :not_allowed}` when the tenant does not let them use the
  assistant (`Assistant.Access.may_use?/2`).
  """
  @spec mint(Conversation.t(), User.t()) ::
          {:ok, ApiKey.t(), String.t()} | {:error, term()}
  def mint(%Conversation{} = conversation, %User{} = user) do
    cond do
      not Availability.licensed?() ->
        Logger.warning(
          "[Assistant] refused to mint a key for conversation #{conversation.id}: " <>
            "the :assistant feature is turned off"
        )

        {:error, :not_licensed}

      conversation.user_id != user.id ->
        Logger.error(
          "[Assistant] refused to mint a key for conversation #{conversation.id}: " <>
            "user #{user.id} does not own it"
        )

        {:error, :not_owner}

      not Access.may_use?(user, conversation.tenant_id) ->
        Logger.warning(
          "[Assistant] refused to mint a key for conversation #{conversation.id}: " <>
            "user #{user.id} may not use the assistant in tenant #{conversation.tenant_id}"
        )

        {:error, :not_allowed}

      true ->
        do_mint(conversation, user)
    end
  end

  @doc """
  Destroys every key of the conversation (normally one), which also drops the
  user's cached MCP authentications. Succeeds when there is none.
  """
  @spec revoke(Ash.UUID.t()) :: :ok | {:error, term()}
  def revoke(conversation_id) do
    with {:ok, keys} <- keys_of(conversation_id) do
      Enum.reduce_while(keys, :ok, fn key, :ok ->
        case Ash.destroy(key, authorize?: false) do
          :ok ->
            {:cont, :ok}

          {:error, error} = result ->
            Logger.error(
              "[Assistant] failed to revoke key #{key.id} of conversation " <>
                "#{conversation_id}: #{inspect(error)}"
            )

            {:halt, result}
        end
      end)
    end
  end

  @doc "Moves the key's expiry a full lifetime ahead of now."
  @spec renew(ApiKey.t()) :: {:ok, ApiKey.t()} | {:error, term()}
  def renew(%ApiKey{} = key) do
    case ApiKey.renew(key, %{expires_at: expires_at()}, authorize?: false) do
      {:ok, renewed} ->
        {:ok, renewed}

      {:error, error} = result ->
        Logger.error("[Assistant] failed to renew key #{key.id}: #{inspect(error)}")
        result
    end
  end

  defp do_mint(conversation, user) do
    with :ok <- revoke(conversation.id),
         {:ok, role} <- role(user, conversation.tenant_id),
         {:ok, key} <- create(conversation, user, role) do
      {:ok, key, key.__metadata__[:plaintext_api_key]}
    else
      {:error, error} = result ->
        Logger.error(
          "[Assistant] failed to mint a key for conversation #{conversation.id}: #{inspect(error)}"
        )

        result
    end
  end

  defp create(conversation, user, role) do
    ApiKey.create_for_conversation(
      %{
        tenant_id: conversation.tenant_id,
        user_id: user.id,
        conversation_id: conversation.id,
        role: role,
        name: "assistant:#{conversation.id}",
        expires_at: expires_at()
      },
      authorize?: false
    )
  end

  @doc """
  The role a conversation key of `user` in `tenant_id` carries: the
  user's enabled membership's, or tenant admin for a super admin without
  one; `{:error, :not_member}` otherwise.
  """
  @spec role(struct(), String.t()) :: {:ok, atom()} | {:error, term()}
  def role(user, tenant_id) do
    query =
      Ash.Query.for_read(UserTenantMembership, :enabled_for_user_and_tenant, %{
        user_id: user.id,
        tenant_id: tenant_id
      })

    case Ash.read(query, authorize?: false) do
      {:ok, [%{role: role} | _]} -> {:ok, role}
      {:ok, []} when user.is_super_admin == true -> {:ok, :tenant_admin}
      {:ok, []} -> {:error, :not_member}
      {:error, _error} = result -> result
    end
  end

  @doc """
  `role/2`, with the user's enabled memberships it was answered from (one
  read of all of them): `{:ok, role, memberships}`. For a caller that asks
  many policies about the key at once and hands the list to them
  (`Checks.ActorRoles.memberships/1`), as `Mcp.ContextReport` does. The
  same answers as `role/2`: a membership is unique per user and tenant.
  """
  @spec role_and_memberships(struct(), String.t()) ::
          {:ok, atom(), [struct()]} | {:error, term()}
  def role_and_memberships(user, tenant_id) do
    query =
      UserTenantMembership
      |> Ash.Query.for_read(:enabled_for_user, %{user_id: user.id})
      |> Ash.Query.select([:id, :user_id, :tenant_id, :role, :view_unmasked, :disabled])

    case Ash.read(query, authorize?: false) do
      {:ok, memberships} ->
        case Enum.find(memberships, &(to_string(&1.tenant_id) == to_string(tenant_id))) do
          %{role: role} -> {:ok, role, memberships}
          nil when user.is_super_admin == true -> {:ok, :tenant_admin, memberships}
          nil -> {:error, :not_member}
        end

      {:error, error} = result ->
        Logger.error(
          "[Assistant] failed to read the memberships of user #{user.id}: #{inspect(error)}"
        )

        result
    end
  end

  defp keys_of(conversation_id) do
    ApiKey
    |> Ash.Query.filter(conversation_id == ^conversation_id)
    |> Ash.read(authorize?: false)
    |> case do
      {:ok, keys} ->
        {:ok, keys}

      {:error, error} = result ->
        Logger.error(
          "[Assistant] failed to read the keys of conversation #{conversation_id}: #{inspect(error)}"
        )

        result
    end
  end

  defp expires_at, do: DateTime.add(DateTime.utc_now(), @lifetime_seconds, :second)
end
