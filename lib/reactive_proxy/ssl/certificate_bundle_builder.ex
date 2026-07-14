defmodule ReactiveProxy.SSL.CertificateBundleBuilder do
  @moduledoc """
  Builds certificate bundles for domains in "Record Selected" mode.
  Allows users to trust only specific domains instead of the entire CA.

  This module generates PEM bundles containing domain-specific certificates,
  following the principle of least privilege for SSL/TLS trust.
  """

  require Logger
  alias ReactiveProxy.Settings
  alias ReactiveProxy.SSL.CertificateManager

  @doc """
  Builds a PEM bundle containing certificates for all recorded hosts.

  ## Examples

      iex> build_bundle_for_recorded_hosts(tenant_id)
      {:ok, "-----BEGIN CERTIFICATE-----\\n..."}

      iex> build_bundle_for_recorded_hosts("no-hosts")
      {:error, :no_recorded_hosts}
  """
  def build_bundle_for_recorded_hosts(tenant_id) do
    recorded_hosts = Settings.get_recorded_hosts(tenant_id)

    if Enum.empty?(recorded_hosts) do
      {:error, :no_recorded_hosts}
    else
      build_bundle_for_domains(tenant_id, recorded_hosts)
    end
  end

  @doc """
  Builds a PEM bundle containing all domain certificates that have been generated.

  This includes certificates for all hosts that have been accessed through the proxy.
  Note: This only includes already-generated certificates. Certificates for new hosts
  accessed after download will not be included - download again to get updated certificates.

  ## Parameters
  - tenant_id: The tenant ID

  ## Returns
  - `{:ok, pem_bundle, domain_names}` on success with list of included domains
  - `{:error, :no_certificates}` if no domain certificates exist
  """
  def build_bundle_for_all_domain_certificates(tenant_id) do
    Logger.info("Building all-domain-certificates bundle for tenant: #{tenant_id}")

    # Get the directory where domain certificates are stored
    cert_dir = get_tenant_domains_directory(tenant_id)

    if File.exists?(cert_dir) do
      # Find all certificate files (exclude key files)
      cert_files =
        Path.wildcard(Path.join(cert_dir, "*.pem"))
        |> Enum.reject(&String.ends_with?(&1, "-key.pem"))
        |> Enum.sort()

      if Enum.empty?(cert_files) do
        Logger.warning("No domain certificates found for tenant: #{tenant_id}")
        {:error, :no_certificates}
      else
        # Read all certificate contents and extract domain names
        cert_data =
          cert_files
          |> Enum.map(fn path ->
            domain = Path.basename(path, ".pem")
            # Clean up domain name (remove wildcard. prefix for display)
            display_name =
              if String.starts_with?(domain, "wildcard.") do
                "*." <> String.replace_prefix(domain, "wildcard.", "")
              else
                domain
              end

            case File.read(path) do
              {:ok, content} -> {display_name, content}
              {:error, _} -> nil
            end
          end)
          |> Enum.reject(&is_nil/1)

        if Enum.empty?(cert_data) do
          {:error, :no_certificates}
        else
          bundle = Enum.map_join(cert_data, "\n\n", fn {_name, pem} -> pem end)
          names = Enum.map(cert_data, fn {name, _pem} -> name end)

          Logger.info(
            "Successfully built all-domain-certificates bundle with #{length(names)} certificates"
          )

          {:ok, bundle, names}
        end
      end
    else
      Logger.warning("Certificate directory does not exist for tenant: #{tenant_id}")
      {:error, :no_certificates}
    end
  end

  @doc """
  Builds a PEM bundle containing all domain certificates for a specific CA certificate.

  ## Parameters
  - tenant_id: The tenant ID
  - cert_id: The CA certificate ID

  ## Returns
  - `{:ok, pem_bundle, domain_count}` on success
  - `{:error, :no_certificates}` if no domain certificates exist
  - `{:error, :cert_not_found}` if the CA certificate doesn't exist
  """
  def build_bundle_for_cert(tenant_id, cert_id) do
    domain_certs = CertificateManager.list_generated_domain_certificates(tenant_id, cert_id)

    if Enum.empty?(domain_certs) do
      {:error, :no_certificates}
    else
      cert_data =
        domain_certs
        |> Enum.map(fn %{cert_path: path, domain: domain} ->
          case File.read(path) do
            {:ok, content} -> {domain, content}
            {:error, _} -> nil
          end
        end)
        |> Enum.reject(&is_nil/1)

      if Enum.empty?(cert_data) do
        {:error, :no_certificates}
      else
        bundle = Enum.map_join(cert_data, "\n\n", fn {_name, pem} -> pem end)
        {:ok, bundle, length(cert_data)}
      end
    end
  end

  @doc """
  Lists all domains that have certificates generated for a tenant.

  ## Returns
  - List of domain names that have certificates
  """
  def list_domain_certificates(tenant_id) do
    cert_dir = get_tenant_domains_directory(tenant_id)

    if File.exists?(cert_dir) do
      Path.wildcard(Path.join(cert_dir, "*.pem"))
      |> Enum.reject(&String.ends_with?(&1, "-key.pem"))
      |> Enum.map(fn path ->
        domain = Path.basename(path, ".pem")

        if String.starts_with?(domain, "wildcard.") do
          "*." <> String.replace_prefix(domain, "wildcard.", "")
        else
          domain
        end
      end)
      |> Enum.sort()
    else
      []
    end
  end

  # Get the domains directory for a tenant's active certificate
  defp get_tenant_domains_directory(tenant_id) do
    ssl_base_dir =
      Path.dirname(
        Application.get_env(:reactive_proxy, :storage_paths, [])[:ca_cert_file] ||
          "priv/ssl/ca-cert.pem"
      )

    # Use the 'active' symlink which points to the active certificate
    Path.join([ssl_base_dir, "tenants", tenant_id, "active", "domains"])
  end

  @doc """
  Builds a PEM bundle for specific domains.

  ## Parameters
  - tenant_id: The tenant ID
  - domains: List of domain names

  ## Returns
  - `{:ok, pem_bundle}` on success
  - `{:error, reason}` on failure
  """
  def build_bundle_for_domains(tenant_id, domains) when is_list(domains) do
    Logger.info(
      "Building certificate bundle for #{length(domains)} domains (tenant: #{tenant_id})"
    )

    reduce_result =
      domains
      |> Enum.map(&get_or_generate_domain_cert(tenant_id, &1))
      |> Enum.reduce({:ok, []}, fn
        {:ok, cert}, {:ok, acc} -> {:ok, [cert | acc]}
        {:error, reason}, _acc -> {:error, reason}
        _result, {:error, _} = error -> error
      end)

    case reduce_result do
      {:ok, certs} ->
        bundle = Enum.join(Enum.reverse(certs), "\n\n")
        Logger.info("Successfully built certificate bundle with #{length(certs)} certificates")
        {:ok, bundle}

      error ->
        Logger.error("Failed to build certificate bundle: #{inspect(error)}")
        error
    end
  end

  @doc """
  Gets certificate for a single domain.
  Verifies the domain is in the tenant's recorded_hosts list.

  ## Parameters
  - tenant_id: The tenant ID
  - domain: The domain name

  ## Returns
  - `{:ok, pem_content}` on success
  - `{:error, :not_recorded}` if domain is not in recorded_hosts
  - `{:error, reason}` on other failures
  """
  def get_domain_certificate(tenant_id, domain) do
    # Verify domain is in recorded_hosts
    recorded_hosts = Settings.get_recorded_hosts(tenant_id)

    if domain in recorded_hosts do
      get_or_generate_domain_cert(tenant_id, domain)
    else
      Logger.warning(
        "Attempt to download certificate for non-recorded domain: #{domain} (tenant: #{tenant_id})"
      )

      {:error, :not_recorded}
    end
  end

  # Private functions

  defp get_or_generate_domain_cert(tenant_id, domain) do
    Logger.debug("Getting certificate for domain: #{domain} (tenant: #{tenant_id})")

    # Use CertificateManager to get or generate the certificate
    case CertificateManager.get_certificate_for_domain(domain, tenant_id) do
      {:ok, cert_path, _key_path} ->
        # Certificate exists or was generated, now read it
        case File.read(cert_path) do
          {:ok, content} ->
            Logger.debug("Successfully read certificate for #{domain}")
            {:ok, content}

          {:error, reason} ->
            Logger.error("Failed to read certificate file for #{domain}: #{inspect(reason)}")
            {:error, reason}
        end

      {:error, reason} ->
        Logger.error("Failed to get certificate for #{domain}: #{inspect(reason)}")
        {:error, reason}
    end
  end
end
