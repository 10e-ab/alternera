defmodule ReactiveProxy.SSL.CertificateExtractor do
  @moduledoc """
  Extract SSL certificates from remote hosts.

  Connects to a host and retrieves its SSL certificate chain,
  useful for adding server certificates to the trust store.
  """

  require Logger

  @doc """
  Extract certificate information from PEM-encoded certificate data.

  ## Parameters
    - pem_data: PEM-encoded certificate string

  ## Examples

      iex> extract_from_pem("-----BEGIN CERTIFICATE-----\n...")
      {:ok, %{
        pem: "-----BEGIN CERTIFICATE-----\n...",
        subject: "CN=example.com",
        issuer: "CN=DigiCert SHA2 Secure Server CA",
        valid_from: ~U[2023-01-01 00:00:00Z],
        valid_until: ~U[2024-01-01 00:00:00Z]
      }}
  """
  def extract_from_pem(pem_data) when is_binary(pem_data) do
    try do
      # Decode PEM to DER
      case :public_key.pem_decode(pem_data) do
        [{:Certificate, cert_der, :not_encrypted}] ->
          parse_certificate(cert_der)

        [] ->
          {:error, "No certificate found in PEM data"}

        _ ->
          {:error, "Invalid PEM format"}
      end
    rescue
      error ->
        Logger.error("Failed to decode PEM certificate: #{inspect(error)}")
        {:error, "Failed to decode PEM certificate"}
    end
  end

  @doc """
  Extract the server certificate from a remote host.

  Note: Due to limitations in the Erlang SSL API, only the server certificate
  can be extracted. The full certificate chain (including intermediates and root CA)
  is not available through :ssl.peercert/1.

  ## Parameters
    - host: Hostname to connect to
    - port: Port number (default 443)
    - timeout: Connection timeout in ms (default 10000)

  ## Examples

      iex> extract_from_host("example.com")
      {:ok, %{
        pem: "-----BEGIN CERTIFICATE-----\n...",
        subject: "CN=example.com",
        issuer: "CN=DigiCert SHA2 Secure Server CA",
        valid_from: ~U[2023-01-01 00:00:00Z],
        valid_until: ~U[2024-01-01 00:00:00Z]
      }}
  """
  def extract_from_host(host, port \\ 443, timeout \\ 10_000) do
    with {:ok, cert_der} <- connect_and_get_cert(host, port, timeout),
         {:ok, cert_info} <- parse_certificate(cert_der) do
      {:ok, cert_info}
    else
      {:error, reason} when is_atom(reason) or is_tuple(reason) ->
        Logger.error("Failed to extract certificate from #{host}:#{port}: #{inspect(reason)}")
        {:error, format_connection_error(reason)}

      {:error, reason} ->
        Logger.error("Failed to extract certificate from #{host}:#{port}: #{inspect(reason)}")
        {:error, reason}
    end
  end

  # Connect to host and retrieve the server certificate
  defp connect_and_get_cert(host, port, timeout) do
    host_charlist = String.to_charlist(host)

    ssl_opts = [
      verify: :verify_none,
      server_name_indication: host_charlist,
      customize_hostname_check: [
        match_fun: fn _, _ -> true end
      ]
    ]

    case :ssl.connect(host_charlist, port, ssl_opts, timeout) do
      {:ok, socket} ->
        result = :ssl.peercert(socket)
        :ssl.close(socket)
        result

      {:error, reason} ->
        {:error, reason}
    end
  end

  # Parse DER certificate and extract information
  defp parse_certificate(cert_der) do
    try do
      cert = :public_key.pkix_decode_cert(cert_der, :otp)
      pem = :public_key.pem_encode([{:Certificate, cert_der, :not_encrypted}])

      tbs_cert = elem(cert, 1)
      issuer = extract_issuer(tbs_cert)
      validity = elem(tbs_cert, 5)
      subject = extract_subject(tbs_cert)
      {valid_from, valid_until} = extract_validity(validity)

      # Extract serial number
      serial_number = elem(tbs_cert, 2) |> Integer.to_string()

      # Calculate SHA256 fingerprint
      fingerprint = :crypto.hash(:sha256, cert_der) |> Base.encode16(case: :lower)

      # Extract public key information
      public_key_info = elem(tbs_cert, 7)
      {key_type, key_size} = extract_key_info(public_key_info)

      {:ok,
       %{
         pem: pem,
         subject: subject,
         issuer: issuer,
         valid_from: valid_from,
         valid_until: valid_until,
         serial_number: serial_number,
         fingerprint_sha256: fingerprint,
         key_type: key_type,
         key_size: key_size
       }}
    rescue
      error ->
        {:error, error}
    end
  end

  # Extract public key type and size
  defp extract_key_info(public_key_info) do
    # public_key_info is {:OTPSubjectPublicKeyInfo, algorithm, public_key}
    algorithm = elem(public_key_info, 1)
    public_key = elem(public_key_info, 2)

    # Algorithm is {:PublicKeyAlgorithm, oid, params}
    algorithm_oid = elem(algorithm, 1)

    case algorithm_oid do
      {1, 2, 840, 113_549, 1, 1, 1} ->
        # RSA
        # For RSA, public_key could be a bitstring or tuple
        public_key_binary =
          case public_key do
            {_, key_bits} when is_bitstring(key_bits) ->
              # Convert bitstring to binary
              for <<bit::1 <- key_bits>>, into: <<>>, do: <<bit::1>>

            key_bits when is_bitstring(key_bits) ->
              # Convert bitstring to binary
              for <<bit::1 <- key_bits>>, into: <<>>, do: <<bit::1>>

            key_binary when is_binary(key_binary) ->
              key_binary
          end

        # Decode the RSA public key
        case :public_key.der_decode(:RSAPublicKey, public_key_binary) do
          {:RSAPublicKey, modulus, _exponent} ->
            # Calculate key size in bits
            key_size = modulus |> Integer.digits(2) |> length()
            {:rsa, key_size}

          _ ->
            {:rsa, 0}
        end

      {1, 2, 840, 10_045, 2, 1} ->
        # EC (Elliptic Curve)
        # For EC, key size depends on the curve parameter
        # Algorithm params: {:namedCurve, curve_oid}
        algorithm_params = elem(algorithm, 2)

        key_size =
          case algorithm_params do
            # P-256 (secp256r1)
            {:namedCurve, {1, 2, 840, 10_045, 3, 1, 7}} ->
              256

            # P-384 (secp384r1)
            {:namedCurve, {1, 3, 132, 0, 34}} ->
              384

            # P-521 (secp521r1)
            {:namedCurve, {1, 3, 132, 0, 35}} ->
              521

            _ ->
              # Fallback: try to determine from public key size
              case public_key do
                {:ECPoint, point_binary} when is_binary(point_binary) ->
                  # EC point size can give us a hint (uncompressed format is 1 + 2*field_size_bytes)
                  # Rough estimate
                  byte_size(point_binary) * 4

                _ ->
                  0
              end
          end

        {:ec, key_size}

      _ ->
        # Unknown algorithm
        {:unknown, 0}
    end
  rescue
    error ->
      # Log the error for debugging
      require Logger
      Logger.debug("Failed to extract key info: #{inspect(error)}")
      {:unknown, 0}
  end

  # Extract subject from certificate
  defp extract_subject(tbs_cert) do
    subject_rdns = elem(tbs_cert, 6)
    format_rdns(subject_rdns)
  end

  # Extract issuer from certificate
  defp extract_issuer(tbs_cert) do
    issuer_rdns = elem(tbs_cert, 4)
    format_rdns(issuer_rdns)
  end

  # Format RDN sequence to string
  defp format_rdns({:rdnSequence, rdns}) do
    rdns
    |> Enum.map(fn rdn_set ->
      Enum.map(rdn_set, fn {_type, oid, value} ->
        case oid_to_name(oid) do
          {:ok, name} -> "#{name}=#{format_value(value)}"
          :error -> nil
        end
      end)
      |> Enum.reject(&is_nil/1)
      |> Enum.join(", ")
    end)
    |> Enum.reject(&(&1 == ""))
    |> Enum.join(", ")
  end

  # Convert OID to readable name
  defp oid_to_name({2, 5, 4, 3}), do: {:ok, "CN"}
  defp oid_to_name({2, 5, 4, 6}), do: {:ok, "C"}
  defp oid_to_name({2, 5, 4, 7}), do: {:ok, "L"}
  defp oid_to_name({2, 5, 4, 8}), do: {:ok, "ST"}
  defp oid_to_name({2, 5, 4, 10}), do: {:ok, "O"}
  defp oid_to_name({2, 5, 4, 11}), do: {:ok, "OU"}
  defp oid_to_name(_), do: :error

  # Format certificate value
  defp format_value({:utf8String, value}), do: value
  defp format_value({:printableString, value}), do: to_string(value)
  defp format_value(value) when is_binary(value), do: value
  defp format_value(value), do: inspect(value)

  # Extract validity dates
  defp extract_validity({:Validity, not_before, not_after}) do
    {parse_time(not_before), parse_time(not_after)}
  end

  # Parse time from certificate format
  defp parse_time({:utcTime, time_charlist}) do
    # Format: YYMMDDHHMMSSZ
    time_str = to_string(time_charlist)
    parse_utc_time(time_str)
  end

  defp parse_time({:generalTime, time_charlist}) do
    # Format: YYYYMMDDHHMMSSZ
    time_str = to_string(time_charlist)
    parse_general_time(time_str)
  end

  defp parse_utc_time(
         <<yy::binary-2, mm::binary-2, dd::binary-2, hh::binary-2, min::binary-2, ss::binary-2,
           "Z">>
       ) do
    year = String.to_integer(yy)
    # UTCTime uses 2-digit year: 00-49 = 2000-2049, 50-99 = 1950-1999
    full_year = if year < 50, do: 2000 + year, else: 1900 + year

    {:ok, datetime} =
      NaiveDateTime.new(
        full_year,
        String.to_integer(mm),
        String.to_integer(dd),
        String.to_integer(hh),
        String.to_integer(min),
        String.to_integer(ss)
      )

    DateTime.from_naive!(datetime, "Etc/UTC")
  end

  defp parse_general_time(
         <<yyyy::binary-4, mm::binary-2, dd::binary-2, hh::binary-2, min::binary-2, ss::binary-2,
           "Z">>
       ) do
    {:ok, datetime} =
      NaiveDateTime.new(
        String.to_integer(yyyy),
        String.to_integer(mm),
        String.to_integer(dd),
        String.to_integer(hh),
        String.to_integer(min),
        String.to_integer(ss)
      )

    DateTime.from_naive!(datetime, "Etc/UTC")
  end

  # Format connection errors for user display
  defp format_connection_error(:nxdomain), do: "Host not found (DNS resolution failed)"
  defp format_connection_error(:timeout), do: "Connection timeout"
  defp format_connection_error(:econnrefused), do: "Connection refused"
  defp format_connection_error(:ehostunreach), do: "Host unreachable"
  defp format_connection_error(:enetunreach), do: "Network unreachable"

  defp format_connection_error({:tls_alert, {:handshake_failure, _}}),
    do: "TLS handshake failed"

  defp format_connection_error({:tls_alert, alert}), do: "TLS alert: #{inspect(alert)}"
  defp format_connection_error(reason), do: "Connection failed: #{inspect(reason)}"
end
