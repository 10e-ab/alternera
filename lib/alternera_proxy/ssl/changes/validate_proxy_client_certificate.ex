defmodule AlterneraProxy.SSL.Changes.ValidateProxyClientCertificate do
  @moduledoc """
  Create-time validation + derivation for `AlterneraProxy.SSL.ProxyClientCertificate`
  (specs/029-secure-forward-proxy/data-model.md §1). A simplified sibling of
  `AlterneraProxy.SSL.Changes.ValidateClientCertificate` (028) — there is no
  private key, no password, no chain here: only a single leaf certificate
  pinning one `AlterneraProxy.Accounts.ProxyUser`.

  Validation order:

    1. `cert_pem` present and non-blank (else `pem_required`)
    2. parses to exactly one certificate — garbage, non-certificate PEM, or
       a PEM containing more than one certificate are all `invalid_pem`
       (pinning wants only the leaf; a bundle is refused rather than
       guessed at, reusing
       `AlterneraProxy.SSL.UpstreamClientCertificateValidation.parse_leaf/1`,
       which already rejects both non-armored blobs — `pem_required` — and
       multi-certificate PEMs — `invalid_pem`)
    3. not already expired (else `certificate_expired`). A not-yet-valid
       certificate is deliberately ALLOWED here — only the store refuses it
       at match time (data-model.md §4) — so `notBefore` is not checked.
    4. `proxy_user_id`, WHEN GIVEN, resolves to a `ProxyUser` in the SAME
       tenant as this changeset (else `proxy_user_not_found` — identical
       error for "does not exist" and "belongs to another tenant", so the
       API cannot be used to probe other tenants' proxy-user ids). Omitting
       it is allowed: certificates are registered before the user that will
       present them exists, and are bound afterwards.
    5. the derived fingerprint is not known elsewhere: registered in ANOTHER
       tenant, or deleted by another tenant (a
       `ProxyClientCertificateTombstone`) — both refuse as the single
       `certificate_not_registrable`, which says neither which of the two it
       is nor where. Registered in THIS tenant is
       `fingerprint_already_registered`. A friendly pre-check; the
       global `unique_fingerprint` identity is the race backstop

  On success, derives `subject`, `fingerprint_sha256`, `serial_number`,
  `valid_from`, `valid_until`, and re-encodes `cert_pem` from the parsed
  leaf so only that certificate is persisted — a caller cannot smuggle
  extra PEM blocks (a private key, say) into a column that is public and
  readable by any tenant reader. Nothing is persisted on any failure (Ash
  aborts the create when a change adds an error to the changeset).
  """
  use Ash.Resource.Change

  require Ash.Query
  require Logger

  alias AlterneraProxy.Accounts.ProxyUser
  alias AlterneraProxy.SSL.ProxyClientCertificate
  alias AlterneraProxy.SSL.ProxyClientCertificateTombstone
  alias AlterneraProxy.SSL.UpstreamClientCertificateValidation, as: Validation
  alias AlterneraProxy.SSL.X509

  alias AlterneraProxy.SSL.Errors.{
    CertificateExpired,
    CertificateNotRegistrable,
    FingerprintAlreadyRegistered,
    InvalidPem,
    PemRequired,
    ProxyUserNotFound
  }

  @impl true
  def change(changeset, _opts, _context) do
    # All validation runs in before_action, i.e. AFTER policy authorization:
    # an unauthorized caller must get 403, never a validation error — the
    # fingerprint pre-check in particular would otherwise leak cross-tenant
    # registration existence to callers who aren't allowed to write.
    Ash.Changeset.before_action(changeset, &validate_and_derive/1)
  end

  defp validate_and_derive(changeset) do
    cert_pem = Ash.Changeset.get_attribute(changeset, :cert_pem)
    proxy_user_id = Ash.Changeset.get_attribute(changeset, :proxy_user_id)
    tenant_id = changeset.tenant

    with {:ok, leaf_der} <- parse_leaf(cert_pem),
         {:ok, otp_cert} <- Validation.decode_otp_certificate(leaf_der),
         {:ok, valid_from, valid_until} <- Validation.validity_window(otp_cert),
         :ok <- Validation.ensure_not_expired(valid_until),
         :ok <- ensure_proxy_user(proxy_user_id, tenant_id),
         fingerprint <- X509.fingerprint(leaf_der),
         :ok <- ensure_fingerprint_available(fingerprint, tenant_id) do
      changeset
      # Re-encode from the parsed leaf rather than persisting the caller's
      # string: parse_leaf/1 only asserts that exactly one CERTIFICATE block
      # is present, so anything else bundled alongside it — notably a
      # `-----BEGIN PRIVATE KEY-----` block — would otherwise be stored
      # verbatim in `cert_pem`, which is PUBLIC and readable by any tenant
      # reader. This resource holds public certificate material, never a key.
      |> Ash.Changeset.force_change_attribute(:cert_pem, encode_leaf_pem(leaf_der))
      |> Ash.Changeset.force_change_attribute(:subject, Validation.subject(otp_cert))
      |> Ash.Changeset.force_change_attribute(:fingerprint_sha256, fingerprint)
      |> Ash.Changeset.force_change_attribute(:serial_number, Validation.serial_number(otp_cert))
      |> Ash.Changeset.force_change_attribute(:valid_from, valid_from)
      |> Ash.Changeset.force_change_attribute(:valid_until, valid_until)
    else
      {:error, reason} ->
        # Reason is an atom (or small tagged tuple) — never certificate
        # material. Logged so repeated failed registrations leave a
        # server-side trail.
        Logger.warning(
          "[ProxyClientCertificate] certificate validation failed for tenant " <>
            "#{inspect(tenant_id)}: #{inspect(reason)}"
        )

        Ash.Changeset.add_error(changeset, error_for(reason))
    end
  end

  defp encode_leaf_pem(leaf_der),
    do: :public_key.pem_encode([{:Certificate, leaf_der, :not_encrypted}])

  defp parse_leaf(nil), do: {:error, :pem_required}
  defp parse_leaf(""), do: {:error, :pem_required}
  defp parse_leaf(cert_pem) when is_binary(cert_pem), do: Validation.parse_leaf(cert_pem)
  defp parse_leaf(_other), do: {:error, :pem_required}

  # Unbound is legitimate: certificates are registered before the proxy user
  # that will use them exists (see the resource's :proxy_user relationship).
  # The store refuses an unbound certificate at handshake time.
  defp ensure_proxy_user(nil, _tenant_id), do: :ok

  defp ensure_proxy_user(proxy_user_id, tenant_id) do
    case Ash.get(ProxyUser, proxy_user_id, tenant: tenant_id, authorize?: false) do
      {:ok, _proxy_user} -> :ok
      {:error, _error} -> {:error, :proxy_user_not_found}
    end
  end

  defp ensure_fingerprint_available(fingerprint, tenant_id) do
    registered_in =
      ProxyClientCertificate
      |> Ash.Query.filter(fingerprint_sha256 == ^fingerprint)
      |> Ash.Query.select([:tenant_id])
      |> Ash.read!(authorize?: false)
      |> Enum.map(& &1.tenant_id)

    tombstoned_by =
      ProxyClientCertificateTombstone
      |> Ash.Query.filter(fingerprint_sha256 == ^fingerprint)
      |> Ash.read!(authorize?: false)
      |> Enum.map(& &1.tenant_id)

    cond do
      Enum.any?(registered_in, &(&1 != tenant_id)) -> {:error, :certificate_not_registrable}
      Enum.any?(tombstoned_by, &(&1 != tenant_id)) -> {:error, :certificate_not_registrable}
      registered_in != [] -> {:error, {:fingerprint_already_registered, fingerprint}}
      true -> :ok
    end
  end

  defp error_for(:pem_required), do: PemRequired.exception([])
  defp error_for(:invalid_pem), do: InvalidPem.exception([])
  defp error_for(:certificate_expired), do: CertificateExpired.exception([])
  defp error_for(:certificate_not_registrable), do: CertificateNotRegistrable.exception([])
  defp error_for(:proxy_user_not_found), do: ProxyUserNotFound.exception([])

  defp error_for({:fingerprint_already_registered, fingerprint}),
    do: FingerprintAlreadyRegistered.exception(fingerprint: fingerprint)
end
