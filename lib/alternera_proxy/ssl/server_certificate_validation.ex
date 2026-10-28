defmodule AlterneraProxy.SSL.ServerCertificateValidation do
  @moduledoc """
  Pure validation for uploaded `AlterneraProxy.SSL.ServerCertificate` PEM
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
        | {:error, {:certificate_not_yet_valid, DateTime.t()}}

  Error taxonomy (contracts/server_certificates_api.md):

    * any unparsable PEM part (leaf, chain element, or key) -> `:invalid_pem`
    * key does not match the leaf public key -> `:key_mismatch`
    * `not_after` in the past at upload time -> `:certificate_expired`
    * `not_before` still in the future -> `{:certificate_not_yet_valid, not_before}`
      (a stored certificate is immediately selectable by a site and would
      fail every handshake until then)

  Chain elements only need to PARSE (research.md R9) — no chain-of-trust
  verification is part of this contract.
  """

  require AlterneraProxy.SSL.X509

  alias AlterneraProxy.SSL.X509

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
          | {:error, {:certificate_not_yet_valid, DateTime.t()}}
  def validate(cert_pem, chain_pem, key_pem) do
    with {:ok, leaf_der} <- decode_leaf_der(cert_pem),
         {:ok, otp_cert} <- decode_otp_certificate(leaf_der),
         :ok <- validate_chain(chain_pem),
         {:ok, private_key} <- decode_private_key(key_pem),
         :ok <- match_keys(otp_cert, private_key),
         {:ok, not_before, not_after} <- validity_window(otp_cert),
         :ok <- ensure_not_expired(not_after),
         :ok <- ensure_already_valid(not_before) do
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
  `AlterneraProxy.SSL.LeafCertificateMinter`, which caps a minted leaf's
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
    case X509.find_pem_entry(cert_pem, [:Certificate]) do
      {:ok, der, _type} -> {:ok, der}
      :error -> {:error, :invalid_pem}
    end
  end

  defp decode_leaf_der(_), do: {:error, :invalid_pem}

  # Policy: for a server certificate every parse failure is `:invalid_pem`
  # (there is no second interpretation to offer the uploader).
  defp decode_otp_certificate(der) do
    with :error <- X509.decode_otp_certificate(der), do: {:error, :invalid_pem}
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

  defp decode_private_key(key_pem) do
    with :error <- X509.decode_private_key(key_pem), do: {:error, :invalid_pem}
  end

  # -- key <-> leaf public key matching -------------------------------------

  defp match_keys(otp_cert, private_key) do
    if X509.keys_match?(otp_cert, private_key), do: :ok, else: {:error, :key_mismatch}
  end

  # -- validity window -------------------------------------------------------

  defp validity_window(otp_cert) do
    with :error <- X509.validity_window(otp_cert), do: {:error, :invalid_pem}
  end

  defp ensure_not_expired(not_after) do
    if DateTime.compare(not_after, DateTime.utc_now()) == :gt do
      :ok
    else
      {:error, :certificate_expired}
    end
  end

  defp ensure_already_valid(not_before) do
    if DateTime.compare(not_before, DateTime.utc_now()) == :gt do
      {:error, {:certificate_not_yet_valid, not_before}}
    else
      :ok
    end
  end

  # -- subjects (CN + SAN) ----------------------------------------------------

  defp subjects(otp_cert) do
    tbs = X509.otp_certificate(otp_cert, :tbsCertificate)

    cn = X509.common_name(X509.otp_tbs_certificate(tbs, :subject))
    sans = san_subjects(X509.otp_tbs_certificate(tbs, :extensions))

    [cn | sans]
    |> Enum.reject(&is_nil/1)
    |> Enum.uniq()
  end

  # SAN extraction stays here: which names a SERVER certificate claims is
  # this module's policy, not a shared parsing primitive.
  defp san_subjects(extensions) when is_list(extensions) do
    extensions
    |> Enum.find(&san_extension?/1)
    |> case do
      nil -> []
      ext -> ext |> X509.extension(:extnValue) |> extract_dns_names()
    end
  rescue
    _ -> []
  end

  defp san_subjects(_other), do: []

  defp san_extension?(ext) do
    X509.extension(ext, :extnID) == @san_oid
  rescue
    _ -> false
  end

  defp extract_dns_names(general_names) when is_list(general_names) do
    general_names
    |> Enum.filter(&match?({:dNSName, _}, &1))
    |> Enum.map(fn {:dNSName, dns} -> to_string(dns) end)
  end

  defp extract_dns_names(_other), do: []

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
