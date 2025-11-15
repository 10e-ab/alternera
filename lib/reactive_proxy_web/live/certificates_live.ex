defmodule ReactiveProxyWeb.CertificatesLive do
  @moduledoc """
  LiveView for managing tenant SSL certificates.
  """
  use ReactiveProxyWeb, :live_view
  require Logger
  require Ash.Query
  alias ReactiveProxy.SSL.{TenantCertificate, CertificateHelper}

  on_mount {ReactiveProxyWeb.LiveUserAuth, :live_user_required}

  @impl true
  def mount(_params, _session, socket) do
    current_user = socket.assigns[:current_user]
    tenant = get_current_tenant(current_user)
    membership = get_user_membership(current_user, tenant)

    if tenant && can_manage_certificates_with_user?(current_user, membership) do
      certificates = load_tenant_certificates(tenant.id)

      # Check permissions for different tabs
      can_edit_tenant =
        case membership do
          %{role: :tenant_admin} -> true
          _ -> current_user.is_super_admin
        end

      # Same permission as can_edit_tenant
      can_manage_proxy = can_edit_tenant

      # Load user tenants for tenant switcher
      user_tenants = load_user_tenants(current_user.id)

      socket =
        socket
        |> assign(:page_title, "SSL Certificates")
        |> assign(:current_scope, current_user)
        |> assign(:current_user, current_user)
        |> assign(:current_uri, "/certificates")
        |> assign(:current_tenant, tenant)
        |> assign(:current_membership, membership)
        |> assign(:certificates, certificates)
        |> assign(:has_certificates, length(certificates) > 0)
        |> assign(:can_edit_tenant, can_edit_tenant)
        |> assign(:can_manage_proxy, can_manage_proxy)
        |> assign(:user_tenants, user_tenants)
        |> assign(:show_generate_form, false)
        |> assign(:show_upload_form, false)
        |> assign(:generate_form, to_form(default_generate_params()))
        |> assign(:upload_form, to_form(%{}))
        |> assign(:selected_certificate, nil)

      {:ok, socket}
    else
      socket =
        socket
        |> put_flash(:error, "You don't have permission to manage certificates")
        |> redirect(to: ~p"/settings")

      {:ok, socket}
    end
  end

  @impl true
  def handle_event("show_generate_form", _params, socket) do
    {:noreply, assign(socket, :show_generate_form, true)}
  end

  def handle_event("hide_generate_form", _params, socket) do
    {:noreply, assign(socket, :show_generate_form, false)}
  end

  def handle_event("show_upload_form", _params, socket) do
    {:noreply, assign(socket, :show_upload_form, true)}
  end

  def handle_event("hide_upload_form", _params, socket) do
    {:noreply, assign(socket, :show_upload_form, false)}
  end

  def handle_event("view_details", %{"id" => id}, socket) do
    # Find certificate from assigns
    cert = Enum.find(socket.assigns.certificates, &(&1.id == id))
    {:noreply, assign(socket, :selected_certificate, cert)}
  end

  def handle_event("close_details", _params, socket) do
    {:noreply, assign(socket, :selected_certificate, nil)}
  end

  def handle_event("generate_certificate", %{"certificate" => params}, socket) do
    tenant = socket.assigns.current_tenant
    Logger.info("Generating certificate with params: #{inspect(params)}")

    case generate_and_save_certificate(params, tenant.id) do
      {:ok, cert} ->
        Logger.info("Certificate generated successfully: #{inspect(cert.id)}")

        # Add to certificates list at the beginning
        updated_certificates = [cert | socket.assigns.certificates]

        socket =
          socket
          |> assign(:certificates, updated_certificates)
          |> assign(:has_certificates, true)
          |> assign(:show_generate_form, false)
          |> put_flash(:info, "Certificate generated successfully")

        {:noreply, socket}

      {:error, reason} ->
        Logger.error("Failed to generate certificate: #{inspect(reason)}")
        socket = put_flash(socket, :error, "Failed to generate certificate: #{inspect(reason)}")
        {:noreply, socket}
    end
  end

  def handle_event("upload_certificate", %{"certificate" => params}, socket) do
    tenant = socket.assigns.current_tenant

    case upload_and_save_certificate(params, tenant.id) do
      {:ok, cert} ->
        # Add to certificates list at the beginning
        updated_certificates = [cert | socket.assigns.certificates]

        socket =
          socket
          |> assign(:certificates, updated_certificates)
          |> assign(:has_certificates, true)
          |> assign(:show_upload_form, false)
          |> put_flash(:info, "Certificate uploaded successfully")

        {:noreply, socket}

      {:error, reason} ->
        socket = put_flash(socket, :error, "Failed to upload certificate: #{reason}")
        {:noreply, socket}
    end
  end

  def handle_event("activate", %{"id" => id}, socket) do
    Logger.info("Activating certificate with id: #{id}")
    tenant_id = socket.assigns.current_tenant.id

    # Get all certificates from assigns
    all_certs = socket.assigns.certificates
    cert = Enum.find(all_certs, &(&1.id == id))

    if cert do
      Logger.info("Found certificate: #{cert.name}, current active status: #{cert.active}")

      # Check if certificate is already active
      if cert.active do
        Logger.info("Certificate #{cert.id} is already active")
        {:noreply, put_flash(socket, :info, "Certificate is already active")}
      else
        # Find any currently active certificates
        active_certs =
          all_certs
          |> Enum.filter(&(&1.active && &1.id != cert.id))

        Logger.info("Found #{length(active_certs)} active certificates to deactivate")

        # Deactivate all currently active certificates in the database
        deactivation_results =
          active_certs
          |> Enum.map(fn active_cert ->
            Logger.info("Deactivating certificate: #{active_cert.id}")
            result = TenantCertificate.deactivate(active_cert, authorize?: false)
            Logger.info("Deactivation result for #{active_cert.id}: #{inspect(result)}")
            result
          end)

        # Check if all deactivations succeeded
        all_deactivations_succeeded =
          Enum.all?(deactivation_results, fn
            {:ok, _} -> true
            _ -> false
          end)

        if not all_deactivations_succeeded do
          Logger.error("Failed to deactivate some certificates")
          socket = put_flash(socket, :error, "Failed to deactivate existing certificate")
          {:noreply, socket}
        else
          Logger.info("All deactivations succeeded, now activating certificate #{cert.id}")

          # Activate the selected certificate in the database
          case TenantCertificate.activate(cert, authorize?: false) do
            {:ok, updated_cert} ->
              Logger.info(
                "Certificate #{cert.id} activated in database: active=#{updated_cert.active}"
              )

              # Update the filesystem and clear cache
              # This function handles removing old symlink and creating new one
              case ReactiveProxy.SSL.CertificateManager.activate_tenant_certificate(
                     tenant_id,
                     cert.id
                   ) do
                :ok ->
                  Logger.info(
                    "Certificate #{cert.id} activated successfully on disk and cache cleared"
                  )

                  # Update certificates in assigns only - maintain original order
                  updated_certificates =
                    all_certs
                    |> Enum.map(fn c ->
                      cond do
                        c.id == cert.id -> %{c | active: true}
                        c.active -> %{c | active: false}
                        true -> c
                      end
                    end)

                  socket =
                    socket
                    |> assign(:certificates, updated_certificates)
                    |> put_flash(:info, "Certificate activated successfully")

                  {:noreply, socket}

                {:error, reason} ->
                  Logger.error("Failed to activate certificate on disk: #{inspect(reason)}")
                  # Rollback the database change
                  TenantCertificate.deactivate(updated_cert, authorize?: false)

                  socket =
                    put_flash(
                      socket,
                      :error,
                      "Failed to activate certificate on disk: #{inspect(reason)}"
                    )

                  {:noreply, socket}
              end

            {:error, error} ->
              Logger.error("Failed to activate certificate in database: #{inspect(error)}")

              error_message =
                case error do
                  %Ash.Error.Invalid{errors: errors} ->
                    errors
                    |> Enum.map(fn e -> Map.get(e, :message, "Unknown error") end)
                    |> Enum.join(", ")

                  _ ->
                    inspect(error)
                end

              socket =
                put_flash(socket, :error, "Failed to activate certificate: #{error_message}")

              {:noreply, socket}
          end
        end
      end
    else
      Logger.error("Certificate not found with id: #{id}")
      {:noreply, put_flash(socket, :error, "Certificate not found")}
    end
  end

  def handle_event("deactivate", %{"id" => id}, socket) do
    cert = Enum.find(socket.assigns.certificates, &(&1.id == id))

    if cert do
      case TenantCertificate.deactivate(cert, authorize?: false) do
        {:ok, _} ->
          # Clean up certificate files and cache for this tenant
          ReactiveProxy.SSL.CertificateManager.deactivate_tenant_certificate(
            socket.assigns.current_tenant.id
          )

          # Update certificates in assigns only - maintain original order
          updated_certificates =
            socket.assigns.certificates
            |> Enum.map(fn c ->
              if c.id == cert.id do
                %{c | active: false}
              else
                c
              end
            end)

          socket =
            socket
            |> assign(:certificates, updated_certificates)
            |> put_flash(:info, "Certificate deactivated")

          {:noreply, socket}

        {:error, _} ->
          socket = put_flash(socket, :error, "Failed to deactivate certificate")
          {:noreply, socket}
      end
    else
      {:noreply, put_flash(socket, :error, "Certificate not found")}
    end
  end

  def handle_event("delete", %{"id" => id}, socket) do
    cert = Enum.find(socket.assigns.certificates, &(&1.id == id))

    if cert do
      case TenantCertificate.destroy(cert, authorize?: false) do
        {:ok, _} ->
          # Clean up certificate files from disk
          ReactiveProxy.SSL.CertificateManager.delete_tenant_certificate(
            socket.assigns.current_tenant.id,
            cert.id
          )

          # Remove certificate from assigns
          updated_certificates =
            socket.assigns.certificates
            |> Enum.filter(fn c -> c.id != cert.id end)

          has_more = length(updated_certificates) > 0

          socket =
            socket
            |> assign(:certificates, updated_certificates)
            |> assign(:has_certificates, has_more)
            |> put_flash(:info, "Certificate deleted")

          {:noreply, socket}

        {:error, _} ->
          socket = put_flash(socket, :error, "Failed to delete certificate")
          {:noreply, socket}
      end
    else
      {:noreply, put_flash(socket, :error, "Certificate not found")}
    end
  end

  def handle_event("download", %{"id" => id}, socket) do
    cert = Enum.find(socket.assigns.certificates, &(&1.id == id))

    if cert && cert.ca_cert_pem do
      # Base64 encode the certificate content for the DownloadHook
      content_base64 = Base.encode64(cert.ca_cert_pem)

      # Push download event matching DownloadHook expectations
      socket =
        socket
        |> push_event("download", %{
          content: content_base64,
          filename: "#{cert.name |> String.replace(" ", "_") |> String.downcase()}_ca.crt",
          content_type: "application/x-x509-ca-cert"
        })

      {:noreply, socket}
    else
      socket = put_flash(socket, :error, "Certificate not found")
      {:noreply, socket}
    end
  end

  # Private functions

  defp get_current_tenant(user) do
    # Check if user has current_tenant_id set
    tenant_id = user.current_tenant_id || get_first_tenant_id(user)

    if tenant_id do
      case Ash.get(ReactiveProxy.Accounts.Tenant, tenant_id, authorize?: false) do
        {:ok, tenant} -> tenant
        _ -> nil
      end
    else
      nil
    end
  end

  defp get_first_tenant_id(user) do
    case Ash.Query.for_read(ReactiveProxy.Accounts.UserTenantMembership, :read)
         |> Ash.Query.filter(user_id == ^user.id)
         |> Ash.Query.limit(1)
         |> Ash.read(authorize?: false) do
      {:ok, [membership | _]} -> membership.tenant_id
      _ -> nil
    end
  end

  defp get_user_membership(_user, nil), do: nil

  defp get_user_membership(user, tenant) do
    case Ash.Query.for_read(ReactiveProxy.Accounts.UserTenantMembership, :read)
         |> Ash.Query.filter(user_id == ^user.id and tenant_id == ^tenant.id)
         |> Ash.read(authorize?: false) do
      {:ok, [membership | _]} -> membership
      _ -> nil
    end
  end

  defp can_manage_certificates?(nil), do: false
  defp can_manage_certificates?(%{role: :tenant_admin}), do: true
  defp can_manage_certificates?(_), do: false

  # Also check for super admin
  defp can_manage_certificates_with_user?(user, membership) do
    (user && user.is_super_admin) || can_manage_certificates?(membership)
  end

  defp load_tenant_certificates(tenant_id) do
    query =
      TenantCertificate
      |> Ash.Query.for_read(:read)
      |> Ash.Query.filter(tenant_id: tenant_id)
      |> Ash.Query.sort(inserted_at: :desc)

    case Ash.read(query, authorize?: false) do
      {:ok, certs} -> certs
      _ -> []
    end
  end

  defp default_generate_params do
    %{
      "organization" => "",
      "country" => "US",
      "state" => "CA",
      "city" => "San Francisco",
      "validity_days" => "365",
      "key_size" => "2048"
    }
  end

  defp generate_and_save_certificate(params, tenant_id) do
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
            country: params["country"],
            state: params["state"],
            city: params["city"],
            validity_days: gen_params.validity_days,
            key_size: gen_params.key_size,
            subject_info: metadata.subject_info,
            issuer_info: metadata.issuer_info,
            valid_from: metadata.valid_from,
            valid_until: metadata.valid_until,
            fingerprint: metadata.fingerprint,
            serial_number: metadata.serial_number
          },
          authorize?: false
        )

      error ->
        error
    end
  end

  defp upload_and_save_certificate(params, tenant_id) do
    cert_pem = params["cert_pem"]
    key_pem = params["key_pem"]

    # Validate the certificate and key
    case CertificateHelper.validate_certificate_pair(cert_pem, key_pem) do
      {:ok, metadata} ->
        # Encrypt the private key
        encrypted_key = CertificateHelper.encrypt_private_key(key_pem, tenant_id)

        # Save to database
        TenantCertificate.create(
          %{
            tenant_id: tenant_id,
            name: params["name"],
            description: params["description"],
            cert_type: :uploaded,
            ca_cert_pem: cert_pem,
            ca_key_pem_encrypted: encrypted_key,
            subject_info: metadata.subject_info,
            issuer_info: metadata.issuer_info,
            valid_from: metadata.valid_from,
            valid_until: metadata.valid_until,
            fingerprint: metadata.fingerprint,
            serial_number: metadata.serial_number
          },
          authorize?: false
        )

      error ->
        error
    end
  end

  defp format_datetime(nil), do: "-"

  defp format_datetime(datetime) do
    Calendar.strftime(datetime, "%B %d, %Y at %I:%M %p")
  end

  defp is_expired?(nil), do: false

  defp is_expired?(datetime) do
    DateTime.compare(datetime, DateTime.utc_now()) == :lt
  end

  defp load_user_tenants(user_id) do
    query =
      ReactiveProxy.Accounts.UserTenantMembership
      |> Ash.Query.filter(user_id: user_id)
      |> Ash.Query.load([:tenant])

    case Ash.read(query, authorize?: false) do
      {:ok, memberships} ->
        Enum.map(memberships, fn m ->
          %{
            id: m.tenant.id,
            name: m.tenant.name,
            role: m.role
          }
        end)

      _ ->
        []
    end
  end
end
