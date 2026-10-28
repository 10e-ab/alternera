defmodule AlterneraProxy.Accounts.TenantDeletionTest do
  use AlterneraProxy.DataCase, async: false

  import AlterneraProxy.TestHelpers
  import AlterneraProxy.TenantDeletionFixtures

  alias AlterneraProxy.Accounts.Errors.TenantHasDependents
  alias AlterneraProxy.Accounts.TenantDeletion
  alias AlterneraProxy.Partition.Manager
  alias AlterneraProxy.Partition.Naming

  @seedable ~w(environments variables tests pipelines scenarios saved_searches auth_profiles
               tenant_certificates server_certificates upstream_ca_certificates
               upstream_client_certificates proxy_client_certificates reverse_sites)a

  describe "blockers/2" do
    test "an enabled, empty tenant is blocked only by being enabled" do
      tenant = create_tenant()
      assert TenantDeletion.blockers(tenant) == [%{kind: :not_disabled, count: 1}]
    end

    test "a disabled, empty tenant has no blockers" do
      tenant = create_tenant() |> disable!()
      assert TenantDeletion.blockers(tenant) == []
    end

    test "reads the disabled flag from the database, not the stale struct" do
      tenant = create_tenant()
      _ = disable!(tenant)
      assert TenantDeletion.blockers(tenant) == []
    end

    for kind <- @seedable do
      test "one #{kind} row blocks with count 1" do
        tenant = create_tenant() |> disable!()
        seed_blocker!(unquote(kind), tenant.id)
        assert TenantDeletion.blockers(tenant) == [%{kind: unquote(kind), count: 1}]
      end
    end

    test "counts rows per kind and keeps message order" do
      tenant = create_tenant() |> disable!()
      seed_blocker!(:variables, tenant.id)
      seed_blocker!(:variables, tenant.id)
      seed_blocker!(:environments, tenant.id)

      assert TenantDeletion.blockers(tenant) == [
               %{kind: :environments, count: 1},
               %{kind: :variables, count: 2}
             ]
    end

    test "other members block; the acting user's own membership does not" do
      tenant = create_tenant() |> disable!()
      admin = create_user(%{is_super_admin: true})
      other = create_user()
      create_membership(admin, tenant)
      create_membership(other, tenant)

      assert TenantDeletion.blockers(tenant, actor: admin) == [%{kind: :members, count: 1}]

      assert TenantDeletion.blockers(tenant, actor: AlterneraProxy.SystemActor.new()) == [
               %{kind: :members, count: 2}
             ]

      assert TenantDeletion.blockers(tenant) == [%{kind: :members, count: 2}]
    end

    test "API keys of the tenant and keys defaulting to it both block" do
      tenant = create_tenant() |> disable!()
      elsewhere = create_tenant()
      user = create_user()
      create_api_key(user, tenant)
      create_api_key(user, elsewhere, %{default_tenant_id: tenant.id})

      assert TenantDeletion.blockers(tenant) == [%{kind: :api_keys, count: 2}]
    end

    test "pipelines block even though the table has no FK to tenants" do
      tenant = create_tenant() |> disable!()
      seed_blocker!(:pipelines, tenant.id)
      assert [%{kind: :pipelines, count: 1}] = TenantDeletion.blockers(tenant)
    end
  end

  describe "TenantHasDependents message" do
    test "names every blocker with a count" do
      message =
        TenantHasDependents.exception(
          blockers: [
            %{kind: :not_disabled, count: 1},
            %{kind: :members, count: 1},
            %{kind: :environments, count: 3},
            %{kind: :api_keys, count: 2}
          ]
        )
        |> Exception.message()

      assert message =~ "still enabled"
      assert message =~ "1 other member"
      assert message =~ "3 environments"
      assert message =~ "2 API keys (including keys whose default tenant is this one)"
      assert message =~ "remove them first"
    end
  end

  describe "flush_buffers_if_deletable/2" do
    # Flushing drains EVERY tenant's recording buffers (four GenServer.calls,
    # 30s timeout each) and runs BEFORE the transaction, while the
    # authoritative blocker check runs inside it. Without this gate a destroy
    # that is certain to be refused — an operator who forgot to disable the
    # tenant, retrying — would trigger a full-system flush per attempt.
    test "skips the flush for a tenant that will be refused, naming the blockers" do
      tenant = create_tenant()

      assert {:skipped, [%{kind: :not_disabled}]} =
               TenantDeletion.flush_buffers_if_deletable(tenant, nil)

      disabled = create_tenant() |> disable!()
      seed_blocker!(:variables, disabled.id)

      assert {:skipped, blockers} = TenantDeletion.flush_buffers_if_deletable(disabled, nil)
      assert Enum.any?(blockers, &(&1.kind == :variables))
    end

    test "flushes for a tenant that is actually deletable" do
      tenant = create_tenant() |> disable!()
      assert TenantDeletion.flush_buffers_if_deletable(tenant, nil) == :flushed
    end
  end

  describe "purge_rows/1" do
    test "deletes the rows neither a cascade nor a blocker covers, including global-default-partition rows" do
      tenant = create_tenant()
      other = create_tenant()
      tenant_bin = Ecto.UUID.dump!(tenant.id)
      now = NaiveDateTime.utc_now() |> NaiveDateTime.truncate(:second)

      # scenario + execution, reverse site + hostname (FK parents are blockers,
      # children are purged)
      seed_blocker!(:scenarios, tenant.id)

      %{rows: [[scenario_id]]} =
        Repo.query!("SELECT id FROM scenarios WHERE tenant_id = $1", [tenant_bin])

      seed_row!("scenario_executions", tenant.id, %{
        "execution_result" => "passed",
        "started_at" => now,
        "scenario_id" => scenario_id
      })

      seed_blocker!(:reverse_sites, tenant.id)

      %{rows: [[site_id]]} =
        Repo.query!("SELECT id FROM reverse_sites WHERE tenant_id = $1", [tenant_bin])

      seed_row!("reverse_site_hostnames", tenant.id, %{
        "hostname" => "h-#{System.unique_integer([:positive])}.example",
        "reverse_site_id" => site_id
      })

      seed_row!("cleanup_stats", tenant.id, %{"cleanup_date" => Date.utc_today()})

      seed_row!("pipeline_metric_snapshots", tenant.id, %{
        "pipeline_id" => Ecto.UUID.dump!(Ecto.UUID.generate()),
        "node" => "test@127.0.0.1",
        "snapshot_at" => DateTime.utc_now()
      })

      for table <- ~w(pipelines_versions tests_versions) do
        seed_row!(table, tenant.id, %{
          "version_action_type" => "create",
          "version_action_name" => "create",
          "version_source_id" => Ecto.UUID.dump!(Ecto.UUID.generate())
        })
      end

      # Creating the tenant already wrote a tenants_versions row.
      assert count("tenants_versions", tenant.id, "version_source_id") >= 1

      # No tenant partition exists under the sandbox, so this lands in the
      # global default partition of http_exchanges.
      Repo.query!(
        "INSERT INTO http_exchanges (tenant_id, method, url) VALUES ($1, 'GET', 'http://x/')",
        [tenant_bin]
      )

      Repo.query!(
        "INSERT INTO http_exchanges (tenant_id, method, url) VALUES ($1, 'GET', 'http://y/')",
        [Ecto.UUID.dump!(other.id)]
      )

      default = Naming.default_partition(:http_exchanges)
      assert count(default, tenant.id) == 1

      assert {:ok, purged} = TenantDeletion.purge_rows(tenant.id)

      assert purged["scenario_executions"] == 1
      assert purged["reverse_site_hostnames"] == 1
      assert purged["cleanup_stats"] == 1
      assert purged["pipelines_versions"] == 1
      assert purged["tests_versions"] == 1
      assert purged["pipeline_metric_snapshots"] == 1
      assert purged["tenants_versions"] >= 1
      assert purged[default] == 1

      for table <-
            ~w(scenario_executions reverse_site_hostnames cleanup_stats pipelines_versions tests_versions pipeline_metric_snapshots) do
        assert count(table, tenant.id) == 0, table
      end

      assert count("tenants_versions", tenant.id, "version_source_id") == 0
      assert count(default, tenant.id) == 0
      # The other tenant's misrouted row is untouched.
      assert count(default, other.id) == 1

      # Blocker parents were deliberately left alone.
      assert count("scenarios", tenant.id) == 1
      assert count("reverse_sites", tenant.id) == 1
    end

    test "does not walk the tenant's own partitions" do
      tenant = create_tenant()
      :ok = Manager.create_tenant_partition(:http_exchanges, tenant.id)
      :ok = Manager.create_default_partition(:http_exchanges, tenant.id)

      Repo.query!(
        "INSERT INTO http_exchanges (tenant_id, method, url) VALUES ($1, 'GET', 'http://x/')",
        [Ecto.UUID.dump!(tenant.id)]
      )

      assert count("http_exchanges", tenant.id) == 1
      assert {:ok, _} = TenantDeletion.purge_rows(tenant.id)
      assert count("http_exchanges", tenant.id) == 1
    end
  end
end
