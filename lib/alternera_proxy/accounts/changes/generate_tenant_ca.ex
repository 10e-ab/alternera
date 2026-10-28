defmodule AlterneraProxy.Accounts.Changes.GenerateTenantCa do
  @moduledoc """
  Ash change that auto-provisions a default per-tenant MITM CA for a newly
  created tenant, so every active tenant owns its own CA rather than relying on
  a shared installation-wide default CA.

  Runs in an `after_transaction` hook (same pattern as
  `CreateTenantPartitions`), so the certificate row can only ever reference a
  committed tenant. By default the work is spawned as a task: CA generation
  shells out to openssl (~tens of ms) and the disk/cache side effects should
  not block the request that created the tenant. The brief window before the
  CA lands is harmless for a tenant created from the UI or the API — it has no
  clients connecting yet.

  It is not harmless for the seeds: `mix run priv/repo/seeds.exs` returns as
  soon as the script ends and the BEAM exits with the task still queued, so a
  fresh install came up with no CA at all and every `CONNECT` was blind
  passthrough. `AlterneraProxy.Seeds` therefore sets `provision_sync: true` in
  the changeset context, which runs the provisioning inline in the calling
  process before the create returns.

  The async path is skipped under the SQL sandbox (tests): spawned tasks don't
  inherit the sandbox connection, and generating a real CA per tenant fixture
  would be slow and pointless. The sync path runs under the sandbox, because
  it stays in the owning process; the seeds test relies on that.
  """

  use Ash.Resource.Change

  alias AlterneraProxy.SSL.TenantCaProvisioner

  @impl true
  def change(changeset, _opts, _context) do
    Ash.Changeset.after_transaction(changeset, fn changeset, result ->
      with {:ok, tenant} <- result,
           :ok <- provision(tenant, sync?(changeset)) do
        result
      end
    end)
  end

  # Inline: a failure becomes the action's result. The tenant row is already
  # committed, so the caller sees a raise from `Ash.create!` rather than a
  # silently bare tenant, and the next seeds run repairs it through
  # `Seeds.default_tenant!/0`'s existing-tenant branch.
  defp provision(tenant, true) do
    case TenantCaProvisioner.provision_default_ca(tenant.id, tenant.name) do
      {:ok, _} ->
        :ok

      {:error, reason} ->
        {:error, "could not provision a default CA for tenant #{tenant.id}: #{inspect(reason)}"}
    end
  end

  # Spawned: the provisioner logs its own failure, and the "no active CA"
  # notification is the safety net.
  defp provision(tenant, false) do
    unless using_sandbox_pool?() do
      Task.start(fn ->
        TenantCaProvisioner.provision_default_ca(tenant.id, tenant.name)
      end)
    end

    :ok
  end

  defp sync?(changeset), do: Map.get(changeset.context, :provision_sync, false) == true

  defp using_sandbox_pool? do
    repo_config = Application.get_env(:alternera_proxy, AlterneraProxy.Repo, [])
    Keyword.get(repo_config, :pool) == Ecto.Adapters.SQL.Sandbox
  end
end
