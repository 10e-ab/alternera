defmodule AlterneraProxyWeb.OperationalApiAccess do
  @moduledoc """
  Who may call the operational controllers: `SystemController` under
  `/api/system` and `TestController` under `/api/test`.

  Both do their work with `authorize?: false` or as the system actor, so no
  resource policy stands behind them and this module is the whole check. The
  `:tenant_api` pipeline only proves that the API key is valid.

  An endpoint that names a tenant asks two questions:

    * **Reach** — `AlterneraProxyWeb.TenantAccess.reach/2`, the rule the
      JSON:API router and the webhook use (they ask it as `allows?/2`). A
      tenant-bound key reaches no further than its user does IN that tenant
      (an enabled membership, or the licensed super-admin bypass) — pinning
      only narrows which tenant is asked about, it does not skip asking; a
      tenant-less key reaches every tenant under the licensed super-admin
      bypass, otherwise the tenants its user is an enabled member of.
    * **Role** — the *effective* role, the lower of the key's role and its
      user's role in that tenant, must reach the endpoint's required role. The
      user's role is their enabled membership's, or `:super_admin` under the
      licensed bypass. A key's role is capped by its creator's membership only
      when it is created, so without this read a key outlives a demotion or a
      removal from the tenant. `reach/2` already read that membership to
      answer reach, and hands the row over so this does not read it again —
      true for a tenant-bound key exactly as for an open one now, since both
      reach through the same `{:membership, membership}` grant.

  One exception, and only while `:test_mode_enabled` is true: a tenant-bound
  key may reach another tenant. The role question still applies, answered by
  the user's enabled membership alone, so it reaches only tenants where its
  user is a member with the role — what gives way is the key's narrower scope,
  not the user's permissions. The super-admin bypass does not count here: as
  in `TenantAccess`, it never carries a tenant-bound key out of its tenant,
  and without that a licensed super admin's bound key would reach every
  tenant in test mode. The system tests need it: their runner key is bound to
  "System Test", while a test that wants a tenant of its own creates one and
  then configures it through these routes. Test mode is off by default and
  never meant for production; with it off there is no exception.

  Endpoints that name no tenant (`refresh-settings`, `pool-stats`) are judged
  by `authorize_installation/2`: a tenant-bound key in its own tenant, a
  tenant-less key only under the licensed bypass. It answers with the
  tenants the caller may be shown, since deciding that is the same branch,
  and `pool-stats` is narrowed to them.
  """

  require Logger

  alias AlterneraProxy.Accounts.{ApiKey, UserTenantMembership}
  alias AlterneraProxy.Policies.SuperAdminCheck
  alias AlterneraProxyWeb.TenantAccess

  @type role :: :log_viewer | :test_admin | :tenant_admin | :super_admin

  @typedoc """
  The tenants an installation-wide caller may be shown: every one, or the
  single tenant its key is bound to.
  """
  @type visibility :: :all | [String.t()]
  @type refusal ::
          :forbidden
          | :insufficient_role
          | :invalid_tenant_id
          | :tenant_id_missing
          | :tenant_id_required
          | :unavailable

  @doc """
  `{:ok, tenant_id}` when `actor` may call an endpoint needing
  `required_role` in `tenant_id`; the id comes back in canonical form.

  `:forbidden` — the key may not act in that tenant at all.
  `:insufficient_role` — it may, but its effective role is too low.
  `:invalid_tenant_id` — not a UUID.
  `:unavailable` — the membership could not be read; not a refusal, and
  callers must not present it as one.
  """
  @spec authorize(map() | nil, term(), role()) :: {:ok, String.t()} | {:error, refusal()}
  def authorize(actor, tenant_id, required_role) do
    with {:ok, key} <- api_key(actor),
         {:ok, tenant_id} <- cast_tenant_id(tenant_id),
         {:ok, reached_by} <- reach(actor, key, tenant_id),
         {:ok, user_role} <- user_role(actor, tenant_id, reached_by),
         :ok <- role_suffices(key, user_role, required_role, tenant_id) do
      {:ok, tenant_id}
    end
  end

  @doc """
  `{:ok, visibility}` when `actor` may call an installation-wide endpoint
  needing `required_role`. A tenant-bound key is judged in its own tenant; a
  tenant-less key needs the licensed super-admin bypass.

  `visibility` is the tenants whose installation-wide data the caller may be
  shown — `:all` for the tenant-less key under the bypass, its own tenant for
  a bound one — because that is the branch this took, not a second question.
  `pool-stats` used to re-derive it from the actor after the plug had already
  decided, asking the bypass twice per request and leaving two places to
  disagree about who sees everything.

  Note what does *not* belong in the visibility: the key's own role. This
  function has already required the endpoint's role of it, and an extra test
  for a literal `:super_admin` once let a tenant-less `tenant_admin` key pass
  the role gate for `pool-stats` and then be shown nothing.
  """
  @spec authorize_installation(map() | nil, role()) ::
          {:ok, visibility()} | {:error, refusal()}
  def authorize_installation(actor, required_role) do
    case api_key(actor) do
      {:ok, %{tenant_id: tenant_id}} when is_binary(tenant_id) ->
        with {:ok, tenant_id} <- authorize(actor, tenant_id, required_role),
             do: {:ok, [tenant_id]}

      {:ok, key} ->
        if super_admin_bypass?(actor) do
          with :ok <- role_suffices(key, :super_admin, required_role, :installation),
               do: {:ok, :all}
        else
          Logger.warning(
            "[OperationalApiAccess] Tenant-less API key of user #{actor.id} refused an " <>
              "installation-wide endpoint: no licensed super-admin bypass"
          )

          {:error, :forbidden}
        end

      {:error, reason} ->
        {:error, reason}
    end
  end

  @doc "The tenant the caller's key is bound to, or nil for a tenant-less key."
  @spec key_tenant_id(map() | nil) :: String.t() | nil
  def key_tenant_id(actor) do
    case api_key(actor) do
      {:ok, %{tenant_id: tenant_id}} -> tenant_id
      _ -> nil
    end
  end

  @doc """
  How a controller answers a refusal: `{status, error, message}`. `error` is
  the short label, `message` the sentence; each controller renders them in
  its own envelope. One mapping for both, so a new refusal cannot be handled
  by one controller and crash the other.
  """
  @spec refusal_response(refusal()) :: {atom(), String.t(), String.t()}
  def refusal_response(:forbidden),
    do: {:forbidden, "Tenant access denied", "API key may not act on this tenant"}

  def refusal_response(:insufficient_role),
    do: {:forbidden, "Insufficient role", "API key role is not sufficient for this operation"}

  def refusal_response(:invalid_tenant_id),
    do: {:bad_request, "tenant_id must be a UUID", "tenant_id must be a UUID"}

  # Raised by a controller, not by authorize/3: the route names a tenant and
  # the request did not.
  def refusal_response(:tenant_id_missing),
    do:
      {:bad_request, "Missing required parameter: tenant_id",
       "Missing required parameter: tenant_id"}

  # An exchange read by a tenant-less key, which has no tenant to fall back on.
  def refusal_response(:tenant_id_required),
    do:
      {:bad_request, "tenant_id required for keys without a tenant",
       "tenant_id required for keys without a tenant"}

  def refusal_response(:unavailable),
    do: {:service_unavailable, "Could not verify tenant access", "Could not verify tenant access"}

  @doc "Whether the test-mode API, and the cross-tenant allowance with it, is on."
  @spec test_mode?() :: boolean()
  def test_mode?, do: Application.get_env(:alternera_proxy, :test_mode_enabled, false) == true

  # The licensed super-admin bypass, asked the same way as everywhere else.
  defp super_admin_bypass?(actor), do: SuperAdminCheck.match?(actor, %{}, [])

  defp api_key(actor) do
    case ApiKey.from_actor(actor) do
      %{role: _} = key ->
        {:ok, key}

      _ ->
        Logger.warning("[OperationalApiAccess] Request without an API key actor refused")
        {:error, :forbidden}
    end
  end

  defp cast_tenant_id(tenant_id) do
    case Ecto.UUID.cast(tenant_id) do
      {:ok, tenant_id} ->
        {:ok, tenant_id}

      :error ->
        Logger.warning(
          "[OperationalApiAccess] Refused a tenant_id that is not a UUID: #{inspect(tenant_id)}"
        )

        {:error, :invalid_tenant_id}
    end
  end

  defp reach(actor, key, tenant_id) do
    if bound_elsewhere?(key, tenant_id) and test_mode?() do
      {:ok, :test_mode_allowance}
    else
      TenantAccess.reach(actor, tenant_id)
    end
  end

  defp bound_elsewhere?(%{tenant_id: key_tenant_id}, tenant_id) when is_binary(key_tenant_id),
    do: key_tenant_id != tenant_id

  defp bound_elsewhere?(_key, _tenant_id), do: false

  # Reached through the test-mode allowance, only a membership counts.
  defp user_role(actor, tenant_id, :test_mode_allowance), do: membership_role(actor, tenant_id)

  # Reached *by* that membership: the row `TenantAccess` read to answer reach
  # is the one `membership_role/2` would fetch, so the request reads it once.
  # Covers a tenant-bound key too — `TenantAccess.reach/2` now answers a
  # pinned key's reach through this same grant, not a separate `:key_pinned`
  # atom, so there is nothing left to special-case here.
  defp user_role(_actor, _tenant_id, {:membership, membership}), do: {:ok, membership.role}

  # A licensed super admin never arrives here via a bare membership lookup —
  # `TenantAccess.reach/2` answers reach with this grant before any
  # membership is looked at, whether the actor's key is pinned or not.
  defp user_role(_actor, _tenant_id, :super_admin_bypass), do: {:ok, :super_admin}

  defp membership_role(actor, tenant_id) do
    query =
      UserTenantMembership
      |> Ash.Query.for_read(:enabled_for_user_and_tenant, %{
        user_id: actor.id,
        tenant_id: tenant_id
      })
      |> Ash.Query.limit(1)

    case Ash.read(query, actor: AlterneraProxy.SystemActor.new()) do
      {:ok, [membership | _]} ->
        {:ok, membership.role}

      {:ok, []} ->
        Logger.warning(
          "[OperationalApiAccess] API key of user #{actor.id} refused in tenant #{tenant_id}: " <>
            "no enabled membership"
        )

        {:error, :forbidden}

      {:error, error} ->
        Logger.error(
          "[OperationalApiAccess] Could not read the membership of user #{actor.id} in " <>
            "tenant #{tenant_id}: #{inspect(error)}"
        )

        {:error, :unavailable}
    end
  end

  defp role_suffices(key, user_role, required_role, scope) do
    effective = Enum.min_by([key.role, user_role], &ApiKey.role_weight/1)

    if ApiKey.role_weight(effective) >= ApiKey.role_weight(required_role) do
      :ok
    else
      Logger.warning(
        "[OperationalApiAccess] #{key.role} API key refused in #{inspect(scope)}: effective role " <>
          "#{effective} (user role #{user_role}) is below the required #{required_role}"
      )

      {:error, :insufficient_role}
    end
  end
end
