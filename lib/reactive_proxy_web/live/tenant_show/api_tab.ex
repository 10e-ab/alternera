defmodule ReactiveProxyWeb.TenantShow.ApiTab do
  @moduledoc """
  LiveComponent for managing API keys in tenant settings.
  """

  use ReactiveProxyWeb, :live_component
  require Logger
  require Ash.Query

  alias ReactiveProxy.Accounts.ApiKey

  @per_page 10

  @impl true
  def mount(socket) do
    socket =
      socket
      |> assign(:all_api_keys, [])
      |> assign(:api_keys, [])
      |> assign(:api_keys_page, 1)
      |> assign(:api_keys_total_pages, 1)
      |> assign(:api_keys_total_count, 0)
      |> assign(:show_add_api_key_modal, false)
      |> assign(:add_api_key_form, %{"name" => "", "expires_in_days" => "30"})
      |> assign(:add_api_key_error, nil)
      |> assign(:api_key_credentials, nil)

    {:ok, socket}
  end

  @impl true
  def update(%{tenant: tenant, current_user: current_user} = assigns, socket) do
    socket =
      socket
      |> assign(:tenant, tenant)
      |> assign(:current_user, current_user)
      |> assign(:timezone, assigns[:timezone] || "UTC")

    # Load API keys if not already loaded or if tenant changed
    socket =
      if socket.assigns[:all_api_keys] == [] ||
           Map.get(socket.assigns, :tenant_id) != tenant.id do
        socket
        |> assign(:tenant_id, tenant.id)
        |> load_api_keys()
      else
        socket
      end

    {:ok, socket}
  end

  @impl true
  def handle_event("show_add_api_key_modal", _params, socket) do
    socket =
      socket
      |> assign(:show_add_api_key_modal, true)
      |> assign(:add_api_key_form, %{"name" => "", "expires_in_days" => "30"})
      |> assign(:add_api_key_error, nil)
      |> assign(:api_key_credentials, nil)

    {:noreply, socket}
  end

  def handle_event("hide_add_api_key_modal", _params, socket) do
    socket =
      socket
      |> assign(:show_add_api_key_modal, false)
      |> assign(:add_api_key_error, nil)
      |> assign(:api_key_credentials, nil)

    {:noreply, socket}
  end

  def handle_event("add_api_key", params, socket) do
    tenant = socket.assigns.tenant
    current_user = socket.assigns.current_user

    form_params = params["add_api_key_form"] || params
    expires_in_days = String.to_integer(form_params["expires_in_days"] || "30")
    expires_at = DateTime.add(DateTime.utc_now(), expires_in_days, :day)

    case ApiKey.create(
           %{
             tenant_id: tenant.id,
             name: form_params["name"],
             expires_at: expires_at,
             user_id: current_user.id
           },
           actor: current_user,
           tenant: tenant.id
         ) do
      {:ok, api_key} ->
        # The plaintext API key is in metadata from AshAuthentication.Strategy.ApiKey.GenerateApiKey
        api_key_string = api_key.__metadata__[:plaintext_api_key]

        socket =
          socket
          |> assign(:api_key_credentials, api_key_string)
          |> assign(:add_api_key_error, nil)
          # Keep modal open to show credentials
          |> assign(:show_add_api_key_modal, true)
          |> load_api_keys()

        {:noreply, socket}

      {:error, error} ->
        Logger.error("Failed to create API key: #{inspect(error)}")
        socket = assign(socket, :add_api_key_error, format_changeset_errors(error))
        {:noreply, socket}
    end
  end

  def handle_event("api_keys_page", %{"page" => page}, socket) do
    page = page |> String.to_integer() |> max(1) |> min(socket.assigns.api_keys_total_pages)
    {:noreply, paginate_api_keys(socket, page)}
  end

  def handle_event("delete_api_key", %{"api-key-id" => api_key_id}, socket) do
    api_key = Enum.find(socket.assigns.all_api_keys, &(&1.id == api_key_id))
    current_user = socket.assigns.current_user
    tenant = socket.assigns.tenant

    if api_key do
      case ApiKey.destroy(api_key, actor: current_user, tenant: tenant.id) do
        :ok ->
          socket = load_api_keys(socket)
          notify_parent({:success, "API key deleted successfully"})
          {:noreply, socket}

        {:error, error} ->
          notify_parent({:error, "Failed to delete API key: #{inspect(error)}"})
          {:noreply, socket}
      end
    else
      {:noreply, socket}
    end
  end

  # Private helpers

  defp notify_parent(msg) do
    send(self(), {:api_tab_notify, msg})
  end

  defp load_api_keys(socket) do
    tenant = socket.assigns.tenant
    current_user = socket.assigns.current_user

    query =
      ApiKey
      |> Ash.Query.filter(tenant_id == ^tenant.id)
      |> Ash.Query.load([:user])
      |> Ash.Query.sort(inserted_at: :desc)

    api_keys =
      case Ash.read(query, actor: current_user, tenant: tenant.id) do
        {:ok, results} ->
          results

        {:error, error} ->
          Logger.error("Error loading API keys: #{inspect(error)}")
          []
      end

    socket
    |> assign(:all_api_keys, api_keys)
    |> paginate_api_keys(socket.assigns.api_keys_page)
  end

  defp paginate_api_keys(socket, page) do
    all = socket.assigns.all_api_keys
    total = length(all)
    total_pages = if total > 0, do: ceil(total / @per_page), else: 1
    page = min(page, total_pages)
    page_items = all |> Enum.drop((page - 1) * @per_page) |> Enum.take(@per_page)

    socket
    |> assign(:api_keys, page_items)
    |> assign(:api_keys_page, page)
    |> assign(:api_keys_total_pages, total_pages)
    |> assign(:api_keys_total_count, total)
  end

  defp format_changeset_errors(%Ash.Changeset{errors: errors}) when errors != [] do
    Enum.map_join(errors, ", ", fn error ->
      case error do
        %{field: field, message: message} -> "#{field}: #{message}"
        %{message: message} -> message
        _ -> "Unknown error"
      end
    end)
  end

  defp format_changeset_errors(_), do: "Unknown error"
end
