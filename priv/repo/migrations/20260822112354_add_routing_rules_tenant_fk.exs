defmodule AlterneraProxy.Repo.Migrations.AddRoutingRulesTenantFk do
  @moduledoc """
  Gives `routing_rules.tenant_id` the foreign key the resource has always
  declared but no migration ever created.

  Routing rules are a tenant-deletion BLOCKER
  (`AlterneraProxy.Accounts.TenantDeletion`), and until now the only thing
  enforcing that was a `COUNT` inside the destroy transaction: a rule created
  between the count and the tenant-row delete survived as an orphan pointing
  at a tenant that no longer exists. `ON DELETE RESTRICT` makes Postgres
  refuse that delete instead, so the blocker cannot be raced.

  Generated with `mix ash.codegen add_routing_rules_tenant_fk`; the tolerant
  drop and the orphan pre-flight check in `up/0` were added by hand — see the
  comments.
  """

  use Ecto.Migration

  def up do
    # The resource snapshots claimed this constraint already existed, but the
    # migration that was supposed to create it (20251020165456) only added the
    # column. The test database had no such constraint, so the drop has to
    # tolerate its absence; where it does exist it is `ON DELETE CASCADE` and
    # is replaced below.
    drop_if_exists constraint(:routing_rules, "routing_rules_tenant_id_fkey")

    # Rows whose tenant is already gone would block the new constraint. This
    # migration deliberately does NOT delete them: they are the symptom this
    # foreign key exists to prevent, and deciding what happens to a database's
    # data is the operator's call, not a migration's. Fail with the count and
    # the exact query instead.
    execute """
            DO $$
            DECLARE orphans bigint;
            BEGIN
              SELECT count(*) INTO orphans
              FROM routing_rules r
              LEFT JOIN tenants t ON t.id = r.tenant_id
              WHERE t.id IS NULL;

              IF orphans > 0 THEN
                RAISE EXCEPTION
                  'routing_rules holds % row(s) whose tenant no longer exists, so the tenant foreign key cannot be created',
                  orphans
                  USING HINT =
                    'Review them (SELECT id, name, tenant_id FROM routing_rules WHERE tenant_id NOT IN (SELECT id FROM tenants)), then delete them and re-run this migration.';
              END IF;
            END $$;
            """,
            ""

    alter table(:routing_rules) do
      modify :tenant_id,
             references(:tenants,
               column: :id,
               name: "routing_rules_tenant_id_fkey",
               type: :uuid,
               prefix: "public",
               on_delete: :restrict,
               on_update: :update_all
             )
    end
  end

  def down do
    drop_if_exists constraint(:routing_rules, "routing_rules_tenant_id_fkey")

    alter table(:routing_rules) do
      modify :tenant_id,
             references(:tenants,
               column: :id,
               name: "routing_rules_tenant_id_fkey",
               type: :uuid,
               prefix: "public",
               on_delete: :delete_all,
               on_update: :update_all
             )
    end
  end
end
