defmodule Alternera.Repo.Migrations.ProxyUserUniqueDisplayName do
  @moduledoc """
  Makes a proxy user's display name unique in its tenant
  (`ProxyUser`'s `:unique_display_name` identity). An export names a
  step's proxy user by its display name and an import finds the user by it,
  so two users of one name in a tenant leave the import unable to choose.

  Generated with `mix ash.codegen proxy_user_unique_display_name`; the
  renaming of existing duplicates in `up/0` was added by hand. `down/0`
  drops the index and leaves the renamed users as they are: the
  migration's output, one line per rename, is the record of their old
  names.
  """

  use Ecto.Migration

  def up do
    # Names already used twice in a tenant would stop the index. The oldest
    # user keeps the name; each later one gets the start of its id appended,
    # `Billing (0193a4f2)`, cut to the 100 characters the attribute allows,
    # and a counter after the id if a user already has that name. Nothing is
    # deleted, and each rename is listed in the migration's output.
    execute """
            DO $$
            DECLARE
              dup record;
              candidate text;
              k integer;
            BEGIN
              FOR dup IN
                SELECT id, tenant_id, display_name
                FROM (
                  SELECT id, tenant_id, display_name,
                         row_number() OVER (
                           PARTITION BY tenant_id, display_name
                           ORDER BY inserted_at, id
                         ) AS n
                  FROM proxy_users
                ) ranked
                WHERE n > 1
                ORDER BY tenant_id, display_name, n
              LOOP
                k := 0;

                LOOP
                  candidate :=
                    left(dup.display_name, 89 - CASE WHEN k = 0 THEN 0 ELSE length(k::text) + 1 END)
                    || ' (' || left(dup.id::text, 8)
                    || CASE WHEN k = 0 THEN '' ELSE '-' || k END || ')';

                  EXIT WHEN NOT EXISTS (
                    SELECT 1 FROM proxy_users
                    WHERE tenant_id = dup.tenant_id AND display_name = candidate
                  );

                  k := k + 1;
                END LOOP;

                UPDATE proxy_users SET display_name = candidate WHERE id = dup.id;

                RAISE NOTICE 'proxy user % renamed from "%" to "%": another user in its tenant has that name',
                  dup.id, dup.display_name, candidate;
              END LOOP;
            END $$;
            """,
            ""

    create unique_index(:proxy_users, [:tenant_id, :display_name],
             name: "proxy_users_unique_display_name_index"
           )
  end

  def down do
    drop_if_exists unique_index(:proxy_users, [:tenant_id, :display_name],
                     name: "proxy_users_unique_display_name_index"
                   )
  end
end
