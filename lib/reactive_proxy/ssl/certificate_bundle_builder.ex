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

  @doc """
  Gets information about the application's default CA certificate.

  ## Returns
  A map with CA certificate details or {:error, reason}
  """
  def get_app_ca_info do
    ca_cert_file = get_ca_cert_file()

    case File.read(ca_cert_file) do
      {:ok, pem_content} ->
        case parse_certificate_info(pem_content) do
          {:ok, info} ->
            {:ok, Map.put(info, :pem_content, pem_content)}

          error ->
            error
        end

      {:error, reason} ->
        Logger.error("Failed to read app CA certificate: #{inspect(reason)}")
        {:error, reason}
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

  defp parse_certificate_info(pem_content) do
    # Parse PEM to extract certificate information
    case :public_key.pem_decode(pem_content) do
      [{:Certificate, cert_der, _}] ->
        cert = :public_key.pkix_decode_cert(cert_der, :otp)

        # Extract validity
        validity = elem(cert, 4)
        {:Validity, not_before, not_after} = validity

        # Extract subject info
        tbs_cert = elem(cert, 1)
        subject = elem(tbs_cert, 6)

        # Calculate fingerprint (SHA-256)
        fingerprint =
          :crypto.hash(:sha256, cert_der)
          |> Base.encode16()

        {:ok,
         %{
           valid_from: parse_asn1_time(not_before),
           valid_until: parse_asn1_time(not_after),
           fingerprint: fingerprint,
           subject: format_subject(subject)
         }}

      _ ->
        {:error, :invalid_certificate}
    end
  rescue
    e ->
      Logger.error("Failed to parse certificate: #{inspect(e)}")
      {:error, :parse_failed}
  end

  defp parse_asn1_time({:utcTime, time_str}) do
    # UTCTime format: YYMMDDHHMMSSZ
    <<year::binary-2, month::binary-2, day::binary-2, hour::binary-2, min::binary-2,
      sec::binary-2, "Z">> = time_str

    # Convert 2-digit year to 4-digit (00-49 -> 2000-2049, 50-99 -> 1950-1999)
    year_int = String.to_integer(year)
    full_year = if year_int < 50, do: 2000 + year_int, else: 1900 + year_int

    {:ok, datetime} =
      NaiveDateTime.new(
        full_year,
        String.to_integer(month),
        String.to_integer(day),
        String.to_integer(hour),
        String.to_integer(min),
        String.to_integer(sec)
      )

    DateTime.from_naive!(datetime, "Etc/UTC")
  end

  defp parse_asn1_time({:generalTime, time_str}) do
    # GeneralizedTime format: YYYYMMDDHHMMSSZ
    <<year::binary-4, month::binary-2, day::binary-2, hour::binary-2, min::binary-2,
      sec::binary-2, "Z">> = time_str

    {:ok, datetime} =
      NaiveDateTime.new(
        String.to_integer(year),
        String.to_integer(month),
        String.to_integer(day),
        String.to_integer(hour),
        String.to_integer(min),
        String.to_integer(sec)
      )

    DateTime.from_naive!(datetime, "Etc/UTC")
  end

  defp format_subject({:rdnSequence, rdn_sequence}) do
    rdn_sequence
    |> Enum.flat_map(fn rdn ->
      Enum.map(rdn, fn
        {:AttributeTypeAndValue, oid, {:utf8String, value}} ->
          {oid_to_name(oid), value}

        {:AttributeTypeAndValue, oid, {:printableString, value}} ->
          {oid_to_name(oid), to_string(value)}

        _ ->
          nil
      end)
    end)
    |> Enum.reject(&is_nil/1)
    |> Enum.into(%{})
  end

  defp oid_to_name({2, 5, 4, 3}), do: :cn
  defp oid_to_name({2, 5, 4, 6}), do: :c
  defp oid_to_name({2, 5, 4, 7}), do: :l
  defp oid_to_name({2, 5, 4, 8}), do: :st
  defp oid_to_name({2, 5, 4, 10}), do: :o
  defp oid_to_name({2, 5, 4, 11}), do: :ou
  defp oid_to_name(_), do: :unknown

  @doc """
  Lists all domains that have certificates generated by the application CA.
  """
  def list_app_domain_certificates do
    cert_dir = get_app_certs_dir()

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

  @doc """
  Builds a PEM bundle containing all domain certificates generated by the application CA.
  """
  def build_bundle_for_app_ca do
    cert_dir = get_app_certs_dir()

    if File.exists?(cert_dir) do
      cert_files =
        Path.wildcard(Path.join(cert_dir, "*.pem"))
        |> Enum.reject(&String.ends_with?(&1, "-key.pem"))
        |> Enum.sort()

      if Enum.empty?(cert_files) do
        {:error, :no_certificates}
      else
        cert_data =
          cert_files
          |> Enum.map(fn path ->
            case File.read(path) do
              {:ok, content} -> content
              {:error, _} -> nil
            end
          end)
          |> Enum.reject(&is_nil/1)

        if Enum.empty?(cert_data) do
          {:error, :no_certificates}
        else
          bundle = Enum.join(cert_data, "\n\n")
          {:ok, bundle, length(cert_data)}
        end
      end
    else
      {:error, :no_certificates}
    end
  end

  defp get_app_certs_dir do
    storage_paths = Application.get_env(:reactive_proxy, :storage_paths, [])
    storage_paths[:ssl_certs_dir] || "priv/ssl/certs"
  end

  defp get_ca_cert_file do
    storage_paths = Application.get_env(:reactive_proxy, :storage_paths, [])
    storage_paths[:ca_cert_file] || "priv/ssl/ca-cert.pem"
  end
end
