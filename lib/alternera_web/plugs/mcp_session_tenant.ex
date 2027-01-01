defmodule AlterneraWeb.Plugs.McpSessionTenant do
  @moduledoc """
  Resolves the active tenant for each MCP request and injects session context.

  Tenant resolution order:
  1. Existing session state (from SessionStore)
  2. api_key.default_tenant_id
  3. actor.current_tenant_id (if User)
  4. First active membership (if User)

  A key bound to a tenant works in that tenant or not at all: when the
  tenant is disabled, cannot be read, or its user no longer stands in it,
  the request is answered 403. With no tenant the tools that need none would
  still run, for every tenant the user is in. Any other key goes on without
  a tenant.

  Sets the resolved tenant via Ash.PlugHelpers.set_tenant/2 and injects
  session_id into Ash context so tools can update session state.
  """

  @behaviour Plug

  require Logger

  alias Alternera.Accounts.ApiKey
  alias Alternera.Accounts.EffectiveRole
  alias Alternera.Accounts.TenantCache
  alias Alternera.Mcp.SessionStore
  alias Alternera.Proxy.DatabaseHealth

  @impl true
  def init(opts), do: opts

  @impl true
  def call(%Plug.Conn{halted: true} = conn, _opts), do: conn

  def call(conn, _opts) do
    actor = Ash.PlugHelpers.get_actor(conn)

    # Without the database no tool runs (`McpNormalizeInput`), so there is no
    # tenant to settle.
    if is_nil(actor) or DatabaseHealth.offline?() do
      conn
    else
      session_id = get_session_id(conn)
      {tenant_id, api_key} = resolve_tenant(actor, session_id)
      tenant_id = refuse_disabled_tenant(tenant_id)

      if is_nil(tenant_id) and bound?(api_key),
        do: refuse(conn),
        else: go_on(conn, actor, api_key, session_id, tenant_id)
    end
  end

  defp bound?(api_key), do: api_key != nil and api_key.tenant_id != nil

  # Why is logged where the tenant was refused.
  defp refuse(conn) do
    body = %{
      jsonrpc: "2.0",
      id: nil,
      error: %{
        code: -32_600,
        message:
          "This API key belongs to a tenant that is disabled, or that its user is no longer in."
      }
    }

    conn
    |> Plug.Conn.put_resp_content_type("application/json")
    |> Plug.Conn.send_resp(403, Jason.encode!(body))
    |> Plug.Conn.halt()
  end

  defp go_on(conn, actor, api_key, session_id, tenant_id) do
    conn =
      if tenant_id do
        if session_id && reads_session_tenant?(api_key) do
          # A refusal at capacity is logged by the store; this request still
          # runs in the tenant it resolved, only the next one re-resolves.
          # So is one for a session id that is another user's.
          SessionStore.set_tenant(session_id, actor.id, tenant_id)
        end

        conn
        |> Ash.PlugHelpers.set_tenant(tenant_id)
        |> maybe_set_api_key_metadata(actor, api_key)
      else
        conn
      end

    if session_id do
      existing_context = Ash.PlugHelpers.get_context(conn) || %{}
      Ash.PlugHelpers.set_context(conn, Map.merge(existing_context, %{session_id: session_id}))
    else
      conn
    end
  end

  # Cap session IDs to 256 bytes to prevent memory bloat from malicious clients
  @max_session_id_bytes 256

  defp get_session_id(conn) do
    case Plug.Conn.get_req_header(conn, "mcp-session-id") do
      [session_id | _] when byte_size(session_id) <= @max_session_id_bytes -> session_id
      _ -> nil
    end
  end

  defp resolve_tenant(actor, session_id) do
    api_key = ApiKey.from_actor(actor)

    tenant_id =
      cond do
        # Tenant-scoped key: pinned to its tenant, no session switching — but
        # only as far as its user currently stands there (an enabled
        # membership, or the licensed super-admin bypass). A key survives its
        # user being demoted out of the tenant or having their membership
        # disabled; without this check the key still resolved straight to
        # its pinned tenant and every MCP tool policy trusted that tenant
        # context, same gap as `AlterneraWeb.TenantAccess.reach/2` closed
        # for the JSON:API router.
        api_key && !is_nil(api_key.tenant_id) ->
          refuse_unreachable_key_tenant(actor, api_key.tenant_id)

        # Super admin key: session → default_tenant_id → first membership
        reads_session_tenant?(api_key) ->
          (session_id && session_tenant(session_id, actor.id)) ||
            api_key.default_tenant_id ||
            actor_tenant_fallback(actor)

        # Fallback
        true ->
          actor_tenant_fallback(actor)
      end

    {tenant_id, api_key}
  end

  # Only an unpinned super-admin key reads its session's tenant back (and only
  # it may `switch_tenant`), so only it writes one: an entry written for any
  # other key would never be read, yet would hold one of the store's capped
  # slots for its four-hour lifetime.
  defp reads_session_tenant?(api_key) do
    api_key != nil and is_nil(api_key.tenant_id) and api_key.role == :super_admin
  end

  defp refuse_unreachable_key_tenant(actor, tenant_id) do
    if EffectiveRole.at_least?(actor, tenant_id, :log_viewer) do
      tenant_id
    else
      Logger.warning(
        "[McpSessionTenant] Refused tenant-bound key of user #{actor.id}: no enabled " <>
          "membership in tenant #{tenant_id} and no licensed super-admin bypass"
      )

      nil
    end
  end

  # The session's tenant as this user set it: a session id of another
  # user's reads as none (`SessionStore`).
  defp session_tenant(session_id, owner) do
    case SessionStore.get_tenant(session_id, owner) do
      {:ok, tenant_id} -> tenant_id
      {:error, :not_found} -> nil
    end
  end

  # A disabled tenant is not a context anyone works in (same rule as
  # `LiveUserAuth.resolve_tenant_from_params/2`): whatever source resolved
  # it — session, default, membership fallback — the request
  # proceeds with NO tenant context, so tenant-scoped tools fail with their
  # usual missing-tenant error instead of quietly operating on a disabled
  # tenant; a pinned key's is refused outright (`refuse/1`). Fails closed
  # when the tenant cannot be read. Re-enabling over MCP is not possible
  # (update_tenant_basic needs the tenant as context) — use the tenant admin
  # page, `PATCH /api/json/tenants/:id/basic`, or `/api/system/tenants/:id`.
  defp refuse_disabled_tenant(nil), do: nil

  defp refuse_disabled_tenant(tenant_id) do
    case TenantCache.fetch(tenant_id) do
      {:ok, %{disabled: false}} ->
        tenant_id

      {:ok, %{disabled: true}} ->
        Logger.warning("[McpSessionTenant] Refused disabled tenant #{tenant_id} as MCP context")
        nil

      {:error, error} ->
        Logger.error(
          "[McpSessionTenant] Could not check disabled state of tenant #{tenant_id}: " <>
            inspect(error)
        )

        nil
    end
  end

  defp actor_tenant_fallback(actor) do
    if actor.__struct__ == Alternera.Accounts.User do
      # A user parked on a disabled tenant falls through to an enabled
      # membership instead of ending up with no context at all — the MCP
      # equivalent of LiveUserAuth's re-homing on mount.
      #
      # This re-checks what the caller checks again on the way out, which is
      # deliberate: re-homing is only correct for THIS source. A pinned key's
      # tenant or a session tenant that turns out to be disabled must yield no
      # context at all, never a silent switch to some other tenant, so the
      # refusal cannot be hoisted into one shared call. The repeat costs an
      # ETS read — `TenantCache` has the row warm from the check above.
      refuse_disabled_tenant(actor.current_tenant_id) || first_membership_tenant(actor.id)
    end
  end

  defp first_membership_tenant(user_id) do
    import Ash.Query

    # `:enabled_in_enabled_tenants` mirrors LiveUserAuth's default-tenant
    # selection: falling back to a disabled tenant's membership would just be
    # nilled out by refuse_disabled_tenant/1, hiding an enabled one.
    query =
      Alternera.Accounts.UserTenantMembership
      |> for_read(:enabled_in_enabled_tenants, %{user_id: user_id})
      |> limit(1)

    case Ash.read(query, actor: Alternera.SystemActor.new()) do
      {:ok, [membership | _]} -> membership.tenant_id
      _ -> nil
    end
  end

  defp maybe_set_api_key_metadata(conn, _actor, nil), do: conn

  defp maybe_set_api_key_metadata(conn, actor, api_key) do
    updated_actor = %{actor | __metadata__: Map.put(actor.__metadata__ || %{}, :api_key, api_key)}
    Ash.PlugHelpers.set_actor(conn, updated_actor)
  end
end
