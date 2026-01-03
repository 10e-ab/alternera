defmodule ReactiveProxyWeb.Settings.CertificatesTab do
  @moduledoc """
  SSL Certificates tab for Settings.
  Displays application CA and tenant-specific certificates for download.
  Read-only - no event handlers.
  """
  use ReactiveProxyWeb, :live_component
  require Logger
  alias ReactiveProxy.SSL.{CertificateBundleBuilder, TenantCertificate}

  @impl true
  def mount(socket) do
    {:ok, assign(socket, :initialized, false)}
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

      {tenant_certificates, app_ca_info, domain_certificates} =
        if current_tenant do
          {
            load_tenant_certificates(current_tenant.id, current_user),
            load_app_ca_info(),
            CertificateBundleBuilder.list_domain_certificates(current_tenant.id)
          }
        else
          {[], nil, []}
        end

      socket
      |> assign(:initialized, true)
      |> assign(:tenant_certificates, tenant_certificates)
      |> assign(:app_ca_info, app_ca_info)
      |> assign(:domain_certificates, domain_certificates)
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
