defmodule AlterneraProxy.SSL.ClientKeyDecryptor do
  @moduledoc """
  Upload-time private-key PEM handling for upstream client certificates
  (feature 028, FR-019). Turns whatever key PEM a user brings — plaintext
  or password-protected — into a PLAINTEXT key PEM ready for Vault
  encryption at rest, so key problems can never surface later than
  upload (and the dial path handles exactly one key shape).

  Supported protected encodings (verified against OTP 29 / ssl-11.7.3):

    * traditional encrypted PEM (`Proc-Type: 4,ENCRYPTED` / DEK-Info)
    * PKCS#8 PBES2 with PBKDF2 (`openssl pkcs8 -topk8 -v2 aes256`)

  NOT supported by OTP (and therefore rejected with conversion
  guidance): PKCS#8 PBES2 with the scrypt KDF (OID 1.3.6.1.4.1.11591.4.11
  — `openssl pkcs8 -scrypt` output).

  Error classification is grounded in observed `:public_key` behavior,
  not guesswork:

    * encrypted entry ⇔ the PEM entry's cipher-info element is not
      `:not_encrypted` (both protected encodings carry a cipher tuple)
    * wrong password ⇒ decryption yields garbage and the subsequent
      ASN.1 decode raises `MatchError` on `{:error, {:asn1, _}}`
    * scrypt ⇒ parameter PARSING raises `MatchError` on a
      `{:"PBES2-params_keyDerivationFunc", {1,3,6,1,4,1,11591,4,11}, _}`
      term — before the password is even used, so this classification
      wins over `wrong_password` (correctly: no password would help)

  This module never logs and never appears in logs with key or password
  material; callers own error logging.
  """

  alias AlterneraProxy.SSL.X509

  @scrypt_kdf_oid {1, 3, 6, 1, 4, 1, 11_591, 4, 11}

  @key_entry_types [:RSAPrivateKey, :DSAPrivateKey, :ECPrivateKey, :PrivateKeyInfo]

  @typedoc "Distinct upload-time failures (contracts/client_certificates_api.md)."
  @type error_reason ::
          :invalid_pem
          | :password_required
          | :wrong_password
          | :unsupported_key_encryption

  @doc """
  Decrypt/normalize a private-key PEM.

  Returns `{:ok, plaintext_pem}` — an UNENCRYPTED PEM re-encoding of the
  key (input encryption stripped) — or `{:error, reason}` with one of
  `t:error_reason/0`. A password supplied alongside a plaintext key is
  ignored (not an error): retrying an upload without re-clearing the
  password field must not fail.
  """
  @spec decrypt(binary(), binary() | nil) :: {:ok, binary()} | {:error, error_reason()}
  def decrypt(key_pem, password \\ nil)

  def decrypt(key_pem, password) when is_binary(key_pem) do
    # `@key_entry_types` deliberately keeps :DSAPrivateKey, unlike
    # `X509.private_key_entry_types/0`: decryption happens before any
    # key↔leaf comparison, so refusing DSA here would report an honest
    # (if unsupported) key as unparseable.
    case X509.find_entry(key_pem, @key_entry_types) do
      :error -> {:error, :invalid_pem}
      {:ok, entry} -> decrypt_entry(entry, password)
    end
  end

  defp decrypt_entry({_type, _der, :not_encrypted} = entry, _password) do
    # Plaintext already — normalize to our canonical re-encoding.
    {:ok, entry |> :public_key.pem_entry_decode() |> unwrap_pkcs8() |> encode_plain()}
  rescue
    _undecodable -> {:error, :invalid_pem}
  end

  defp decrypt_entry(_encrypted_entry, nil), do: {:error, :password_required}
  defp decrypt_entry(_encrypted_entry, ""), do: {:error, :password_required}

  defp decrypt_entry(entry, password) when is_binary(password) do
    decoded = :public_key.pem_entry_decode(entry, String.to_charlist(password))
    {:ok, decoded |> unwrap_pkcs8() |> encode_plain()}
  rescue
    error -> {:error, classify_decrypt_failure(error)}
  end

  # PKCS#8 decode can hand back the PrivateKeyInfo wrapper; unwrap to the
  # concrete key record so the stored plaintext PEM is the same shape
  # regardless of which encoding the user brought.
  #
  # NOTE: `pem_entry_decode/1` takes an UNDECODED pem ENTRY tuple
  # (`{type, der, cipher_info}`), not a decoded record — handing it a
  # `:PrivateKeyInfo` record raises FunctionClauseError (verified on
  # OTP 29), which the caller's rescue would misreport as
  # `:unsupported_key_encryption`, i.e. silently rejecting a supported
  # key. Re-encode to DER and go through the entry-tuple form instead.
  # On OTP 29 this branch is unreachable (decode already yields
  # `:RSAPrivateKey`/`:ECPrivateKey`); it exists for other/older builds,
  # so it must degrade rather than raise.
  defp unwrap_pkcs8(decoded) when elem(decoded, 0) == :PrivateKeyInfo do
    der = :public_key.der_encode(:PrivateKeyInfo, decoded)
    :public_key.pem_entry_decode({:PrivateKeyInfo, der, :not_encrypted})
  rescue
    _error -> decoded
  end

  defp unwrap_pkcs8(decoded), do: decoded

  defp encode_plain(key_entity) do
    type = elem(key_entity, 0)
    :public_key.pem_encode([:public_key.pem_entry_encode(type, key_entity)])
  end

  defp classify_decrypt_failure(%MatchError{term: term}) do
    cond do
      unsupported_kdf?(term) -> :unsupported_key_encryption
      asn1_garbage?(term) -> :wrong_password
      true -> :wrong_password
    end
  end

  # Unexpected raise class from :public_key internals — the safe report is
  # "we could not handle this encryption", not "your password is wrong".
  defp classify_decrypt_failure(_other), do: :unsupported_key_encryption

  defp unsupported_kdf?({:"PBES2-params_keyDerivationFunc", @scrypt_kdf_oid, _params}), do: true
  defp unsupported_kdf?({:"PBES2-params_keyDerivationFunc", _other_oid, _params}), do: true
  defp unsupported_kdf?(_term), do: false

  defp asn1_garbage?({:error, {:asn1, _detail}}), do: true
  defp asn1_garbage?(_term), do: false
end
