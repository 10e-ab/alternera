defmodule Alternera.Seeds do
  @moduledoc """
  Idempotent bootstrap helpers used by `priv/repo/seeds.exs`.

  These live in `lib/` rather than inline in the seed script so they can be
  tested — the fresh-install path is otherwise only exercised on a real
  install, which is exactly where a regression is most expensive.
  """

  use Boundary,
    top_level?: true,
    deps: [Alternera, Alternera.{SSL, Workers}],
    exports: :all

  require Ash.Query

  alias Alternera.Accounts.Tenant
  alias Alternera.SSL.TenantCaProvisioner
  alias Alternera.Workers.PartitionMaintenanceWorker

  @default_tenant_name "Default Organization"

  @doc "Name of the tenant created on a fresh install."
  def default_tenant_name, do: @default_tenant_name

  @doc """
  Fetch the default tenant, creating it if this is a fresh install.

  Creation goes through the `:create` action rather than `Ash.Seed.seed!/2`
  so the tenant inherits the installation's configured `:default_settings`
  (masking headers, query params and body patterns). Seeding wrote straight
  to the data layer, bypassing the action, and additionally passed empty
  masking lists — so the primary tenant of every fresh install recorded
  authorization headers and passwords in the clear, while any tenant created
  later through the UI was masked correctly.

  Only `:name` is passed: every other field must fall through to its default
  so there is a single source of truth for what a new tenant looks like.

  The create action provisions the tenant's CA and its partitions in
  `after_transaction` hooks that normally run as spawned tasks. The seeding
  BEAM exits as soon as the script ends, before such a task gets to run, which
  left every fresh install with a tenant that had no CA (every `CONNECT` a
  blind passthrough) and no partitions. `provision_sync: true` in the
  changeset context makes both hooks run inline, so they are done when this
  function returns.
  """
  def default_tenant! do
    case find_default_tenant() do
      {:ok, %Tenant{} = tenant} ->
        ensure_provisioned!(tenant)

      _ ->
        Tenant
        |> Ash.Changeset.new()
        |> Ash.Changeset.set_context(%{provision_sync: true})
        |> Ash.Changeset.for_create(:create, %{name: @default_tenant_name})
        |> Ash.create!(authorize?: false)
    end
  end

  @doc """
  The addresses the seeded **Localhost Client** admits with no credential,
  each with its description.

  `127.0.0.1` always. `172.18.0.1`, the gateway of the first network Docker
  Compose makes, only outside a release: in the development container it is
  the address a client on the host arrives from. A release must not trust
  it. Where a release runs on such a bridge and the published proxy port is
  source-NATed to the gateway, every outside client arrives from that
  address, and the entry made the installation an open forward proxy.

  `release?` defaults to whether this BEAM was started by a release script,
  which exports `RELEASE_NAME` (`bin/seed`); `mix run priv/repo/seeds.exs`
  has none.
  """
  @spec localhost_client_addresses(boolean()) :: [{String.t(), String.t()}]
  def localhost_client_addresses(release? \\ release?()) do
    loopback = {"127.0.0.1", "Localhost"}

    if release? do
      [loopback]
    else
      [loopback, {"172.18.0.1", "Docker host bridge IP (development)"}]
    end
  end

  defp release?, do: System.get_env("RELEASE_NAME") not in [nil, ""]

  # A tenant that exists before the seeds run did not come through the sync
  # create above. Two known sources: the multitenancy data migration, which
  # until 2026-09-26 inserted "Default Organization" into a fresh database
  # (bypassing the action: no CA, no partitions), and installs seeded while
  # the create hooks were fire-and-forget. Both are idempotent to repair, and
  # the seeds run at every container start, so such an install heals itself.
  # The tenant's settings are left alone: a narrow protocol list or empty
  # masking on an existing tenant may be deliberate.
  defp ensure_provisioned!(%Tenant{} = tenant) do
    case TenantCaProvisioner.provision_default_ca(tenant.id, tenant.name) do
      {:ok, _} ->
        :ok

      {:error, reason} ->
        raise "cannot provision a CA for tenant #{tenant.id}: #{inspect(reason)}"
    end

    case PartitionMaintenanceWorker.maintain_tenant(tenant.id) do
      :ok ->
        :ok

      {:error, reason} ->
        raise "cannot create partitions for tenant #{tenant.id}: #{inspect(reason)}"
    end

    tenant
  end

  defp find_default_tenant do
    Tenant
    |> Ash.Query.filter(name: @default_tenant_name)
    |> Ash.read_one(authorize?: false)
  end
end
