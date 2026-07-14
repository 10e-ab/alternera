defmodule ReactiveProxy.Accounts.Changes.GenerateTenantCa do
  @moduledoc """
  Ash change that auto-provisions a default per-tenant MITM CA for a newly
  created tenant, so every active tenant owns its own CA rather than relying on
  a shared installation-wide default CA.

  Runs asynchronously in an `after_action` hook (same pattern as
  `CreateTenantPartitions`): CA generation shells out to openssl (~tens of ms)
  and the disk/cache side effects should not block or ride the tenant-create
  transaction. The brief window before the CA lands is harmless — a
  just-created tenant has no clients connecting yet, and traffic falls back to
  the still-present system CA until the tenant CA is active.

  Skipped under the SQL sandbox (tests): spawned tasks don't inherit the
  sandbox connection, and generating a real CA per tenant fixture would be slow
  and pointless. `TenantCaProvisioner.provision_default_ca/3` is unit-tested
  directly instead.
  """

  use Ash.Resource.Change

  alias ReactiveProxy.SSL.TenantCaProvisioner

  @impl true
  def change(changeset, _opts, _context) do
    Ash.Changeset.after_action(changeset, fn _changeset, tenant ->
      unless using_sandbox_pool?() do
        Task.start(fn ->
          TenantCaProvisioner.provision_default_ca(tenant.id, tenant.name)
        end)
      end

      {:ok, tenant}
    end)
  end

  defp using_sandbox_pool? do
    repo_config = Application.get_env(:reactive_proxy, ReactiveProxy.Repo, [])
    Keyword.get(repo_config, :pool) == Ecto.Adapters.SQL.Sandbox
  end
end
