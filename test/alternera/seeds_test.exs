defmodule Alternera.SeedsTest do
  @moduledoc """
  Guards the fresh-install path.

  The default tenant used to be created with `Ash.Seed.seed!/2`, which writes
  straight to the data layer and bypasses the `:create` action that applies the
  configured `:default_settings`. It also passed explicit empty masking lists.
  Either alone was enough to leave the primary tenant of every fresh install
  recording authorization headers and passwords in the clear, while tenants
  created later through the UI were masked correctly.
  """
  # async: false — the seeds create the default tenant's partitions, and
  # `CREATE TABLE ... PARTITION OF` locks the shared parent tables until the
  # sandbox transaction ends; the default tenant's name is unique, too.
  use Alternera.DataCase, async: false

  require Ash.Query

  alias Alternera.Accounts.{Tenant, TenantSlug}
  alias Alternera.Partition.Naming
  alias Alternera.Repo
  alias Alternera.Seeds
  alias Alternera.Settings.Defaults
  alias Alternera.SSL.TenantCertificate

  # The test database is already seeded with a default tenant, so exercising the
  # fresh-install branch means removing it first. Rolled back with the sandbox
  # transaction at the end of each test. Tenant deletion refuses enabled
  # tenants, so disable before destroying.
  defp simulate_fresh_install do
    Tenant
    |> Ash.read!(authorize?: false)
    |> Enum.filter(&(&1.name == Seeds.default_tenant_name()))
    |> Enum.each(fn tenant ->
      tenant
      |> Ash.update!(%{disabled: true}, action: :update, authorize?: false)
      |> Ash.destroy!(authorize?: false)
    end)
  end

  # One fresh install for the module, in its shared sandbox
  # (`DataCase.start_shared_sandbox/1`): each test rolls back to it on exit.
  # What "when the seeds return" means is read right after the call, before
  # anything else runs, as each test used to do after its own install;
  # installing took about a third of a second per test.
  setup_all do
    shared = Alternera.DataCase.start_shared_sandbox()
    simulate_fresh_install()
    tenant = Seeds.default_tenant!()

    Map.merge(shared, %{
      fresh: tenant,
      fresh_active_cas: active_cas(tenant),
      fresh_partitions: Map.new(Naming.table_types(), &{&1, tenant_partition_exists?(tenant, &1)})
    })
  end

  defp active_cas(tenant) do
    TenantCertificate
    |> Ash.Query.filter(active == true)
    |> Ash.read!(authorize?: false, tenant: tenant.id)
  end

  defp tenant_partition_exists?(tenant, table_type),
    do: partition_exists?(Naming.tenant_partition_name(table_type, tenant.id))

  describe "default_tenant!/0 on a fresh install" do
    test "the fresh-install tenant inherits the configured masking defaults", %{fresh: tenant} do
      assert tenant.mask_headers == Defaults.mask_headers()
      assert tenant.mask_query_params == Defaults.mask_query_params()
      assert tenant.mask_body_patterns == Defaults.mask_body_patterns()
    end

    test "masking is actually populated, not merely equal to an empty default", %{
      fresh: tenant
    } do
      # Pins the property that matters on a real install: the shipped config is
      # non-empty and reaches the tenant. Equality alone would pass vacuously if
      # someone emptied :default_settings.
      assert "authorization" in tenant.mask_headers
      assert "cookie" in tenant.mask_headers
      # The response that issues a session, beside the request that carries it.
      assert "set-cookie" in tenant.mask_headers
      assert "password" in tenant.mask_query_params
      assert tenant.mask_body_patterns != []
    end

    test "redaction stays off — it destroys data and must be opted into", %{fresh: tenant} do
      refute tenant.redaction_enabled
      assert tenant.redact_headers == []
      assert tenant.redact_query_params == []
      assert tenant.redact_body_patterns == []
    end

    # The create action provisions the CA and the partitions in hooks that
    # normally run as spawned tasks. The seeding BEAM exits before a task runs,
    # so on a real fresh install both were missing: HTTPS was blind passthrough
    # and traffic landed in the catch-all partition. The seeds run the hooks
    # inline; these two tests fail if that regresses to fire-and-forget,
    # because what they check was read the moment the seeds returned.
    test "the fresh-install tenant has an active CA when the seeds return", ctx do
      assert [%TenantCertificate{}] = ctx.fresh_active_cas
    end

    test "the fresh-install tenant has its own partitions when the seeds return", ctx do
      for table_type <- Naming.table_types() do
        name = Naming.tenant_partition_name(table_type, ctx.fresh.id)

        assert ctx.fresh_partitions[table_type],
               "expected #{name} to exist for the seeded tenant (#{table_type})"
      end
    end
  end

  defp partition_exists?(name) do
    %{rows: [[exists]]} =
      Repo.query!("SELECT EXISTS (SELECT 1 FROM pg_class WHERE relname = $1)", [name])

    exists
  end

  describe "default_tenant!/0 on a tenant that exists but was never provisioned" do
    setup %{fresh: fresh} do
      # The module's fresh install is provisioned, so it cannot be destroyed
      # (it has dependents): rename it out of the way instead, which leaves
      # no tenant of the default name, as `simulate_fresh_install/0` does.
      Ash.Seed.update!(fresh, %{name: "Moved aside", slug: TenantSlug.derive("Moved aside")})

      # As the multitenancy data migration created it until 2026-09-26, and as
      # a fire-and-forget seeding left it: a bare row, no action hooks.
      bare =
        Ash.Seed.seed!(Tenant, %{
          name: Seeds.default_tenant_name(),
          slug: TenantSlug.derive(Seeds.default_tenant_name())
        })

      %{bare: bare}
    end

    test "gets an active CA and its partitions on the next seeds run", %{bare: bare} do
      tenant = Seeds.default_tenant!()
      assert tenant.id == bare.id

      active =
        TenantCertificate
        |> Ash.Query.filter(active == true)
        |> Ash.read!(authorize?: false, tenant: tenant.id)

      assert [%TenantCertificate{}] = active

      for table_type <- Naming.table_types() do
        assert partition_exists?(Naming.tenant_partition_name(table_type, tenant.id))
      end
    end

    test "leaves the existing tenant's settings alone", %{bare: bare} do
      tenant = Seeds.default_tenant!()

      assert tenant.mask_headers == bare.mask_headers
      assert tenant.allowed_inbound_protocols == bare.allowed_inbound_protocols
    end
  end

  describe "localhost_client_addresses/1" do
    # A release on a 172.18.0.0/16 bridge whose published proxy port is
    # source-NATed to the gateway sees every outside client as 172.18.0.1:
    # seeding that address there made the installation an open proxy.
    test "a release admits loopback only" do
      assert [{"127.0.0.1", _}] = Seeds.localhost_client_addresses(true)
    end

    test "the development seeds keep the Docker bridge gateway" do
      addresses = Seeds.localhost_client_addresses(false)

      assert {"127.0.0.1", _} = List.keyfind(addresses, "127.0.0.1", 0)
      assert {"172.18.0.1", _} = List.keyfind(addresses, "172.18.0.1", 0)
    end

    test "the seed script takes its addresses from here" do
      script = File.read!(Path.join(File.cwd!(), "priv/repo/seeds.exs"))

      assert script =~ "Alternera.Seeds.localhost_client_addresses()"
      refute script =~ "172.18."
    end
  end

  describe "default_tenant!/0 re-runs" do
    test "is idempotent — a second run returns the same tenant", %{fresh: first} do
      second = Seeds.default_tenant!()

      assert first.id == second.id

      matching =
        Tenant
        |> Ash.read!(authorize?: false)
        |> Enum.filter(&(&1.name == Seeds.default_tenant_name()))

      assert length(matching) == 1
    end

    test "an existing tenant is returned untouched", %{fresh: existing} do
      {:ok, customized} =
        existing
        |> Ash.Changeset.for_update(:update_masking, %{mask_headers: ["x-custom"]})
        |> Ash.update(authorize?: false)

      # A re-run must not reset an operator's customizations.
      assert Seeds.default_tenant!().mask_headers == customized.mask_headers
    end
  end
end
