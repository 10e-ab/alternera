defmodule AlterneraProxy.Repo.Migrations.SeedPipelineNeedsTestConvention do
  @moduledoc """
  Gives every existing tenant the convention a new tenant starts with
  (`AlterneraProxy.Pipelines.Conventions.default_rules/0`): a new pipeline
  saved through the MCP tools comes with its tests, refusing. Data only;
  the table is `AddPipelineConventions`'. A tenant that already has a
  `pipeline_needs_test` rule is left as it is. No version row is written:
  the rule's first version is the first change a tenant admin makes.
  """

  use Ecto.Migration

  def up do
    execute("""
    INSERT INTO pipeline_conventions
      (tenant_id, applies_to, rule_kind, "values", severity, message, enabled, position,
       inserted_at, updated_at)
    SELECT t.id, 'pipeline_needs_test', 'required', '{}', 'refuse',
           'A new pipeline is saved with the tests that prove it', true, 0,
           now() AT TIME ZONE 'utc', now() AT TIME ZONE 'utc'
    FROM tenants t
    WHERE NOT EXISTS (
      SELECT 1 FROM pipeline_conventions c
      WHERE c.tenant_id = t.id AND c.applies_to = 'pipeline_needs_test'
    )
    """)
  end

  def down do
    execute("""
    DELETE FROM pipeline_conventions
    WHERE applies_to = 'pipeline_needs_test'
      AND message = 'A new pipeline is saved with the tests that prove it'
    """)
  end
end
