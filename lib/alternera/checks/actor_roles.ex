defmodule Alternera.Checks.ActorRoles do
  @moduledoc """
  What the policy checks (`Checks.ApiKeyRole`, `Checks.ApiKeyInsufficientRole`,
  `Checks.ActorTenantMembership`) ask about an actor: the API key it
  authenticated with, its effective role in a tenant, and whether it is a
  user with an enabled membership there.

  Every resource that names one of those checks in its `policies` depends on
  the check at compile time, and so on everything the check reaches. The
  answers live in `Alternera.Accounts` (`Accounts.EffectiveRole`, which
  reads `UserTenantMembership`), and the Accounts resources reach most of the
  application, so a check that called them directly made an edit almost
  anywhere recompile every one of those resources. This module references
  none of them: `api_key/1` and `memberships/1` answer themselves, and the rest go to the
  implementation `config/config.exs` names under `:actor_roles`
  (`Accounts.EffectiveRole`), looked up when a check runs. The code that
  answers is the same as when the checks called it directly.
  """

  @typedoc "A role a membership or a key can carry."
  @type role :: :log_viewer | :test_admin | :tenant_admin | :super_admin

  @doc "Whether the actor's effective role in the tenant is one of `roles`; see `Accounts.EffectiveRole.one_of?/3`."
  @callback one_of?(actor :: term(), tenant_id :: String.t() | nil, roles :: [role()]) ::
              boolean()

  @doc "`{:ok, id}` when the actor is a user (`Accounts.User`), `:error` for any other actor."
  @callback user_id(actor :: term()) :: {:ok, String.t() | nil} | :error

  @doc """
  Whether the user has an enabled membership in the tenant, with one of
  `roles` unless `nil`; answered from `memberships` (`memberships/1`) when
  it is a list, read otherwise.
  """
  @callback membership?(
              user_id :: String.t(),
              tenant_id :: String.t(),
              roles :: [role()] | nil,
              memberships :: [struct()] | nil
            ) :: boolean()

  @doc """
  The API key the actor authenticated with, as `Accounts.ApiKey.from_actor/1`
  describes it, or `nil` for an actor with none (a signed-in user).
  """
  @spec api_key(term()) :: map() | nil
  def api_key(%{__metadata__: metadata}) when is_map(metadata), do: Map.get(metadata, :api_key)
  def api_key(_actor), do: nil

  @doc """
  The actor's enabled memberships, as one read returned them, when the code
  that built the actor read them for a batch of checks
  (`Alternera.Mcp.ContextReport` asks every tool's policies at once), or
  `nil` for an actor without (each check reads the row it asks about). See
  "Answering from memberships already read" in `Accounts.EffectiveRole`.
  """
  @spec memberships(term()) :: [struct()] | nil
  def memberships(%{__metadata__: metadata}) when is_map(metadata),
    do: Map.get(metadata, :memberships)

  def memberships(_actor), do: nil

  @doc "See `c:one_of?/3`."
  @spec one_of?(term(), String.t() | nil, [role()]) :: boolean()
  def one_of?(actor, tenant_id, roles), do: impl().one_of?(actor, tenant_id, roles)

  @doc "See `c:user_id/1`."
  @spec user_id(term()) :: {:ok, String.t() | nil} | :error
  def user_id(actor), do: impl().user_id(actor)

  @doc "See `c:membership?/4`."
  @spec membership?(String.t(), String.t(), [role()] | nil, [struct()] | nil) :: boolean()
  def membership?(user_id, tenant_id, roles, memberships \\ nil),
    do: impl().membership?(user_id, tenant_id, roles, memberships)

  defp impl, do: Application.fetch_env!(:alternera, :actor_roles)
end
