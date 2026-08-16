defmodule ReactiveProxyWeb.CertificateController do
  use ReactiveProxyWeb, :controller
  require Logger
  alias ReactiveProxy.SSL.{CertificateBundleBuilder, EndpointCertificate, TenantCertificate}

  @doc """
  Downloads the secure forward-proxy endpoint certificate (public PEM only)
  so clients can pin it (`curl --proxy-cacert`). Installation-wide: the
  active `SSL.EndpointCertificate`, whether in-app generated or operator-
  activated.

  Deliberately broader than the resource's own super-admin policies, which
  this bypasses with the system actor: any authenticated user may fetch it.
  The listener hands the identical bytes to every client that opens a TLS
  connection to the proxy port, so gating the download would not keep the
  certificate secret — it would only stop a tenant admin from pinning it.
  The private key lives in `key_pem_encrypted` and is never served here.
  """
  def download_endpoint_cert(conn, _params) do
    case EndpointCertificate.get_active(actor: ReactiveProxy.SystemActor.new()) do
      {:ok, cert} ->
        Logger.info("Downloading endpoint certificate #{cert.fingerprint_sha256}")

        send_download(conn, {:binary, cert.cert_pem},
          filename: "reactive-proxy-endpoint.pem",
          content_type: "application/x-pem-file",
          disposition: :attachment
        )

      other ->
        # {:error, NotFound} (get? true) — or a defensive {:ok, nil}.
        Logger.warning(
          "Endpoint certificate download requested but none is active: #{inspect(other)}"
        )

        conn
        |> put_status(:not_found)
        |> json(%{
          error:
            "No endpoint certificate is active — configure SECURE_INGRESS_CERTFILE/KEYFILE " <>
              "or let in-app provisioning generate one (requires the secure_ingress feature)."
        })
    end
  end

  @doc """
  Downloads a tenant-specific CA certificate by its ID.
  """
  def download_tenant_ca(conn, %{"id" => cert_id}) do
    tenant_id = get_current_tenant_id(conn)

    case Ash.get(TenantCertificate, cert_id,
           actor: ReactiveProxy.SystemActor.new(),
           tenant: tenant_id
         ) do
      {:ok, cert} when cert.tenant_id == tenant_id ->
        Logger.info("Downloading tenant certificate: #{cert.name} (#{cert_id})")

        # Extract PEM from database
        pem_content = cert.ca_cert_pem

        send_download(conn, {:binary, pem_content},
          filename: "#{sanitize_filename(cert.name)}-CA.pem",
          content_type: "application/x-pem-file",
          disposition: :attachment
        )

      {:ok, _cert} ->
        Logger.warning(
          "Unauthorized certificate download attempt: #{cert_id} by tenant #{tenant_id}"
        )

        conn
        |> put_status(:forbidden)
        |> put_flash(:error, "Access denied")
        |> redirect(to: ~p"/settings")

      {:error, reason} ->
        Logger.error("Certificate not found: #{cert_id}, reason: #{inspect(reason)}")

        conn
        |> put_status(:not_found)
        |> put_flash(:error, "Certificate not found")
        |> redirect(to: ~p"/settings")
    end
  end

  @doc """
  Downloads a certificate bundle containing all certificates for recorded hosts.
  Only available for tenants using "Record Selected" mode.
  """
  def download_domain_bundle(conn, %{"tenant_id" => tenant_id}) do
    current_tenant_id = get_current_tenant_id(conn)

    if tenant_id == current_tenant_id do
      Logger.info("Building domain certificate bundle for tenant: #{tenant_id}")

      case CertificateBundleBuilder.build_bundle_for_recorded_hosts(tenant_id) do
        {:ok, bundle_content} ->
          Logger.info("Successfully built domain bundle for tenant: #{tenant_id}")

          send_download(conn, {:binary, bundle_content},
            filename: "domain-certificates-bundle.pem",
            content_type: "application/x-pem-file",
            disposition: :attachment
          )

        {:error, :no_recorded_hosts} ->
          Logger.warning("No recorded hosts for tenant: #{tenant_id}")

          conn
          |> put_status(:bad_request)
          |> put_flash(:error, "No recorded hosts configured. Add hosts in settings first.")
          |> redirect(to: ~p"/settings")

        {:error, reason} ->
          Logger.error("Failed to generate bundle for tenant #{tenant_id}: #{inspect(reason)}")

          conn
          |> put_status(:internal_server_error)
          |> put_flash(:error, "Failed to generate certificate bundle: #{inspect(reason)}")
          |> redirect(to: ~p"/settings")
      end
    else
      Logger.warning("Forbidden bundle download attempt: #{tenant_id} by #{current_tenant_id}")

      conn
      |> put_status(:forbidden)
      |> redirect(to: ~p"/settings")
    end
  end

  @doc """
  Downloads an individual domain certificate.
  Only available for domains in the tenant's recorded_hosts list.
  """
  def download_domain_cert(conn, %{"tenant_id" => tenant_id, "domain" => domain}) do
    current_tenant_id = get_current_tenant_id(conn)

    if tenant_id == current_tenant_id do
      Logger.info("Downloading domain certificate: #{domain} for tenant: #{tenant_id}")

      case CertificateBundleBuilder.get_domain_certificate(tenant_id, domain) do
        {:ok, cert_content} ->
          Logger.info("Successfully retrieved certificate for domain: #{domain}")

          send_download(conn, {:binary, cert_content},
            filename: "#{sanitize_filename(domain)}.pem",
            content_type: "application/x-pem-file",
            disposition: :attachment
          )

        {:error, :not_recorded} ->
          Logger.warning("Domain not in recorded hosts: #{domain} (tenant: #{tenant_id})")

          conn
          |> put_status(:forbidden)
          |> put_flash(:error, "Domain '#{domain}' is not in your recorded hosts list")
          |> redirect(to: ~p"/settings")

        {:error, reason} ->
          Logger.error("Failed to get certificate for #{domain}: #{inspect(reason)}")

          conn
          |> put_status(:internal_server_error)
          |> put_flash(:error, "Failed to get certificate: #{inspect(reason)}")
          |> redirect(to: ~p"/settings")
      end
    else
      Logger.warning("Forbidden domain cert download: #{domain} by #{current_tenant_id}")

      conn
      |> put_status(:forbidden)
      |> redirect(to: ~p"/settings")
    end
  end

  @doc """
  Downloads a certificate bundle containing all domain certificates (public keys only).
  This includes certificates for all hosts that have been accessed through the proxy.
  """
  def download_all_certs_bundle(conn, %{"tenant_id" => tenant_id}) do
    current_tenant_id = get_current_tenant_id(conn)

    if tenant_id == current_tenant_id do
      Logger.info("Building all-domain-certificates bundle for tenant: #{tenant_id}")

      case CertificateBundleBuilder.build_bundle_for_all_domain_certificates(tenant_id) do
        {:ok, bundle_content, domain_names} ->
          Logger.info(
            "Successfully built all-domain-certificates bundle for tenant: #{tenant_id} with #{length(domain_names)} domains"
          )

          send_download(conn, {:binary, bundle_content},
            filename: "all-domain-certificates-bundle.pem",
            content_type: "application/x-pem-file",
            disposition: :attachment
          )

        {:error, :no_certificates} ->
          Logger.warning("No domain certificates found for tenant: #{tenant_id}")

          conn
          |> put_status(:bad_request)
          |> put_flash(
            :error,
            "No domain certificates found. Access some HTTPS hosts first to generate certificates."
          )
          |> redirect(to: ~p"/settings")
      end
    else
      Logger.warning(
        "Forbidden all-domain-certificates bundle download attempt: #{tenant_id} by #{current_tenant_id}"
      )

      conn
      |> put_status(:forbidden)
      |> redirect(to: ~p"/settings")
    end
  end

  @doc """
  Downloads a certificate bundle containing all domain certificates for a specific CA certificate.
  """
  def download_cert_bundle(conn, %{"tenant_id" => tenant_id, "cert_id" => cert_id}) do
    current_tenant_id = get_current_tenant_id(conn)

    if tenant_id == current_tenant_id do
      case CertificateBundleBuilder.build_bundle_for_cert(tenant_id, cert_id) do
        {:ok, bundle_content, domain_count} ->
          Logger.info(
            "Successfully built cert bundle for cert #{cert_id} with #{domain_count} domains"
          )

          send_download(conn, {:binary, bundle_content},
            filename: "domain-certificates-#{String.slice(cert_id, 0..7)}.pem",
            content_type: "application/x-pem-file",
            disposition: :attachment
          )

        {:error, :no_certificates} ->
          conn
          |> put_status(:bad_request)
          |> put_flash(:error, "No domain certificates found for this CA certificate.")
          |> redirect(to: ~p"/settings")
      end
    else
      Logger.warning("Forbidden cert bundle download: #{cert_id} by #{current_tenant_id}")

      conn
      |> put_status(:forbidden)
      |> redirect(to: ~p"/settings")
    end
  end

  # Helper functions

  defp get_current_tenant_id(conn) do
    conn.assigns.current_user.current_tenant_id
  end

  defp sanitize_filename(name) do
    name
    |> String.replace(~r/[^a-zA-Z0-9-_.]/, "-")
    |> String.slice(0..50)
  end
end
