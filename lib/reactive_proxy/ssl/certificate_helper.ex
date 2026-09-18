defmodule ReactiveProxy.SSL.CertificateHelper do
  @moduledoc """
  Helper functions for generating and managing tenant certificates.
  """

  require Logger

  # Generate a unique temporary directory path using UUID to prevent TOCTOU race conditions
  defp unique_temp_dir(prefix) do
    temp_dir = System.tmp_dir!()
    unique_id = Ecto.UUID.generate()
    Path.join(temp_dir, "#{prefix}_#{unique_id}")
  end

  @doc """
  Generate a new CA certificate for a tenant.
  Returns {:ok, %{cert_pem: String.t(), key_pem: String.t(), metadata: map()}} or {:error, reason}
  """
  def generate_ca_certificate(params) do
    # Create temporary directory for certificate generation
    # Using UUID instead of timestamp to prevent TOCTOU race conditions
    work_dir = unique_temp_dir("cert_gen")
    File.mkdir_p!(work_dir)

    cert_file = Path.join(work_dir, "ca-cert.pem")
    key_file = Path.join(work_dir, "ca-key.pem")
    config_file = Path.join(work_dir, "ca.conf")

    try do
      # Extract parameters
      validity_days = params[:validity_days] || 3650
      key_size = params[:key_size] || 2048
      country = params[:country] || "US"
      state = params[:state] || "CA"
      city = params[:city] || "San Francisco"
      organization = params[:organization] || "Organization"
      common_name = params[:common_name] || "#{organization} Root CA"

      # Create OpenSSL config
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

      File.write!(config_file, ca_config)

      # Generate certificate using OpenSSL
      {output, exit_code} =
        System.cmd(
          "openssl",
          [
            "req",
            "-x509",
            "-newkey",
            "rsa:#{key_size}",
            "-keyout",
            key_file,
            "-out",
            cert_file,
            "-days",
            to_string(validity_days),
            "-nodes",
            "-config",
            config_file,
            "-subj",
            "/C=#{country}/ST=#{state}/L=#{city}/O=#{organization}/CN=#{common_name}"
          ],
          stderr_to_stdout: true
        )

      if exit_code != 0 do
        {:error, "Certificate generation failed: #{output}"}
      else
        # Read generated files
        with {:ok, cert_pem} <- File.read(cert_file),
             {:ok, key_pem} <- File.read(key_file) do
          # Extract metadata
          metadata = extract_certificate_metadata(cert_pem)

          {:ok,
           %{
             cert_pem: cert_pem,
             key_pem: key_pem,
             metadata: metadata
           }}
        else
          {:error, reason} ->
            Logger.error("Failed to read generated certificate files: #{inspect(reason)}")
            {:error, "Failed to read generated certificate: #{inspect(reason)}"}
        end
      end
    rescue
      e ->
        {:error, "Certificate generation error: #{Exception.message(e)}"}
    after
      # Clean up temporary files
      File.rm_rf!(work_dir)
    end
  end

  @doc """
  Validate an uploaded certificate and key pair.
  Returns {:ok, metadata} or {:error, reason}
  """
  def validate_certificate_pair(cert_pem, key_pem) do
    # Using UUID instead of timestamp to prevent TOCTOU race conditions
    work_dir = unique_temp_dir("cert_validate")
    File.mkdir_p!(work_dir)

    cert_file = Path.join(work_dir, "cert.pem")
    key_file = Path.join(work_dir, "key.pem")

    try do
      File.write!(cert_file, cert_pem)
      File.write!(key_file, key_pem)

      # Check if certificate is valid
      {_, exit_code1} =
        System.cmd(
          "openssl",
          [
            "x509",
            "-in",
            cert_file,
            "-noout",
            "-text"
          ],
          stderr_to_stdout: true
        )

      if exit_code1 != 0 do
        {:error, "Invalid certificate format"}
      else
        # Check if key is valid
        {_, exit_code2} =
          System.cmd(
            "openssl",
            [
              "rsa",
              "-in",
              key_file,
              "-check",
              "-noout"
            ],
            stderr_to_stdout: true
          )

        if exit_code2 != 0 do
          {:error, "Invalid private key format"}
        else
          # Check if certificate and key match
          {cert_modulus, _} =
            System.cmd("openssl", [
              "x509",
              "-in",
              cert_file,
              "-modulus",
              "-noout"
            ])

          {key_modulus, _} =
            System.cmd("openssl", [
              "rsa",
              "-in",
              key_file,
              "-modulus",
              "-noout"
            ])

          if cert_modulus == key_modulus do
            # Check if it's a CA certificate
            {ca_check, _} =
              System.cmd("openssl", [
                "x509",
                "-in",
                cert_file,
                "-text",
                "-noout"
              ])

            if String.contains?(ca_check, "CA:TRUE") do
              metadata = extract_certificate_metadata(cert_pem)
              {:ok, metadata}
            else
              {:error, "Certificate is not a CA certificate"}
            end
          else
            {:error, "Certificate and private key do not match"}
          end
        end
      end
    rescue
      e ->
        {:error, "Validation error: #{Exception.message(e)}"}
    after
      File.rm_rf!(work_dir)
    end
  end

  @doc """
  Extract metadata from a PEM-encoded certificate.
  """
  def extract_certificate_metadata(cert_pem) do
    # Using UUID instead of timestamp to prevent TOCTOU race conditions
    temp_dir = System.tmp_dir!()
    unique_id = Ecto.UUID.generate()
    cert_file = Path.join(temp_dir, "cert_meta_#{unique_id}.pem")

    try do
      File.write!(cert_file, cert_pem)

      # Get subject
      {subject_output, _} =
        System.cmd("openssl", [
          "x509",
          "-in",
          cert_file,
          "-subject",
          "-noout",
          "-nameopt",
          "RFC2253"
        ])

      subject = parse_openssl_dn(subject_output)

      # Get issuer
      {issuer_output, _} =
        System.cmd("openssl", [
          "x509",
          "-in",
          cert_file,
          "-issuer",
          "-noout",
          "-nameopt",
          "RFC2253"
        ])

      issuer = parse_openssl_dn(issuer_output)

      # Get validity dates
      {dates_output, _} =
        System.cmd("openssl", [
          "x509",
          "-in",
          cert_file,
          "-dates",
          "-noout"
        ])

      {valid_from, valid_until} = parse_validity_dates(dates_output)

      # Get fingerprint
      {fingerprint_output, _} =
        System.cmd("openssl", [
          "x509",
          "-in",
          cert_file,
          "-fingerprint",
          "-sha256",
          "-noout"
        ])

      fingerprint = parse_fingerprint(fingerprint_output)

      # Get serial number
      {serial_output, _} =
        System.cmd("openssl", [
          "x509",
          "-in",
          cert_file,
          "-serial",
          "-noout"
        ])

      serial_number = parse_serial(serial_output)

      %{
        subject_info: subject,
        issuer_info: issuer,
        valid_from: valid_from,
        valid_until: valid_until,
        fingerprint: fingerprint,
        serial_number: serial_number
      }
    rescue
      error ->
        Logger.warning("Failed to extract certificate info: #{inspect(error)}")
        %{}
    after
      File.rm(cert_file)
    end
  end

  # Legacy envelope framing: IV ++ GCM tag ++ ciphertext, both 16 bytes.
  @legacy_iv_bytes 16
  @legacy_tag_bytes 16

  @doc """
  Encrypt a tenant CA private key with the Cloak vault.

  The ciphertext is whatever `ReactiveProxy.Vault.encrypt!/1` produces — the
  same envelope, under the same `CLOAK_KEY`, that already protects every other
  private key in the product (reverse-site, endpoint and upstream client keys).

  `tenant_id` is accepted for call-site symmetry and is deliberately unused. It
  used to derive the encryption key as `sha256("\#{secret_key_base}:\#{tenant_id}")`,
  which read as per-tenant isolation but was not: every derived key is
  computable from one shared `secret_key_base`, so anyone holding the database
  and that secret held all of them. What it did buy was a silent catastrophe —
  rotating `SECRET_KEY_BASE`, whose lifecycle is the cookie-signing secret's and
  not a CA's, left every tenant CA key permanently undecryptable.
  """
  @spec encrypt_private_key(binary(), String.t()) :: binary()
  def encrypt_private_key(key_pem, _tenant_id) when is_binary(key_pem) do
    ReactiveProxy.Vault.encrypt!(key_pem)
  end

  @doc """
  Decrypt a tenant CA private key, in either envelope.

  Reads both formats, dispatching on the tag header Cloak prepends:

    * `<<1, len>> <> "AES.GCM.V" <> _` — a vault ciphertext, the format
      `encrypt_private_key/2` writes today.
    * anything else — the legacy `secret_key_base`-derived envelope, decrypt
      only, for rows written before the vault migration.

  The dispatch is safe rather than a guess: a legacy blob opens with 16 random
  IV bytes, so hitting Cloak's fixed header by chance is a ~2^-96 event. Once
  `scripts/reencrypt_vault_rows.exs` reports no legacy rows on an instance, the
  fallback clause can go.

  Never raises. A `nil`, empty or truncated blob comes back as an error tuple:
  every caller is on the HTTPS interception path, and the previous bare binary
  match turned a malformed row into a `MatchError` mid-request.
  """
  @spec decrypt_private_key(binary() | nil, String.t()) :: {:ok, binary()} | {:error, atom()}
  def decrypt_private_key(nil, _tenant_id), do: {:error, :no_key_material}

  def decrypt_private_key(<<1, _len, "AES.GCM.V", _rest::binary>> = ciphertext, _tenant_id) do
    ReactiveProxy.Vault.safe_decrypt(ciphertext)
  end

  def decrypt_private_key(encrypted_key, tenant_id) when is_binary(encrypted_key) do
    legacy_decrypt_private_key(encrypted_key, tenant_id)
  end

  def decrypt_private_key(_other, _tenant_id), do: {:error, :malformed_envelope}

  defp legacy_decrypt_private_key(
         <<iv::binary-size(@legacy_iv_bytes), tag::binary-size(@legacy_tag_bytes),
           ciphertext::binary>>,
         tenant_id
       )
       when byte_size(ciphertext) > 0 do
    secret_key_base =
      Application.get_env(:reactive_proxy, ReactiveProxyWeb.Endpoint)[:secret_key_base]

    key = :crypto.hash(:sha256, "#{secret_key_base}:#{tenant_id}")

    case :crypto.crypto_one_time_aead(:aes_256_gcm, key, iv, ciphertext, "", tag, false) do
      plaintext when is_binary(plaintext) -> {:ok, plaintext}
      :error -> {:error, :decrypt_failed}
    end
  end

  defp legacy_decrypt_private_key(_malformed, _tenant_id), do: {:error, :malformed_envelope}

  # Private helper functions

  # The commands above ask for RFC 2253 (`-nameopt RFC2253`) rather than
  # leaving the format to whichever openssl the host has. The defaults differ
  # by build — OpenSSL 1.1 prints `C = US, O = Org`, OpenSSL 3 `C=US, O=Org`,
  # LibreSSL (the `/usr/bin/openssl` on macOS) `/C=US/O=Org` — and none of
  # them escapes a comma inside a value, so a real subject like
  # `O=Example, Inc.` split into `O => "Example"` plus a dropped fragment and
  # the wrong organisation was stored against the certificate. RFC 2253 is one
  # format everywhere and escapes its own separators, so this parses what the
  # certificate actually says.
  # Whitespace is stripped narrowly and never from a value. RFC 2253 escapes a
  # leading or trailing space as `\ ` precisely so it survives a trim, so
  # trimming the line (or the value) would eat the space and leave the
  # backslash dangling: `O=Acme\ ` came back as `Acme\` rather than `Acme `.
  # Only the line ending goes, plus whatever sits between the label and the
  # first RDN — LibreSSL prints `subject= CN=…` with a space there, OpenSSL
  # does not.
  defp parse_openssl_dn(output) do
    output
    |> String.trim_trailing("\n")
    |> String.trim_trailing("\r")
    |> String.replace(~r/\A\s*(subject|issuer)=[ \t]*/, "")
    |> split_rdns()
    |> Enum.map(&split_attribute/1)
    |> Enum.reject(&is_nil/1)
    |> Map.new()
  end

  # Split on the separators the encoder did NOT escape; `\,` stays part of its
  # value and `unescape_rfc2253/1` puts it back below.
  defp split_rdns(dn) do
    dn
    |> do_split_rdns("", [])
    |> Enum.reverse()
    |> Enum.reject(&(&1 == ""))
  end

  defp do_split_rdns(<<>>, current, parts), do: [current | parts]

  defp do_split_rdns(<<?\\, char, rest::binary>>, current, parts),
    do: do_split_rdns(rest, current <> <<?\\, char>>, parts)

  defp do_split_rdns(<<char, rest::binary>>, current, parts) when char in [?,, ?+],
    do: do_split_rdns(rest, "", [current | parts])

  defp do_split_rdns(<<char, rest::binary>>, current, parts),
    do: do_split_rdns(rest, current <> <<char>>, parts)

  # The attribute type is unescaped by construction, so it may be trimmed; the
  # value may not be (see `parse_openssl_dn/1`).
  defp split_attribute(rdn) do
    case String.split(rdn, "=", parts: 2) do
      [key, value] -> {String.trim(key), unescape_rfc2253(value)}
      _ -> nil
    end
  end

  @hex ~c"0123456789abcdefABCDEF"

  defp unescape_rfc2253(value), do: unescape_rfc2253(value, "")

  defp unescape_rfc2253(<<>>, acc), do: acc

  # `\XX` encodes one raw byte (RFC 2253 escapes non-ASCII as UTF-8 bytes),
  # so it is appended as a byte rather than as a codepoint.
  defp unescape_rfc2253(<<?\\, a, b, rest::binary>>, acc) when a in @hex and b in @hex,
    do: unescape_rfc2253(rest, acc <> <<String.to_integer(<<a, b>>, 16)>>)

  defp unescape_rfc2253(<<?\\, char, rest::binary>>, acc),
    do: unescape_rfc2253(rest, acc <> <<char>>)

  defp unescape_rfc2253(<<char, rest::binary>>, acc),
    do: unescape_rfc2253(rest, acc <> <<char>>)

  defp parse_validity_dates(output) do
    # Parse output like:
    # notBefore=Jan  1 00:00:00 2024 GMT
    # notAfter=Jan  1 00:00:00 2025 GMT
    lines = String.split(output, "\n", trim: true)

    valid_from =
      lines
      |> Enum.find(&String.starts_with?(&1, "notBefore="))
      |> parse_date_line()

    valid_until =
      lines
      |> Enum.find(&String.starts_with?(&1, "notAfter="))
      |> parse_date_line()

    {valid_from, valid_until}
  end

  defp parse_date_line(nil), do: nil

  defp parse_date_line(line) do
    # Parse OpenSSL date format to DateTime
    date_str = String.replace(line, ~r/^not(Before|After)=/, "")

    # This is a simplified parser - in production you'd want more robust parsing
    case parse_openssl_date(date_str) do
      {:ok, datetime} -> datetime
      _ -> nil
    end
  end

  @month_map %{
    "Jan" => 1,
    "Feb" => 2,
    "Mar" => 3,
    "Apr" => 4,
    "May" => 5,
    "Jun" => 6,
    "Jul" => 7,
    "Aug" => 8,
    "Sep" => 9,
    "Oct" => 10,
    "Nov" => 11,
    "Dec" => 12
  }

  defp parse_openssl_date(date_str) do
    # Parse format like "Jan  1 00:00:00 2024 GMT"
    [month_str, day, time, year, _tz] = String.split(date_str, " ", trim: true)
    month = Map.get(@month_map, month_str)
    [hour, minute, second] = String.split(time, ":")

    build_datetime(year, month, day, hour, minute, second)
  rescue
    _ -> {:error, "Invalid date format"}
  end

  defp build_datetime(year, month, day, hour, minute, second) do
    DateTime.new!(
      Date.new!(String.to_integer(year), month, String.to_integer(day)),
      Time.new!(String.to_integer(hour), String.to_integer(minute), String.to_integer(second))
    )
    |> then(&{:ok, &1})
  end

  defp parse_fingerprint(output) do
    output
    |> String.trim()
    |> String.replace(~r/^SHA256 Fingerprint=/, "")
    |> String.replace(":", "")
  end

  defp parse_serial(output) do
    output
    |> String.trim()
    |> String.replace(~r/^serial=/, "")
  end
end
