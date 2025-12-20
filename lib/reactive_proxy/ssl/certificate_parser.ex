defmodule ReactiveProxy.SSL.CertificateParser do
  @moduledoc """
  PEM parsing and metadata extraction using Erlang's :public_key module.

  Parses X.509 certificates in PEM format and extracts metadata including:
  - Subject and Issuer Distinguished Names
  - Validity period (notBefore, notAfter)
  - SHA-256 fingerprint
  - Serial number
  - Public key type and size
  """

  @doc """
  Parse a PEM-encoded certificate and extract metadata.

  ## Examples

      iex> pem = File.read!("cert.pem")
      iex> CertificateParser.parse_pem(pem)
      {:ok, %{
        subject: "CN=Example CA, O=Example Inc, C=US",
        issuer: "CN=Example CA, O=Example Inc, C=US",
        valid_from: ~U[2024-01-01 00:00:00Z],
        valid_until: ~U[2034-01-01 00:00:00Z],
        fingerprint_sha256: "a1b2c3d4...",
        serial_number: "1234567890abcdef",
        key_type: "RSA",
        key_size: 2048
      }}

  ## Returns

  - `{:ok, metadata_map}` on success
  - `{:error, reason}` on failure
  """
  @spec parse_pem(binary()) :: {:ok, map()} | {:error, String.t()}
  def parse_pem(pem) when is_binary(pem) do
    try do
      # Decode PEM to DER
      case :public_key.pem_decode(pem) do
        [] ->
          {:error, "no certificates found"}

        [{:Certificate, der_cert, :not_encrypted} | _] ->
          # Decode DER to OTP certificate record
          cert = :public_key.pkix_decode_cert(der_cert, :otp)

          # Extract metadata
          metadata = %{
            subject: extract_subject(cert),
            issuer: extract_issuer(cert),
            valid_from: extract_not_before(cert),
            valid_until: extract_not_after(cert),
            fingerprint_sha256: calculate_fingerprint(der_cert),
            serial_number: extract_serial(cert),
            key_type: extract_key_type(cert),
            key_size: extract_key_size(cert)
          }

          {:ok, metadata}

        _ ->
          {:error, "invalid PEM format or encrypted certificate"}
      end
    rescue
      e ->
        {:error, "failed to parse certificate: #{Exception.message(e)}"}
    end
  end

  def parse_pem(_), do: {:error, "invalid input: expected binary"}

  # Extract subject Distinguished Name
  defp extract_subject(cert) do
    cert
    # Get TBSCertificate
    |> elem(1)
    # Get subject
    |> elem(6)
    |> format_rdn_sequence()
  end

  # Extract issuer Distinguished Name
  defp extract_issuer(cert) do
    cert
    # Get TBSCertificate
    |> elem(1)
    # Get issuer
    |> elem(4)
    |> format_rdn_sequence()
  end

  # Extract notBefore (validity start)
  defp extract_not_before(cert) do
    cert
    # Get TBSCertificate
    |> elem(1)
    # Get validity
    |> elem(5)
    # Get notBefore
    |> elem(1)
    |> parse_time()
  end

  # Extract notAfter (validity end)
  defp extract_not_after(cert) do
    cert
    # Get TBSCertificate
    |> elem(1)
    # Get validity
    |> elem(5)
    # Get notAfter
    |> elem(2)
    |> parse_time()
  end

  # Calculate SHA-256 fingerprint
  defp calculate_fingerprint(der_cert) do
    :crypto.hash(:sha256, der_cert)
    |> Base.encode16(case: :lower)
  end

  # Extract serial number
  defp extract_serial(cert) do
    serial =
      cert
      # Get TBSCertificate
      |> elem(1)
      # Get serialNumber
      |> elem(2)

    serial
    |> Integer.to_string(16)
    |> String.downcase()
  end

  # Extract public key type
  defp extract_key_type(cert) do
    cert
    # Get TBSCertificate
    |> elem(1)
    # Get subjectPublicKeyInfo
    |> elem(7)
    # Get algorithm
    |> elem(1)
    # Get algorithm OID
    |> elem(1)
    |> key_type_from_oid()
  end

  # Extract public key size
  defp extract_key_size(cert) do
    subject_public_key_info =
      cert
      # Get TBSCertificate
      |> elem(1)
      # Get subjectPublicKeyInfo
      |> elem(7)

    algorithm = elem(subject_public_key_info, 1)
    public_key = elem(subject_public_key_info, 2)

    case elem(algorithm, 1) do
      {1, 2, 840, 113_549, 1, 1, 1} ->
        # RSA
        case public_key do
          {:RSAPublicKey, modulus, _exponent} when is_integer(modulus) ->
            bit_size(<<modulus::big-unsigned-integer>>)

          _ ->
            0
        end

      {1, 2, 840, 10_045, 2, 1} ->
        # ECDSA - key size depends on curve
        # Common curves: P-256 (256 bits), P-384 (384 bits), P-521 (521 bits)
        # For simplicity, we'll return the bit length of the public key
        case public_key do
          point when is_binary(point) ->
            # Uncompressed point format: 0x04 || x || y
            # Key size is (length - 1) / 2 * 8
            (byte_size(point) - 1) * 4

          _ ->
            # Default to 256 for ECDSA
            256
        end

      _ ->
        0
    end
  end

  # Map OID to key type string
  defp key_type_from_oid({1, 2, 840, 113_549, 1, 1, 1}), do: "RSA"
  defp key_type_from_oid({1, 2, 840, 10_045, 2, 1}), do: "ECDSA"
  defp key_type_from_oid({1, 2, 840, 10_040, 4, 1}), do: "DSA"
  defp key_type_from_oid(_), do: "Unknown"

  # Format RDN sequence as string
  defp format_rdn_sequence({:rdnSequence, rdn_list}) do
    rdn_list
    |> Enum.reverse()
    |> Enum.map(fn rdn_set ->
      Enum.map(rdn_set, fn attr_value ->
        format_attribute(attr_value)
      end)
      |> Enum.join(", ")
    end)
    |> Enum.join(", ")
  end

  # Format individual attribute
  defp format_attribute({:AttributeTypeAndValue, oid, value}) do
    attr_name = oid_to_attribute_name(oid)
    attr_value = extract_string_value(value)
    "#{attr_name}=#{attr_value}"
  end

  # Map OID to attribute name
  # commonName
  defp oid_to_attribute_name({2, 5, 4, 3}), do: "CN"
  # countryName
  defp oid_to_attribute_name({2, 5, 4, 6}), do: "C"
  # localityName
  defp oid_to_attribute_name({2, 5, 4, 7}), do: "L"
  # stateOrProvinceName
  defp oid_to_attribute_name({2, 5, 4, 8}), do: "ST"
  # organizationName
  defp oid_to_attribute_name({2, 5, 4, 10}), do: "O"
  # organizationalUnitName
  defp oid_to_attribute_name({2, 5, 4, 11}), do: "OU"
  defp oid_to_attribute_name(oid), do: inspect(oid)

  # Extract string value from various ASN.1 string types
  defp extract_string_value({:utf8String, value}), do: to_string(value)
  defp extract_string_value({:printableString, value}), do: to_string(value)
  defp extract_string_value({:ia5String, value}), do: to_string(value)
  defp extract_string_value({:teletexString, value}), do: to_string(value)
  defp extract_string_value({:universalString, value}), do: to_string(value)
  defp extract_string_value({:bmpString, value}), do: to_string(value)
  defp extract_string_value(value) when is_binary(value), do: value
  defp extract_string_value(value), do: inspect(value)

  # Parse time from ASN.1 time format
  defp parse_time({:utcTime, time_str}) do
    # UTCTime format: YYMMDDHHMMSSZ
    parse_utc_time(to_string(time_str))
  end

  defp parse_time({:generalTime, time_str}) do
    # GeneralizedTime format: YYYYMMDDHHMMSSZ
    parse_generalized_time(to_string(time_str))
  end

  # Parse UTCTime (2-digit year)
  defp parse_utc_time(
         <<yy::binary-size(2), mm::binary-size(2), dd::binary-size(2), hh::binary-size(2),
           min::binary-size(2), ss::binary-size(2), "Z">>
       ) do
    year = String.to_integer(yy)
    # UTCTime uses 2-digit years: 00-49 = 2000-2049, 50-99 = 1950-1999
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

  # Parse GeneralizedTime (4-digit year)
  defp parse_generalized_time(
         <<yyyy::binary-size(4), mm::binary-size(2), dd::binary-size(2), hh::binary-size(2),
           min::binary-size(2), ss::binary-size(2), "Z">>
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
end
