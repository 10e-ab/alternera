defmodule AlterneraProxy.SSL.Changes.ValidateClientCertificate do
  @moduledoc """
  Runs `AlterneraProxy.SSL.UpstreamClientCertificateValidation` plus
  `AlterneraProxy.SSL.ClientKeyDecryptor` against the uploaded PEM
  material on `UpstreamClientCertificate` create, in the exact order of
  `specs/028-upstream-mtls-client/data-model.md` validation rules 1–9:

    1. leaf `cert_pem` parses to exactly one certificate (else
       `invalid_pem`, or `pem_required` if it isn't PEM-armored at all)
    2. `chain_pem` (if given) parses to ≥1 certificates (else `invalid_pem`)
    3. the `key_pem` argument decrypts (`password_required`,
       `wrong_password`, `unsupported_key_encryption`, or `invalid_pem`)
    4. the decrypted key matches the leaf's public key (else `key_mismatch`)
    5. the leaf is not already expired (else `certificate_expired`)
    6. the chain links into a single leaf-first path (else `broken_chain`;
       stores the NORMALIZED order regardless of upload order)
    7. `host_patterns` is non-empty and every entry is syntactically valid
       (else `invalid_host_pattern`)

  On success, derives `subject`, `fingerprint_sha256`, `serial_number`,
  `key_type`, `valid_from`, `valid_until`, the normalized `chain_pem`, and
  Vault-encrypts the DECRYPTED plaintext key into `key_pem_encrypted` —
  the original (possibly password-protected) upload and the password
  argument are both discarded, never persisted.

  Nothing is persisted on any failure (Ash aborts the create when a
  change adds an error to the changeset). Failures are logged with the
  reason atom only — key and password material never appear in logs.
  """
  use Ash.Resource.Change

  require Logger

  alias AlterneraProxy.SSL.ClientKeyDecryptor
  alias AlterneraProxy.SSL.UpstreamClientCertificateValidation, as: Validation

  alias AlterneraProxy.SSL.Errors.{
    BrokenChain,
    CertificateExpired,
    CertificateNotYetValid,
    InvalidHostPattern,
    InvalidPem,
    KeyMismatch,
    PasswordRequired,
    PemRequired,
    UnsupportedKeyEncryption,
    WrongPassword
  }

  @impl true
  def change(changeset, _opts, _context) do
    cert_pem = Ash.Changeset.get_attribute(changeset, :cert_pem)
    chain_pem = Ash.Changeset.get_attribute(changeset, :chain_pem)
    host_patterns = Ash.Changeset.get_attribute(changeset, :host_patterns)
    key_pem = Ash.Changeset.get_argument(changeset, :key_pem)
    key_password = Ash.Changeset.get_argument(changeset, :key_password)

    with {:ok, leaf_der} <- Validation.parse_leaf(cert_pem),
         {:ok, otp_cert} <- Validation.decode_otp_certificate(leaf_der),
         {:ok, chain_ders} <- Validation.parse_chain(chain_pem),
         {:ok, decrypted_key_pem} <- ClientKeyDecryptor.decrypt(key_pem, key_password),
         :ok <- Validation.match_key(otp_cert, decrypted_key_pem),
         {:ok, valid_from, valid_until} <- Validation.validity_window(otp_cert),
         :ok <- Validation.ensure_not_expired(valid_until),
         :ok <- Validation.ensure_already_valid(valid_from),
         {:ok, normalized_chain_ders} <- Validation.normalize_chain(leaf_der, chain_ders),
         :ok <- Validation.validate_host_patterns(host_patterns) do
      changeset
      |> Ash.Changeset.force_change_attribute(:subject, Validation.subject(otp_cert))
      |> Ash.Changeset.force_change_attribute(
        :fingerprint_sha256,
        Validation.fingerprint(leaf_der)
      )
      |> Ash.Changeset.force_change_attribute(:serial_number, Validation.serial_number(otp_cert))
      |> Ash.Changeset.force_change_attribute(:key_type, Validation.key_type(otp_cert))
      |> Ash.Changeset.force_change_attribute(:valid_from, valid_from)
      |> Ash.Changeset.force_change_attribute(:valid_until, valid_until)
      |> Ash.Changeset.force_change_attribute(
        :chain_pem,
        Validation.encode_chain_pem(normalized_chain_ders)
      )
      |> Ash.Changeset.force_change_attribute(
        :key_pem_encrypted,
        AlterneraProxy.Vault.encrypt!(decrypted_key_pem)
      )
    else
      {:error, reason} ->
        # Reason is an atom — never PEM/key/password material. Logged so
        # repeated failed uploads leave a server-side trail.
        Logger.warning(
          "[UpstreamClientCertificate] certificate validation failed for tenant " <>
            "#{inspect(changeset.tenant)}: #{inspect(reason)}"
        )

        Ash.Changeset.add_error(changeset, error_for(reason))
    end
  end

  defp error_for(:pem_required), do: PemRequired.exception([])
  defp error_for(:invalid_pem), do: InvalidPem.exception([])
  defp error_for(:password_required), do: PasswordRequired.exception([])
  defp error_for(:wrong_password), do: WrongPassword.exception([])
  defp error_for(:unsupported_key_encryption), do: UnsupportedKeyEncryption.exception([])
  defp error_for(:key_mismatch), do: KeyMismatch.exception([])
  defp error_for(:certificate_expired), do: CertificateExpired.exception([])

  defp error_for({:certificate_not_yet_valid, valid_from}),
    do: CertificateNotYetValid.exception(valid_from: valid_from)

  defp error_for(:broken_chain), do: BrokenChain.exception([])
  defp error_for(:invalid_host_pattern), do: InvalidHostPattern.exception([])
end
