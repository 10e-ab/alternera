defmodule Alternera.Accounts.TenantDeletionTest do
  use Alternera.DataCase, async: false

  import Alternera.TestHelpers
  import Alternera.TenantDeletionFixtures

  alias Alternera.Accounts.Errors.TenantHasDependents
  alias Alternera.Accounts.TenantDeletion
  alias Alternera.Partition.Manager
  alias Alternera.Partition.Naming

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

      assert TenantDeletion.blockers(tenant, actor: Alternera.SystemActor.new()) == [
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

  describe "purge_rows/1 and purge_unlinked_rows/1" do
    test "delete a row in every purged table, and global-default-partition rows" do
      tenant = create_tenant()
      other = create_tenant()
      tables = TenantDeletion.purged_tables()

      for table <- tables, id <- [tenant.id, other.id], do: seed_purged!(table, id)

      # Creating the tenant already wrote a tenants_versions row.
      assert count("tenants_versions", tenant.id, "version_source_id") >= 1

      # No tenant partition exists under the sandbox, so these land in the
      # global default partition of http_exchanges.
      for id <- [tenant.id, other.id] do
        Repo.query!(
          "INSERT INTO http_exchanges (tenant_id, method, url) VALUES ($1, 'GET', 'http://x/')",
          [Ecto.UUID.dump!(id)]
        )
      end

      default = Naming.default_partition(:http_exchanges)
      assert count(default, tenant.id) == 1

      assert {:ok, before} = TenantDeletion.purge_rows(tenant.id)
      assert {:ok, unlinked} = TenantDeletion.purge_unlinked_rows(tenant.id)
      purged = Map.merge(before, unlinked)

      for table <- tables do
        assert purged[table] == 1, table
        assert count(table, tenant.id) == 0, table
        assert count(table, other.id) == 1, table
      end

      assert purged["tenants_versions"] >= 1
      assert purged[default] == 1
      assert count("tenants_versions", tenant.id, "version_source_id") == 0
      assert count(default, tenant.id) == 0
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

  # A new table with a tenant_id must say what a tenant's deletion does with
  # it. Nothing else notices: the destroy succeeds and leaves the rows.
  describe "every public table with a tenant_id" do
    test "is purged, partitioned, a blocker, kept on purpose or cascaded by a foreign key" do
      listed =
        TenantDeletion.purged_tables() ++
          TenantDeletion.blocker_tables() ++
          TenantDeletion.kept_tables() ++
          Enum.map(Naming.table_types(), &Naming.parent_table/1)

      # Empty once the tenant row goes, so what cascades from them goes too.
      emptied = MapSet.new(["tenants" | TenantDeletion.blocker_tables()])
      uncovered = (tenant_tables() -- listed) -- cascaded(emptied)

      assert uncovered == [],
             "a deleted tenant leaves its rows in #{Enum.join(uncovered, ", ")}: give the table a " <>
               "foreign key to tenants with ON DELETE CASCADE, or list it in " <>
               "Alternera.Accounts.TenantDeletion (see its moduledoc)"
    end

    test "the lists name only tables that exist" do
      listed =
        TenantDeletion.purged_tables() ++
          TenantDeletion.blocker_tables() ++ TenantDeletion.kept_tables()

      assert listed -- tenant_tables() == []
    end
  end

  defp tenant_tables do
    %{rows: rows} =
      Repo.query!("""
      SELECT c.relname::text
      FROM pg_class c
      JOIN pg_attribute a ON a.attrelid = c.oid AND a.attname = 'tenant_id' AND NOT a.attisdropped
      WHERE c.relnamespace = 'public'::regnamespace
        AND c.relkind IN ('r', 'p') AND NOT c.relispartition
      ORDER BY 1
      """)

    List.flatten(rows)
  end

  # Tables whose every row for the tenant goes by ON DELETE CASCADE: through
  # tenant_id itself, or through a NOT NULL key to a table that is emptied.
  defp cascaded(emptied) do
    %{rows: rows} =
      Repo.query!("""
      SELECT c.relname::text, p.relname::text
      FROM pg_constraint f
      JOIN pg_class c ON c.oid = f.conrelid
      JOIN pg_class p ON p.oid = f.confrelid
      WHERE f.contype = 'f' AND f.confdeltype = 'c'
        AND c.relnamespace = 'public'::regnamespace
        AND (
          (p.relname = 'tenants' AND f.conkey = ARRAY[(
            SELECT attnum FROM pg_attribute WHERE attrelid = c.oid AND attname = 'tenant_id')])
          OR (p.relname <> 'tenants' AND NOT EXISTS (
            SELECT 1 FROM pg_attribute a
            WHERE a.attrelid = c.oid AND a.attnum = ANY (f.conkey) AND NOT a.attnotnull))
        )
      """)

    follow(rows, emptied)
  end

  defp follow(edges, reached) do
    next = for [child, parent] <- edges, parent in reached, into: reached, do: child
    if next == reached, do: MapSet.to_list(reached), else: follow(edges, next)
  end
end
