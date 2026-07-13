defmodule ReactiveProxyWeb.TenantShow.CertificatesTab do
  @moduledoc """
  LiveComponent for managing SSL certificates in tenant settings.
  """

  use ReactiveProxyWeb, :live_component
  require Logger

  alias ReactiveProxy.SSL.{
    CaNotifications,
    CertificateHelper,
    CertificateManager,
    TenantCertificate
  }

  @per_page 10
  @domain_certs_per_page 10

  @impl true
  def mount(socket) do
    socket =
      socket
      |> assign(:all_certificates, [])
      |> assign(:certificates, [])
      |> assign(:certificates_page, 1)
      |> assign(:certificates_total_pages, 1)
      |> assign(:certificates_total_count, 0)
      |> assign(:has_certificates, false)
      |> assign(:show_generate_cert_form, false)
      |> assign(:show_upload_cert_form, false)
      |> assign(:selected_certificate, nil)
      |> assign(:selected_domain_cert_id, nil)
      |> assign(:all_domain_certificates, [])
      |> assign(:domain_certificates, [])
      |> assign(:domain_cert_page, 1)
      |> assign(:domain_cert_total_pages, 1)
      |> assign(:domain_cert_total_count, 0)
      |> assign(:show_domain_cert_form, false)
      |> assign(:domain_certs_per_page, @domain_certs_per_page)
      |> assign(:domain_cert_form, to_form(%{"domain" => ""}))

    {:ok, socket}
  end

  @impl true
  def update(%{tenant: tenant, current_user: current_user} = assigns, socket) do
    socket =
      socket
      |> assign(:tenant, tenant)
      |> assign(:current_user, current_user)
      |> assign(:timezone, assigns[:timezone] || "UTC")

    # Load certificates if not already loaded or if tenant changed
    socket =
      if socket.assigns[:all_certificates] == [] ||
           Map.get(socket.assigns, :tenant_id) != tenant.id do
        socket
        |> assign(:tenant_id, tenant.id)
        |> load_certificates()
        |> load_domain_cert_state()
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
    cert = Enum.find(socket.assigns.all_certificates, &(&1.id == id))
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
    cert = Enum.find(socket.assigns.all_certificates, &(&1.id == id))
    tenant_id = socket.assigns.tenant.id

    if cert do
      current_user = socket.assigns.current_user

      # Deactivate any currently active certificates
      Enum.each(socket.assigns.all_certificates, fn c ->
        if c.active && c.id != cert.id do
          TenantCertificate.deactivate(c, actor: current_user)
        end
      end)

      # Activate the selected certificate
      case TenantCertificate.activate(cert, actor: socket.assigns.current_user) do
        {:ok, _} ->
          # Update filesystem and clear cache
          CertificateManager.activate_tenant_certificate(tenant_id, cert.id)
          # Resolve the "no active CA -> 100% passthrough" warning (now active).
          CaNotifications.reconcile(tenant_id, current_user)

          socket =
            socket
            |> load_certificates()
            |> load_domain_cert_state()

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
    cert = Enum.find(socket.assigns.all_certificates, &(&1.id == id))

    if cert do
      case TenantCertificate.deactivate(cert, actor: socket.assigns.current_user) do
        {:ok, _} ->
          # Clean up certificate files and cache
          CertificateManager.deactivate_tenant_certificate(socket.assigns.tenant.id)
          # Raise the "no active CA -> 100% passthrough" warning (now none active).
          CaNotifications.reconcile(socket.assigns.tenant.id, socket.assigns.current_user)

          socket =
            socket
            |> load_certificates()
            |> load_domain_cert_state()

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
    cert = Enum.find(socket.assigns.all_certificates, &(&1.id == id))

    if cert do
      case TenantCertificate.destroy(cert, actor: socket.assigns.current_user) do
        {:ok, _} ->
          # Clean up certificate files from disk
          CertificateManager.delete_tenant_certificate(
            socket.assigns.tenant.id,
            cert.id
          )

          # Deleting the active cert leaves the tenant with none — reconcile.
          CaNotifications.reconcile(socket.assigns.tenant.id, socket.assigns.current_user)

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
    cert = Enum.find(socket.assigns.all_certificates, &(&1.id == id))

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

  def handle_event("show_domain_cert_form", _params, socket) do
    {:noreply, assign(socket, :show_domain_cert_form, true)}
  end

  def handle_event("hide_domain_cert_form", _params, socket) do
    {:noreply,
     socket
     |> assign(:show_domain_cert_form, false)
     |> assign(:domain_cert_form, to_form(%{"domain" => ""}))}
  end

  def handle_event("select_domain_cert", %{"cert_id" => cert_id}, socket) do
    tenant_id = socket.assigns.tenant.id

    all_domain_certificates =
      CertificateManager.list_generated_domain_certificates(tenant_id, cert_id)

    socket =
      socket
      |> assign(:selected_domain_cert_id, cert_id)
      |> assign(:all_domain_certificates, all_domain_certificates)
      |> paginate_domain_certs(1)

    {:noreply, socket}
  end

  def handle_event("generate_domain_cert", %{"domain" => domain}, socket) do
    domain = String.trim(domain)
    tenant_id = socket.assigns.tenant.id
    cert_id = socket.assigns.selected_domain_cert_id

    if domain == "" do
      notify_parent({:error, "Domain name cannot be empty"})
      {:noreply, socket}
    else
      case CertificateManager.get_certificate_for_domain_with_cert(domain, tenant_id, cert_id) do
        {:ok, _cert_file, _key_file} ->
          all_domain_certificates =
            CertificateManager.list_generated_domain_certificates(tenant_id, cert_id)

          socket =
            socket
            |> assign(:all_domain_certificates, all_domain_certificates)
            |> paginate_domain_certs(1)
            |> assign(:show_domain_cert_form, false)
            |> assign(:domain_cert_form, to_form(%{"domain" => ""}))

          notify_parent({:success, "Domain certificate generated for #{domain}"})
          {:noreply, socket}

        {:error, reason} ->
          Logger.error("Failed to generate domain certificate for #{domain}: #{inspect(reason)}")

          notify_parent({:error, "Failed to generate certificate: #{inspect(reason)}"})
          {:noreply, socket}
      end
    end
  end

  def handle_event("delete_domain_cert", %{"domain" => domain}, socket) do
    tenant_id = socket.assigns.tenant.id
    cert_id = socket.assigns.selected_domain_cert_id

    case CertificateManager.delete_domain_certificate(domain, tenant_id, cert_id) do
      :ok ->
        all_domain_certificates =
          CertificateManager.list_generated_domain_certificates(tenant_id, cert_id)

        socket =
          socket
          |> assign(:all_domain_certificates, all_domain_certificates)
          |> paginate_domain_certs(socket.assigns.domain_cert_page)

        notify_parent({:success, "Domain certificate deleted for #{domain}"})
        {:noreply, socket}

      {:error, :not_found} ->
        notify_parent({:error, "Certificate not found"})
        {:noreply, socket}
    end
  end

  def handle_event("certificates_page", %{"page" => page}, socket) do
    page = page |> String.to_integer() |> max(1) |> min(socket.assigns.certificates_total_pages)
    {:noreply, paginate_certificates(socket, page)}
  end

  def handle_event("domain_cert_page", %{"page" => page}, socket) do
    page = page |> String.to_integer() |> max(1) |> min(socket.assigns.domain_cert_total_pages)
    {:noreply, paginate_domain_certs(socket, page)}
  end

  def handle_event("download_domain_cert", %{"domain" => domain}, socket) do
    tenant_id = socket.assigns.tenant.id
    cert_id = socket.assigns.selected_domain_cert_id
    cert = Enum.find(socket.assigns.all_domain_certificates, &(&1.domain == domain))

    if cert && File.exists?(cert.cert_path) do
      content = File.read!(cert.cert_path)
      content_base64 = Base.encode64(content)

      safe_domain = String.replace(domain, "*", "wildcard")

      socket =
        push_event(socket, "download", %{
          content: content_base64,
          filename: "#{safe_domain}.pem",
          content_type: "application/x-pem-file"
        })

      {:noreply, socket}
    else
      Logger.error(
        "Domain cert file not found for #{domain}, tenant #{tenant_id}, cert #{cert_id}"
      )

      notify_parent({:error, "Certificate file not found"})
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
    |> assign(:all_certificates, certificates)
    |> assign(:has_certificates, certificates != [])
    |> paginate_certificates(socket.assigns.certificates_page)
  end

  defp paginate_certificates(socket, page) do
    all = socket.assigns.all_certificates
    total = length(all)
    total_pages = if total > 0, do: ceil(total / @per_page), else: 1
    page = min(page, total_pages)
    page_items = all |> Enum.drop((page - 1) * @per_page) |> Enum.take(@per_page)

    socket
    |> assign(:certificates, page_items)
    |> assign(:certificates_page, page)
    |> assign(:certificates_total_pages, total_pages)
    |> assign(:certificates_total_count, total)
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
            valid_until: metadata.valid_until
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
          valid_until: metadata.valid_until
        },
        actor: current_user,
        tenant: tenant_id
      )
    end
  end

  defp load_domain_cert_state(socket) do
    tenant_id = socket.assigns.tenant.id
    certificates = socket.assigns.all_certificates

    # Default to the currently selected cert, or active cert, or first cert
    selected_id =
      socket.assigns[:selected_domain_cert_id] ||
        find_default_cert_id(certificates)

    all_domain_certificates =
      if selected_id do
        tenant_id
        |> CertificateManager.list_generated_domain_certificates(selected_id)
        |> Enum.map(fn cert ->
          Map.update(cert, :created_at, nil, &erlang_datetime_to_utc/1)
        end)
      else
        []
      end

    socket
    |> assign(:selected_domain_cert_id, selected_id)
    |> assign(:all_domain_certificates, all_domain_certificates)
    |> paginate_domain_certs(1)
  end

  defp paginate_domain_certs(socket, page) do
    all = socket.assigns.all_domain_certificates
    total = length(all)
    total_pages = if total > 0, do: ceil(total / @domain_certs_per_page), else: 1
    page = min(page, total_pages)

    page_items =
      all
      |> Enum.drop((page - 1) * @domain_certs_per_page)
      |> Enum.take(@domain_certs_per_page)

    socket
    |> assign(:domain_certificates, page_items)
    |> assign(:domain_cert_page, page)
    |> assign(:domain_cert_total_pages, total_pages)
    |> assign(:domain_cert_total_count, total)
  end

  defp find_default_cert_id(certificates) do
    case Enum.find(certificates, & &1.active) do
      %{id: id} -> id
      nil -> if cert = List.first(certificates), do: cert.id, else: nil
    end
  end

  defp erlang_datetime_to_utc(nil), do: nil

  defp erlang_datetime_to_utc({{y, m, d}, {h, min, s}}) do
    {:ok, naive} = NaiveDateTime.new(y, m, d, h, min, s)
    DateTime.from_naive!(naive, "Etc/UTC")
  end

  defp erlang_datetime_to_utc(other), do: other
end
