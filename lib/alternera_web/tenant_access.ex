defmodule AlterneraWeb.TenantAccess do
  @moduledoc """
  One answer to "may this actor act in that tenant" for the HTTP surfaces.

  Three rules, in this order:

    * a **tenant-bound API key** is confined to its own tenant — it can never
      reach any OTHER tenant, whatever its user could otherwise reach
      (including a super admin's bypass). WITHIN its own tenant it reaches no
      further than its user does: the same standing rule below applies to the
      user behind the key, so a key outlives neither a demotion out of the
      tenant nor a disabled membership. A key bound elsewhere is refused
      outright, no standing check needed.
    * a **super admin** reaches every tenant, but only where
      `:super_admin_bypass` is licensed. Without the licence they fall back to
      the membership rule like anyone else.
    * everyone else needs an **enabled membership** in that tenant. A disabled
      membership revokes access without deleting the row, so it grants
      nothing (see `Accounts.UserTenantMembership`'s `enabled_*` read
      actions).

  The first rule used to stop at "the key names this tenant" — a pinned key
  reached with no further question, so a key survived its user being
  disabled out of the tenant or removed from it outright (the resource's own
  `exists(tenant.memberships, ...)` policies don't filter `disabled` either,
  so nothing caught it downstream). It now asks the SAME standing question
  of the user behind a pinned key that it already asked of an unpinned one,
  which is why a pinned key's reach and an open user's reach share one
  function (`user_allows?/2`) below.

  This lived twice — once in `AshJsonApiRouter.validate_tenant_access/2`, once
  hand-copied into `WebhookController` — which is a poor shape for a tenant
  isolation boundary: a change to the pinning rule or the licence gate that
  reaches one copy and not the other leaves one surface quietly more
  permissive than the other. Both now call this.

  A `nil` actor is NOT handled here, deliberately: the two callers mean
  different things by it (the JSON:API router lets the auth middleware answer;
  the webhook treats it as a refusal), and folding those together would hide
  the difference.
  """

  require Logger

  alias Alternera.Accounts.{ApiKey, TenantCache, UserTenantMembership}
  alias Alternera.Checks.ActorRoles
  alias Alternera.Proxy.SignInCopy

  @typedoc """
  Which of the three rules let the actor in. `{:membership, membership}`
  carries the row that allowed it, so a caller that also needs the role does
  not read it again — including for a tenant-bound key: it reaches through
  the same membership row its user would, not a separate `:key_pinned`
  grant, so there is nothing distinct left for a caller to special-case.
  """
  @type grant :: :super_admin_bypass | {:membership, struct()}

  @doc """
  `:ok` when `actor` may act in `tenant_id`, `{:error, :forbidden}` otherwise.

  Callers decide what a refusal looks like on the wire — the webhook answers
  the same `404` an unknown token gets, so a token cannot be probed across
  tenants.
  """
  @spec allows?(map(), String.t()) :: :ok | {:error, :forbidden}
  def allows?(actor, tenant_id) when is_binary(tenant_id) do
    with {:ok, _grant} <- reach(actor, tenant_id), do: :ok
  end

  @doc """
  `allows?/2`, but saying which rule allowed it.

  `AlterneraWeb.OperationalApiAccess` asks reach and role of the same
  request, and both come off one membership row. Asking `allows?/2` and then
  reading the membership again cost two round trips for one question, and left
  two reads — one policy-checked here, one as the system actor there — that a
  later change to the resource's read policy could answer differently.
  """
  @spec reach(map(), String.t()) :: {:ok, grant()} | {:error, :forbidden}
  def reach(actor, tenant_id) when is_binary(tenant_id) do
    case ApiKey.from_actor(actor) do
      %{tenant_id: key_tenant_id} when is_binary(key_tenant_id) and key_tenant_id == tenant_id ->
        # Pinned to THIS tenant: reaches no further than its user does here —
        # see the moduledoc. `user_allows?/2` already logs a warning when it
        # refuses, so a demoted, disabled or removed membership behind a
        # still-valid key is refused with the same log line an unpinned
        # actor would get.
        user_allows?(actor, tenant_id)

      %{tenant_id: key_tenant_id} when is_binary(key_tenant_id) ->
        Logger.warning(
          "[TenantAccess] API key for tenant #{key_tenant_id} attempted to access tenant #{tenant_id}"
        )

        {:error, :forbidden}

      _ ->
        user_allows?(actor, tenant_id)
    end
  end

  @doc """
  `:ok` when `tenant_id` names a tenant that is not disabled.

  Separate from `allows?/2` because the two questions have different answers
  on the wire and in the log: "you may not act here" against "nobody may act
  here right now". `where` describes the request for the log line.

  A tenant that cannot be read still refuses (fail closed), but an unknown id
  and an unreadable one are not the same thing to whoever reads the log: a
  super-admin-bypass actor skips the membership check in `allows?/2`, so a
  deleted or mistyped tenant id lands straight here, and telling that operator
  "this tenant is disabled" sends them looking for a tenant that was never
  there.
  """
  @spec tenant_enabled(String.t(), String.t()) ::
          :ok | {:error, :tenant_disabled | :tenant_not_found | :tenant_unreadable}
  def tenant_enabled(tenant_id, where) when is_binary(tenant_id) do
    case fetch_tenant(tenant_id) do
      {:ok, %{disabled: true}} ->
        Logger.warning("[TenantAccess] Refused #{where}: tenant #{tenant_id} is disabled")

        {:error, :tenant_disabled}

      {:ok, _tenant} ->
        :ok

      {:error, error} ->
        refuse_unreadable_tenant(tenant_id, where, error)
    end
  end

  # From the copy in memory while the database is away. A tenant it does not
  # have is read as before, and so refused as one that cannot be read.
  defp fetch_tenant(tenant_id) do
    case SignInCopy.answers?() && SignInCopy.tenant(tenant_id) do
      %{} = tenant -> {:ok, tenant}
      _none -> TenantCache.fetch(tenant_id)
    end
  end

  defp refuse_unreadable_tenant(tenant_id, where, error) do
    if tenant_not_found?(error) do
      Logger.warning("[TenantAccess] Refused #{where}: unknown tenant #{tenant_id}")

      {:error, :tenant_not_found}
    else
      Logger.error(
        "[TenantAccess] Could not check the disabled state of tenant #{tenant_id} " <>
          "for #{where}: #{inspect(error)}"
      )

      {:error, :tenant_unreadable}
    end
  end

  defp tenant_not_found?(%Ash.Error.Invalid{errors: errors}),
    do: Enum.any?(errors, &tenant_not_found?/1)

  defp tenant_not_found?(%Ash.Error.Query.NotFound{}), do: true
  defp tenant_not_found?(_error), do: false

  defp user_allows?(%{is_super_admin: true} = actor, tenant_id) do
    if Alternera.Licensing.feature_enabled?(:super_admin_bypass) do
      {:ok, :super_admin_bypass}
    else
      membership_allows?(actor, tenant_id)
    end
  end

  defp user_allows?(actor, tenant_id), do: membership_allows?(actor, tenant_id)

  defp membership_allows?(actor, tenant_id) do
    case membership(actor, tenant_id) do
      {:ok, [membership | _]} ->
        {:ok, {:membership, membership}}

      {:ok, []} ->
        Logger.warning(
          "[TenantAccess] User #{actor.id} attempted to access tenant #{tenant_id} " <>
            "without an enabled membership"
        )

        {:error, :forbidden}

      {:error, error} ->
        Logger.error("[TenantAccess] Error checking tenant membership: #{inspect(error)}")

        {:error, :forbidden}
    end
  end

  # An actor signed in from the copy in memory (`Proxy.SignInCopy`) carries
  # its enabled memberships.
  defp membership(actor, tenant_id) do
    case ActorRoles.memberships(actor) do
      nil ->
        UserTenantMembership
        |> Ash.Query.for_read(:enabled_for_user_and_tenant, %{
          user_id: actor.id,
          tenant_id: tenant_id
        })
        |> Ash.Query.limit(1)
        |> Ash.read(actor: actor)

      memberships ->
        {:ok, Enum.filter(memberships, &(&1.tenant_id == tenant_id))}
    end
  end
end
