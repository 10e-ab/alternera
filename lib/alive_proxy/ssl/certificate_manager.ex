defmodule AliveProxy.SSL.CertificateManager do
  @moduledoc """
  Manages SSL certificates for MITM proxy functionality.
  Generates a root CA certificate and dynamically creates domain-specific certificates.
  Includes in-memory caching to avoid repeated disk reads.
  """

  require Logger

  @ca_key_file "priv/ssl/ca-key.pem"
  @ca_cert_file "priv/ssl/ca-cert.pem"
  @certs_dir "priv/ssl/certs"

  # ETS table for certificate caching
  @cert_cache_table :certificate_cache
  # Cache TTL in milliseconds (1 hour)
  @cache_ttl_ms 3_600_000

  # Certificate validity in days
  # 10 years
  @ca_validity_days 3650
  # 1 year
  @cert_validity_days 365

  @doc """
  Initialize the certificate manager by ensuring CA certificate exists
  """
  def init do
    # Create ETS table for certificate caching
    :ets.new(@cert_cache_table, [:named_table, :public, :set, {:read_concurrency, true}])
    Logger.info("Certificate cache initialized")

    # Ensure SSL directories exist
    File.mkdir_p!("priv/ssl")
    File.mkdir_p!(@certs_dir)

    # Generate CA certificate if it doesn't exist
    if not File.exists?(@ca_cert_file) or not File.exists?(@ca_key_file) do
      Logger.info("Generating new proxy CA certificate...")
      generate_ca_certificate()
    else
      Logger.info("Using existing proxy CA certificate")
    end

    {:ok, load_ca_certificate()}
  end

  @doc """
  Generate or retrieve a certificate for the given hostname
  Uses wildcard certificates for subdomains to reduce certificate count
  Includes in-memory caching to avoid repeated disk reads
  """
  def get_certificate_for_domain(hostname) do
    # RE-ADDING: Wildcard certificate logic for better certificate reuse
    cert_name = get_cert_name_for_host(hostname)

    # TEMPORARILY DISABLED CACHE - Always load from disk
    # case get_from_cache(cert_name) do
    #   {:ok, cached_cert} ->
    #     Logger.debug("Certificate cache HIT for #{cert_name}")
    #     {:ok, cached_cert}

    #   :not_found ->
    Logger.debug("Certificate loading from disk (cache disabled) for cert: #{cert_name}")
    cert_file = Path.join(@certs_dir, "#{cert_name}.pem")
    key_file = Path.join(@certs_dir, "#{cert_name}-key.pem")

    try do
      if File.exists?(cert_file) and File.exists?(key_file) do
        # Certificate exists, load it (cache disabled)
        result = load_domain_certificate(cert_name)

        case result do
          {:ok, cert_data} ->
            # CACHE DISABLED - not caching
            # put_in_cache(cert_name, cert_data)
            result

          error ->
            error
        end
      else
        # Generate new certificate for this domain/wildcard
        result = generate_domain_certificate_for_name(hostname, cert_name)

        case result do
          {:ok, cert_data} ->
            # CACHE DISABLED - not caching
            # put_in_cache(cert_name, cert_data)
            result

          error ->
            error
        end
      end
    rescue
      e in RuntimeError ->
        Logger.error("Certificate error for #{hostname}: #{e.message}")
        # Regenerate the certificate
        File.rm_rf(cert_file)
        File.rm_rf(key_file)

        try do
          generate_domain_certificate_for_name(hostname, cert_name)
        rescue
          error ->
            Logger.error("Failed to regenerate certificate for #{hostname}: #{inspect(error)}")
            # Return a fallback error
            {:error, "Certificate generation failed: #{Exception.message(error)}"}
        end
    catch
      {:invalid_certificate, msg} ->
        Logger.error("Certificate error for #{hostname}: #{msg}")
        # Regenerate the certificate
        File.rm_rf(cert_file)
        File.rm_rf(key_file)

        try do
          generate_domain_certificate(hostname)
        catch
          error ->
            Logger.error("Failed to regenerate certificate for #{hostname}: #{inspect(error)}")

            # Return a fallback error
            {:error, "Certificate generation failed"}
        end

      {:unsupported_certificate_format, format} ->
        Logger.error("Unsupported certificate format for #{hostname}: #{inspect(format)}")
        # Regenerate the certificate
        File.rm_rf(cert_file)
        File.rm_rf(key_file)

        try do
          generate_domain_certificate(hostname)
        catch
          error ->
            Logger.error("Failed to regenerate certificate for #{hostname}: #{inspect(error)}")

            # Return a fallback error
            {:error, "Certificate generation failed"}
        end

      {:unsupported_key_format, format} ->
        Logger.error("Unsupported key format for #{hostname}: #{inspect(format)}")
        # Regenerate the certificate
        File.rm_rf(cert_file)
        File.rm_rf(key_file)

        try do
          generate_domain_certificate(hostname)
        catch
          error ->
            Logger.error("Failed to regenerate certificate for #{hostname}: #{inspect(error)}")

            # Return a fallback error
            {:error, "Certificate generation failed"}
        end
    end

    # end # This was the closing for the :not_found case (cache disabled)
  end

  @doc """
  Get the CA certificate content for client installation
  """
  def get_ca_certificate do
    case File.read(@ca_cert_file) do
      {:ok, content} -> {:ok, content}
      {:error, reason} -> {:error, "Failed to read CA certificate: #{reason}"}
    end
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

    config_file = "priv/ssl/ca.conf"
    File.write!(config_file, ca_config)

    # Use system openssl to generate certificates (more reliable)
    System.cmd("openssl", [
      "req",
      "-x509",
      "-newkey",
      "rsa:2048",
      "-keyout",
      @ca_key_file,
      "-out",
      @ca_cert_file,
      "-days",
      to_string(@ca_validity_days),
      "-nodes",
      "-config",
      config_file,
      "-subj",
      "/C=US/ST=CA/L=San Francisco/O=AliveProxy/CN=AliveProxy Root CA"
    ])

    # Clean up config file
    File.rm(config_file)

    Logger.info("Generated new CA certificate at #{@ca_cert_file}")
    Logger.info("Install #{@ca_cert_file} as a trusted root certificate on client devices")

    load_ca_certificate()
  end

  defp generate_domain_certificate_for_name(hostname, cert_name) do
    Logger.debug("Generating certificate '#{cert_name}' for domain: #{hostname}")

    key_file = Path.join(@certs_dir, "#{cert_name}-key.pem")
    cert_file = Path.join(@certs_dir, "#{cert_name}.pem")
    csr_file = Path.join(@certs_dir, "#{cert_name}.csr")
    config_file = Path.join(@certs_dir, "#{cert_name}.conf")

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

    # Sign certificate with CA
    # Use existing serial file if it exists, create it only if missing
    serial_file = "priv/ssl/ca-cert.srl"

    serial_args =
      if File.exists?(serial_file) do
        ["-CAserial", serial_file]
      else
        ["-CAcreateserial"]
      end

    System.cmd(
      "openssl",
      [
        "x509",
        "-req",
        "-in",
        csr_file,
        "-CA",
        @ca_cert_file,
        "-CAkey",
        @ca_key_file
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
        ]
    )

    # Clean up temporary files
    File.rm(csr_file)
    File.rm(config_file)

    Logger.debug("Generated certificate '#{cert_name}' for #{hostname}")

    load_domain_certificate(cert_name)
  end

  defp load_ca_certificate do
    # Load CA private key (handle both RSA and PKCS#8 formats)
    {:ok, ca_key_pem} = File.read(@ca_key_file)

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
    {:ok, ca_cert_pem} = File.read(@ca_cert_file)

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

  # Backward compatibility wrapper
  defp generate_domain_certificate(hostname) do
    cert_name = get_cert_name_for_host(hostname)
    generate_domain_certificate_for_name(hostname, cert_name)
  end

  defp load_domain_certificate(cert_name) do
    cert_file = Path.join(@certs_dir, "#{cert_name}.pem")
    key_file = Path.join(@certs_dir, "#{cert_name}-key.pem")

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
