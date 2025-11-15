defmodule ReactiveProxyWeb.TenantsLive do
  @moduledoc """
  LiveView for managing tenants (organizations).
  Only accessible by super admins.
  """

  use ReactiveProxyWeb, :live_view
  import ReactiveProxyWeb.NotificationHelpers
  require Logger
  alias ReactiveProxy.Accounts.{Tenant, UserTenantMembership}

  on_mount {ReactiveProxyWeb.LiveUserAuth, :live_user_required}

  @impl true
  def mount(params, _session, socket) do
    current_user = socket.assigns.current_user

    # Check if user is a super admin
    if current_user.is_super_admin do
      # Build current_uri from params to preserve query params
      current_uri = build_tenants_uri(params)
      query_string = get_query_string(current_uri)

      socket =
        socket
        |> assign(:page_title, "Tenant Management")
        |> assign(:current_scope, current_user)
        |> assign(:current_uri, current_uri)
        |> assign(:query_string, query_string)
        |> assign(:show_create_modal, false)
        |> assign(:create_form, %{"name" => ""})
        |> assign(:create_error, nil)
        |> load_tenants()

      {:ok, socket}
    else
      socket =
        socket
        |> notify_error("You must be a super admin to access this page")
        |> redirect(to: ~p"/")

      {:ok, socket}
    end
  end

  @impl true
  def handle_event("show_create_modal", _params, socket) do
    socket =
      socket
      |> assign(:show_create_modal, true)
      |> assign(:create_form, %{"name" => ""})
      |> assign(:create_error, nil)

    {:noreply, socket}
  end

  def handle_event("hide_create_modal", _params, socket) do
    socket =
      socket
      |> assign(:show_create_modal, false)
      |> assign(:create_error, nil)

    {:noreply, socket}
  end

  def handle_event("update_create_form", %{"create_form" => form_params}, socket) do
    socket = assign(socket, :create_form, form_params)
    {:noreply, socket}
  end

  def handle_event("create_tenant", %{"create_form" => form_params}, socket) do
    current_user = socket.assigns.current_user

    case Tenant.create(
           %{
             name: form_params["name"]
           },
           actor: current_user
         ) do
      {:ok, tenant} ->
        # Optionally add the super admin as a member of the new tenant
        UserTenantMembership.create(
          %{
            user_id: current_user.id,
            tenant_id: tenant.id,
            role: :tenant_admin
          },
          actor: current_user
        )

        socket =
          socket
          |> assign(:show_create_modal, false)
          |> assign(:create_error, nil)
          |> notify_success("Tenant created successfully")
          |> load_tenants()

        {:noreply, socket}

      {:error, changeset} ->
        error_message = format_changeset_errors(changeset)

        socket =
          socket
          |> assign(:create_error, error_message)

        {:noreply, socket}
    end
  end

  def handle_event("delete_tenant", %{"tenant-id" => tenant_id}, socket) do
    current_user = socket.assigns.current_user

    case find_tenant_by_id(tenant_id) do
      {:ok, tenant} ->
        case Tenant.destroy(tenant, actor: current_user) do
          :ok ->
            socket =
              socket
              |> notify_success("Tenant deleted successfully")
              |> load_tenants()

            {:noreply, socket}

          {:error, _} ->
            socket = notify_error(socket, "Failed to delete tenant")
            {:noreply, socket}
        end

      _ ->
        socket = notify_error(socket, "Tenant not found")
        {:noreply, socket}
    end
  end

  defp load_tenants(socket) do
    current_user = socket.assigns.current_user

    # Load tenants (simplified without counts for now)
    tenants =
      case Ash.read(Tenant, actor: current_user) do
        {:ok, results} ->
          Enum.map(results, fn tenant ->
            %{
              tenant: tenant,
              # Placeholder
              member_count: 0,
              # Placeholder
              proxy_user_count: 0,
              # Placeholder
              exchange_count: 0
            }
          end)

        {:error, _} ->
          []
      end

    assign(socket, :tenants, tenants)
  end

  defp find_tenant_by_id(tenant_id) do
    case Ash.get(Tenant, tenant_id, actor: :system, authorize?: false) do
      {:ok, tenant} -> {:ok, tenant}
      _ -> {:error, :not_found}
    end
  end

  defp format_changeset_errors(%Ash.Changeset{errors: errors}) when errors != [] do
    errors
    |> Enum.map(fn error ->
      case error do
        %{field: field, message: message} -> "#{field}: #{message}"
        %{message: message} -> message
        _ -> "Unknown error"
      end
    end)
    |> Enum.join(", ")
  end

  defp format_changeset_errors(_), do: "Unknown error"

  # Build current URI to preserve query params
  defp build_tenants_uri(params) do
    query_params =
      params
      |> Enum.filter(fn
        {_key, list} when is_list(list) -> length(list) > 0
        {_key, ""} -> false
        {_key, nil} -> false
        {_key, _value} -> true
      end)
      |> Enum.into(%{})

    if map_size(query_params) > 0 do
      "/tenants?" <> URI.encode_query(query_params)
    else
      "/tenants"
    end
  end

  # Helper function to extract query string from current_uri for use in navigation links
  defp get_query_string(current_uri) when is_binary(current_uri) do
    uri = URI.parse(current_uri)
    if uri.query, do: "?" <> uri.query, else: ""
  end

  defp get_query_string(_), do: ""
end
