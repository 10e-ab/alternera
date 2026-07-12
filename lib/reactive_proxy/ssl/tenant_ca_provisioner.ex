defmodule ReactiveProxy.SSL.TenantCaProvisioner do
  @moduledoc """
  Generates and activates a default per-tenant MITM CA.

  This is what makes the invariant "an active tenant always has an active CA"
  true by construction. It is invoked from an `after_action` hook on tenant
  creation (`ReactiveProxy.Accounts.Changes.GenerateTenantCa`) so a new tenant
  is born with its own CA instead of leaning on a shared installation-wide
  default CA. It reuses the exact generate → encrypt → persist → activate path
  the admin certificates UI uses, extracted here so it can run headless from
  the create hook and be unit-tested directly.

  Idempotence: if the tenant already has an active certificate this is a no-op
  (`{:ok, :already_active}`) — the single-active-per-tenant unique index means
  we must never blindly create+activate a second one.
  """

  require Logger

  alias ReactiveProxy.SSL.CertificateHelper
  alias ReactiveProxy.SSL.CertificateManager
  alias ReactiveProxy.SSL.TenantCertificate

  @default_validity_days 3650
  @default_key_size 2048

  @doc """
  Provisions (generate + persist + activate) a default CA for a tenant.

  Returns `{:ok, cert}` on success, `{:ok, :already_active}` if the tenant
  already has an active certificate, or `{:error, reason}`. Errors are logged;
  fire-and-forget callers (the create hook) may ignore the result.

  Options: `:validity_days` (default #{@default_validity_days}),
  `:key_size` (default #{@default_key_size}).
  """
  @spec provision_default_ca(String.t(), String.t() | nil, keyword()) ::
          {:ok, struct()} | {:ok, :already_active} | {:error, term()}
  def provision_default_ca(tenant_id, tenant_name \\ nil, opts \\ []) when is_binary(tenant_id) do
    actor = ReactiveProxy.SystemActor.new()

    case TenantCertificate.get_active_for_tenant(%{tenant_id: tenant_id},
           actor: actor,
           tenant: tenant_id
         ) do
      {:ok, %{} = _existing} ->
        {:ok, :already_active}

      _no_active ->
        generate_and_activate(tenant_id, tenant_name, opts, actor)
    end
  end

  defp generate_and_activate(tenant_id, tenant_name, opts, actor) do
    org = tenant_org(tenant_name)

    gen_params = %{
      organization: org,
      common_name: "#{org} Proxy CA",
      validity_days: Keyword.get(opts, :validity_days, @default_validity_days),
      key_size: Keyword.get(opts, :key_size, @default_key_size)
    }

    with {:ok, %{cert_pem: cert_pem, key_pem: key_pem, metadata: metadata}} <-
           CertificateHelper.generate_ca_certificate(gen_params),
         encrypted_key = CertificateHelper.encrypt_private_key(key_pem, tenant_id),
         {:ok, cert} <-
           TenantCertificate.create(
             %{
               tenant_id: tenant_id,
               name: "Default CA",
               description: "Auto-generated when the tenant was created",
               cert_type: :generated,
               ca_cert_pem: cert_pem,
               ca_key_pem_encrypted: encrypted_key,
               organization: org,
               common_name: gen_params.common_name,
               subject_info: metadata[:subject_info],
               issuer_info: metadata[:issuer_info],
               valid_from: metadata[:valid_from],
               valid_until: metadata[:valid_until],
               fingerprint: metadata[:fingerprint],
               serial_number: metadata[:serial_number]
             },
             actor: actor,
             tenant: tenant_id
           ),
         {:ok, activated} <- TenantCertificate.activate(cert, actor: actor, tenant: tenant_id) do
      # The DB row is the source of truth for "the tenant has an active CA".
      # Writing the CA files to disk is a cache and is best-effort: a failure
      # here must not fail provisioning (the row still holds, and the signing
      # path materializes on demand / falls back while the system CA still
      # exists).
      materialize_to_disk(tenant_id, cert.id)

      Logger.info(
        "[TenantCaProvisioner] Provisioned default CA #{cert.id} for tenant #{tenant_id}"
      )

      {:ok, activated}
    else
      {:error, reason} = error ->
        Logger.error(
          "[TenantCaProvisioner] Failed to provision default CA for tenant #{tenant_id}: #{inspect(reason)}"
        )

        error
    end
  end

  defp materialize_to_disk(tenant_id, cert_id) do
    case CertificateManager.activate_tenant_certificate(tenant_id, cert_id) do
      :ok ->
        :ok

      {:error, reason} ->
        Logger.error(
          "[TenantCaProvisioner] CA row active but disk materialization failed for tenant " <>
            "#{tenant_id} (will materialize on demand): #{inspect(reason)}"
        )

        :ok
    end
  rescue
    e ->
      Logger.error(
        "[TenantCaProvisioner] disk materialization raised for tenant #{tenant_id}: #{inspect(e)}"
      )

      :ok
  catch
    :exit, reason ->
      Logger.error(
        "[TenantCaProvisioner] disk materialization exited for tenant #{tenant_id}: #{inspect(reason)}"
      )

      :ok
  end

  defp tenant_org(name) when is_binary(name) do
    case String.trim(name) do
      "" -> "ReactiveProxy Tenant"
      trimmed -> trimmed
    end
  end

  defp tenant_org(_), do: "ReactiveProxy Tenant"
end
