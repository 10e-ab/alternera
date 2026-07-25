defmodule ReactiveProxy.SSL.ServerCertificateValidation do
  @moduledoc """
  Pure validation for uploaded `ReactiveProxy.SSL.ServerCertificate` PEM
  material (026 data-model.md §3, FR-013). No Ash/Ecto/DB dependency — only
  `:public_key` and `:crypto`.

      validate(cert_pem, chain_pem_or_nil, key_pem) ::
        {:ok, %{
          subjects: [String.t()],           # CN + SAN DNS entries
          not_before: DateTime.t(),
          not_after: DateTime.t(),
          fingerprint_sha256: String.t()
        }}
        | {:error, :invalid_pem | :key_mismatch | :certificate_expired}

  Error taxonomy (contracts/server_certificates_api.md):

    * any unparsable PEM part (leaf, chain element, or key) -> `:invalid_pem`
    * key does not match the leaf public key -> `:key_mismatch`
    * `not_after` in the past at upload time -> `:certificate_expired`

  Chain elements only need to PARSE (research.md R9) — no chain-of-trust
  verification is part of this contract.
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

  Record.defrecordp(:extension, :Extension, Record.extract(:Extension, from_lib: @hrl))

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

  @cn_oid {2, 5, 4, 3}
  @san_oid {2, 5, 29, 17}

  @type metadata :: %{
          subjects: [String.t()],
          not_before: DateTime.t(),
          not_after: DateTime.t(),
          fingerprint_sha256: String.t()
        }

  @spec validate(String.t(), String.t() | nil, String.t()) ::
          {:ok, metadata()}
          | {:error, :invalid_pem | :key_mismatch | :certificate_expired}
  def validate(cert_pem, chain_pem, key_pem) do
    with {:ok, leaf_der} <- decode_leaf_der(cert_pem),
         {:ok, otp_cert} <- decode_otp_certificate(leaf_der),
         :ok <- validate_chain(chain_pem),
         {:ok, private_key} <- decode_private_key(key_pem),
         :ok <- match_keys(otp_cert, private_key),
         {:ok, not_before, not_after} <- validity_window(otp_cert),
         :ok <- ensure_not_expired(not_after) do
      {:ok,
       %{
         subjects: subjects(otp_cert),
         not_before: not_before,
         not_after: not_after,
         fingerprint_sha256: fingerprint(leaf_der)
       }}
    end
  end

  @doc """
  Returns the validity window of a single PEM-encoded certificate.

  Exposed for callers that need to reason about a certificate's lifetime
  without a matching private key — notably
  `ReactiveProxy.SSL.LeafCertificateMinter`, which caps a minted leaf's
  validity at the signing CA's remaining lifetime.
  """
  @spec certificate_window(String.t()) ::
          {:ok, DateTime.t(), DateTime.t()} | {:error, :invalid_pem}
  def certificate_window(cert_pem) do
    with {:ok, der} <- decode_leaf_der(cert_pem),
         {:ok, otp_cert} <- decode_otp_certificate(der) do
      validity_window(otp_cert)
    end
  end

  # -- leaf certificate --------------------------------------------------

  defp decode_leaf_der(cert_pem) when is_binary(cert_pem) do
    case find_pem_entry(cert_pem, [:Certificate]) do
      {:ok, der, _type} -> {:ok, der}
      :error -> {:error, :invalid_pem}
    end
  end

  defp decode_leaf_der(_), do: {:error, :invalid_pem}

  defp decode_otp_certificate(der) do
    {:ok, :public_key.pkix_decode_cert(der, :otp)}
  rescue
    _ -> {:error, :invalid_pem}
  catch
    _, _ -> {:error, :invalid_pem}
  end

  # -- chain (parse-only, no chain-of-trust verification) -----------------

  defp validate_chain(nil), do: :ok

  defp validate_chain(chain_pem) when is_binary(chain_pem) do
    chain_pem
    |> :public_key.pem_decode()
    |> Enum.filter(fn {type, _der, _cipher} -> type == :Certificate end)
    |> case do
      [] -> {:error, :invalid_pem}
      certs -> parse_all_chain_certs(certs)
    end
  rescue
    _ -> {:error, :invalid_pem}
  catch
    _, _ -> {:error, :invalid_pem}
  end

  defp validate_chain(_), do: {:error, :invalid_pem}

  defp parse_all_chain_certs(certs) do
    Enum.reduce_while(certs, :ok, fn {_type, der, _cipher}, :ok ->
      case decode_otp_certificate(der) do
        {:ok, _} -> {:cont, :ok}
        {:error, _} = error -> {:halt, error}
      end
    end)
  end

  # -- private key ---------------------------------------------------------

  defp decode_private_key(key_pem) when is_binary(key_pem) do
    # No :DSAPrivateKey here: derived_public_key/1 has no DSA clause, so
    # accepting the entry type would only convert every DSA key into a
    # misleading :key_mismatch instead of an honest :invalid_pem.
    case find_pem_entry(key_pem, [:RSAPrivateKey, :ECPrivateKey, :PrivateKeyInfo]) do
      {:ok, der, type} -> decode_key_entry(type, der)
      :error -> {:error, :invalid_pem}
    end
  end

  defp decode_private_key(_), do: {:error, :invalid_pem}

  defp decode_key_entry(type, der) do
    {:ok, :public_key.pem_entry_decode({type, der, :not_encrypted})}
  rescue
    _ -> {:error, :invalid_pem}
  catch
    _, _ -> {:error, :invalid_pem}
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

  # -- key <-> leaf public key matching -------------------------------------

  defp match_keys(otp_cert, private_key) do
    leaf_pub = leaf_public_key(otp_cert)
    priv_pub = derived_public_key(private_key)

    if leaf_pub != :unsupported and leaf_pub == priv_pub do
      :ok
    else
      {:error, :key_mismatch}
    end
  rescue
    _ -> {:error, :key_mismatch}
  end

  defp leaf_public_key(otp_cert) do
    tbs = otp_certificate(otp_cert, :tbsCertificate)
    spki = otp_tbs_certificate(tbs, :subjectPublicKeyInfo)
    normalize_public_key(otp_subject_public_key_info(spki, :subjectPublicKey))
  end

  defp normalize_public_key(rsa_public_key(modulus: m, publicExponent: e)), do: {:rsa, m, e}
  defp normalize_public_key(ec_point(point: point)), do: {:ec, point}
  defp normalize_public_key(_other), do: :unsupported

  # Named-curve OID → :crypto curve, for deriving an EC public key from the
  # private scalar when the key PEM omits the (RFC 5915-optional) publicKey
  # field. Covers the curves usable for TLS server certs (P-256 is what the
  # tenant-CA minter produces).
  @ec_named_curves %{
    {1, 2, 840, 10_045, 3, 1, 7} => :secp256r1,
    {1, 3, 132, 0, 34} => :secp384r1,
    {1, 3, 132, 0, 35} => :secp521r1,
    {1, 3, 132, 0, 10} => :secp256k1
  }

  defp derived_public_key(rsa_private_key(modulus: m, publicExponent: e)), do: {:rsa, m, e}

  defp derived_public_key(ec_private_key(publicKey: pub)) when is_binary(pub),
    do: {:ec, pub}

  # publicKey is OPTIONAL in an EC private key (RFC 5915) and some exporters
  # omit it. Derive the point from the private scalar + curve so a valid,
  # matching key isn't spuriously rejected as :key_mismatch.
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

  # -- validity window -------------------------------------------------------

  defp validity_window(otp_cert) do
    tbs = otp_certificate(otp_cert, :tbsCertificate)
    v = otp_tbs_certificate(tbs, :validity)

    with {:ok, not_before} <- asn1_time_to_datetime(validity(v, :notBefore)),
         {:ok, not_after} <- asn1_time_to_datetime(validity(v, :notAfter)) do
      {:ok, not_before, not_after}
    end
  rescue
    _ -> {:error, :invalid_pem}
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

  defp ensure_not_expired(not_after) do
    if DateTime.compare(not_after, DateTime.utc_now()) == :gt do
      :ok
    else
      {:error, :certificate_expired}
    end
  end

  # -- subjects (CN + SAN) ----------------------------------------------------

  defp subjects(otp_cert) do
    tbs = otp_certificate(otp_cert, :tbsCertificate)

    cn = cn_subject(otp_tbs_certificate(tbs, :subject))
    sans = san_subjects(otp_tbs_certificate(tbs, :extensions))

    [cn | sans]
    |> Enum.reject(&is_nil/1)
    |> Enum.uniq()
  end

  defp cn_subject({:rdnSequence, rdns}) do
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

  defp cn_subject(_other), do: nil

  defp san_subjects(extensions) when is_list(extensions) do
    extensions
    |> Enum.find(&san_extension?/1)
    |> case do
      nil -> []
      ext -> ext |> extension(:extnValue) |> extract_dns_names()
    end
  rescue
    _ -> []
  end

  defp san_subjects(_other), do: []

  defp san_extension?(ext) do
    extension(ext, :extnID) == @san_oid
  rescue
    _ -> false
  end

  defp extract_dns_names(general_names) when is_list(general_names) do
    general_names
    |> Enum.filter(&match?({:dNSName, _}, &1))
    |> Enum.map(fn {:dNSName, dns} -> to_string(dns) end)
  end

  defp extract_dns_names(_other), do: []

  defp directory_string({:utf8String, value}) when is_binary(value), do: value
  defp directory_string({:printableString, value}), do: to_string(value)
  defp directory_string({:teletexString, value}), do: to_string(value)
  defp directory_string({:universalString, value}), do: to_string(value)
  defp directory_string({:bmpString, value}), do: to_string(value)
  defp directory_string({:ia5String, value}), do: to_string(value)
  defp directory_string(value) when is_binary(value), do: value
  defp directory_string(value) when is_list(value), do: to_string(value)
  defp directory_string(_other), do: nil

  # -- fingerprint --------------------------------------------------------

  defp fingerprint(der) do
    :sha256
    |> :crypto.hash(der)
    |> Base.encode16(case: :upper)
    |> String.to_charlist()
    |> Enum.chunk_every(2)
    |> Enum.map_join(":", &List.to_string/1)
  end
end
