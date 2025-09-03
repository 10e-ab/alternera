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

  # ETS table for certificate caching
  @cert_cache_table :certificate_cache
  # Cache TTL in milliseconds (1 hour)
  @cache_ttl_ms 3_600_000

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
    # Create ETS table for certificate caching
    :ets.new(@cert_cache_table, [:named_table, :public, :set, {:read_concurrency, true}])
    Logger.info("Certificate cache initialized")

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
  def get_certificate_for_domain(hostname) do
    # Use GenServer for coordinated access
    GenServer.call(__MODULE__, {:get_certificate, hostname}, 30_000)
  end

  # GenServer callback for certificate retrieval
  def handle_call({:get_certificate, hostname}, _from, state) do
    cert_name = get_cert_name_for_host(hostname)

    # Check cache first
    case get_from_cache(cert_name) do
      {:ok, cached_cert} ->
        Logger.debug("Certificate cache HIT for #{cert_name}")
        {:reply, {:ok, cached_cert}, state}

      :not_found ->
        Logger.debug("Certificate cache MISS for cert: #{cert_name}")
        cert_file = Path.join(certs_dir(), "#{cert_name}.pem")
        key_file = Path.join(certs_dir(), "#{cert_name}-key.pem")

        result =
          if File.exists?(cert_file) and File.exists?(key_file) do
            # Certificate exists, load it
            load_and_cache_certificate(cert_name)
          else
            # Use atomics for locking certificate generation
            # This prevents multiple processes from generating the same cert
            lock_key = :erlang.phash2(cert_name)
            lock_index = rem(lock_key, 1) + 1

            case :atomics.compare_exchange(state.generation_lock, lock_index, 0, 1) do
              :ok ->
                # We got the lock, generate the certificate
                try do
                  result = generate_domain_certificate_for_name(hostname, cert_name)

                  # Cache the result if successful
                  case result do
                    {:ok, cert_data} ->
                      put_in_cache(cert_name, cert_data)
                      result

                    error ->
                      error
                  end
                after
                  # Release the lock
                  :atomics.put(state.generation_lock, lock_index, 0)
                end

              _ ->
                # Another process is generating, wait and retry
                Process.sleep(100)

                # Check if certificate now exists
                if File.exists?(cert_file) and File.exists?(key_file) do
                  load_and_cache_certificate(cert_name)
                else
                  # Wait a bit more and try loading again
                  Process.sleep(500)
                  load_and_cache_certificate(cert_name)
                end
            end
          end

        {:reply, result, state}
    end
  end

  # Helper function to load and cache certificate
  defp load_and_cache_certificate(cert_name) do
    cert_file = Path.join(certs_dir(), "#{cert_name}.pem")
    key_file = Path.join(certs_dir(), "#{cert_name}-key.pem")

    try do
      if File.exists?(cert_file) and File.exists?(key_file) do
        result = load_domain_certificate(cert_name)

        case result do
          {:ok, cert_data} ->
            # Cache the successfully loaded certificate
            put_in_cache(cert_name, cert_data)
            result

          error ->
            error
        end
      else
        {:error, "Certificate files not found after generation"}
      end
    rescue
      e in RuntimeError ->
        Logger.error("Certificate error for #{cert_name}: #{e.message}")
        # Regenerate the certificate
        File.rm_rf(cert_file)
        File.rm_rf(key_file)

        # Clear from cache
        :ets.delete(@cert_cache_table, cert_name)

        {:error, "Certificate loading failed: #{e.message}"}
    catch
      {:invalid_certificate, msg} ->
        Logger.error("Invalid certificate for #{cert_name}: #{msg}")
        File.rm_rf(cert_file)
        File.rm_rf(key_file)
        :ets.delete(@cert_cache_table, cert_name)
        {:error, "Invalid certificate: #{msg}"}

      {:unsupported_certificate_format, format} ->
        Logger.error("Unsupported certificate format for #{cert_name}: #{inspect(format)}")
        File.rm_rf(cert_file)
        File.rm_rf(key_file)
        :ets.delete(@cert_cache_table, cert_name)
        {:error, "Unsupported certificate format"}

      {:unsupported_key_format, format} ->
        Logger.error("Unsupported key format for #{cert_name}: #{inspect(format)}")
        File.rm_rf(cert_file)
        File.rm_rf(key_file)
        :ets.delete(@cert_cache_table, cert_name)
        {:error, "Unsupported key format"}
    end
  end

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
    next_serial_hex = Integer.to_string(next_serial, 16) |> String.upcase()

    # Backup current serial file if it exists
    if File.exists?(serial_file()) do
      File.copy!(serial_file(), serial_backup_file())
    end

    # Write new serial file
    File.write!(serial_file(), next_serial_hex <> "\n")
    Logger.info("Recovered serial file with next serial: #{next_serial_hex}")

    {:ok, next_serial_hex}
  end

  @doc """
  Clear the certificate cache (useful for testing or forced reload)
  """
  def clear_cache do
    :ets.delete_all_objects(@cert_cache_table)
    Logger.info("Certificate cache cleared")
  end

  @doc """
  Get cache statistics
  """
  def cache_stats do
    size = :ets.info(@cert_cache_table, :size)
    memory = :ets.info(@cert_cache_table, :memory)
    %{size: size, memory_words: memory}
  end

  # Private functions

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

  defp get_from_cache(cert_name) do
    case :ets.lookup(@cert_cache_table, cert_name) do
      [{^cert_name, cert_data, expiry}] ->
        now = System.monotonic_time(:millisecond)

        if now < expiry do
          {:ok, cert_data}
        else
          # Expired, remove from cache
          :ets.delete(@cert_cache_table, cert_name)
          :not_found
        end

      [] ->
        :not_found
    end
  end

  defp put_in_cache(cert_name, cert_data) do
    expiry = System.monotonic_time(:millisecond) + @cache_ttl_ms
    :ets.insert(@cert_cache_table, {cert_name, cert_data, expiry})
    :ok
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

  defp generate_domain_certificate_for_name(hostname, cert_name) do
    Logger.debug("Generating certificate '#{cert_name}' for domain: #{hostname}")

    key_file = Path.join(certs_dir(), "#{cert_name}-key.pem")
    cert_file = Path.join(certs_dir(), "#{cert_name}.pem")
    csr_file = Path.join(certs_dir(), "#{cert_name}.csr")
    config_file = Path.join(certs_dir(), "#{cert_name}.conf")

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
    File.write!(config_file, """
    [v3_req]
    keyUsage = critical, digitalSignature, keyEncipherment, dataEncipherment
    extendedKeyUsage = serverAuth
    subjectAltName = #{san_entries}
    """)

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
    # Backup serial file before use
    backup_serial_file()

    # Always use serial file (it's validated/created in init)
    serial_args = ["-CAserial", serial_file()]

    {output, exit_code} =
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

    Logger.debug("Generated certificate '#{cert_name}' for #{hostname}")

    load_domain_certificate(cert_name)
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

  # Removed unused generate_domain_certificate backward compatibility wrapper

  defp load_domain_certificate(cert_name) do
    cert_file = Path.join(certs_dir(), "#{cert_name}.pem")
    key_file = Path.join(certs_dir(), "#{cert_name}-key.pem")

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
    {:ok, {private_key, cert_der}}
  end
end
