defmodule AliveProxyWeb.LiveUserAuth do
  @moduledoc """
  Helpers for authenticating users in LiveViews.
  """

  import Phoenix.Component
  use AliveProxyWeb, :verified_routes
  require Ash.Query

  # This is used for nested liveviews to fetch the current user.
  # To use, place the following at the top of that liveview:
  # on_mount {AliveProxyWeb.LiveUserAuth, :current_user}
  def on_mount(:current_user, _params, session, socket) do
    {:cont, AshAuthentication.Phoenix.LiveSession.assign_new_resources(socket, session)}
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

      socket =
        if user.current_tenant_id do
          socket
        else
          # Set the first available tenant as current if not set
          user_id = user.id

          query =
            AliveProxy.Accounts.UserTenantMembership
            |> Ash.Query.filter(user_id: user_id)

          case Ash.read(query, authorize?: false) do
            {:ok, [membership | _]} ->
              case Ash.update(user, %{current_tenant_id: membership.tenant_id},
                     action: :set_current_tenant,
                     authorize?: false
                   ) do
                {:ok, updated_user} ->
                  assign(socket, :current_user, updated_user)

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
