defmodule Alternera.Accounts.EffectiveRole do
  @moduledoc """
  The role an actor acts with in a tenant, right now.

  Two things bound it, and the lower one wins:

    * **The user's role**: `:super_admin` under the licensed super-admin
      bypass (`Alternera.Policies.SuperAdminCheck`), otherwise the role of
      their enabled membership in the tenant, otherwise none. A disabled
      membership is none.
    * **The API key's role**, when the actor authenticated with one
      (`Alternera.Accounts.ApiKey.from_actor/1`). A signed-in user has no
      key and acts with the user's role.

  A key's role is capped by its creator's membership only when the key is
  made, so the key alone says what its owner was allowed then. Asking the
  membership as well is what makes a demotion, a disabled membership or a
  lapsed licence reach the keys that already exist.

  `AlterneraWeb.OperationalApiAccess` computes the same minimum for
  `/api/system` and `/api/test`, from the membership row its reach check has
  already read.

  ## Answering from memberships already read

  `fetch/3` and `fetch_standing/3` take an optional `memberships`: the actor's ENABLED
  memberships as one read returned them (each with `user_id`, `tenant_id`,
  `role` and `view_unmasked`), or `nil` to read the one row asked about. A
  LiveView mount passes the list `AlterneraWeb.LiveUserAuth` resolved the
  tab's tenant from (`:mount_memberships`), so the page's role checks and its
  tenant access agree and cost no further reads. Pass it only to checks made
  while mounting: an event handler or a tenant switch passes nothing and reads
  the row again, so a change made since the mount is what it acts on.

  An actor can carry such a list itself, as its `:memberships` metadata
  (`Checks.ActorRoles.memberships/1`): a caller that asks many policies
  about one actor at once puts it there, and every check of the batch
  (`fetch/3` with no list of its own, `membership?/4`) answers from it.
  `Mcp.ContextReport` does, for the stand-in key it asks every tool's
  policies with: one read instead of two per tool. Only an actor built for
  one batch carries it; the signed-in user and an API key's actor do not,
  and their checks read the row.
  """

  @behaviour Alternera.Checks.ActorRoles

  require Ash.Query
  require Logger

  alias Alternera.Accounts.ApiKey
  alias Alternera.Accounts.User
  alias Alternera.Accounts.UserTenantMembership
  alias Alternera.Checks.ActorRoles
  alias Alternera.Policies.SuperAdminCheck

  @type role :: :log_viewer | :test_admin | :tenant_admin | :super_admin

  @doc """
  `{:ok, role}`, `{:ok, nil}` when the actor has no role in the tenant, or
  `{:error, reason}` when the membership could not be read (logged here).

  With no tenant only the installation-wide answer exists: `:super_admin`
  under the licensed bypass, bounded by the key, and none otherwise.
  """
  @spec fetch(term(), Ash.UUID.t() | String.t() | nil, [struct()] | nil) ::
          {:ok, role() | nil} | {:error, term()}
  def fetch(actor, tenant_id, memberships \\ nil)

  def fetch(%{id: _} = actor, tenant_id, memberships) do
    memberships = memberships || ActorRoles.memberships(actor)

    with {:ok, %{role: user_role}} <- user_standing(actor, tenant_id, memberships) do
      {:ok, bound_by_key(user_role, ApiKey.from_actor(actor))}
    end
  end

  def fetch(_actor, _tenant_id, _memberships), do: {:ok, nil}

  @doc """
  `{:ok, standing}` with the actor's OWN standing in the tenant — never
  capped by an API key, unlike `fetch/2` — as `%{role: role() | nil,
  view_unmasked: boolean()}`, or `{:error, reason}` when the membership
  could not be read (logged here).

  `:super_admin` under the licensed bypass reports `view_unmasked: true`
  (the bypass already grants everything the flag would); no tenant or no
  enabled membership reports `role: nil, view_unmasked: false`. One
  membership read, shared with `fetch/2` so a caller that needs both the
  role and the flag (`Alternera.MaskingAccess`) does not read the
  membership row twice.
  """
  @spec fetch_standing(term(), Ash.UUID.t() | String.t() | nil, [struct()] | nil) ::
          {:ok, %{role: role() | nil, view_unmasked: boolean()}} | {:error, term()}
  def fetch_standing(actor, tenant_id, memberships \\ nil)

  def fetch_standing(%{id: _} = actor, tenant_id, memberships),
    do: user_standing(actor, tenant_id, memberships || ActorRoles.memberships(actor))

  def fetch_standing(_actor, _tenant_id, _memberships),
    do: {:ok, %{role: nil, view_unmasked: false}}

  @doc """
  Whether the actor's effective role in the tenant reaches `required`. A
  membership that could not be read answers `false`: refusing is the safe
  degraded state.
  """
  @spec at_least?(term(), Ash.UUID.t() | String.t() | nil, role()) :: boolean()
  def at_least?(actor, tenant_id, required) do
    case fetch(actor, tenant_id) do
      {:ok, role} -> ApiKey.role_weight(role) >= ApiKey.role_weight(required)
      {:error, _reason} -> false
    end
  end

  @doc """
  Whether the actor's effective role in the tenant is one of `roles`, or
  `:super_admin`, which passes every role check. Fails closed like
  `at_least?/3`.
  """
  @impl Alternera.Checks.ActorRoles
  @spec one_of?(term(), Ash.UUID.t() | String.t() | nil, [role()]) :: boolean()
  def one_of?(actor, tenant_id, roles) do
    case fetch(actor, tenant_id) do
      {:ok, :super_admin} -> true
      {:ok, role} -> role in roles
      {:error, _reason} -> false
    end
  end

  @doc """
  `{:ok, id}` when the actor is a user, `:error` for any other actor (the
  system actor, a proxy user). `Checks.ActorTenantMembership` judges only
  users.
  """
  @impl Alternera.Checks.ActorRoles
  @spec user_id(term()) :: {:ok, String.t() | nil} | :error
  def user_id(%User{id: user_id}), do: {:ok, user_id}
  def user_id(_actor), do: :error

  @doc """
  Whether the user has an enabled membership in the tenant, with one of
  `roles` unless `nil` (any role). For `Checks.ActorTenantMembership`. A
  membership that could not be read answers `false` (logged here). With
  `memberships` (a list a read already returned) it reads nothing.
  """
  @impl Alternera.Checks.ActorRoles
  @spec membership?(String.t(), String.t(), [role()] | nil, [struct()] | nil) :: boolean()
  def membership?(user_id, tenant_id, roles, memberships \\ nil)

  # The same question, of a list a read already answered (see "Answering
  # from memberships already read").
  def membership?(user_id, tenant_id, roles, memberships) when is_list(memberships) do
    Enum.any?(
      memberships,
      &(enabled_membership?(&1, user_id, tenant_id) and (is_nil(roles) or &1.role in roles))
    )
  end

  def membership?(user_id, tenant_id, roles, nil) do
    query =
      UserTenantMembership
      |> Ash.Query.filter(user_id == ^user_id and tenant_id == ^tenant_id and not disabled)

    query =
      if roles do
        Ash.Query.filter(query, role in ^roles)
      else
        query
      end

    case query |> Ash.Query.limit(1) |> Ash.read(authorize?: false) do
      {:ok, [_ | _]} ->
        true

      {:ok, []} ->
        false

      {:error, error} ->
        Logger.error(
          "ActorTenantMembership check failed for user #{user_id}/tenant #{tenant_id} " <>
            "(roles: #{inspect(roles)}): #{inspect(error)}"
        )

        false
    end
  end

  defp bound_by_key(nil, _key), do: nil
  defp bound_by_key(user_role, %{role: key_role}), do: lower(user_role, key_role)
  defp bound_by_key(user_role, _no_key), do: user_role

  defp lower(a, b) do
    lowest = Enum.min_by([a, b], &ApiKey.role_weight/1)
    if ApiKey.role_weight(lowest) == 0, do: nil, else: lowest
  end

  defp user_standing(actor, tenant_id, memberships) do
    cond do
      SuperAdminCheck.user?(actor) -> {:ok, %{role: :super_admin, view_unmasked: true}}
      is_nil(tenant_id) -> {:ok, %{role: nil, view_unmasked: false}}
      is_list(memberships) -> {:ok, listed_standing(memberships, actor, tenant_id)}
      true -> membership_standing(actor, tenant_id)
    end
  end

  # The same question `:enabled_for_user_and_tenant` asks, of a list that read
  # already answered. A row of another user, or a disabled one, is no answer:
  # a list handed in by mistake denies rather than grants.
  defp listed_standing(memberships, actor, tenant_id) do
    case Enum.find(memberships, &enabled_membership?(&1, actor.id, tenant_id)) do
      nil -> %{role: nil, view_unmasked: false}
      membership -> %{role: membership.role, view_unmasked: membership.view_unmasked == true}
    end
  end

  @doc false
  # Shared with `Alternera.Accounts.TenantRole`, which answers from the
  # same lists. `disabled` is non-null in the table, so only `false` counts as
  # enabled: a row read without the field (nil) denies rather than grants.
  def enabled_membership?(membership, user_id, tenant_id) do
    membership.disabled == false and
      to_string(membership.user_id) == to_string(user_id) and
      to_string(membership.tenant_id) == to_string(tenant_id)
  end

  defp membership_standing(actor, tenant_id) do
    query =
      UserTenantMembership
      |> Ash.Query.for_read(:enabled_for_user_and_tenant, %{
        user_id: actor.id,
        tenant_id: tenant_id
      })
      |> Ash.Query.limit(1)

    case Ash.read(query, actor: Alternera.SystemActor.new()) do
      {:ok, [membership | _]} ->
        {:ok, %{role: membership.role, view_unmasked: membership.view_unmasked}}

      {:ok, []} ->
        {:ok, %{role: nil, view_unmasked: false}}

      {:error, error} ->
        Logger.error(
          "[EffectiveRole] Could not read the membership of user #{actor.id} in tenant " <>
            "#{inspect(tenant_id)}: #{inspect(error)}"
        )

        {:error, error}
    end
  end
end
