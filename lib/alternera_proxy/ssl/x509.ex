defmodule AlterneraProxy.SSL.X509 do
  @moduledoc """
  Shared X.509 parsing primitives for the certificate-validation modules.

  Extracted from `AlterneraProxy.SSL.ServerCertificateValidation` and
  `AlterneraProxy.SSL.UpstreamClientCertificateValidation`, which had grown
  byte-identical copies of the whole toolkit — OTP record definitions, the
  named-curve OID table, key derivation/matching, ASN.1 time parsing and
  directory-string decoding. A parsing fix or a new curve applied to one
  copy did not reach the other; this module is the single place to fix.

  **Policy stays with the callers.** Everything here answers "what does
  this certificate say?" and signals failure with a bare `:error` /
  `:unsupported`. Which failures are fatal, and which domain error they
  map to (`:invalid_pem` vs `:key_mismatch` vs `:certificate_expired`),
  is each validator's decision — the two disagree on purpose (an
  undecodable key is `:invalid_pem` for a server certificate but
  `:key_mismatch` for an uploaded client identity, where the key is
  checked against a leaf the user also supplied).

  Record macros are public: callers `require` this module and use them for
  their own policy code (SAN extraction, subject rendering) without
  re-extracting the OTP records.
  """

  require Logger
  require Record

  @hrl "public_key/include/public_key.hrl"

  Record.defrecord(
    :otp_certificate,
    :OTPCertificate,
    Record.extract(:OTPCertificate, from_lib: @hrl)
  )

  Record.defrecord(
    :otp_tbs_certificate,
    :OTPTBSCertificate,
    Record.extract(:OTPTBSCertificate, from_lib: @hrl)
  )

  Record.defrecord(:validity, :Validity, Record.extract(:Validity, from_lib: @hrl))

  Record.defrecord(
    :otp_subject_public_key_info,
    :OTPSubjectPublicKeyInfo,
    Record.extract(:OTPSubjectPublicKeyInfo, from_lib: @hrl)
  )

  Record.defrecord(
    :attribute_type_and_value,
    :AttributeTypeAndValue,
    Record.extract(:AttributeTypeAndValue, from_lib: @hrl)
  )

  Record.defrecord(:extension, :Extension, Record.extract(:Extension, from_lib: @hrl))

  Record.defrecord(
    :rsa_public_key,
    :RSAPublicKey,
    Record.extract(:RSAPublicKey, from_lib: @hrl)
  )

  Record.defrecord(
    :rsa_private_key,
    :RSAPrivateKey,
    Record.extract(:RSAPrivateKey, from_lib: @hrl)
  )

  Record.defrecord(
    :ec_private_key,
    :ECPrivateKey,
    Record.extract(:ECPrivateKey, from_lib: @hrl)
  )

  Record.defrecord(:ec_point, :ECPoint, Record.extract(:ECPoint, from_lib: @hrl))

  @cn_oid {2, 5, 4, 3}

  @oid_short_names %{
    @cn_oid => "CN",
    {2, 5, 4, 6} => "C",
    {2, 5, 4, 7} => "L",
    {2, 5, 4, 10} => "O",
    {2, 5, 4, 11} => "OU",
    {1, 2, 840, 113_549, 1, 9, 1} => "emailAddress"
  }

  # Named-curve OID → :crypto curve, for deriving an EC public key from the
  # private scalar when the key PEM omits the (RFC 5915-optional) publicKey
  # field.
  @ec_named_curves %{
    {1, 2, 840, 10_045, 3, 1, 7} => :secp256r1,
    {1, 3, 132, 0, 34} => :secp384r1,
    {1, 3, 132, 0, 35} => :secp521r1,
    {1, 3, 132, 0, 10} => :secp256k1
  }

  @typedoc "Normalized public key, comparable across a certificate and a private key."
  @type normalized_key :: {:rsa, integer(), integer()} | {:ec, binary()} | :unsupported

  @doc "Private-key PEM entry types both validators accept."
  @spec private_key_entry_types() :: [atom()]
  def private_key_entry_types, do: [:RSAPrivateKey, :ECPrivateKey, :PrivateKeyInfo]

  ## ── PEM decoding ─────────────────────────────────────────────────────

  @doc "Every `:Certificate` entry's DER in a PEM blob, in file order. `[]` if unparseable."
  @spec certificate_ders(String.t()) :: [binary()]
  def certificate_ders(pem) do
    pem
    |> :public_key.pem_decode()
    |> Enum.filter(fn {type, _der, _cipher} -> type == :Certificate end)
    |> Enum.map(fn {_type, der, _cipher} -> der end)
  rescue
    _ -> []
  catch
    _, _ -> []
  end

  @doc """
  First PEM entry whose type is in `allowed_types`, as the raw
  `{type, der, cipher_info}` tuple — callers that must inspect
  `cipher_info` (encrypted-key handling) need the whole entry.
  """
  @spec find_entry(String.t(), [atom()]) :: {:ok, tuple()} | :error
  def find_entry(pem, allowed_types) do
    pem
    |> :public_key.pem_decode()
    |> Enum.find(fn entry -> elem(entry, 0) in allowed_types end)
    |> case do
      nil -> :error
      entry -> {:ok, entry}
    end
  rescue
    # pem_decode chokes on some malformed armor instead of returning [].
    _ -> :error
  catch
    _, _ -> :error
  end

  @doc "First PEM entry whose type is in `allowed_types`, split into DER + type."
  @spec find_pem_entry(String.t(), [atom()]) :: {:ok, binary(), atom()} | :error
  def find_pem_entry(pem, allowed_types) do
    with {:ok, {type, der, _cipher}} <- find_entry(pem, allowed_types), do: {:ok, der, type}
  end

  @doc "Decodes a certificate DER into OTP record form."
  @spec decode_otp_certificate(binary()) :: {:ok, tuple()} | :error
  def decode_otp_certificate(der) do
    {:ok, :public_key.pkix_decode_cert(der, :otp)}
  rescue
    _ -> :error
  catch
    _, _ -> :error
  end

  @doc """
  Decodes a PLAINTEXT private-key PEM into its key record. Encrypted key
  material must be decrypted first (`AlterneraProxy.SSL.ClientKeyDecryptor`).
  """
  @spec decode_private_key(String.t()) :: {:ok, tuple()} | :error
  def decode_private_key(key_pem) when is_binary(key_pem) do
    # No :DSAPrivateKey: `derived_public_key/1` has no DSA clause, so
    # accepting the entry type would only turn every DSA key into a
    # misleading key-mismatch instead of an honest parse failure.
    case find_pem_entry(key_pem, private_key_entry_types()) do
      {:ok, der, type} -> {:ok, :public_key.pem_entry_decode({type, der, :not_encrypted})}
      :error -> :error
    end
  rescue
    _ -> :error
  catch
    _, _ -> :error
  end

  def decode_private_key(_other), do: :error

  ## ── key ↔ certificate matching ───────────────────────────────────────

  @doc "The certificate's public key, normalized for comparison."
  @spec public_key(tuple()) :: normalized_key()
  def public_key(otp_cert) do
    tbs = otp_certificate(otp_cert, :tbsCertificate)
    spki = otp_tbs_certificate(tbs, :subjectPublicKeyInfo)
    normalize_public_key(otp_subject_public_key_info(spki, :subjectPublicKey))
  end

  @doc "The public key implied by a private key, normalized for comparison."
  @spec derived_public_key(tuple()) :: normalized_key()
  def derived_public_key(rsa_private_key(modulus: m, publicExponent: e)), do: {:rsa, m, e}

  def derived_public_key(ec_private_key(publicKey: pub)) when is_binary(pub), do: {:ec, pub}

  # publicKey is OPTIONAL in an EC private key (RFC 5915) and some exporters
  # omit it. Derive the point from the private scalar + curve so a valid,
  # matching key isn't spuriously rejected as a mismatch.
  def derived_public_key(ec_private_key(privateKey: priv, parameters: {:namedCurve, oid}))
      when is_binary(priv) do
    case Map.fetch(@ec_named_curves, oid) do
      {:ok, curve} ->
        {pub, _priv} = :crypto.generate_key(:ecdh, curve, priv)
        {:ec, pub}

      :error ->
        :unsupported
    end
  rescue
    _ -> :unsupported
  end

  def derived_public_key(_other), do: :unsupported

  @doc "Whether `private_key` is the certificate's key. Unsupported key types never match."
  @spec keys_match?(tuple(), tuple()) :: boolean()
  def keys_match?(otp_cert, private_key) do
    leaf_pub = public_key(otp_cert)
    leaf_pub != :unsupported and leaf_pub == derived_public_key(private_key)
  rescue
    _ -> false
  catch
    _, _ -> false
  end

  defp normalize_public_key(rsa_public_key(modulus: m, publicExponent: e)), do: {:rsa, m, e}
  defp normalize_public_key(ec_point(point: point)), do: {:ec, point}
  defp normalize_public_key(_other), do: :unsupported

  ## ── validity window ──────────────────────────────────────────────────

  @doc "The certificate's `{notBefore, notAfter}` as UTC datetimes."
  @spec validity_window(tuple()) :: {:ok, DateTime.t(), DateTime.t()} | :error
  def validity_window(otp_cert) do
    tbs = otp_certificate(otp_cert, :tbsCertificate)
    v = otp_tbs_certificate(tbs, :validity)

    with {:ok, not_before} <- asn1_time_to_datetime(validity(v, :notBefore)),
         {:ok, not_after} <- asn1_time_to_datetime(validity(v, :notAfter)) do
      {:ok, not_before, not_after}
    end
  rescue
    _ -> :error
  catch
    _, _ -> :error
  end

  defp asn1_time_to_datetime({:utcTime, chars}) do
    case parse_utc_time_digits(to_string(chars)) do
      {:ok, yy, mo, dd, hh, mi, ss} ->
        full_year = if yy < 50, do: 2000 + yy, else: 1900 + yy
        build_datetime(full_year, mo, dd, hh, mi, ss)

      :error ->
        :error
    end
  end

  defp asn1_time_to_datetime({:generalTime, chars}) do
    case parse_generalized_time_digits(to_string(chars)) do
      {:ok, year, mo, dd, hh, mi, ss} -> build_datetime(year, mo, dd, hh, mi, ss)
      :error -> :error
    end
  end

  defp asn1_time_to_datetime(_other), do: :error

  defp parse_utc_time_digits(
         <<yy::binary-2, mo::binary-2, dd::binary-2, hh::binary-2, mi::binary-2, ss::binary-2,
           "Z">>
       ) do
    {:ok, String.to_integer(yy), String.to_integer(mo), String.to_integer(dd),
     String.to_integer(hh), String.to_integer(mi), String.to_integer(ss)}
  rescue
    _ -> :error
  end

  defp parse_utc_time_digits(_binary), do: :error

  defp parse_generalized_time_digits(
         <<yyyy::binary-4, mo::binary-2, dd::binary-2, hh::binary-2, mi::binary-2, ss::binary-2,
           "Z">>
       ) do
    {:ok, String.to_integer(yyyy), String.to_integer(mo), String.to_integer(dd),
     String.to_integer(hh), String.to_integer(mi), String.to_integer(ss)}
  rescue
    _ -> :error
  end

  defp parse_generalized_time_digits(_binary), do: :error

  defp build_datetime(year, mo, dd, hh, mi, ss) do
    with {:ok, date} <- Date.new(year, mo, dd),
         {:ok, time} <- Time.new(hh, mi, ss) do
      {:ok, DateTime.new!(date, time, "Etc/UTC")}
    else
      _ -> :error
    end
  rescue
    _ -> :error
  end

  ## ── derived metadata ─────────────────────────────────────────────────

  @doc "Readable subject string (comma-joined RDN attributes), e.g. `\"C=SE,O=ACME,CN=api\"`."
  @spec subject_string(tuple()) :: String.t()
  def subject_string(otp_cert) do
    tbs = otp_certificate(otp_cert, :tbsCertificate)
    rdn_string(otp_tbs_certificate(tbs, :subject))
  end

  @doc "Readable issuer string, in the form `subject_string/1` gives."
  @spec issuer_string(tuple()) :: String.t()
  def issuer_string(otp_cert) do
    tbs = otp_certificate(otp_cert, :tbsCertificate)
    rdn_string(otp_tbs_certificate(tbs, :issuer))
  end

  @subject_alt_name_oid {2, 5, 29, 17}

  @doc """
  The certificate's DNS names, email addresses and URIs from its
  subjectAltName extension, each as text, in the extension's order; `[]`
  without one. Other name forms are left out.
  """
  @spec subject_alt_names(tuple()) :: [String.t()]
  def subject_alt_names(otp_cert) do
    tbs = otp_certificate(otp_cert, :tbsCertificate)

    case otp_tbs_certificate(tbs, :extensions) do
      extensions when is_list(extensions) ->
        Enum.find_value(extensions, [], fn ext ->
          if extension(ext, :extnID) == @subject_alt_name_oid,
            do: alt_names(extension(ext, :extnValue))
        end)

      _none ->
        []
    end
  rescue
    error ->
      Logger.warning(
        "[SSL.X509] could not read a certificate's subject alt names: #{inspect(error)}"
      )

      []
  end

  defp alt_names(names) when is_list(names) do
    for {type, value} <- names,
        type in [:dNSName, :rfc822Name, :uniformResourceIdentifier],
        do: to_string(value)
  end

  defp alt_names(_other), do: []

  @doc "The subject's CN attribute, or `nil`. Takes an RDN sequence, not a certificate."
  @spec common_name(term()) :: String.t() | nil
  def common_name({:rdnSequence, rdns}) do
    rdns
    |> List.flatten()
    |> Enum.find_value(fn atv ->
      if attribute_type_and_value(atv, :type) == @cn_oid do
        directory_string(attribute_type_and_value(atv, :value))
      end
    end)
  rescue
    _ -> nil
  end

  def common_name(_other), do: nil

  @doc "The certificate's subject O attribute, or `nil`."
  @spec subject_organization(tuple()) :: String.t() | nil
  def subject_organization(otp_cert) do
    tbs = otp_certificate(otp_cert, :tbsCertificate)
    {:rdnSequence, rdns} = otp_tbs_certificate(tbs, :subject)

    rdns
    |> List.flatten()
    |> Enum.find_value(fn atv ->
      if attribute_type_and_value(atv, :type) == {2, 5, 4, 10} do
        directory_string(attribute_type_and_value(atv, :value))
      end
    end)
  rescue
    _ -> nil
  end

  @doc "The certificate's subject CN attribute, or `nil`."
  @spec subject_common_name(tuple()) :: String.t() | nil
  def subject_common_name(otp_cert) do
    tbs = otp_certificate(otp_cert, :tbsCertificate)
    common_name(otp_tbs_certificate(tbs, :subject))
  rescue
    _ -> nil
  end

  @spec serial_number(tuple()) :: String.t()
  def serial_number(otp_cert) do
    tbs = otp_certificate(otp_cert, :tbsCertificate)
    tbs |> otp_tbs_certificate(:serialNumber) |> to_string()
  end

  @doc ~s(Human-readable key type, e.g. `"RSA 2048"` / `"EC"` / `"unknown"`.)
  @spec key_type(tuple()) :: String.t()
  def key_type(otp_cert) do
    case public_key(otp_cert) do
      {:rsa, modulus, _exponent} -> "RSA #{modulus |> :binary.encode_unsigned() |> bit_size()}"
      {:ec, _point} -> "EC"
      :unsupported -> "unknown"
    end
  end

  @doc "Lowercase hex SHA-256 of a certificate DER."
  @spec fingerprint(binary()) :: String.t()
  def fingerprint(der), do: :sha256 |> :crypto.hash(der) |> Base.encode16(case: :lower)

  @doc "Decodes an ASN.1 DirectoryString in any of its encodings. `nil` when undecodable."
  @spec directory_string(term()) :: String.t() | nil
  def directory_string({:utf8String, value}) when is_binary(value), do: value
  def directory_string({:printableString, value}), do: to_string(value)
  def directory_string({:teletexString, value}), do: to_string(value)
  def directory_string({:universalString, value}), do: to_string(value)
  def directory_string({:bmpString, value}), do: to_string(value)
  def directory_string({:ia5String, value}), do: to_string(value)
  def directory_string(value) when is_binary(value), do: value
  def directory_string(value) when is_list(value), do: to_string(value)
  def directory_string(_other), do: nil

  defp rdn_string({:rdnSequence, rdns}) do
    rdns
    |> List.flatten()
    |> Enum.map(&format_atv/1)
    |> Enum.reject(&is_nil/1)
    |> Enum.join(",")
  end

  defp rdn_string(_other), do: ""

  defp format_atv(atv) do
    type = attribute_type_and_value(atv, :type)
    value = directory_string(attribute_type_and_value(atv, :value))

    if value do
      "#{Map.get(@oid_short_names, type, oid_to_string(type))}=#{value}"
    end
  rescue
    _ -> nil
  end

  defp oid_to_string(oid) when is_tuple(oid), do: oid |> Tuple.to_list() |> Enum.join(".")
  defp oid_to_string(_other), do: "unknown"
end
