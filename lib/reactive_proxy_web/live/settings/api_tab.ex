defmodule ReactiveProxyWeb.Settings.ApiTab do
  @moduledoc """
  API & Integration settings tab for Settings.
  Handles API key creation, deletion, and display.
  """
  use ReactiveProxyWeb, :live_component
  require Logger
  require Ash.Query
  import ReactiveProxyWeb.NotificationHelpers

  @impl true
  def mount(socket) do
    {:ok, assign(socket, :initialized, false)}
  end

  @impl true
  def update(assigns, socket) do
    socket =
      socket
      |> assign(:current_user, assigns.current_user)
      |> assign(:current_tenant, assigns.current_tenant)
      |> maybe_initialize(assigns)

    {:ok, socket}
  end

  defp maybe_initialize(socket, _assigns) do
    if socket.assigns.initialized do
      socket
    else
      current_user = socket.assigns.current_user
      current_tenant = socket.assigns.current_tenant

      api_keys =
        if current_tenant,
          do: load_user_api_keys(current_user.id, current_user),
          else: []

      socket
      |> assign(:initialized, true)
      |> assign(:api_keys, api_keys)
      |> assign(:new_api_key, nil)
      |> assign(:show_api_keys, false)
      |> assign(:api_key_name, "")
    end
  end

  @impl true
  def handle_event("create_api_key", %{"name" => name}, socket) do
    current_user = socket.assigns.current_user
    current_tenant = socket.assigns.current_tenant

    expires_at =
      DateTime.utc_now()
      |> DateTime.add(365, :day)
      |> DateTime.truncate(:second)

    case Ash.create(
           ReactiveProxy.Accounts.ApiKey,
           %{
             user_id: current_user.id,
             tenant_id: current_tenant.id,
             name: name,
             expires_at: expires_at
           },
           actor: current_user
         ) do
      {:ok, api_key} ->
        # Get the generated key from metadata - same as tenant_show_live.ex
        generated_key = api_key.__metadata__[:plaintext_api_key]

        {:noreply,
         socket
         |> assign(:api_keys, [api_key | socket.assigns.api_keys])
         |> assign(:new_api_key, generated_key)
         |> assign(:api_key_name, "")
         |> notify_success("API key created successfully")}

      {:error, error} ->
        Logger.error("Failed to create API key: #{inspect(error)}")
        {:noreply, notify_error(socket, "Failed to create API key")}
    end
  end

  @impl true
  def handle_event("delete_api_key", %{"id" => key_id}, socket) do
    case find_and_delete_api_key(key_id, socket.assigns.api_keys, socket.assigns.current_user) do
      {:ok, deleted_key} ->
        {:noreply,
         socket
         |> assign(:api_keys, Enum.reject(socket.assigns.api_keys, &(&1.id == deleted_key.id)))
         |> notify_success("API key deleted successfully")}

      {:error, error} ->
        Logger.error("Failed to delete API key #{key_id}: #{inspect(error)}")
        {:noreply, notify_error(socket, "Failed to delete API key")}
    end
  end

  @impl true
  def handle_event("update_api_key_name", %{"value" => name}, socket) do
    {:noreply, assign(socket, :api_key_name, name)}
  end

  @impl true
  def handle_event("toggle_api_keys", _params, socket) do
    {:noreply, assign(socket, :show_api_keys, !socket.assigns.show_api_keys)}
  end

  @impl true
  def handle_event("close_new_api_key", _params, socket) do
    {:noreply, assign(socket, :new_api_key, nil)}
  end

  # Private helpers

  defp load_user_api_keys(user_id, current_user) do
    query =
      ReactiveProxy.Accounts.ApiKey
      |> Ash.Query.filter(user_id: user_id, tenant_id: current_user.current_tenant_id)
      |> Ash.Query.load([:valid])

    case Ash.read(query, actor: current_user) do
      {:ok, keys} ->
        keys

      {:error, error} ->
        Logger.warning("Failed to load API keys for user #{user_id}: #{inspect(error)}")
        []
    end
  end

  defp find_and_delete_api_key(key_id, api_keys, current_user) do
    case Enum.find(api_keys, &(&1.id == key_id)) do
      nil ->
        {:error, :not_found}

      api_key ->
        case Ash.destroy(api_key, actor: current_user) do
          :ok -> {:ok, api_key}
          error -> error
        end
    end
  end
end
