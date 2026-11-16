defmodule AlterneraProxy.Repo.Migrations.ApiDefinitionsOwnSchemaNamespaces do
  @moduledoc """
  An API definition owns the registry schemas directly under its
  namespace (`ApiDefinitions.schema_names/2`), and from now on a new
  schema in a namespace without a definition gets one
  (`ApiDefinitions.ensure_for_namespace/3`). This gives every namespace
  that already has schemas and no definition the same: a definition that
  only holds schemas, as `ensure_for_namespace/3` makes it (no hosts, an
  OpenAPI 3.1 document titled after the namespace with no paths, named
  after the namespace, or `<namespace> schemas` when that name is taken),
  with its first version row, so its history and release pins read it as
  any other. A schema without a namespace is left as it is.

  Data only. Its version rows are named `own_schema_namespaces`, and
  `down` removes the definitions that carry one while nothing changed
  them since (revision 1). The name falls back to `<namespace> schemas`
  and then to that with a short tag of the namespace, as
  `ApiDefinitions.library_name/2` does.
  """

  use Ecto.Migration

  # The version rows this writes say so, so `down` removes these and not a
  # library the app made later for a namespace's first schema.
  @action_name "own_schema_namespaces"

  def up, do: execute(up_sql())

  @doc false
  # Public so a test can run it on rows of its own.
  def up_sql do
    """
    WITH orphans AS (
      SELECT DISTINCT s.tenant_id, regexp_replace(s.name, '/[^/]*$', '') AS namespace
      FROM pipeline_schemas s
      WHERE position('/' IN s.name) > 0
        AND NOT EXISTS (
          SELECT 1 FROM api_definitions d
          WHERE d.tenant_id = s.tenant_id
            AND d.namespace = regexp_replace(s.name, '/[^/]*$', '')
        )
    ),
    inserted AS (
      INSERT INTO api_definitions
        (tenant_id, name, namespace, description, labels, hosts, document, source,
         schema_revisions, revision)
      SELECT o.tenant_id,
             CASE
               WHEN NOT EXISTS (
                 SELECT 1 FROM api_definitions d
                 WHERE d.tenant_id = o.tenant_id AND d.name = o.namespace
               ) THEN o.namespace
               WHEN NOT EXISTS (
                 SELECT 1 FROM api_definitions d
                 WHERE d.tenant_id = o.tenant_id AND d.name = o.namespace || ' schemas'
               ) THEN o.namespace || ' schemas'
               ELSE o.namespace || ' schemas ' || left(md5(o.namespace), 6)
             END,
             o.namespace,
             'The schemas under ' || o.namespace,
             '{}'::jsonb,
             '{}',
             jsonb_build_object(
               'openapi', '3.1.0',
               'info', jsonb_build_object('title', o.namespace, 'version', '1'),
               'paths', '{}'::jsonb
             ),
             'openapi: "3.1.0"' || chr(10) ||
               'info:' || chr(10) ||
               '  title: "' || o.namespace || '"' || chr(10) ||
               '  version: "1"' || chr(10) ||
               'paths: {}' || chr(10),
             '{}'::jsonb,
             1
      FROM orphans o
      RETURNING *
    )
    INSERT INTO api_definitions_versions
      (version_action_type, version_action_name, tenant_id, version_source_id, changes)
    SELECT 'create', '#{@action_name}', i.tenant_id, i.id,
           to_jsonb(i) - 'inserted_at' - 'updated_at'
    FROM inserted i
    """
  end

  def down do
    execute("""
    WITH made AS (
      DELETE FROM api_definitions d
      WHERE d.revision = 1
        AND EXISTS (
          SELECT 1 FROM api_definitions_versions v
          WHERE v.version_source_id = d.id AND v.version_action_name = '#{@action_name}'
        )
      RETURNING d.id
    )
    DELETE FROM api_definitions_versions v
    USING made
    WHERE v.version_source_id = made.id
    """)
  end
end
