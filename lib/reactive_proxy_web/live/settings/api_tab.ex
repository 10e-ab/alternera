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
      |> assign(:api_key_name, "")
      |> assign(:regenerate_api_key_id, nil)
      |> assign(:regenerate_expires_days, "30")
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
  def handle_event("close_new_api_key", _params, socket) do
    {:noreply, assign(socket, :new_api_key, nil)}
  end

  def handle_event("show_regenerate_modal", %{"id" => key_id}, socket) do
    {:noreply,
     socket |> assign(:regenerate_api_key_id, key_id) |> assign(:regenerate_expires_days, "30")}
  end

  def handle_event("cancel_regenerate", _params, socket) do
    {:noreply, assign(socket, :regenerate_api_key_id, nil)}
  end

  def handle_event("confirm_regenerate", %{"expires_in_days" => days_str}, socket) do
    key_id = socket.assigns.regenerate_api_key_id
    current_user = socket.assigns.current_user
    current_tenant = socket.assigns.current_tenant

    case Enum.find(socket.assigns.api_keys, &(&1.id == key_id)) do
      nil ->
        {:noreply, assign(socket, :regenerate_api_key_id, nil)}

      old_key ->
        expires_at =
          DateTime.utc_now()
          |> DateTime.add(String.to_integer(days_str), :day)
          |> DateTime.truncate(:second)

        # Disable old key first so there's no window with two active keys
        case Ash.update(old_key, %{disabled: true}, actor: current_user) do
          {:ok, _disabled_key} ->
            case Ash.create(
                   ReactiveProxy.Accounts.ApiKey,
                   %{
                     tenant_id: current_tenant.id,
                     name: old_key.name,
                     expires_at: expires_at,
                     role: old_key.role,
                     default_tenant_id: old_key.default_tenant_id
                   },
                   actor: current_user
                 ) do
              {:ok, new_key} ->
                generated_key = new_key.__metadata__[:plaintext_api_key]

                case Ash.destroy(old_key, actor: current_user) do
                  :ok ->
                    :ok

                  {:error, e} ->
                    Logger.error("Failed to destroy old key during regeneration: #{inspect(e)}")
                end

                api_keys = load_user_api_keys(current_user.id, current_user)

                {:noreply,
                 socket
                 |> assign(:api_keys, api_keys)
                 |> assign(:new_api_key, generated_key)
                 |> assign(:regenerate_api_key_id, nil)
                 |> notify_success("API key regenerated")}

              {:error, error} ->
                Logger.error("Failed to regenerate API key: #{inspect(error)}")

                # Roll back — re-enable the old key since creation failed
                case Ash.update(old_key, %{disabled: false}, actor: current_user) do
                  {:ok, _} ->
                    :ok

                  {:error, e} ->
                    Logger.error(
                      "Failed to re-enable old key after failed regeneration: #{inspect(e)}"
                    )
                end

                {:noreply,
                 socket
                 |> assign(:regenerate_api_key_id, nil)
                 |> notify_error("Failed to regenerate API key")}
            end

          {:error, error} ->
            Logger.error("Failed to disable old key before regeneration: #{inspect(error)}")

            {:noreply,
             socket
             |> assign(:regenerate_api_key_id, nil)
             |> notify_error("Failed to regenerate API key")}
        end
    end
  end

  def handle_event("revoke_api_key", %{"id" => key_id}, socket) do
    current_user = socket.assigns.current_user

    case Enum.find(socket.assigns.api_keys, &(&1.id == key_id)) do
      nil ->
        {:noreply, socket}

      api_key ->
        case Ash.update(api_key, %{disabled: true}, actor: current_user) do
          {:ok, updated_key} ->
            api_keys =
              Enum.map(socket.assigns.api_keys, fn k ->
                if k.id == updated_key.id, do: updated_key, else: k
              end)

            {:noreply, socket |> assign(:api_keys, api_keys) |> notify_success("API key revoked")}

          {:error, error} ->
            Logger.error("Failed to revoke API key #{key_id}: #{inspect(error)}")
            {:noreply, notify_error(socket, "Failed to revoke API key")}
        end
    end
  end

  # Private helpers

  defp load_user_api_keys(user_id, current_user) do
    query =
      ReactiveProxy.Accounts.ApiKey
      |> Ash.Query.filter(user_id: user_id, tenant_id: current_user.current_tenant_id)
      |> Ash.Query.load([:valid, :default_tenant])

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
