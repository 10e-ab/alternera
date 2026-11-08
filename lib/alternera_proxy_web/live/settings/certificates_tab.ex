defmodule AlterneraProxyWeb.Settings.CertificatesTab do
  @moduledoc """
  The Settings page's "Certificates to install" tab (id `certificates`).
  Displays the current tenant's active CA and its per-tenant certificates for
  download, along with collapsible guides for certificate installation and proxy
  configuration. There is no installation-wide app/system CA anymore (H5) — the
  install guide is personalized to the tenant's active CA.
  """
  use AlterneraProxyWeb, :live_component
  require Logger

  # `format_date/1` is the certificate tabs' shared date rendering; this tab
  # had its own byte-identical copy, which is what that module exists to stop.
  import AlterneraProxyWeb.Live.TenantShow.CertificateTabHelpers, only: [format_date: 1]

  alias AlterneraProxy.SSL.{CertificateManager, TenantCertificate}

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
  def handle_event("select_proxy_tool", %{"tab" => tool}, socket) do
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

      tenant_certificates =
        if current_tenant do
          load_tenant_certificates(current_tenant.id, current_user)
        else
          []
        end

      # The tenant's active CA drives the install guide (identity + download).
      active_ca = Enum.find(tenant_certificates, & &1.active)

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
      |> assign(:active_ca, active_ca)
      |> assign(:ca_filename, ca_download_filename(active_ca))
      |> assign(:ca_filename_crt, Path.rootname(ca_download_filename(active_ca)) <> ".crt")
      |> assign(:ca_display_name, ca_display_name(active_ca))
      |> assign(:cert_domain_counts, cert_domain_counts)
      |> assign(:bundles?, bundles?(current_tenant, cert_domain_counts))
    end
  end

  # Filename the tenant-CA download saves as — mirrors CertificateController's
  # `#{sanitize_filename(cert.name)}-CA.pem` so the install guide references the
  # exact file the user downloads. Falls back to a generic name when there is no
  # active CA (the guide still renders, just without a tenant-specific filename).
  defp ca_download_filename(nil), do: "tenant-ca.pem"

  defp ca_download_filename(active_ca) do
    sanitized =
      active_ca.name
      |> String.replace(~r/[^a-zA-Z0-9-_.]/, "-")
      |> String.slice(0..50)

    "#{sanitized}-CA.pem"
  end

  # The name the install guide tells the user to look for in a keystore.
  defp ca_display_name(nil), do: "the tenant CA"
  defp ca_display_name(active_ca), do: active_ca.name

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

  # Whether the page offers a bundle download: a CA that has signed domain
  # certificates (its Bundle button), or the recorded hosts' bundle. The
  # notes about bundles show only then.
  defp bundles?(tenant, cert_domain_counts) do
    Enum.any?(cert_domain_counts, fn {_id, count} -> count > 0 end) or
      (tenant != nil and tenant.recording_mode == :record_selected and
         tenant.recorded_hosts != [])
  end
end
