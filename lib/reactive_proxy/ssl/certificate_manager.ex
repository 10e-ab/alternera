defmodule ReactiveProxy.SSL.CertificateManager do
  @moduledoc """
  Manages SSL certificates for MITM proxy functionality.
  Generates a root CA certificate and dynamically creates domain-specific certificates.
  Includes in-memory caching to avoid repeated disk reads.
  """

  require Logger
  use GenServer

  # Storage path helper functions
  defp storage_paths do
    Application.get_env(:reactive_proxy, :storage_paths, [])
  end

  defp ca_key_file do
    Path.join(
      Path.dirname(storage_paths()[:ca_cert_file] || "priv/ssl/ca-cert.pem"),
      "ca-key.pem"
    )
  end

  defp ca_cert_file do
    storage_paths()[:ca_cert_file] || "priv/ssl/ca-cert.pem"
  end

  defp certs_dir do
    storage_paths()[:ssl_certs_dir] || "priv/ssl/certs"
  end

  defp serial_file do
    storage_paths()[:ca_serial_file] || "priv/ssl/ca-cert.srl"
  end

  defp serial_backup_file do
    storage_paths()[:ca_serial_backup_file] || "priv/ssl/ca-cert.srl.backup"
  end

  # Certificate validity in days
  # 10 years
  @ca_validity_days 3650
  # 1 year
  @cert_validity_days 365

  # GenServer state
  defmodule State do
    defstruct [:ca_key, :ca_cert, :generation_lock]
  end

  @doc """
  Start the certificate manager GenServer
  """
  def start_link(opts \\ []) do
    GenServer.start_link(__MODULE__, opts, name: __MODULE__)
  end

  @doc """
  Initialize the certificate manager by ensuring CA certificate exists
  """
  def init(_opts) do
    # Ensure SSL directories exist
    ssl_dir = Path.dirname(ca_cert_file())
    File.mkdir_p!(ssl_dir)
    File.mkdir_p!(certs_dir())

    # Validate and repair serial file if needed
    validate_and_repair_serial_file()

    # Generate CA certificate if it doesn't exist
    if not File.exists?(ca_cert_file()) or not File.exists?(ca_key_file()) do
      Logger.info("Generating new proxy CA certificate...")
      generate_ca_certificate()
    else
      Logger.info("Using existing proxy CA certificate")
    end

    {ca_key, ca_cert} = load_ca_certificate()

    {:ok,
     %State{
       ca_key: ca_key,
       ca_cert: ca_cert,
       generation_lock: :atomics.new(1, [])
     }}
  end

  @doc """
  Initialize the certificate manager (backward compatibility)
  """
  def init do
    # Start the GenServer if not already started
    case GenServer.whereis(__MODULE__) do
      nil ->
        {:ok, _pid} = start_link()
        :ok

      _pid ->
        :ok
    end
  end

  @doc """
  Generate or retrieve a certificate for the given hostname
  Uses wildcard certificates for subdomains to reduce certificate count
  Includes in-memory caching to avoid repeated disk reads
  """
  def get_certificate_for_domain(hostname, tenant_id \\ nil) do
    # Use GenServer for coordinated access
    GenServer.call(__MODULE__, {:get_certificate, hostname, tenant_id}, 30_000)
  end

  # GenServer callback for certificate retrieval
  def handle_call({:get_certificate, hostname, tenant_id}, _from, state)
      when is_binary(hostname) and hostname != "" do
    # Validate hostname - must not contain invalid characters (except * for wildcards)
    invalid_chars = ["/", "\\", ":", "?", "\"", "<", ">", "|"]
    # Allow * only at the beginning for wildcard certificates (e.g., *.example.com)
    is_valid =
      cond do
        String.starts_with?(hostname, "*.") ->
          # Check the rest of the hostname after *.
          rest = String.slice(hostname, 2..-1//1)
          not String.contains?(rest, invalid_chars ++ ["*"])

        true ->
          not String.contains?(hostname, invalid_chars ++ ["*"])
      end

    if not is_valid do
      {:reply, {:error, :invalid_hostname}, state}
    else
      cert_name = get_cert_name_for_host(hostname)

      # Determine certificate directory
      cert_dir =
        if tenant_id do
          # Get active certificate ID from SettingsCache
          active_cert_id =
            case ReactiveProxy.SettingsCache.get_active_certificate_id(tenant_id) do
              :no_active_cert ->
                nil

              cert_id when not is_nil(cert_id) ->
                cert_id

              nil ->
                nil
            end

          if active_cert_id do
            # Build path directly to certificate directory
            ssl_base_dir = Path.dirname(storage_paths()[:ca_cert_file] || "priv/ssl/ca-cert.pem")

            Path.join([
              ssl_base_dir,
              "tenants",
              tenant_id,
              "certificates",
              "cert-#{active_cert_id}",
              "domains"
            ])
          else
            # No active certificate, fall back to system cert directory

            certs_dir()
          end
        else
          # No tenant, use system cert directory
          certs_dir()
        end

      # Ensure directory exists
      File.mkdir_p!(cert_dir)

      # Sanitize filename for storage
      safe_cert_name = sanitize_filename(cert_name)
      cert_file = Path.join(cert_dir, "#{safe_cert_name}.pem")
      key_file = Path.join(cert_dir, "#{safe_cert_name}-key.pem")

      result =
        if File.exists?(cert_file) and File.exists?(key_file) do
          # Certificate exists, return just the paths
          {:ok, cert_file, key_file}
        else
          # Generate new certificate - pass safe_cert_name for file operations
          case generate_domain_certificate_for_name(hostname, safe_cert_name, tenant_id, state) do
            {:ok, {_private_key, _cert_der, cert_path, key_path}} ->
              # Return just the paths from the generated certificate
              {:ok, cert_path, key_path}

            error ->
              error
          end
        end

      {:reply, result, state}
    end
  end

  # Handle invalid hostname inputs
  def handle_call({:get_certificate, _hostname, _tenant_id}, _from, state) do
    {:reply, {:error, :invalid_hostname}, state}
  end

  # Removed cache miss handler functions - no longer needed

  # Handle cleanup of temporary files
  def handle_info({:cleanup_temp_files, files}, state) do
    Enum.each(files, &File.rm/1)
    {:noreply, state}
  end

  # Removed load_and_cache_certificate function - no longer caching certificate data

  @doc """
  Get the CA certificate content for client installation
  """
  def get_ca_certificate do
    case File.read(ca_cert_file()) do
      {:ok, content} -> {:ok, content}
      {:error, reason} -> {:error, "Failed to read CA certificate: #{reason}"}
    end
  end

  @doc """
  Validate all existing certificates and check for issues
  """
  def validate_certificates do
    issues = []

    # Check CA certificate
    ca_issues = validate_ca_certificate()
    issues = issues ++ ca_issues

    # Check all domain certificates
    cert_files =
      Path.wildcard(Path.join(certs_dir(), "*.pem"))
      |> Enum.reject(&String.contains?(&1, "-key.pem"))

    cert_issues = Enum.flat_map(cert_files, &validate_domain_certificate/1)
    issues = issues ++ cert_issues

    # Check for serial number conflicts
    serial_issues = check_serial_conflicts(cert_files)
    issues = issues ++ serial_issues

    if issues == [] do
      {:ok, "All certificates valid"}
    else
      {:error, issues}
    end
  end

  @doc """
  Recover serial file from existing certificates
  """
  def recover_serial_file do
    cert_files =
      Path.wildcard(Path.join(certs_dir(), "*.pem"))
      |> Enum.reject(&String.contains?(&1, "-key.pem"))

    max_serial =
      cert_files
      |> Enum.map(&get_certificate_serial/1)
      |> Enum.reject(&is_nil/1)
      |> Enum.map(&String.to_integer(&1, 16))
      |> Enum.max(fn -> 0 end)

    # Next serial should be max + 1
    next_serial = max_serial + 1
    # OpenSSL requires at least 2 hex digits, pad with zeros
    next_serial_hex =
      Integer.to_string(next_serial, 16) |> String.upcase() |> String.pad_leading(2, "0")

    # Backup current serial file if it exists
    if File.exists?(serial_file()) do
      File.copy!(serial_file(), serial_backup_file())
    end

    # Write new serial file
    File.write!(serial_file(), next_serial_hex <> "\n")
    Logger.info("Recovered serial file with next serial: #{next_serial_hex}")

    {:ok, next_serial_hex}
  end

  # Private functions

  # Sanitize a string to be safe for use as a filename
  defp sanitize_filename(name) do
    # Replace problematic characters with underscores
    name
    |> String.replace("/", "_")
    |> String.replace("\\", "_")
    |> String.replace(":", "_")
    |> String.replace("*", "_")
    |> String.replace("?", "_")
    |> String.replace("\"", "_")
    |> String.replace("<", "_")
    |> String.replace(">", "_")
    |> String.replace("|", "_")
  end

  defp validate_and_repair_serial_file do
    cond do
      not File.exists?(serial_file()) ->
        Logger.warning("Serial file missing, recovering from certificates...")
        recover_serial_file()

      true ->
        case File.read(serial_file()) do
          {:ok, content} ->
            # Validate format (should be hex string)
            serial = String.trim(content)

            if Regex.match?(~r/^[0-9A-Fa-f]+$/, serial) do
              # Backup the valid serial file
              File.copy!(serial_file(), serial_backup_file())
              :ok
            else
              Logger.error("Invalid serial file format: #{inspect(serial)}, recovering...")
              recover_serial_file()
            end

          {:error, reason} ->
            Logger.error("Failed to read serial file: #{reason}, recovering...")
            recover_serial_file()
        end
    end
  end

  defp validate_ca_certificate do
    issues = []

    # Check if CA files exist
    issues =
      if not File.exists?(ca_cert_file()) do
        ["CA certificate file missing" | issues]
      else
        issues
      end

    issues =
      if not File.exists?(ca_key_file()) do
        ["CA key file missing" | issues]
      else
        issues
      end

    # Try to load and validate CA certificate
    if File.exists?(ca_cert_file()) do
      case validate_certificate_file(ca_cert_file()) do
        {:error, msg} -> ["CA cert: #{msg}" | issues]
        _ -> issues
      end
    else
      issues
    end
  end

  defp validate_domain_certificate(cert_file) do
    cert_name = Path.basename(cert_file, ".pem")
    key_file = Path.join(certs_dir(), "#{cert_name}-key.pem")
    issues = []

    # Check if key file exists
    issues =
      if not File.exists?(key_file) do
        ["Missing key for #{cert_name}" | issues]
      else
        issues
      end

    # Validate certificate
    case validate_certificate_file(cert_file) do
      {:error, msg} -> ["#{cert_name}: #{msg}" | issues]
      _ -> issues
    end

    issues
  end

  defp validate_certificate_file(cert_file) do
    case System.cmd("openssl", ["x509", "-in", cert_file, "-noout", "-checkend", "0"],
           stderr_to_stdout: true
         ) do
      {_, 0} ->
        :ok

      {output, _} ->
        if String.contains?(output, "expired") do
          {:error, "Certificate expired"}
        else
          {:error, "Certificate invalid: #{output}"}
        end
    end
  end

  defp check_serial_conflicts(cert_files) do
    serials =
      cert_files
      |> Enum.map(fn file -> {file, get_certificate_serial(file)} end)
      |> Enum.reject(fn {_, serial} -> is_nil(serial) end)

    # Group by serial to find duplicates
    grouped = Enum.group_by(serials, fn {_, serial} -> serial end, fn {file, _} -> file end)

    conflicts =
      grouped
      |> Enum.filter(fn {_, files} -> length(files) > 1 end)
      |> Enum.map(fn {serial, files} ->
        "Serial conflict #{serial}: #{Enum.join(files, ", ")}"
      end)

    conflicts
  end

  defp get_certificate_serial(cert_file) do
    case System.cmd("openssl", ["x509", "-in", cert_file, "-noout", "-serial"],
           stderr_to_stdout: true
         ) do
      {output, 0} ->
        # Extract serial from output like "serial=3B11FF..."
        case Regex.run(~r/serial=([0-9A-Fa-f]+)/, output) do
          [_, serial] -> serial
          _ -> nil
        end

      _ ->
        nil
    end
  end

  defp backup_serial_file do
    if File.exists?(serial_file()) do
      timestamp = :os.system_time(:second)
      backup_file = "#{serial_file()}.#{timestamp}"
      File.copy!(serial_file(), backup_file)
      # Keep only the latest backup
      File.copy!(backup_file, serial_backup_file())
      File.rm!(backup_file)
    end
  end

  # Removed unused atomic_write_serial function

  @doc """
  Activates a tenant certificate by creating/updating the active symlink.
  This is called when a certificate is activated via the UI.
  """
  def activate_tenant_certificate(tenant_id, certificate_id) do
    ssl_base_dir = Path.dirname(storage_paths()[:ca_cert_file] || "priv/ssl/ca-cert.pem")
    tenant_base_dir = Path.join(ssl_base_dir, "tenants/#{tenant_id}")
    certificates_dir = Path.join(tenant_base_dir, "certificates")
    cert_dir = Path.join(certificates_dir, "cert-#{certificate_id}")

    Logger.info("Activating certificate #{certificate_id} for tenant #{tenant_id}")

    # First, get the certificate from the database to write its files
    case ReactiveProxy.SSL.TenantCertificate.get_by_id(%{id: certificate_id}, authorize?: false) do
      {:ok, tenant_cert} when not is_nil(tenant_cert) ->
        # Ensure certificate directory exists and write files
        File.mkdir_p!(cert_dir)

        ca_cert_path = Path.join(cert_dir, "ca.pem")
        ca_key_path = Path.join(cert_dir, "ca-key.pem")
        serial_file_path = Path.join(cert_dir, "ca-cert.srl")

        # Write certificate files
        File.write!(ca_cert_path, tenant_cert.ca_cert_pem)

        # Decrypt and write key
        tenant_iding = tenant_id

        {:ok, decrypted_key} =
          ReactiveProxy.SSL.CertificateHelper.decrypt_private_key(
            tenant_cert.ca_key_pem_encrypted,
            tenant_iding
          )

        File.write!(ca_key_path, decrypted_key)
        File.chmod!(ca_key_path, 0o600)

        # Reset serial number file
        File.write!(serial_file_path, "01\n")

        # Refresh settings cache to include the newly activated certificate
        ReactiveProxy.SettingsCache.refresh()

        Logger.info(
          "Successfully activated certificate #{certificate_id} for tenant #{tenant_id}"
        )

        :ok

      _ ->
        Logger.error("Certificate #{certificate_id} not found for tenant #{tenant_id}")
        {:error, "Certificate not found"}
    end
  end

  @doc """
  Deactivates a tenant certificate by clearing the cache.
  Certificate files are kept on disk for potential reactivation.
  """
  def deactivate_tenant_certificate(tenant_id) do
    Logger.info("Deactivating certificate for tenant #{tenant_id}")

    # Refresh settings cache to reflect the deactivated certificate
    ReactiveProxy.SettingsCache.refresh()

    Logger.info(
      "Tenant certificate deactivated for tenant #{tenant_id}. Certificate files preserved on disk."
    )
  end

  @doc """
  Permanently deletes a tenant certificate from disk.
  This removes the certificate files.
  """
  def delete_tenant_certificate(tenant_id, certificate_id) do
    ssl_base_dir = Path.dirname(storage_paths()[:ca_cert_file] || "priv/ssl/ca-cert.pem")
    tenant_base_dir = Path.join(ssl_base_dir, "tenants/#{tenant_id}")
    certificates_dir = Path.join(tenant_base_dir, "certificates")
    cert_dir = Path.join(certificates_dir, "cert-#{certificate_id}")

    Logger.info("Permanently deleting certificate #{certificate_id} for tenant #{tenant_id}")

    # Check if the certificate directory exists
    if File.exists?(cert_dir) do
      Logger.info("Found certificate directory, removing: #{cert_dir}")

      case File.rm_rf(cert_dir) do
        {:ok, _} ->
          Logger.info("Successfully removed certificate files for #{certificate_id}")

        {:error, reason, _} ->
          Logger.error("Failed to remove certificate files: #{inspect(reason)}")
          raise "Failed to delete certificate #{certificate_id}: #{inspect(reason)}"
      end
    else
      Logger.warning("Certificate directory does not exist: #{cert_dir}")
    end

    # Refresh settings cache to reflect the deleted certificate
    ReactiveProxy.SettingsCache.refresh()

    Logger.info("Permanently deleted certificate #{certificate_id} for tenant #{tenant_id}")
  end

  @doc """
  Get the certificate name to use for a given hostname.
  Implements wildcard logic to reduce certificate count.
  """
  def get_cert_name_for_host(hostname) do
    # Extract the base domain for wildcard certificate
    # For complex multi-level subdomains, we need to be more careful
    # Examples:
    # - "www.google.com" -> "wildcard.google.com"
    # - "mail.google.com" -> "wildcard.google.com"
    # - "mq-eu-central-1.eu1.anypoint.mulesoft.com" -> use exact hostname (too complex for wildcard)
    # - "google.com" -> "google.com"
    # - "localhost" -> "localhost"
    # - IP addresses -> use as-is

    cond do
      # Check if it's an IP address
      is_ip_address?(hostname) ->
        hostname

      # Check if it's localhost or a local domain
      hostname in ["localhost", "127.0.0.1", "::1"] ->
        hostname

      # For regular domains, use wildcard for subdomains
      true ->
        parts = String.split(hostname, ".")

        case length(parts) do
          1 ->
            # Single word hostname (e.g., "localhost")
            hostname

          2 ->
            # Base domain (e.g., "google.com")
            hostname

          3 ->
            # Single-level subdomain (e.g., "www.google.com", "api-v2-staging.google.com")
            # ALWAYS use wildcard for single-level subdomains, regardless of complexity
            base_domain = parts |> Enum.take(-2) |> Enum.join(".")
            "wildcard.#{base_domain}"

          _ ->
            # Multi-level subdomain (e.g., "mq-eu-central-1.eu1.anypoint.mulesoft.com")
            # Wildcards don't work for multi-level (*.example.com won't match sub.sub.example.com)
            # So we must use exact hostname for these
            hostname
        end
    end
  end

  defp is_ip_address?(hostname) do
    # Check for IPv4
    case :inet.parse_ipv4_address(String.to_charlist(hostname)) do
      {:ok, _} ->
        true

      {:error, _} ->
        # Check for IPv6
        case :inet.parse_ipv6_address(String.to_charlist(hostname)) do
          {:ok, _} -> true
          {:error, _} -> false
        end
    end
  end

  defp generate_ca_certificate do
    Logger.info("Generating CA certificate using openssl...")

    # Create a config file for the CA with proper extensions
    ca_config = """
    [req]
    distinguished_name = req_distinguished_name
    x509_extensions = v3_ca

    [req_distinguished_name]

    [v3_ca]
    subjectKeyIdentifier = hash
    authorityKeyIdentifier = keyid:always,issuer
    basicConstraints = critical,CA:true
    keyUsage = critical, digitalSignature, keyCertSign, cRLSign
    """

    config_file = Path.join(Path.dirname(ca_cert_file()), "ca.conf")
    File.write!(config_file, ca_config)

    # Use system openssl to generate certificates (more reliable)
    System.cmd("openssl", [
      "req",
      "-x509",
      "-newkey",
      "rsa:2048",
      "-keyout",
      ca_key_file(),
      "-out",
      ca_cert_file(),
      "-days",
      to_string(@ca_validity_days),
      "-nodes",
      "-config",
      config_file,
      "-subj",
      "/C=US/ST=CA/L=San Francisco/O=ReactiveProxy/CN=ReactiveProxy Root CA"
    ])

    # Clean up config file
    File.rm(config_file)

    Logger.info("Generated new CA certificate at #{ca_cert_file()}")
    Logger.info("Install #{ca_cert_file()} as a trusted root certificate on client devices")

    load_ca_certificate()
  end

  defp generate_domain_certificate_for_name(hostname, cert_name, tenant_id, state) do
    # Get CA certificate and key paths for signing
    {ca_cert_file_path, ca_key_file_path} = get_ca_paths_for_tenant(tenant_id, state)

    try do
      generate_domain_certificate_with_ca(
        hostname,
        cert_name,
        ca_cert_file_path,
        ca_key_file_path,
        tenant_id
      )
    rescue
      e in File.Error ->
        Logger.error("File system error during certificate generation: #{inspect(e)}")
        {:error, {:file_system_error, e.reason}}

      e ->
        Logger.error("Unexpected error during certificate generation: #{inspect(e)}")
        {:error, {:generation_failed, e}}
    end
  end

  defp generate_domain_certificate_with_ca(
         hostname,
         cert_name,
         ca_cert_file_val,
         ca_key_file_val,
         tenant_id
       ) do
    # Store domain certificates in tenant-specific directory if tenant_id is provided
    cert_dir =
      if tenant_id do
        # Get active certificate ID from SettingsCache to determine where to store domain cert
        active_cert_id =
          case ReactiveProxy.SettingsCache.get_active_certificate_id(tenant_id) do
            :no_active_cert -> nil
            cert_id -> cert_id
          end

        if active_cert_id do
          # Store in the active certificate's domains directory
          ssl_base_dir = Path.dirname(storage_paths()[:ca_cert_file] || "priv/ssl/ca-cert.pem")

          tenant_cert_dir =
            Path.join([
              ssl_base_dir,
              "tenants",
              tenant_id,
              "certificates",
              "cert-#{active_cert_id}",
              "domains"
            ])

          File.mkdir_p!(tenant_cert_dir)
          tenant_cert_dir
        else
          # No active certificate, fall back to system cert directory

          certs_dir()
        end
      else
        # Fall back to system cert directory if no tenant
        certs_dir()
      end

    # cert_name is already sanitized by caller
    key_file = Path.join(cert_dir, "#{cert_name}-key.pem")
    cert_file = Path.join(cert_dir, "#{cert_name}.pem")
    csr_file = Path.join(cert_dir, "#{cert_name}.csr")
    config_file = Path.join(cert_dir, "#{cert_name}.conf")

    # Determine the SAN entries based on cert_name
    san_entries =
      if String.starts_with?(cert_name, "wildcard.") do
        # Extract base domain from wildcard cert name
        base_domain = String.replace_prefix(cert_name, "wildcard.", "")
        # Include wildcard, base domain, and common subdomains for better compatibility
        # This mirrors mitmproxy's approach of including multiple SANs
        "DNS:*.#{base_domain}, DNS:#{base_domain}, DNS:www.#{base_domain}"
      else
        # For non-wildcard, include the hostname and www variant if applicable
        if String.starts_with?(hostname, "www.") do
          "DNS:#{hostname}, DNS:#{String.replace_prefix(hostname, "www.", "")}"
        else
          "DNS:#{hostname}, DNS:www.#{hostname}"
        end
      end

    # Determine the CN (Common Name) for the certificate
    # mitmproxy validates CN must be < 64 chars
    cn =
      if String.starts_with?(cert_name, "wildcard.") do
        base_domain = String.replace_prefix(cert_name, "wildcard.", "")
        cn_candidate = "*.#{base_domain}"
        # Validate CN length (must be < 64 chars per X.509 spec)
        if String.length(cn_candidate) >= 64 do
          # Use just the base domain if wildcard is too long
          base_domain
        else
          cn_candidate
        end
      else
        # Use the actual hostname for CN, truncate if too long
        if String.length(hostname) >= 64 do
          String.slice(hostname, 0, 63)
        else
          hostname
        end
      end

    # Create config file for certificate extensions
    config_content = """
    [v3_req]
    keyUsage = critical, digitalSignature, keyEncipherment, dataEncipherment
    extendedKeyUsage = serverAuth
    subjectAltName = #{san_entries}
    """

    # Try to write config file, handle errors gracefully
    File.write!(config_file, config_content)

    # Generate private key
    System.cmd("openssl", ["genrsa", "-out", key_file, "2048"])

    # Generate CSR
    System.cmd("openssl", [
      "req",
      "-new",
      "-key",
      key_file,
      "-out",
      csr_file,
      "-subj",
      "/C=US/ST=CA/L=San Francisco/O=Proxy/CN=#{cn}"
    ])

    # Sign certificate with CA (with serial file protection)
    # Use tenant-specific serial file only if tenant has an active certificate
    serial_file_path =
      if tenant_id do
        # Get active certificate ID from SettingsCache
        active_cert_id =
          case ReactiveProxy.SettingsCache.get_active_certificate_id(tenant_id) do
            :no_active_cert -> nil
            cert_id -> cert_id
          end

        if active_cert_id do
          # Use tenant-specific serial file
          ssl_base_dir = Path.dirname(storage_paths()[:ca_cert_file] || "priv/ssl/ca-cert.pem")

          cert_dir =
            Path.join([
              ssl_base_dir,
              "tenants",
              tenant_id,
              "certificates",
              "cert-#{active_cert_id}"
            ])

          tenant_serial_file = Path.join(cert_dir, "ca-cert.srl")
          # Ensure serial file exists for tenant
          unless File.exists?(tenant_serial_file) do
            File.write!(tenant_serial_file, "01\n")
          end

          tenant_serial_file
        else
          # No active certificate, use system serial
          backup_serial_file()
          serial_file()
        end
      else
        # Use system serial file
        backup_serial_file()
        serial_file()
      end

    serial_args = ["-CAserial", serial_file_path]

    {output, exit_code} =
      System.cmd(
        "openssl",
        [
          "x509",
          "-req",
          "-in",
          csr_file,
          "-CA",
          ca_cert_file_val,
          "-CAkey",
          ca_key_file_val
        ] ++
          serial_args ++
          [
            "-out",
            cert_file,
            "-days",
            to_string(@cert_validity_days),
            "-extensions",
            "v3_req",
            "-extfile",
            config_file
          ],
        stderr_to_stdout: true
      )

    if exit_code != 0 do
      Logger.error("Certificate signing failed: #{output}")
      # Try to recover serial file and retry once
      recover_serial_file()

      {output2, exit_code2} =
        System.cmd(
          "openssl",
          [
            "x509",
            "-req",
            "-in",
            csr_file,
            "-CA",
            ca_cert_file(),
            "-CAkey",
            ca_key_file()
          ] ++
            serial_args ++
            [
              "-out",
              cert_file,
              "-days",
              to_string(@cert_validity_days),
              "-extensions",
              "v3_req",
              "-extfile",
              config_file
            ],
          stderr_to_stdout: true
        )

      if exit_code2 != 0 do
        raise "Certificate signing failed after recovery: #{output2}"
      end
    end

    # Clean up temporary files
    File.rm(csr_file)
    File.rm(config_file)

    load_domain_certificate(cert_name, cert_dir)
  end

  defp load_ca_certificate do
    # Load CA private key (handle both RSA and PKCS#8 formats)
    {:ok, ca_key_pem} = File.read(ca_key_file())

    # Improved error handling for PEM decoding
    ca_key =
      case :public_key.pem_decode(ca_key_pem) do
        [{:RSAPrivateKey, key_der, _}] ->
          :public_key.der_decode(:RSAPrivateKey, key_der)

        [{:PrivateKeyInfo, key_der, _}] ->
          :public_key.der_decode(:PrivateKeyInfo, key_der)

        [] ->
          raise "Empty PEM decode result for CA private key"

        other ->
          raise "Unsupported key format: #{inspect(other)}"
      end

    # Load CA certificate
    {:ok, ca_cert_pem} = File.read(ca_cert_file())

    ca_cert_der =
      case :public_key.pem_decode(ca_cert_pem) do
        [{:Certificate, cert_der, _}] ->
          cert_der

        [] ->
          raise "Empty PEM decode result for CA certificate"

        other ->
          raise "Unsupported certificate format: #{inspect(other)}"
      end

    ca_cert = :public_key.pkix_decode_cert(ca_cert_der, :otp)

    {ca_key, ca_cert}
  end

  # Get CA paths for a tenant, falling back to system CA if needed
  defp get_ca_paths_for_tenant(nil, _state) do
    # No tenant, use system CA
    {ca_cert_file(), ca_key_file()}
  end

  defp get_ca_paths_for_tenant(tenant_id, _state) do
    # Get active certificate ID from SettingsCache
    active_cert_id =
      case ReactiveProxy.SettingsCache.get_active_certificate_id(tenant_id) do
        :no_active_cert ->
          nil

        cert_id when not is_nil(cert_id) ->
          cert_id

        nil ->
          nil
      end

    if active_cert_id do
      # Build path directly to certificate CA files
      ssl_base_dir = Path.dirname(storage_paths()[:ca_cert_file] || "priv/ssl/ca-cert.pem")

      cert_dir =
        Path.join([
          ssl_base_dir,
          "tenants",
          tenant_id,
          "certificates",
          "cert-#{active_cert_id}"
        ])

      ca_cert_path = Path.join(cert_dir, "ca.pem")
      ca_key_path = Path.join(cert_dir, "ca-key.pem")

      # Verify files exist
      if File.exists?(ca_cert_path) and File.exists?(ca_key_path) do
        {ca_cert_path, ca_key_path}
      else
        Logger.warning(
          "CA files not found for active cert #{active_cert_id}, falling back to system CA"
        )

        {ca_cert_file(), ca_key_file()}
      end
    else
      # No active certificate, use system CA
      {ca_cert_file(), ca_key_file()}
    end
  end

  # Removed update_active_symlink function - no longer using symlinks

  # Removed migrate_existing_active_directory_if_needed - no longer using symlinks

  # Removed unused generate_domain_certificate backward compatibility wrapper

  defp load_domain_certificate(cert_name, cert_dir) do
    cert_dir = cert_dir || certs_dir()
    cert_file = Path.join(cert_dir, "#{cert_name}.pem")
    key_file = Path.join(cert_dir, "#{cert_name}-key.pem")

    # Load private key (handle both RSA and PKCS#8 formats)
    {:ok, key_pem} = File.read(key_file)

    # Improved error handling for PEM decoding
    private_key =
      case :public_key.pem_decode(key_pem) do
        [{:RSAPrivateKey, key_der, _}] ->
          :public_key.der_decode(:RSAPrivateKey, key_der)

        [{:PrivateKeyInfo, key_der, _}] ->
          :public_key.der_decode(:PrivateKeyInfo, key_der)

        [] ->
          raise "Empty PEM decode result for domain private key: #{cert_name}"

        other ->
          raise "Unsupported key format for #{cert_name}: #{inspect(other)}"
      end

    # Load certificate
    {:ok, cert_pem} = File.read(cert_file)

    cert_der =
      case :public_key.pem_decode(cert_pem) do
        [{:Certificate, certificate_der, _}] ->
          certificate_der

        [] ->
          raise "Empty PEM decode result for domain certificate: #{cert_name}"

        other ->
          raise "Unsupported certificate format for #{cert_name}: #{inspect(other)}"
      end

    # Return both the private key and the DER-encoded certificate
    # The DER format is what SSL expects for the cert option if passing data directly
    # But since we're using file paths, we return this for compatibility
    # Also return the file paths for the proxy server to use
    {:ok, {private_key, cert_der, cert_file, key_file}}
  end
end
