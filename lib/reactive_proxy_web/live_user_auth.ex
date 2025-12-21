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
      # Ensure user has a current tenant set
      user = socket.assigns.current_user

      # Load the current_tenant relationship
      user =
        case Ash.load(user, [:current_tenant], authorize?: false) do
          {:ok, loaded_user} -> loaded_user
          _ -> user
        end

      socket =
        if user.current_tenant_id do
          socket
          |> assign(:current_user, user)
          |> assign(:current_tenant, user.current_tenant)
        else
          # Set the first available tenant as current if not set
          user_id = user.id

          query =
            UserTenantMembership
            |> Ash.Query.filter(user_id: user_id)

          case Ash.read(query, authorize?: false) do
            {:ok, [membership | _]} ->
              case Ash.update(user, %{current_tenant_id: membership.tenant_id},
                     action: :set_current_tenant,
                     authorize?: false
                   ) do
                {:ok, updated_user} ->
                  # Load the current_tenant relationship for the updated user
                  updated_user =
                    case Ash.load(updated_user, [:current_tenant], authorize?: false) do
                      {:ok, loaded_user} -> loaded_user
                      _ -> updated_user
                    end

                  socket
                  |> assign(:current_user, updated_user)
                  |> assign(:current_tenant, updated_user.current_tenant)

                _ ->
                  socket
              end

            _ ->
              # User has no tenants, they need to be added to one
              socket
          end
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
end
