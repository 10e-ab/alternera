defmodule ReactiveProxyWeb.LiveUserAuth do
  @moduledoc """
  Helpers for authenticating users in LiveViews.
  """

  import Phoenix.Component
  use ReactiveProxyWeb, :verified_routes
  require Ash.Query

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

  def on_mount(:live_user_required, _params, _session, socket) do
    if socket.assigns[:current_user] do
      user = load_user_with_tenant(socket.assigns.current_user)
      socket = ensure_user_has_tenant(socket, user)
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
