defmodule Alternera.SSL.Changes.GenerateFromTenantCa do
  @moduledoc """
  Mints a `Alternera.SSL.ServerCertificate` from the tenant's own
  certificate authority instead of accepting uploaded material.

  Resolves the tenant's active CA, decrypts its private key, mints a leaf
  covering the requested `subjects` via
  `Alternera.SSL.LeafCertificateMinter`, and stores the CA certificate
  as `chain_pem` so clients receive the full path to the tenant CA.

  The resulting row is deliberately **indistinguishable** from an uploaded
  one apart from `source: :tenant_ca` — the minted PEMs are handed to
  `ValidateAndDeriveCertificateMetadata`, which performs the same
  validation, derives the same metadata (`subjects`, `not_before`,
  `not_after`, `fingerprint_sha256`), and Vault-encrypts the key. Every
  downstream consumer (SNI selection, site references, expiry warnings)
  therefore needs no knowledge of how the material was obtained.

  ## Trust

  A leaf signed by the tenant CA is only trusted by clients that already
  trust that CA — typically the same internal callers that trust it for
  MITM interception. Public-facing hostnames still need an uploaded,
  publicly-trusted certificate.
  """
  use Ash.Resource.Change

  require Logger

  alias Alternera.SSL.CaNotifications
  alias Alternera.SSL.CertificateHelper
  alias Alternera.SSL.Changes.ValidateAndDeriveCertificateMetadata
  alias Alternera.SSL.Errors.CertificateGenerationFailed
  alias Alternera.SSL.Errors.InvalidSubject
  alias Alternera.SSL.Errors.TenantCaUnavailable
  alias Alternera.SSL.LeafCertificateMinter
  alias Alternera.SSL.TenantCertificate

  @impl true
  def change(changeset, _opts, context) do
    # All of it runs in before_action, i.e. AFTER policy authorization:
    # decrypting the tenant CA key and minting a leaf (three `openssl`
    # processes) is expensive, and `change/3` runs when the changeset is
    # built, before `authorize`, so a caller the policies refuse would have
    # the node do that work, with the CA key of the tenant it named, for
    # nothing.
    Ash.Changeset.before_action(changeset, &generate(&1, context))
  end

  defp generate(changeset, context) do
    subjects = Ash.Changeset.get_argument(changeset, :subjects) || []
    validity_days = Ash.Changeset.get_argument(changeset, :validity_days)
    tenant_id = tenant_id(changeset, context)

    with {:ok, ca} <- fetch_active_ca(tenant_id),
         {:ok, ca_key_pem} <- decrypt_ca_key(ca, tenant_id),
         {:ok, minted} <-
           LeafCertificateMinter.mint(subjects, ca.ca_cert_pem, ca_key_pem,
             validity_days: validity_days
           ) do
      changeset
      |> Ash.Changeset.force_change_attribute(:cert_pem, minted.cert_pem)
      |> Ash.Changeset.force_change_attribute(:chain_pem, ca.ca_cert_pem)
      # Reuse the upload path's validation + metadata derivation verbatim so
      # generated and uploaded rows are byte-for-byte comparable. The minted
      # key is handed over as an option because this action deliberately has
      # no writable `key_pem` argument — the key is never client-supplied.
      |> ValidateAndDeriveCertificateMetadata.change([key_pem: minted.key_pem], context)
    else
      {:error, reason} -> Ash.Changeset.add_error(changeset, error_for(reason))
    end
  end

  # Attribute multitenancy: the tenant is on the changeset for tenant-scoped
  # calls, but internal callers may set the attribute directly instead.
  defp tenant_id(changeset, context) do
    changeset.tenant ||
      Ash.Changeset.get_attribute(changeset, :tenant_id) ||
      get_in(context, [Access.key(:actor), Access.key(:current_tenant_id)])
  end

  defp fetch_active_ca(nil), do: {:error, :no_active_ca}

  defp fetch_active_ca(tenant_id) do
    case TenantCertificate.get_active_for_tenant(%{tenant_id: tenant_id},
           actor: Alternera.SystemActor.new(),
           tenant: tenant_id
         ) do
      {:ok, %{ca_cert_pem: ca_cert_pem} = ca}
      when is_binary(ca_cert_pem) and ca_cert_pem != "" ->
        {:ok, ca}

      {:ok, _incomplete} ->
        Logger.error(
          "[GenerateFromTenantCa] active CA for tenant #{tenant_id} has no certificate material"
        )

        {:error, :no_active_ca}

      {:error, reason} ->
        Logger.warning(
          "[GenerateFromTenantCa] no active CA for tenant #{tenant_id}: #{inspect(reason)}"
        )

        {:error, :no_active_ca}
    end
  end

  # The tenant CA key and the minted leaf key now share one crypto system: the
  # Cloak vault. `CertificateHelper.decrypt_private_key/2` additionally reads
  # the retired secret_key_base-derived envelope for rows written before the
  # migration, so this call site does not care which format a row carries.
  defp decrypt_ca_key(%{ca_key_pem_encrypted: encrypted}, tenant_id)
       when is_binary(encrypted) do
    case CertificateHelper.decrypt_private_key(encrypted, tenant_id) do
      {:ok, pem} ->
        CaNotifications.clear_undecryptable_key(tenant_id)
        {:ok, pem}

      {:error, reason} ->
        Logger.error(
          "[GenerateFromTenantCa] could not decrypt CA key for tenant #{tenant_id}: #{inspect(reason)}"
        )

        # Surfaces as :no_active_ca to the caller, i.e. passthrough. Raise the
        # notification so that degradation is visible to an operator.
        CaNotifications.flag_undecryptable_key(tenant_id)

        {:error, :decrypt_failed}
    end
  end

  defp decrypt_ca_key(_ca, tenant_id) do
    Logger.error("[GenerateFromTenantCa] active CA for tenant #{tenant_id} has no private key")
    {:error, :decrypt_failed}
  end

  defp error_for({:invalid_subject, subject}), do: InvalidSubject.exception(subject: subject)
  defp error_for(:no_subjects), do: InvalidSubject.exception(subject: nil)

  defp error_for(reason) when reason in [:no_active_ca, :ca_expired, :decrypt_failed],
    do: TenantCaUnavailable.exception(reason: reason)

  # Distinct from :no_active_ca — an active CA row exists but its stored
  # certificate can't be parsed; reactivating a CA won't fix that.
  defp error_for(:invalid_ca_pem), do: TenantCaUnavailable.exception(reason: :invalid_ca_pem)
  defp error_for(reason), do: CertificateGenerationFailed.exception(reason: reason)
end
