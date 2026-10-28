defmodule AlterneraProxy.SSL.Changes.ValidateAndDeriveCertificateMetadata do
  @moduledoc """
  Runs `AlterneraProxy.SSL.ServerCertificateValidation.validate/3` against
  the uploaded PEM material on `ServerCertificate` create (FR-013).

  On success, derives `subjects`, `not_before`, `not_after`, and
  `fingerprint_sha256`, and Vault-encrypts the write-only `key_pem`
  argument into `key_pem_encrypted` — the raw key never gets persisted or
  echoed back (contracts/server_certificates_api.md).

  On failure, adds the specific `AlterneraProxy.SSL.Errors.*` exception so
  the JSON:API layer renders the exact FR-013 error code (`invalid_pem`,
  `key_mismatch`, `certificate_expired`, `certificate_not_yet_valid`)
  instead of a generic validation error.
  """
  use Ash.Resource.Change

  require Logger

  alias AlterneraProxy.SSL.Errors.CertificateExpired
  alias AlterneraProxy.SSL.Errors.CertificateNotYetValid
  alias AlterneraProxy.SSL.Errors.InvalidPem
  alias AlterneraProxy.SSL.Errors.KeyMismatch
  alias AlterneraProxy.SSL.ServerCertificateValidation

  @impl true
  def change(changeset, opts, _context) do
    cert_pem = Ash.Changeset.get_attribute(changeset, :cert_pem)
    chain_pem = Ash.Changeset.get_attribute(changeset, :chain_pem)
    # `:key_pem` is the write-only argument on the upload action. Actions that
    # produce the key themselves (`:generate_from_tenant_ca`) have no such
    # argument to set, so they hand it over as an option instead.
    key_pem = opts[:key_pem] || Ash.Changeset.get_argument(changeset, :key_pem)

    case ServerCertificateValidation.validate(cert_pem, chain_pem, key_pem) do
      {:ok, meta} ->
        changeset
        |> Ash.Changeset.force_change_attribute(:subjects, meta.subjects)
        |> Ash.Changeset.force_change_attribute(:not_before, meta.not_before)
        |> Ash.Changeset.force_change_attribute(:not_after, meta.not_after)
        |> Ash.Changeset.force_change_attribute(:fingerprint_sha256, meta.fingerprint_sha256)
        |> Ash.Changeset.force_change_attribute(
          :key_pem_encrypted,
          AlterneraProxy.Vault.encrypt!(key_pem)
        )

      {:error, reason} ->
        # Reason is an atom — never PEM/key material. Logged so repeated
        # failed uploads leave a server-side trail for support/security work.
        Logger.warning(
          "[ServerCertificate] certificate validation failed for tenant " <>
            "#{inspect(changeset.tenant)}: #{inspect(reason)}"
        )

        Ash.Changeset.add_error(changeset, error_for(reason))
    end
  end

  defp error_for(:invalid_pem), do: InvalidPem.exception([])
  defp error_for(:key_mismatch), do: KeyMismatch.exception([])
  defp error_for(:certificate_expired), do: CertificateExpired.exception([])

  defp error_for({:certificate_not_yet_valid, valid_from}),
    do: CertificateNotYetValid.exception(valid_from: valid_from)
end
