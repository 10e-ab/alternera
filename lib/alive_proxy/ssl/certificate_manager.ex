defmodule AliveProxy.SSL.CertificateManager do
  @moduledoc """
  Manages SSL certificates for MITM proxy functionality.
  Generates a root CA certificate and dynamically creates domain-specific certificates.
  """

  require Logger

  @ca_key_file "priv/ssl/ca-key.pem"
  @ca_cert_file "priv/ssl/ca-cert.pem"
  @certs_dir "priv/ssl/certs"

  # Certificate validity in days
  # 10 years
  @ca_validity_days 3650
  # 1 year
  @cert_validity_days 365

  @doc """
  Initialize the certificate manager by ensuring CA certificate exists
  """
  def init do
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
  """
  def get_certificate_for_domain(hostname) do
    cert_file = Path.join(@certs_dir, "#{hostname}.pem")
    key_file = Path.join(@certs_dir, "#{hostname}-key.pem")

    if File.exists?(cert_file) and File.exists?(key_file) do
      # Certificate exists, load it
      load_domain_certificate(hostname)
    else
      # Generate new certificate for this domain
      generate_domain_certificate(hostname)
    end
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

  # Private functions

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

  defp generate_domain_certificate(hostname) do
    Logger.debug("Generating certificate for domain: #{hostname}")

    key_file = Path.join(@certs_dir, "#{hostname}-key.pem")
    cert_file = Path.join(@certs_dir, "#{hostname}.pem")
    csr_file = Path.join(@certs_dir, "#{hostname}.csr")
    config_file = Path.join(@certs_dir, "#{hostname}.conf")

    # Create config file for certificate extensions
    File.write!(config_file, """
    [v3_req]
    keyUsage = critical, digitalSignature, keyEncipherment, dataEncipherment
    extendedKeyUsage = serverAuth
    subjectAltName = DNS:#{hostname}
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
      "/C=US/ST=CA/L=San Francisco/O=Proxy/CN=#{hostname}"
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

    Logger.debug("Generated certificate for #{hostname}")

    load_domain_certificate(hostname)
  end

  defp load_ca_certificate do
    # Load CA private key (handle both RSA and PKCS#8 formats)
    {:ok, ca_key_pem} = File.read(@ca_key_file)

    ca_key =
      case :public_key.pem_decode(ca_key_pem) do
        [{:RSAPrivateKey, ca_key_der, _}] ->
          :public_key.der_decode(:RSAPrivateKey, ca_key_der)

        [{:PrivateKeyInfo, ca_key_der, _}] ->
          :public_key.der_decode(:PrivateKeyInfo, ca_key_der)

        other ->
          throw({:unsupported_key_format, other})
      end

    # Load CA certificate
    {:ok, ca_cert_pem} = File.read(@ca_cert_file)
    [{:Certificate, ca_cert_der, _}] = :public_key.pem_decode(ca_cert_pem)
    ca_cert = :public_key.pkix_decode_cert(ca_cert_der, :otp)

    {ca_key, ca_cert}
  end

  defp load_domain_certificate(hostname) do
    cert_file = Path.join(@certs_dir, "#{hostname}.pem")
    key_file = Path.join(@certs_dir, "#{hostname}-key.pem")

    # Load private key (handle both RSA and PKCS#8 formats)
    {:ok, key_pem} = File.read(key_file)

    private_key =
      case :public_key.pem_decode(key_pem) do
        [{:RSAPrivateKey, key_der, _}] ->
          :public_key.der_decode(:RSAPrivateKey, key_der)

        [{:PrivateKeyInfo, key_der, _}] ->
          :public_key.der_decode(:PrivateKeyInfo, key_der)

        other ->
          throw({:unsupported_key_format, other})
      end

    # Load certificate
    {:ok, cert_pem} = File.read(cert_file)
    [{:Certificate, cert_der, _}] = :public_key.pem_decode(cert_pem)
    certificate = :public_key.pkix_decode_cert(cert_der, :otp)

    {:ok, {private_key, certificate}}
  end
end
