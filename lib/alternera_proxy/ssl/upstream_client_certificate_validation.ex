defmodule AlterneraProxy.SSL.UpstreamClientCertificateValidation do
  @moduledoc """
  Pure validation/derivation for uploaded
  `AlterneraProxy.SSL.UpstreamClientCertificate` PEM material
  (specs/028-upstream-mtls-client/data-model.md validation rules 1–9). No
  Ash/Ecto/DB dependency — only `:public_key` and `:crypto`. Mirrors
  `AlterneraProxy.SSL.ServerCertificateValidation` where the shape fits;
  diverges for the pieces unique to client identities: PKCS12/DER
  sniffing (rule 1/8), chain-order normalization (rule 6), and
  host-pattern syntax (rule 7). The decrypted-key handshake (rule 3) is
  `AlterneraProxy.SSL.ClientKeyDecryptor`'s job, not this module's — the
  create-change (`AlterneraProxy.SSL.Changes.ValidateClientCertificate`)
  wires the two together in order.
  """

  alias AlterneraProxy.HostPattern
  alias AlterneraProxy.SSL.X509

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
    with :error <- X509.decode_otp_certificate(der), do: {:error, :invalid_pem}
  end

  defp certificate_entries(pem), do: X509.certificate_ders(pem)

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
    # Policy note: an undecodable key is `:key_mismatch` here, NOT
    # `:invalid_pem` as in ServerCertificateValidation — by this point the
    # key has already been decrypted successfully (rule 3), so the only
    # remaining question is whether it belongs to the supplied leaf.
    with {:ok, private_key} <- X509.decode_private_key(key_pem),
         true <- X509.keys_match?(otp_cert, private_key) do
      :ok
    else
      _ -> {:error, :key_mismatch}
    end
  end

  # -- validity window ----------------------------------------------------------

  @spec validity_window(tuple()) :: {:ok, DateTime.t(), DateTime.t()} | {:error, :invalid_pem}
  def validity_window(otp_cert) do
    with :error <- X509.validity_window(otp_cert), do: {:error, :invalid_pem}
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

  # -- derived metadata (rule 9) --------------------------------------------------

  @doc "Readable subject string (comma-joined RDN attributes) that always contains the CN."
  @spec subject(tuple()) :: String.t()
  defdelegate subject(otp_cert), to: X509, as: :subject_string

  @spec serial_number(tuple()) :: String.t()
  defdelegate serial_number(otp_cert), to: X509

  @spec key_type(tuple()) :: String.t()
  defdelegate key_type(otp_cert), to: X509

  @spec fingerprint(binary()) :: String.t()
  defdelegate fingerprint(der), to: X509

  # -- host patterns (rule 7) -----------------------------------------------------

  @doc """
  `host_patterns` must be non-empty; each entry must be a
  `AlterneraProxy.HostPattern` exact host (a hostname or an IP literal) or
  a `*.suffix` pattern, which matches every host below the suffix at any
  depth and never the suffix itself. A `:port` suffix is refused: the
  identity is chosen by host alone.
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

  defp valid_host_pattern?(pattern) when is_binary(pattern) do
    HostPattern.validate(pattern, tiers: [:exact, :suffix]) == :ok and
      match?({:ok, {_tier, _host, nil}}, HostPattern.parse(pattern))
  end

  defp valid_host_pattern?(_other), do: false
end
