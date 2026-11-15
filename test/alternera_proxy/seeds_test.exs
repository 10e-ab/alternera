defmodule AlterneraProxy.SeedsTest do
  @moduledoc """
  Guards the fresh-install path.

  The default tenant used to be created with `Ash.Seed.seed!/2`, which writes
  straight to the data layer and bypasses the `:create` action that applies the
  configured `:default_settings`. It also passed explicit empty masking lists.
  Either alone was enough to leave the primary tenant of every fresh install
  recording authorization headers and passwords in the clear, while tenants
  created later through the UI were masked correctly.
  """
  use AlterneraProxy.DataCase, async: false

  require Ash.Query

  alias AlterneraProxy.Accounts.{Tenant, TenantSlug}
  alias AlterneraProxy.Partition.Naming
  alias AlterneraProxy.Repo
  alias AlterneraProxy.Seeds
  alias AlterneraProxy.Settings.Defaults
  alias AlterneraProxy.SSL.TenantCertificate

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

  describe "default_tenant!/0 on a fresh install" do
    setup do
      simulate_fresh_install()
      :ok
    end

    test "the fresh-install tenant inherits the configured masking defaults" do
      tenant = Seeds.default_tenant!()

      assert tenant.mask_headers == Defaults.mask_headers()
      assert tenant.mask_query_params == Defaults.mask_query_params()
      assert tenant.mask_body_patterns == Defaults.mask_body_patterns()
    end

    test "masking is actually populated, not merely equal to an empty default" do
      # Pins the property that matters on a real install: the shipped config is
      # non-empty and reaches the tenant. Equality alone would pass vacuously if
      # someone emptied :default_settings.
      tenant = Seeds.default_tenant!()

      assert "authorization" in tenant.mask_headers
      assert "cookie" in tenant.mask_headers
      assert "password" in tenant.mask_query_params
      assert tenant.mask_body_patterns != []
    end

    test "redaction stays off — it destroys data and must be opted into" do
      tenant = Seeds.default_tenant!()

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
    # because the sandbox never runs a spawned task's DB work.
    test "the fresh-install tenant has an active CA when the seeds return" do
      tenant = Seeds.default_tenant!()

      active =
        TenantCertificate
        |> Ash.Query.filter(active == true)
        |> Ash.read!(authorize?: false, tenant: tenant.id)

      assert [%TenantCertificate{}] = active
    end

    test "the fresh-install tenant has its own partitions when the seeds return" do
      tenant = Seeds.default_tenant!()

      for table_type <- Naming.table_types() do
        name = Naming.tenant_partition_name(table_type, tenant.id)

        assert partition_exists?(name),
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
    setup do
      simulate_fresh_install()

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

  describe "default_tenant!/0 re-runs" do
    setup do
      simulate_fresh_install()
      :ok
    end

    test "is idempotent — a second run returns the same tenant" do
      first = Seeds.default_tenant!()
      second = Seeds.default_tenant!()

      assert first.id == second.id

      matching =
        Tenant
        |> Ash.read!(authorize?: false)
        |> Enum.filter(&(&1.name == Seeds.default_tenant_name()))

      assert length(matching) == 1
    end

    test "an existing tenant is returned untouched" do
      existing = Seeds.default_tenant!()

      {:ok, customized} =
        existing
        |> Ash.Changeset.for_update(:update_masking, %{mask_headers: ["x-custom"]})
        |> Ash.update(authorize?: false)

      # A re-run must not reset an operator's customizations.
      assert Seeds.default_tenant!().mask_headers == customized.mask_headers
    end
  end
end
