defmodule AlterneraProxy.Repo.Migrations.WidenTestsNameToText do
  @moduledoc """
  Widens `tests.name` from `varchar(255)` to `text`.

  A generated mock name is `"METHOD url"`, and URLs are unbounded — an OData
  call like

      GET https://…/TechnicalObjectReferenceAttachmentHandling.svc/
          TechnicalObjectReferenceSet(LuName='PartCatalog',
          KeyRef='PART_NO%3D100000002%5E',TechnicalSpecNo=100003)/
          TechnicalSpecNumericArray

  is 281 characters. Postgres rejected the whole INSERT with
  `22001 string_data_right_truncation`, so auto-mock CREATE silently produced
  nothing for those calls (the request itself was proxied normally).

  Truncating instead was considered and rejected for this column: the name IS
  the mock's identity, and for OData-style URLs the distinguishing part is the
  TAIL, so a cut would collapse sibling mocks onto one name. The three sibling
  columns with the same drift and a prefix-carried meaning — `user_agent`,
  `request_content_type`, `response_content_type` — are capped in code instead
  (`AlterneraProxy.Testing.Test.cap_metadata/1`).

  ## Why this is hand-written rather than `mix ash.codegen`

  The drift is invisible to codegen. `20250921190111_create_tests_table.exs`
  used `add :name, :string`, which Ecto renders as `varchar(255)`, but the
  resource declares a plain `:string` with no `max_length` and the current
  resource snapshot already records the column as `text`. Codegen diffs against
  that snapshot, sees no change, and emits nothing — the DB has simply never
  matched what the snapshot claims. No snapshot update belongs with this
  migration for the same reason: it already says `text`.

  `varchar(n)` -> `text` is a catalog-only change in Postgres (identical binary
  representation), so there is no table rewrite; the ACCESS EXCLUSIVE lock is
  held only for the catalog update.
  """

  use Ecto.Migration

  def up do
    execute("ALTER TABLE tests ALTER COLUMN name TYPE text")
  end

  def down do
    # Refuses rather than silently truncating: names longer than the old limit
    # exist precisely because this migration ran.
    execute("""
    DO $$
    DECLARE
      too_long integer;
    BEGIN
      SELECT count(*) INTO too_long FROM tests WHERE length(name) > 255;

      IF too_long > 0 THEN
        RAISE EXCEPTION
          'cannot narrow tests.name: % row(s) have a name longer than 255 characters', too_long;
      END IF;
    END $$;
    """)

    execute("ALTER TABLE tests ALTER COLUMN name TYPE varchar(255)")
  end
end
