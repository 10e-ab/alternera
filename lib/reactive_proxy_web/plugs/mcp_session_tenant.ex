defmodule ReactiveProxyWeb.Plugs.McpSessionTenant do
  @moduledoc """
  Resolves the active tenant for each MCP request and injects session context.

  Tenant resolution order:
  1. Existing session state (from SessionStore)
  2. api_key.default_tenant_id
  3. actor.current_tenant_id (if User)
  4. First active membership (if User)

  Sets the resolved tenant via Ash.PlugHelpers.set_tenant/2 and injects
  session_id into Ash context so tools can update session state.
  """

  @behaviour Plug

  require Logger

  alias ReactiveProxy.Mcp.SessionStore

  @impl true
  def init(opts), do: opts

  @impl true
  def call(%Plug.Conn{halted: true} = conn, _opts), do: conn

  def call(conn, _opts) do
    actor = Ash.PlugHelpers.get_actor(conn)

    if is_nil(actor) do
      conn
    else
      session_id = get_session_id(conn)
      {tenant_id, api_key} = resolve_tenant(actor, session_id)

      conn =
        if tenant_id do
          if session_id do
            SessionStore.set_tenant(session_id, tenant_id)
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
    api_key = get_in(actor, [Access.key(:__metadata__, %{}), :api_key])

    tenant_id =
      cond do
        # Tenant-scoped key: pinned to its tenant, no session switching
        api_key && !is_nil(api_key.tenant_id) ->
          api_key.tenant_id

        # Super admin key: session → default_tenant_id → first membership
        api_key && api_key.role == :super_admin ->
          (session_id && session_tenant(session_id)) ||
            api_key.default_tenant_id ||
            actor_tenant_fallback(actor)

        # Fallback
        true ->
          actor_tenant_fallback(actor)
      end

    {tenant_id, api_key}
  end

  defp session_tenant(session_id) do
    case SessionStore.get_tenant(session_id) do
      {:ok, tenant_id} -> tenant_id
      {:error, :not_found} -> nil
    end
  end

  defp actor_tenant_fallback(actor) do
    if actor.__struct__ == ReactiveProxy.Accounts.User do
      actor.current_tenant_id || first_membership_tenant(actor.id)
    end
  end

  defp first_membership_tenant(user_id) do
    import Ash.Query

    query =
      ReactiveProxy.Accounts.UserTenantMembership
      |> filter(user_id == ^user_id and not disabled)
      |> limit(1)

    case Ash.read(query, actor: ReactiveProxy.SystemActor.new()) do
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
