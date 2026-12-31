defmodule AlterneraWeb.TenantShow.SslVerificationTab do
  @moduledoc """
  LiveComponent for managing SSL verification settings in tenant page.
  Handles verification mode, trusted roots, hostname skip list, and CA
  certificates. The trusted roots are the tenant's own narrowing of the
  installation's list (`AlterneraWeb.TenantShow.TrustedRootsSection`),
  or, for a super admin who cannot open the Admin Panel, the installation's
  list itself (`AlterneraWeb.Admin.TrustedRootsTab`).
  """

  use AlterneraWeb, :live_component

  import AlterneraWeb.Components.SettingRow, only: [applies_at_once: 1]
  require Logger
  require Ash.Query

  alias Alternera.Accounts.Tenant
  alias Alternera.Settings
  alias Alternera.SSL.{CertificateExtractor, UpstreamCaCertificate}
  alias AlterneraWeb.Live.Shared.Pagination
  alias AlterneraWeb.Live.Shared.ViewerModalParam
  alias AlterneraWeb.PipelineWriteAccess
  alias AlterneraWeb.TenantAdminAccess

  # A `"a\nb"` string literal in a HEEx attribute is rewritten to a plain
  # attribute by the formatter, which renders the backslash-n verbatim, so
  # multi-line placeholders are built here.
  defp lines_placeholder(lines), do: Enum.join(lines, "\n")

  @impl true
  def mount(socket) do
    socket =
      socket
      |> assign(:all_ca_certificates, [])
      |> assign(:ca_certificates, [])
      |> assign(:ca_certificates_page, 1)
      |> assign(:ca_certificates_total_pages, 1)
      |> assign(:ca_certificates_total_count, 0)
      |> assign(:selected_ca_cert, nil)
      # Its URL parameter, `ca_certificate` (spec 066).
      |> ViewerModalParam.init()
      |> assign(:show_extracted_cert_review, false)
      |> assign(:extracted_cert_info, nil)

    {:ok, socket}
  end

  @impl true
  def update(%{id: id, tenant: tenant, current_user: current_user} = assigns, socket) do
    socket =
      socket
      |> assign(:id, id)
      |> assign(:tenant, tenant)
      |> assign(:current_user, current_user)
      |> assign(:timezone, assigns[:timezone] || "UTC")
      # The page's own answer to "tenant admin or licensed super admin",
      # read once at its mount. Here it decides whether Extract from Host is
      # rendered; the event asks again.
      |> assign(:can_manage_tenant_data, assigns[:can_manage_tenant_data] || false)
      |> assign(:show_extract_form, assigns[:show_extract_form] || false)
      # The installation's trusted roots are managed here by a super admin
      # who cannot open the Admin Panel (no `super_admin_bypass`).
      |> assign(
        :installation_trust_here?,
        current_user.is_super_admin == true and
          not Alternera.Licensing.feature_enabled?(:super_admin_bypass)
      )
      |> assign(:extract_form_data, assigns[:extract_form_data] || %{})

    # Load CA certificates if not already loaded or if tenant changed
    socket =
      if socket.assigns[:all_ca_certificates] == [] ||
           Map.get(socket.assigns, :tenant_id) != tenant.id do
        socket
        |> assign(:tenant_id, tenant.id)
        |> load_ca_certificates()
      else
        socket
      end

    {:ok, sync_viewer_params(socket, assigns)}
  end

  # Only when the page passed its parameters: an update without them says
  # nothing about the modal.
  defp sync_viewer_params(socket, %{viewer_params: params}),
    do:
      ViewerModalParam.sync(
        socket,
        "ca_certificate",
        params["ca_certificate"],
        &apply_ca_certificate_param/2
      )

  defp sync_viewer_params(socket, _assigns), do: socket

  # The CA-certificate-details modal from the URL (spec 066): the tenant's own
  # CA certificates are loaded above, so an id that is not among them names
  # none of this tenant's and opens nothing.
  defp apply_ca_certificate_param(socket, nil), do: assign(socket, :selected_ca_cert, nil)

  defp apply_ca_certificate_param(socket, id) do
    case Enum.find(socket.assigns.all_ca_certificates, &(to_string(&1.id) == id)) do
      nil ->
        socket
        |> assign(:selected_ca_cert, nil)
        |> ViewerModalParam.refused(
          "ca_certificate",
          id,
          "no such CA certificate in this tenant"
        )

      cert ->
        assign(socket, :selected_ca_cert, cert)
    end
  end

  @impl true
  def handle_event("update_verification_mode", %{"mode" => mode}, socket) do
    tenant = socket.assigns.tenant
    current_user = socket.assigns.current_user

    update_params = %{
      ssl_verification_mode: String.to_existing_atom(mode)
    }

    case Tenant.update(tenant, update_params, actor: current_user) do
      {:ok, updated_tenant} ->
        Settings.update_tenant_settings(tenant.id, updated_tenant)
        notify_parent({:tenant_updated, updated_tenant})
        notify_parent({:success, "SSL verification mode updated successfully"})
        {:noreply, socket}

      {:error, error} ->
        Logger.error("Failed to update SSL verification mode: #{inspect(error)}")
        notify_parent({:error, "Failed to update verification mode"})
        {:noreply, socket}
    end
  end

  def handle_event("update_hostname_skip_list", %{"hostnames" => hostnames}, socket) do
    tenant = socket.assigns.tenant
    current_user = socket.assigns.current_user

    hostname_list =
      hostnames
      |> String.split("\n")
      |> Enum.map(&String.trim/1)
      |> Enum.reject(&(&1 == ""))

    case Tenant.update(tenant, %{ssl_skip_verification_hostnames: hostname_list},
           actor: current_user
         ) do
      {:ok, updated_tenant} ->
        Settings.update_tenant_settings(tenant.id, updated_tenant)
        notify_parent({:tenant_updated, updated_tenant})
        notify_parent({:success, "Hostname skip list updated successfully"})
        {:noreply, socket}

      {:error, error} ->
        Logger.error("Failed to update hostname skip list: #{inspect(error)}")
        notify_parent({:error, "Failed to update hostname skip list"})
        {:noreply, socket}
    end
  end

  def handle_event("upload_ca_certificate", %{"ca_certificate" => params}, socket) do
    tenant = socket.assigns.tenant
    current_user = socket.assigns.current_user

    case upload_ca_certificate(params, tenant.id, current_user) do
      {:ok, _cert} ->
        socket = load_ca_certificates(socket)
        notify_parent({:success, "CA certificate uploaded successfully"})
        {:noreply, socket}

      {:error, reason} ->
        Logger.error("Failed to upload CA certificate: #{inspect(reason)}")
        notify_parent({:error, "Failed to upload CA certificate: #{reason}"})
        {:noreply, socket}
    end
  end

  # Extracting opens a connection from the proxy host to a host and port the
  # user names, and its result is only of use to someone who may save an
  # upstream CA certificate, so it needs the role that save needs: tenant
  # admin (`UpstreamCaCertificate`'s policy), not the developer role that
  # writes pipelines. The role is read again rather than taken from the
  # assigns: leaving the form out stops nobody from pushing its event, and a
  # role can change while the page is open. Nothing is dialled before it is
  # granted. A membership that could not be read refuses too, in other
  # words (`TenantAdminAccess.check/2`).
  def handle_event("extract_certificate_from_host", %{"extract" => params}, socket) do
    %{current_user: user, tenant: tenant} = socket.assigns

    case TenantAdminAccess.check(user, tenant.id) do
      :granted ->
        extract_certificate_from_host(socket, params)

      access ->
        Logger.warning(
          "SslVerificationTab extract_certificate_from_host refused for user " <>
            "#{inspect(user && user.id)} in tenant #{inspect(tenant.id)}: " <>
            TenantAdminAccess.reason(access)
        )

        notify_parent(
          {:error,
           PipelineWriteAccess.refusal_message(access, "extract a certificate from a host")}
        )

        {:noreply, socket}
    end
  end

  def handle_event(
        "save_extracted_certificate",
        %{"name" => name, "description" => description},
        socket
      ) do
    tenant = socket.assigns.tenant
    extracted_cert = socket.assigns.extracted_cert_info

    current_user = socket.assigns.current_user

    if extracted_cert && extracted_cert.pem do
      case save_extracted_certificate(name, description, extracted_cert, tenant.id, current_user) do
        {:ok, _cert} ->
          socket =
            socket
            |> assign(:show_extracted_cert_review, false)
            |> assign(:extracted_cert_info, nil)
            |> load_ca_certificates()

          notify_parent({:success, "CA certificate saved successfully"})
          {:noreply, socket}

        {:error, error} ->
          Logger.error("Failed to save extracted certificate: #{inspect(error)}")
          notify_parent({:error, "Failed to save CA certificate"})
          {:noreply, socket}
      end
    else
      notify_parent({:error, "No extracted certificate to save"})
      {:noreply, socket}
    end
  end

  def handle_event("cancel_extracted_certificate", _params, socket) do
    socket =
      socket
      |> assign(:show_extracted_cert_review, false)
      |> assign(:extracted_cert_info, nil)

    {:noreply, socket}
  end

  def handle_event("ca_certificates_page", %{"page" => page}, socket) do
    {:noreply, paginate_ca_certificates(socket, Pagination.parse_page(page))}
  end

  def handle_event("view_ca_cert_details", %{"id" => id}, socket) do
    case Enum.find(socket.assigns.all_ca_certificates, &(&1.id == id)) do
      nil ->
        Logger.warning(
          "[SslVerificationTab] view_ca_cert_details for unknown CA certificate #{inspect(id)}"
        )

        {:noreply, socket}

      cert ->
        {:noreply,
         socket
         |> assign(:selected_ca_cert, cert)
         |> ViewerModalParam.opened("ca_certificate", id)}
    end
  end

  def handle_event("close_ca_cert_modal", _params, socket) do
    {:noreply,
     socket |> assign(:selected_ca_cert, nil) |> ViewerModalParam.closed("ca_certificate")}
  end

  def handle_event("download_ca_cert", %{"id" => id}, socket) do
    cert = Enum.find(socket.assigns.all_ca_certificates, &(&1.id == id))

    if cert && cert.cert_pem do
      content_base64 = Base.encode64(cert.cert_pem)

      socket =
        socket
        |> push_event("download", %{
          content: content_base64,
          filename: "#{cert.name |> String.replace(" ", "_") |> String.downcase()}_ca.crt",
          content_type: "application/x-x509-ca-cert"
        })

      {:noreply, socket}
    else
      notify_parent({:error, "CA certificate not found"})
      {:noreply, socket}
    end
  end

  def handle_event("delete_ca_cert", %{"id" => id}, socket) do
    cert = Enum.find(socket.assigns.all_ca_certificates, &(&1.id == id))
    current_user = socket.assigns.current_user

    if cert do
      case UpstreamCaCertificate.destroy(cert, actor: current_user) do
        :ok ->
          socket = load_ca_certificates(socket)
          notify_parent({:success, "CA certificate deleted successfully"})
          {:noreply, socket}

        {:error, error} ->
          Logger.error("Failed to delete CA certificate #{cert.id}: #{inspect(error)}")
          notify_parent({:error, "Failed to delete CA certificate"})
          {:noreply, socket}
      end
    else
      notify_parent({:error, "CA certificate not found"})
      {:noreply, socket}
    end
  end

  def handle_event("stop_propagation", _params, socket) do
    {:noreply, socket}
  end

  # Private helpers

  defp notify_parent(msg) do
    send(self(), {:ssl_verification_tab_notify, msg})
  end

  defp extract_certificate_from_host(socket, params) do
    host = params["host"]
    port = String.to_integer(params["port"] || "443")

    case CertificateExtractor.extract_from_host(host, port) do
      {:ok, cert_info} ->
        extracted_cert =
          cert_info
          |> Map.put(:extracted_from, "#{host}:#{port}")
          |> Map.put(:extracted_host, host)

        socket =
          socket
          |> assign(:extracted_cert_info, extracted_cert)
          |> assign(:show_extracted_cert_review, true)

        notify_parent({:success, "Certificate extracted successfully from #{host}"})
        {:noreply, socket}

      {:error, reason} ->
        Logger.error("Failed to extract certificate from #{host}:#{port}: #{inspect(reason)}")
        notify_parent({:error, "Failed to extract certificate: #{reason}"})
        {:noreply, socket}
    end
  end

  defp load_ca_certificates(socket) do
    tenant = socket.assigns.tenant
    current_user = socket.assigns.current_user

    query =
      UpstreamCaCertificate
      |> Ash.Query.filter(tenant_id == ^tenant.id)
      |> Ash.Query.sort(inserted_at: :desc)

    ca_certificates =
      case Ash.read(query, domain: Alternera.SSL, actor: current_user, tenant: tenant.id) do
        {:ok, certs} ->
          certs

        {:error, error} ->
          Logger.error(
            "Failed to load CA certificates for tenant #{tenant.id}: #{inspect(error)}"
          )

          []
      end

    socket
    |> assign(:all_ca_certificates, ca_certificates)
    |> paginate_ca_certificates(socket.assigns.ca_certificates_page)
  end

  defp paginate_ca_certificates(socket, page) do
    Pagination.assign_page(socket, :ca_certificates, socket.assigns.all_ca_certificates, page)
  end

  defp upload_ca_certificate(params, tenant_id, current_user) do
    cert_pem = params["cert_pem"]
    name = params["name"]
    description = params["description"]

    # Parse the uploaded certificate using the extractor
    case CertificateExtractor.extract_from_pem(cert_pem) do
      {:ok, cert_info} ->
        UpstreamCaCertificate.create(
          %{
            tenant_id: tenant_id,
            name: name,
            description: description,
            cert_pem: cert_pem,
            subject: cert_info.subject,
            issuer: cert_info.issuer,
            serial_number: cert_info.serial_number,
            valid_from: cert_info.valid_from,
            valid_until: cert_info.valid_until,
            fingerprint_sha256: cert_info.fingerprint_sha256,
            key_type: cert_info[:key_type],
            key_size: cert_info[:key_size]
          },
          actor: current_user,
          tenant: tenant_id
        )

      {:error, reason} ->
        {:error, reason}
    end
  end

  defp save_extracted_certificate(name, description, extracted_cert, tenant_id, current_user) do
    UpstreamCaCertificate.create(
      %{
        tenant_id: tenant_id,
        name: name,
        description: description,
        cert_pem: extracted_cert.pem,
        subject: extracted_cert.subject,
        issuer: extracted_cert.issuer,
        serial_number: extracted_cert.serial_number,
        valid_from: extracted_cert.valid_from,
        valid_until: extracted_cert.valid_until,
        fingerprint_sha256: extracted_cert.fingerprint_sha256,
        key_type: extracted_cert.key_type,
        key_size: extracted_cert.key_size,
        # What was extracted is the host's own certificate, so it is trusted
        # as that host's and no other's.
        pinned_host: Map.get(extracted_cert, :extracted_host)
      },
      actor: current_user,
      tenant: tenant_id
    )
  end
end
