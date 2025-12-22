defmodule ReactiveProxyWeb.UserShowLive do
  @moduledoc """
  LiveView for displaying a single user's details and tenant memberships.
  Only accessible to super administrators.
  """

  use ReactiveProxyWeb, :live_view
  import ReactiveProxyWeb.NotificationHelpers
  require Logger
  alias ReactiveProxy.Accounts.User
  require Ash.Query

  on_mount {ReactiveProxyWeb.LiveUserAuth, :live_user_required}

  @impl true
  def mount(%{"id" => user_id} = params, _session, socket) do
    current_user = socket.assigns.current_user

    # Check if user is a super admin
    if current_user.is_super_admin do
      case load_user(user_id) do
        {:ok, user} ->
          # Build current_uri from params to preserve query params
          current_uri = build_user_uri(user_id, params)
          query_string = get_query_string(current_uri)

          socket =
            socket
            |> assign(:page_title, "User: #{user.email}")
            |> assign(:current_scope, :admin)
            |> assign(:current_user, current_user)
            |> assign(:current_uri, current_uri)
            |> assign(:query_string, query_string)
            |> assign(:user, user)
            |> assign(:tenant_memberships, user.tenant_memberships || [])

          {:ok, socket}

        {:error, _} ->
          socket =
            socket
            |> notify_error("User not found")
            |> redirect(to: ~p"/admin")

          {:ok, socket}
      end
    else
      socket =
        socket
        |> notify_error("You must be a super admin to access this page")
        |> redirect(to: ~p"/")

      {:ok, socket}
    end
  end

  @impl true
  def handle_params(_params, _url, socket) do
    {:noreply, socket}
  end

  @impl true
  def handle_event("toggle_super_admin", _params, socket) do
    user = socket.assigns.user
    current_user = socket.assigns.current_user

    # Manual authorization check - only super admins can toggle admin status
    if current_user.is_super_admin and user.id != current_user.id do
      case Ash.update(user, %{is_super_admin: !user.is_super_admin},
             action: :update_admin_status,
             authorize?: false
           ) do
        {:ok, updated_user} ->
          socket =
            socket
            |> assign(:user, updated_user)
            |> notify_success("User admin status updated successfully")

          {:noreply, socket}

        {:error, error} ->
          require Logger
          Logger.error("Failed to update user admin status: #{inspect(error)}")
          {:noreply, notify_error(socket, "Failed to update user admin status")}
      end
    else
      {:noreply, notify_error(socket, "Cannot modify your own admin status")}
    end
  end

  @impl true
  def handle_event("toggle_user_disabled", _params, socket) do
    user = socket.assigns.user
    current_user = socket.assigns.current_user

    # Manual authorization check - only super admins can disable/enable users
    if current_user.is_super_admin and user.id != current_user.id do
      case Ash.update(user, %{disabled: !user.disabled},
             action: :update_admin_status,
             authorize?: false
           ) do
        {:ok, updated_user} ->
          action = if user.disabled, do: "enabled", else: "disabled"

          socket =
            socket
            |> assign(:user, updated_user)
            |> notify_success("User account #{action} successfully")

          {:noreply, socket}

        {:error, error} ->
          require Logger
          Logger.error("Failed to update user disabled status: #{inspect(error)}")
          {:noreply, notify_error(socket, "Failed to update user status")}
      end
    else
      {:noreply, notify_error(socket, "Cannot modify your own account status")}
    end
  end

  @impl true
  def handle_event("delete_user", _params, socket) do
    user = socket.assigns.user
    current_user = socket.assigns.current_user

    # Manual authorization check - only super admins can delete users
    if current_user.is_super_admin and user.id != current_user.id do
      case Ash.destroy(user, authorize?: false) do
        :ok ->
          socket =
            socket
            |> notify_success("User deleted successfully")
            |> redirect(to: ~p"/admin")

          {:noreply, socket}

        {:error, _} ->
          {:noreply, notify_error(socket, "Failed to delete user")}
      end
    else
      {:noreply, notify_error(socket, "Cannot delete your own account")}
    end
  end

  @impl true
  def handle_event("toggle_membership_disabled", %{"membership_id" => membership_id}, socket) do
    current_user = socket.assigns.current_user

    if current_user.is_super_admin do
      membership = Enum.find(socket.assigns.tenant_memberships, &(&1.id == membership_id))
      toggle_membership_status(socket, membership)
    else
      {:noreply, notify_error(socket, "You must be a super admin to perform this action")}
    end
  end

  defp toggle_membership_status(socket, nil) do
    {:noreply, notify_error(socket, "Membership not found")}
  end

  defp toggle_membership_status(socket, membership) do
    case Ash.update(membership, %{disabled: !membership.disabled},
           action: :update,
           authorize?: false
         ) do
      {:ok, _updated} -> reload_user_after_toggle(socket, membership)
      {:error, error} -> handle_toggle_error(socket, error)
    end
  end

  defp reload_user_after_toggle(socket, membership) do
    case load_user(socket.assigns.user.id) do
      {:ok, updated_user} ->
        action = if membership.disabled, do: "enabled", else: "disabled"

        socket =
          socket
          |> assign(:user, updated_user)
          |> assign(:tenant_memberships, updated_user.tenant_memberships || [])
          |> notify_success("Membership #{action} successfully")

        {:noreply, socket}

      {:error, _} ->
        {:noreply, notify_error(socket, "Failed to reload user data")}
    end
  end

  defp handle_toggle_error(socket, error) do
    require Logger
    Logger.error("Failed to toggle membership status: #{inspect(error)}")
    {:noreply, notify_error(socket, "Failed to update membership status")}
  end

  # Private functions

  defp load_user(user_id) do
    query =
      User
      |> Ash.Query.filter(id == ^user_id)
      |> Ash.Query.load(tenant_memberships: [:tenant])

    case Ash.read(query, authorize?: false) do
      {:ok, [user]} -> {:ok, user}
      {:ok, []} -> {:error, :not_found}
      {:error, error} -> {:error, error}
    end
  end

  # Build current URI to preserve query params
  defp build_user_uri(user_id, params) do
    query_params =
      params
      |> Map.drop(["id"])
      |> Enum.filter(fn
        {_key, list} when is_list(list) -> list != []
        {_key, ""} -> false
        {_key, nil} -> false
        {_key, _value} -> true
      end)
      |> Enum.into(%{})

    if map_size(query_params) > 0 do
      "/users/#{user_id}?" <> URI.encode_query(query_params)
    else
      "/users/#{user_id}"
    end
  end

  # Helper function to extract query string from current_uri for use in navigation links
  defp get_query_string(current_uri) when is_binary(current_uri) do
    uri = URI.parse(current_uri)
    if uri.query, do: "?" <> uri.query, else: ""
  end

  defp get_query_string(_), do: ""
end
