defmodule ReactiveProxyWeb.TenantShow.CertificatesTab do
  @moduledoc """
  LiveComponent for managing SSL certificates in tenant settings.
  """

  use ReactiveProxyWeb, :live_component
  require Logger
  require Ash.Query

  alias ReactiveProxy.SSL.{CertificateHelper, CertificateManager, TenantCertificate}

  @impl true
  def mount(socket) do
    socket =
      socket
      |> assign(:certificates, [])
      |> assign(:has_certificates, false)
      |> assign(:show_generate_cert_form, false)
      |> assign(:show_upload_cert_form, false)
      |> assign(:selected_certificate, nil)

    {:ok, socket}
  end

  @impl true
  def update(%{tenant: tenant, current_user: current_user} = _assigns, socket) do
    socket =
      socket
      |> assign(:tenant, tenant)
      |> assign(:current_user, current_user)

    # Load certificates if not already loaded or if tenant changed
    socket =
      if socket.assigns[:certificates] == [] ||
           Map.get(socket.assigns, :tenant_id) != tenant.id do
        socket
        |> assign(:tenant_id, tenant.id)
        |> load_certificates()
      else
        socket
      end

    {:ok, socket}
  end

  @impl true
  def handle_event("show_generate_cert_form", _params, socket) do
    {:noreply, assign(socket, :show_generate_cert_form, true)}
  end

  def handle_event("hide_generate_cert_form", _params, socket) do
    {:noreply, assign(socket, :show_generate_cert_form, false)}
  end

  def handle_event("show_upload_cert_form", _params, socket) do
    {:noreply, assign(socket, :show_upload_cert_form, true)}
  end

  def handle_event("hide_upload_cert_form", _params, socket) do
    {:noreply, assign(socket, :show_upload_cert_form, false)}
  end

  def handle_event("view_cert_details", %{"id" => id}, socket) do
    cert = Enum.find(socket.assigns.certificates, &(&1.id == id))
    {:noreply, assign(socket, :selected_certificate, cert)}
  end

  def handle_event("close_cert_details", _params, socket) do
    {:noreply, assign(socket, :selected_certificate, nil)}
  end

  def handle_event("generate_certificate", %{"certificate" => params}, socket) do
    tenant = socket.assigns.tenant
    current_user = socket.assigns.current_user
    Logger.info("Generating certificate with params: #{inspect(params)}")

    case generate_and_save_certificate(params, tenant.id, current_user) do
      {:ok, cert} ->
        Logger.info("Certificate generated successfully: #{inspect(cert.id)}")

        socket =
          socket
          |> load_certificates()
          |> assign(:show_generate_cert_form, false)

        notify_parent({:success, "Certificate generated successfully"})
        {:noreply, socket}

      {:error, error} ->
        Logger.error("Failed to generate certificate for tenant #{tenant.id}: #{inspect(error)}")
        notify_parent({:error, "Failed to generate certificate"})
        {:noreply, socket}
    end
  end

  def handle_event("upload_certificate", %{"certificate" => params}, socket) do
    tenant = socket.assigns.tenant
    current_user = socket.assigns.current_user

    case upload_and_save_certificate(params, tenant.id, current_user) do
      {:ok, _cert} ->
        socket =
          socket
          |> load_certificates()
          |> assign(:show_upload_cert_form, false)

        notify_parent({:success, "Certificate uploaded successfully"})
        {:noreply, socket}

      {:error, reason} ->
        Logger.error("Failed to upload certificate for tenant #{tenant.id}: #{inspect(reason)}")
        notify_parent({:error, "Failed to upload certificate: #{reason}"})
        {:noreply, socket}
    end
  end

  def handle_event("activate_cert", %{"id" => id}, socket) do
    cert = Enum.find(socket.assigns.certificates, &(&1.id == id))
    tenant_id = socket.assigns.tenant.id

    if cert do
      current_user = socket.assigns.current_user

      # Deactivate any currently active certificates
      Enum.each(socket.assigns.certificates, fn c ->
        if c.active && c.id != cert.id do
          TenantCertificate.deactivate(c, actor: current_user)
        end
      end)

      # Activate the selected certificate
      case TenantCertificate.activate(cert, actor: socket.assigns.current_user) do
        {:ok, _} ->
          # Update filesystem and clear cache
          CertificateManager.activate_tenant_certificate(tenant_id, cert.id)

          socket = load_certificates(socket)
          notify_parent({:success, "Certificate activated successfully"})
          {:noreply, socket}

        {:error, error} ->
          Logger.error("Failed to activate certificate #{cert.id}: #{inspect(error)}")
          notify_parent({:error, "Failed to activate certificate"})
          {:noreply, socket}
      end
    else
      {:noreply, socket}
    end
  end

  def handle_event("deactivate_cert", %{"id" => id}, socket) do
    cert = Enum.find(socket.assigns.certificates, &(&1.id == id))

    if cert do
      case TenantCertificate.deactivate(cert, actor: socket.assigns.current_user) do
        {:ok, _} ->
          # Clean up certificate files and cache
          CertificateManager.deactivate_tenant_certificate(socket.assigns.tenant.id)

          socket = load_certificates(socket)
          notify_parent({:success, "Certificate deactivated"})
          {:noreply, socket}

        {:error, error} ->
          Logger.error("Failed to deactivate certificate #{cert.id}: #{inspect(error)}")
          notify_parent({:error, "Failed to deactivate certificate"})
          {:noreply, socket}
      end
    else
      {:noreply, socket}
    end
  end

  def handle_event("delete_cert", %{"id" => id}, socket) do
    cert = Enum.find(socket.assigns.certificates, &(&1.id == id))

    if cert do
      case TenantCertificate.destroy(cert, actor: socket.assigns.current_user) do
        {:ok, _} ->
          # Clean up certificate files from disk
          CertificateManager.delete_tenant_certificate(
            socket.assigns.tenant.id,
            cert.id
          )

          socket = load_certificates(socket)
          notify_parent({:success, "Certificate deleted"})
          {:noreply, socket}

        {:error, error} ->
          Logger.error("Failed to delete certificate #{cert.id}: #{inspect(error)}")
          notify_parent({:error, "Failed to delete certificate"})
          {:noreply, socket}
      end
    else
      {:noreply, socket}
    end
  end

  def handle_event("download_cert", %{"id" => id}, socket) do
    cert = Enum.find(socket.assigns.certificates, &(&1.id == id))

    if cert && cert.ca_cert_pem do
      # Base64 encode the certificate content for the DownloadHook
      content_base64 = Base.encode64(cert.ca_cert_pem)

      socket =
        socket
        |> push_event("download", %{
          content: content_base64,
          filename: "#{cert.name |> String.replace(" ", "_") |> String.downcase()}_ca.crt",
          content_type: "application/x-x509-ca-cert"
        })

      {:noreply, socket}
    else
      notify_parent({:error, "Certificate not found"})
      {:noreply, socket}
    end
  end

  # Private helpers

  defp notify_parent(msg) do
    send(self(), {:certificates_tab_notify, msg})
  end

  defp load_certificates(socket) do
    tenant = socket.assigns.tenant
    current_user = socket.assigns.current_user

    query =
      TenantCertificate
      |> Ash.Query.for_read(:read)
      |> Ash.Query.sort(inserted_at: :desc)

    certificates =
      case Ash.read(query, actor: current_user, tenant: tenant.id) do
        {:ok, certs} -> certs
        _ -> []
      end

    socket
    |> assign(:certificates, certificates)
    |> assign(:has_certificates, certificates != [])
  end

  defp generate_and_save_certificate(params, tenant_id, current_user) do
    # Generate the certificate
    gen_params = %{
      organization: params["organization"],
      common_name: params["common_name"] || "#{params["organization"]} Root CA",
      country: params["country"],
      state: params["state"],
      city: params["city"],
      validity_days: String.to_integer(params["validity_days"]),
      key_size: String.to_integer(params["key_size"])
    }

    Logger.info("Generating certificate with params: #{inspect(gen_params)}")

    case CertificateHelper.generate_ca_certificate(gen_params) do
      {:ok, %{cert_pem: cert_pem, key_pem: key_pem, metadata: metadata}} ->
        Logger.info("Certificate generated, encrypting key...")
        # Encrypt the private key
        encrypted_key = CertificateHelper.encrypt_private_key(key_pem, tenant_id)

        # Save to database
        TenantCertificate.create(
          %{
            tenant_id: tenant_id,
            name: params["name"],
            description: params["description"],
            cert_type: :generated,
            ca_cert_pem: cert_pem,
            ca_key_pem_encrypted: encrypted_key,
            organization: params["organization"],
            common_name: gen_params.common_name,
            valid_from: metadata.valid_from,
            valid_until: metadata.valid_until,
            active: false
          },
          actor: current_user,
          tenant: tenant_id
        )

      {:error, error} ->
        Logger.error("Failed to generate CA certificate: #{inspect(error)}")
        {:error, error}
    end
  end

  defp upload_and_save_certificate(params, tenant_id, current_user) do
    cert_pem = params["cert_pem"]
    key_pem = params["key_pem"]

    # Extract metadata from the certificate
    metadata = CertificateHelper.extract_certificate_metadata(cert_pem)

    if metadata == %{} do
      Logger.error("Failed to parse uploaded certificate")
      {:error, "Invalid certificate format"}
    else
      # Encrypt the private key if provided
      encrypted_key =
        if key_pem && String.trim(key_pem) != "" do
          CertificateHelper.encrypt_private_key(key_pem, tenant_id)
        else
          nil
        end

      # Extract organization and common name from subject_info
      organization = get_in(metadata, [:subject_info, :organization])
      common_name = get_in(metadata, [:subject_info, :common_name])

      # Save to database
      TenantCertificate.create(
        %{
          tenant_id: tenant_id,
          name: params["name"],
          description: params["description"],
          cert_type: :uploaded,
          ca_cert_pem: cert_pem,
          ca_key_pem_encrypted: encrypted_key,
          organization: organization,
          common_name: common_name,
          valid_from: metadata.valid_from,
          valid_until: metadata.valid_until,
          active: false
        },
        actor: current_user,
        tenant: tenant_id
      )
    end
  end
end
