defmodule ReactiveProxyWeb.Settings.CertificatesTab do
  @moduledoc """
  SSL Certificates tab for Settings.
  Displays application CA and tenant-specific certificates for download,
  along with collapsible guides for certificate installation and proxy configuration.
  """
  use ReactiveProxyWeb, :live_component
  require Logger
  alias ReactiveProxy.SSL.{CertificateBundleBuilder, CertificateManager, TenantCertificate}

  @impl true
  def mount(socket) do
    socket =
      socket
      |> assign(:initialized, false)
      |> assign(:show_install_guide, false)
      |> assign(:install_tab, "macos")
      |> assign(:show_proxy_guide, false)
      |> assign(:proxy_tool, "postman")

    {:ok, socket}
  end

  @impl true
  def handle_event("toggle_install_guide", _params, socket) do
    {:noreply, assign(socket, :show_install_guide, !socket.assigns.show_install_guide)}
  end

  @impl true
  def handle_event("select_install_tab", %{"tab" => tab}, socket) do
    {:noreply, assign(socket, :install_tab, tab)}
  end

  @impl true
  def handle_event("toggle_proxy_guide", _params, socket) do
    {:noreply, assign(socket, :show_proxy_guide, !socket.assigns.show_proxy_guide)}
  end

  @impl true
  def handle_event("select_proxy_tool", %{"tool" => tool}, socket) do
    {:noreply, assign(socket, :proxy_tool, tool)}
  end

  @impl true
  def update(assigns, socket) do
    socket =
      socket
      |> assign(:current_tenant, assigns.current_tenant)
      |> assign(:current_user, assigns.current_user)
      |> maybe_initialize(assigns)

    {:ok, socket}
  end

  defp maybe_initialize(socket, _assigns) do
    if socket.assigns.initialized do
      socket
    else
      current_tenant = socket.assigns.current_tenant
      current_user = socket.assigns.current_user

      {tenant_certificates, app_ca_info} =
        if current_tenant do
          {
            load_tenant_certificates(current_tenant.id, current_user),
            load_app_ca_info()
          }
        else
          {[], nil}
        end

      # Count domain certs for the app CA
      app_ca_domain_count = length(CertificateBundleBuilder.list_app_domain_certificates())

      # Build a map of cert_id -> domain cert count for each tenant certificate
      cert_domain_counts =
        if current_tenant do
          Map.new(tenant_certificates, fn cert ->
            domains =
              CertificateManager.list_generated_domain_certificates(current_tenant.id, cert.id)

            {cert.id, length(domains)}
          end)
        else
          %{}
        end

      socket
      |> assign(:initialized, true)
      |> assign(:tenant_certificates, tenant_certificates)
      |> assign(:app_ca_info, app_ca_info)
      |> assign(:app_ca_domain_count, app_ca_domain_count)
      |> assign(:cert_domain_counts, cert_domain_counts)
    end
  end

  # Private helpers

  defp load_tenant_certificates(tenant_id, current_user) do
    query = TenantCertificate

    case Ash.read(query, actor: current_user, tenant: tenant_id) do
      {:ok, certs} ->
        certs

      {:error, reason} ->
        Logger.error("Failed to load tenant certificates: #{inspect(reason)}")
        []
    end
  end

  defp load_app_ca_info do
    case CertificateBundleBuilder.get_app_ca_info() do
      {:ok, info} ->
        info

      {:error, reason} ->
        Logger.error("Failed to load app CA info: #{inspect(reason)}")
        nil
    end
  end
end
