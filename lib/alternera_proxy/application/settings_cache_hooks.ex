defmodule AlterneraProxy.Application.SettingsCacheHooks do
  @moduledoc """
  The implementation of `AlterneraProxy.SettingsCache.Hooks`: what `SSL` and
  `Proxy` answer for the settings cache. It sits in the composition root
  because it names both, and the Kernel may name neither.
  """

  @behaviour AlterneraProxy.SettingsCache.Hooks

  alias AlterneraProxy.Proxy.PoolManager
  alias AlterneraProxy.SSL.TenantCertificate
  alias AlterneraProxy.SystemActor

  # `tenant:` is REQUIRED: TenantCertificate uses attribute multitenancy, so a
  # read without it fails with Ash.Error.Invalid.TenantRequired. Omitting it
  # made this return :no_active_cert for EVERY tenant — silently falling every
  # tenant's MITM leaves back to the system CA instead of their own active CA.
  # `not_found_error?: false` turns "tenant has no active cert" (a normal,
  # expected state for most tenants) into `{:ok, nil}` instead of an
  # Ash.Error.Query.NotFound — so only GENUINE failures reach the error
  # branch and get logged.
  @impl true
  def active_certificate(tenant_id) do
    TenantCertificate.get_active_for_tenant(%{tenant_id: tenant_id},
      actor: SystemActor.new(),
      tenant: tenant_id,
      not_found_error?: false
    )
  end

  @impl true
  def retire_upstream_pools(tenant_id) do
    PoolManager.retire_pools(tenant_id, :upstream_verification_changed)
  end
end
