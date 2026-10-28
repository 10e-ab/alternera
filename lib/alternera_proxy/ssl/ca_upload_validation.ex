defmodule AlterneraProxy.SSL.CaUploadValidation do
  @moduledoc """
  Pure validation for a CA uploaded on the Certificates tab: the certificate
  and, when one is given, its private key. Only `:public_key` and `:crypto`.

  An uploaded CA signs MITM leaves through `openssl`
  (`AlterneraProxy.SSL.CertificateManager`), so what is stored must be
  something `openssl` can sign with unattended:

    * the certificate is a CA (`basicConstraints` says `CA:TRUE`) — a leaf
      stored as a CA signs certificates no client accepts
    * the key is not passphrase-protected — nothing can answer the prompt,
      and every later signature would fail
    * the key is the certificate's own

  The key is optional, as it is on the form: a CA without one can be listed
  but `TenantCertificate`'s `:activate` refuses it.
  """

  require AlterneraProxy.SSL.X509

  alias AlterneraProxy.SSL.X509

  @basic_constraints_oid {2, 5, 29, 19}

  @type reason ::
          :invalid_certificate | :not_a_ca | :key_encrypted | :invalid_key | :key_mismatch

  @spec validate(String.t(), String.t() | nil) :: :ok | {:error, reason()}
  def validate(cert_pem, key_pem) do
    with {:ok, otp_cert} <- decode_certificate(cert_pem),
         :ok <- ensure_ca(otp_cert) do
      validate_key(otp_cert, key_pem)
    end
  end

  @doc "What to tell the person who uploaded it."
  @spec message(reason()) :: String.t()
  def message(:invalid_certificate), do: "Invalid certificate format"

  def message(:not_a_ca),
    do: "This certificate is not a CA certificate (no CA:TRUE basic constraint) and cannot sign"

  def message(:key_encrypted),
    do:
      "The private key is passphrase-protected. Remove the passphrase " <>
        "(openssl pkey -in ca-key.pem -out ca-key-plain.pem) and upload it again"

  def message(:invalid_key), do: "The private key is not a PEM-encoded RSA or EC private key"
  def message(:key_mismatch), do: "The private key does not match the certificate"

  # A paste that carries the CA's chain is accepted; the first certificate is
  # the one that is stored and the one checked.
  defp decode_certificate(cert_pem) when is_binary(cert_pem) do
    with [der | _] <- X509.certificate_ders(cert_pem),
         {:ok, otp_cert} <- X509.decode_otp_certificate(der) do
      {:ok, otp_cert}
    else
      _ -> {:error, :invalid_certificate}
    end
  end

  defp decode_certificate(_cert_pem), do: {:error, :invalid_certificate}

  defp ensure_ca(otp_cert) do
    extensions =
      otp_cert |> X509.otp_certificate(:tbsCertificate) |> X509.otp_tbs_certificate(:extensions)

    if is_list(extensions) and Enum.any?(extensions, &ca_constraint?/1) do
      :ok
    else
      {:error, :not_a_ca}
    end
  end

  defp ca_constraint?(ext) do
    X509.extension(ext, :extnID) == @basic_constraints_oid and
      match?({:BasicConstraints, true, _path_len}, X509.extension(ext, :extnValue))
  end

  defp validate_key(_otp_cert, nil), do: :ok

  defp validate_key(otp_cert, key_pem) when is_binary(key_pem) do
    cond do
      String.trim(key_pem) == "" -> :ok
      encrypted?(key_pem) -> {:error, :key_encrypted}
      true -> match_key(otp_cert, key_pem)
    end
  end

  defp validate_key(_otp_cert, _key_pem), do: {:error, :invalid_key}

  # Read off the armor rather than the decoded entry: `:public_key` cannot
  # decode every encryption `openssl` writes (scrypt, for one), and such a
  # key must still be reported as encrypted, not as unreadable. PKCS#8 says
  # so in its label, the traditional format in a `Proc-Type` header.
  defp encrypted?(key_pem) do
    String.contains?(key_pem, "ENCRYPTED PRIVATE KEY-----") or
      String.contains?(key_pem, "Proc-Type: 4,ENCRYPTED")
  end

  defp match_key(otp_cert, key_pem) do
    case X509.decode_private_key(key_pem) do
      {:ok, private_key} ->
        if X509.keys_match?(otp_cert, private_key), do: :ok, else: {:error, :key_mismatch}

      :error ->
        {:error, :invalid_key}
    end
  end
end
