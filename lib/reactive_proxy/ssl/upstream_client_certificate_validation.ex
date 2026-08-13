defmodule ReactiveProxy.SSL.UpstreamClientCertificateValidation do
  @moduledoc """
  Pure validation/derivation for uploaded
  `ReactiveProxy.SSL.UpstreamClientCertificate` PEM material
  (specs/028-upstream-mtls-client/data-model.md validation rules 1–9). No
  Ash/Ecto/DB dependency — only `:public_key` and `:crypto`. Mirrors
  `ReactiveProxy.SSL.ServerCertificateValidation` where the shape fits;
  diverges for the pieces unique to client identities: PKCS12/DER
  sniffing (rule 1/8), chain-order normalization (rule 6), and
  host-pattern syntax (rule 7). The decrypted-key handshake (rule 3) is
  `ReactiveProxy.SSL.ClientKeyDecryptor`'s job, not this module's — the
  create-change (`ReactiveProxy.SSL.Changes.ValidateClientCertificate`)
  wires the two together in order.
  """

  require Record

  @hrl "public_key/include/public_key.hrl"

  Record.defrecordp(
    :otp_certificate,
    :OTPCertificate,
    Record.extract(:OTPCertificate, from_lib: @hrl)
  )

  Record.defrecordp(
    :otp_tbs_certificate,
    :OTPTBSCertificate,
    Record.extract(:OTPTBSCertificate, from_lib: @hrl)
  )

  Record.defrecordp(:validity, :Validity, Record.extract(:Validity, from_lib: @hrl))

  Record.defrecordp(
    :otp_subject_public_key_info,
    :OTPSubjectPublicKeyInfo,
    Record.extract(:OTPSubjectPublicKeyInfo, from_lib: @hrl)
  )

  Record.defrecordp(
    :attribute_type_and_value,
    :AttributeTypeAndValue,
    Record.extract(:AttributeTypeAndValue, from_lib: @hrl)
  )

  Record.defrecordp(
    :rsa_public_key,
    :RSAPublicKey,
    Record.extract(:RSAPublicKey, from_lib: @hrl)
  )

  Record.defrecordp(
    :rsa_private_key,
    :RSAPrivateKey,
    Record.extract(:RSAPrivateKey, from_lib: @hrl)
  )

  Record.defrecordp(
    :ec_private_key,
    :ECPrivateKey,
    Record.extract(:ECPrivateKey, from_lib: @hrl)
  )

  Record.defrecordp(:ec_point, :ECPoint, Record.extract(:ECPoint, from_lib: @hrl))

  @oid_short_names %{
    {2, 5, 4, 3} => "CN",
    {2, 5, 4, 6} => "C",
    {2, 5, 4, 7} => "L",
    {2, 5, 4, 10} => "O",
    {2, 5, 4, 11} => "OU",
    {1, 2, 840, 113_549, 1, 9, 1} => "emailAddress"
  }

  # Named-curve OID → :crypto curve, for deriving an EC public key from the
  # private scalar when the key PEM omits the (RFC 5915-optional) publicKey
  # field (mirrors ServerCertificateValidation).
  @ec_named_curves %{
    {1, 2, 840, 10_045, 3, 1, 7} => :secp256r1,
    {1, 3, 132, 0, 34} => :secp384r1,
    {1, 3, 132, 0, 35} => :secp521r1,
    {1, 3, 132, 0, 10} => :secp256k1
  }

  # -- leaf certificate -----------------------------------------------------

  @doc """
  Parses the leaf certificate PEM (rules 1 + 8). Distinguishes "not PEM
  at all, but looks like a base64 blob" (PKCS12/DER upload) from "just
  garbage" so the former gets `:pem_required` conversion guidance instead
  of a bare `:invalid_pem`.
  """
  @spec parse_leaf(String.t()) :: {:ok, binary()} | {:error, :pem_required | :invalid_pem}
  def parse_leaf(cert_pem) when is_binary(cert_pem) do
    if not String.contains?(cert_pem, "-----BEGIN") and non_pem_blob?(cert_pem) do
      {:error, :pem_required}
    else
      case certificate_entries(cert_pem) do
        [der] -> {:ok, der}
        _other -> {:error, :invalid_pem}
      end
    end
  end

  def parse_leaf(_other), do: {:error, :invalid_pem}

  defp non_pem_blob?(text) do
    trimmed = String.trim(text)
    trimmed != "" and match?({:ok, _}, Base.decode64(trimmed))
  end

  @spec decode_otp_certificate(binary()) :: {:ok, tuple()} | {:error, :invalid_pem}
  def decode_otp_certificate(der) do
    {:ok, :public_key.pkix_decode_cert(der, :otp)}
  rescue
    _ -> {:error, :invalid_pem}
  catch
    _, _ -> {:error, :invalid_pem}
  end

  defp certificate_entries(pem) do
    pem
    |> :public_key.pem_decode()
    |> Enum.filter(fn {type, _der, _cipher} -> type == :Certificate end)
    |> Enum.map(fn {_type, der, _cipher} -> der end)
  rescue
    _ -> []
  catch
    _, _ -> []
  end

  # -- chain ------------------------------------------------------------------

  @doc "Parses the (optional) chain PEM (rule 2). `nil`/`\"\"` means no chain."
  @spec parse_chain(String.t() | nil) :: {:ok, [binary()]} | {:error, :invalid_pem}
  def parse_chain(nil), do: {:ok, []}
  def parse_chain(""), do: {:ok, []}

  def parse_chain(chain_pem) when is_binary(chain_pem) do
    case certificate_entries(chain_pem) do
      [] -> {:error, :invalid_pem}
      ders -> {:ok, ders}
    end
  end

  def parse_chain(_other), do: {:error, :invalid_pem}

  @doc """
  Orders an unordered set of chain DERs into a single leaf-side-first
  path by walking issuer linkage from the leaf (rule 6). Any certificate
  that cannot be placed on that single path — including certificates
  entirely unrelated to the leaf — makes the whole chain `:broken_chain`.
  """
  @spec normalize_chain(binary(), [binary()]) :: {:ok, [binary()]} | {:error, :broken_chain}
  def normalize_chain(_leaf_der, []), do: {:ok, []}

  def normalize_chain(leaf_der, chain_ders) do
    walk_chain(leaf_der, chain_ders, [])
  end

  defp walk_chain(_current_der, [], acc), do: {:ok, Enum.reverse(acc)}

  defp walk_chain(current_der, remaining, acc) do
    case Enum.find(remaining, &issuer_of?(current_der, &1)) do
      nil -> {:error, :broken_chain}
      next -> walk_chain(next, List.delete(remaining, next), [next | acc])
    end
  end

  defp issuer_of?(cert_der, candidate_der) do
    cert_der != candidate_der and :public_key.pkix_is_issuer(cert_der, candidate_der)
  rescue
    _ -> false
  catch
    _, _ -> false
  end

  @doc "Re-encodes an ordered list of chain DERs as a single concatenated PEM."
  @spec encode_chain_pem([binary()]) :: String.t() | nil
  def encode_chain_pem([]), do: nil
  def encode_chain_pem(ders), do: Enum.map_join(ders, &encode_certificate_pem/1)

  defp encode_certificate_pem(der),
    do: :public_key.pem_encode([{:Certificate, der, :not_encrypted}])

  # -- key <-> leaf match -------------------------------------------------------

  @doc "Verifies a decrypted (plaintext) key PEM matches the leaf's public key (rule 4)."
  @spec match_key(tuple(), String.t()) :: :ok | {:error, :key_mismatch}
  def match_key(otp_cert, key_pem) do
    with {:ok, private_key} <- decode_private_key(key_pem) do
      leaf_pub = leaf_public_key(otp_cert)
      priv_pub = derived_public_key(private_key)

      if leaf_pub != :unsupported and leaf_pub == priv_pub do
        :ok
      else
        {:error, :key_mismatch}
      end
    end
  rescue
    _ -> {:error, :key_mismatch}
  catch
    _, _ -> {:error, :key_mismatch}
  end

  defp decode_private_key(key_pem) do
    case find_pem_entry(key_pem, [:RSAPrivateKey, :ECPrivateKey, :PrivateKeyInfo]) do
      {:ok, der, type} -> {:ok, :public_key.pem_entry_decode({type, der, :not_encrypted})}
      :error -> {:error, :key_mismatch}
    end
  rescue
    _ -> {:error, :key_mismatch}
  catch
    _, _ -> {:error, :key_mismatch}
  end

  defp find_pem_entry(pem, allowed_types) do
    pem
    |> :public_key.pem_decode()
    |> Enum.find(fn {type, _der, _cipher} -> type in allowed_types end)
    |> case do
      {type, der, _cipher} -> {:ok, der, type}
      nil -> :error
    end
  rescue
    _ -> :error
  catch
    _, _ -> :error
  end

  defp leaf_public_key(otp_cert) do
    tbs = otp_certificate(otp_cert, :tbsCertificate)
    spki = otp_tbs_certificate(tbs, :subjectPublicKeyInfo)
    normalize_public_key(otp_subject_public_key_info(spki, :subjectPublicKey))
  end

  defp normalize_public_key(rsa_public_key(modulus: m, publicExponent: e)), do: {:rsa, m, e}
  defp normalize_public_key(ec_point(point: point)), do: {:ec, point}
  defp normalize_public_key(_other), do: :unsupported

  defp derived_public_key(rsa_private_key(modulus: m, publicExponent: e)), do: {:rsa, m, e}

  defp derived_public_key(ec_private_key(publicKey: pub)) when is_binary(pub),
    do: {:ec, pub}

  defp derived_public_key(ec_private_key(privateKey: priv, parameters: {:namedCurve, oid}))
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

  defp derived_public_key(_other), do: :unsupported

  # -- validity window ----------------------------------------------------------

  @spec validity_window(tuple()) :: {:ok, DateTime.t(), DateTime.t()} | {:error, :invalid_pem}
  def validity_window(otp_cert) do
    tbs = otp_certificate(otp_cert, :tbsCertificate)
    v = otp_tbs_certificate(tbs, :validity)

    with {:ok, not_before} <- asn1_time_to_datetime(validity(v, :notBefore)),
         {:ok, not_after} <- asn1_time_to_datetime(validity(v, :notAfter)) do
      {:ok, not_before, not_after}
    end
  rescue
    _ -> {:error, :invalid_pem}
  end

  @spec ensure_not_expired(DateTime.t()) :: :ok | {:error, :certificate_expired}
  def ensure_not_expired(valid_until) do
    if DateTime.compare(valid_until, DateTime.utc_now()) == :gt do
      :ok
    else
      {:error, :certificate_expired}
    end
  end

  @doc """
  Refuse a leaf whose `notBefore` is still in the future. A stored identity
  is immediately selectable, so a pre-staged certificate would be presented
  and rejected by the upstream at REQUEST time (surfacing as a confusing
  `client_cert_rejected`) rather than failing clearly at upload.
  """
  @spec ensure_already_valid(DateTime.t()) ::
          :ok | {:error, {:certificate_not_yet_valid, DateTime.t()}}
  def ensure_already_valid(valid_from) do
    if DateTime.compare(valid_from, DateTime.utc_now()) == :gt do
      {:error, {:certificate_not_yet_valid, valid_from}}
    else
      :ok
    end
  end

  defp asn1_time_to_datetime({:utcTime, chars}) do
    case parse_utc_time_digits(to_string(chars)) do
      {:ok, yy, mo, dd, hh, mi, ss} ->
        full_year = if yy < 50, do: 2000 + yy, else: 1900 + yy
        build_datetime(full_year, mo, dd, hh, mi, ss)

      :error ->
        {:error, :invalid_pem}
    end
  end

  defp asn1_time_to_datetime({:generalTime, chars}) do
    case parse_generalized_time_digits(to_string(chars)) do
      {:ok, year, mo, dd, hh, mi, ss} -> build_datetime(year, mo, dd, hh, mi, ss)
      :error -> {:error, :invalid_pem}
    end
  end

  defp asn1_time_to_datetime(_other), do: {:error, :invalid_pem}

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
      _ -> {:error, :invalid_pem}
    end
  rescue
    _ -> {:error, :invalid_pem}
  end

  # -- derived metadata (rule 9) --------------------------------------------------

  @doc "Readable subject string (comma-joined RDN attributes) that always contains the CN."
  @spec subject(tuple()) :: String.t()
  def subject(otp_cert) do
    tbs = otp_certificate(otp_cert, :tbsCertificate)
    subject_string(otp_tbs_certificate(tbs, :subject))
  end

  defp subject_string({:rdnSequence, rdns}) do
    rdns
    |> List.flatten()
    |> Enum.map(&format_atv/1)
    |> Enum.reject(&is_nil/1)
    |> Enum.join(",")
  end

  defp subject_string(_other), do: ""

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

  defp directory_string({:utf8String, value}) when is_binary(value), do: value
  defp directory_string({:printableString, value}), do: to_string(value)
  defp directory_string({:teletexString, value}), do: to_string(value)
  defp directory_string({:universalString, value}), do: to_string(value)
  defp directory_string({:bmpString, value}), do: to_string(value)
  defp directory_string({:ia5String, value}), do: to_string(value)
  defp directory_string(value) when is_binary(value), do: value
  defp directory_string(value) when is_list(value), do: to_string(value)
  defp directory_string(_other), do: nil

  @spec serial_number(tuple()) :: String.t()
  def serial_number(otp_cert) do
    tbs = otp_certificate(otp_cert, :tbsCertificate)
    tbs |> otp_tbs_certificate(:serialNumber) |> to_string()
  end

  @spec key_type(tuple()) :: String.t()
  def key_type(otp_cert) do
    tbs = otp_certificate(otp_cert, :tbsCertificate)
    spki = otp_tbs_certificate(tbs, :subjectPublicKeyInfo)

    case normalize_public_key(otp_subject_public_key_info(spki, :subjectPublicKey)) do
      {:rsa, modulus, _exponent} -> "RSA #{modulus |> :binary.encode_unsigned() |> bit_size()}"
      {:ec, _point} -> "EC"
      :unsupported -> "unknown"
    end
  end

  @spec fingerprint(binary()) :: String.t()
  def fingerprint(der), do: :sha256 |> :crypto.hash(der) |> Base.encode16(case: :lower)

  # -- host patterns (rule 7) -----------------------------------------------------

  @doc """
  `host_patterns` must be non-empty; each entry must be either an exact
  hostname (no `*`) or a single-level `*.rest` wildcard where `rest`
  contains at least one dot and no further `*`.
  """
  @spec validate_host_patterns(term()) :: :ok | {:error, :invalid_host_pattern}
  def validate_host_patterns(patterns) when is_list(patterns) and patterns != [] do
    if Enum.all?(patterns, &valid_host_pattern?/1) do
      :ok
    else
      {:error, :invalid_host_pattern}
    end
  end

  def validate_host_patterns(_other), do: {:error, :invalid_host_pattern}

  defp valid_host_pattern?(pattern) when is_binary(pattern) and pattern != "" do
    case pattern do
      "*." <> rest ->
        rest != "" and String.contains?(rest, ".") and not String.contains?(rest, "*")

      _other ->
        not String.contains?(pattern, "*")
    end
  end

  defp valid_host_pattern?(_other), do: false
end
