defmodule ReactiveProxyWeb.LiveUserAuth do
  @moduledoc """
  Helpers for authenticating users in LiveViews.

  Supports per-tab tenant selection via URL parameter `tenant_id`.
  When a `tenant_id` is present in the URL, that tenant is used for the tab
  instead of the user's default `current_tenant_id` from the database.
  """

  import Phoenix.Component
  use ReactiveProxyWeb, :verified_routes
  require Ash.Query
  require Logger

  alias AshAuthentication.Phoenix.LiveSession
  alias ReactiveProxy.Accounts.UserTenantMembership

  # This is used for nested liveviews to fetch the current user.
  # To use, place the following at the top of that liveview:
  # on_mount {ReactiveProxyWeb.LiveUserAuth, :current_user}
  def on_mount(:current_user, _params, session, socket) do
    {:cont, LiveSession.assign_new_resources(socket, session)}
  end

  def on_mount(:live_user_optional, _params, _session, socket) do
    if socket.assigns[:current_user] do
      {:cont, socket}
    else
      {:cont, assign(socket, :current_user, nil)}
    end
  end

  def on_mount(:live_user_required, params, _session, socket) do
    if socket.assigns[:current_user] do
      user = load_user_with_tenant(socket.assigns.current_user)

      # Check for tenant_id in URL params for per-tab tenant support
      socket =
        case resolve_tenant_from_params(params, user) do
          {:ok, tenant} ->
            # Use URL-specified tenant for this tab
            socket
            |> assign(:current_user, %{
              user
              | current_tenant: tenant,
                current_tenant_id: tenant.id
            })
            |> assign(:current_tenant, tenant)
            |> assign(:current_tenant_id, tenant.id)
            |> assign(:tenant_from_url, true)

          {:error, :no_access} ->
            # User doesn't have access to requested tenant - fall back to default
            Logger.warning(
              "User #{user.id} attempted to access tenant #{params["tenant_id"]} without permission"
            )

            socket
            |> ensure_user_has_tenant(user)
            |> assign(:tenant_from_url, false)

          {:error, :not_found} ->
            # No tenant_id in URL or invalid - use user's default
            socket
            |> ensure_user_has_tenant(user)
            |> assign(:tenant_from_url, false)
        end

      {:cont, socket}
    else
      {:halt, Phoenix.LiveView.redirect(socket, to: ~p"/sign-in")}
    end
  end

  def on_mount(:live_no_user, _params, _session, socket) do
    if socket.assigns[:current_user] do
      {:halt, Phoenix.LiveView.redirect(socket, to: ~p"/")}
    else
      {:cont, assign(socket, :current_user, nil)}
    end
  end

  @doc """
  Resolves tenant from URL params with access validation.

  Returns:
  - `{:ok, tenant}` if tenant_id is valid and user has access
  - `{:error, :no_access}` if tenant exists but user doesn't have access
  - `{:error, :not_found}` if no tenant_id in params or tenant doesn't exist
  """
  def resolve_tenant_from_params(%{"tenant_id" => tenant_id}, user)
      when is_binary(tenant_id) and tenant_id != "" do
    case Ecto.UUID.cast(tenant_id) do
      {:ok, _uuid} ->
        if has_tenant_access?(user, tenant_id) do
          case get_tenant(tenant_id) do
            {:ok, tenant} -> {:ok, tenant}
            _ -> {:error, :not_found}
          end
        else
          {:error, :no_access}
        end

      :error ->
        {:error, :not_found}
    end
  end

  def resolve_tenant_from_params(_params, _user), do: {:error, :not_found}

  @doc """
  Checks if user has access to a specific tenant.
  Super admins have access to all tenants.
  """
  def has_tenant_access?(user, tenant_id) do
    user.is_super_admin ||
      Enum.any?(user.tenant_memberships || [], &(&1.tenant_id == tenant_id))
  end

  defp get_tenant(tenant_id) do
    Ash.get(ReactiveProxy.Accounts.Tenant, tenant_id, actor: ReactiveProxy.SystemActor.new())
  end

  defp load_user_with_tenant(user) do
    # Only load if current_tenant relationship is not already loaded
    case user.current_tenant do
      %Ash.NotLoaded{} ->
        case Ash.load(user, [:current_tenant], actor: ReactiveProxy.SystemActor.new()) do
          {:ok, loaded_user} -> loaded_user
          _ -> user
        end

      _ ->
        user
    end
  end

  defp ensure_user_has_tenant(socket, user) when not is_nil(user.current_tenant_id) do
    socket
    |> assign(:current_user, user)
    |> assign(:current_tenant, user.current_tenant)
  end

  defp ensure_user_has_tenant(socket, user) do
    query =
      UserTenantMembership
      |> Ash.Query.filter(user_id: user.id)
      |> Ash.Query.select([:id, :tenant_id])
      |> Ash.Query.limit(1)

    case Ash.read(query, actor: ReactiveProxy.SystemActor.new()) do
      {:ok, [membership | _]} ->
        set_user_tenant(socket, user, membership.tenant_id)

      _ ->
        socket
    end
  end

  defp set_user_tenant(socket, user, tenant_id) do
    case Ash.update(user, %{current_tenant_id: tenant_id},
           action: :set_current_tenant,
           actor: ReactiveProxy.SystemActor.new()
         ) do
      {:ok, updated_user} ->
        updated_user = load_user_with_tenant(updated_user)

        socket
        |> assign(:current_user, updated_user)
        |> assign(:current_tenant, updated_user.current_tenant)

      _ ->
        socket
    end
  end
end
