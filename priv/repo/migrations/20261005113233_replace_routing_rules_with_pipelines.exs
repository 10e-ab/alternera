defmodule AlterneraProxy.Repo.Migrations.ReplaceRoutingRulesWithPipelines do
  @moduledoc """
  Replaces routing rules with pipelines (spec 040, research D11 to D14).

  Generated with `mix ash.codegen replace_routing_rules_with_pipelines`. Codegen
  neither renames nor drops a table whose resource changed name, moves no data,
  and cannot see partition children, so the generated body was replaced by hand:

  * `routing_rules` is renamed IN PLACE to `pipelines` (rows and ids kept) with
    its primary key, tenant foreign key and indexes renamed. A new `steps`
    column is filled from `request_transformations`, `response_transformations`
    and `metadata` (a transform step, then a configuration step carrying the
    `retry_policy`, `timeout_ms` and `protocol_preference` overrides as stored),
    after which those three columns are dropped. Any other `metadata` key is
    dropped; the count is reported with `RAISE NOTICE`. A transformation column
    holding a non-empty jsonb OBJECT (the old map form) aborts the migration
    naming the rule. The three source columns are `jsonb` with database default
    `'{}'`; an empty object means an empty list. `steps` is `jsonb NOT NULL
    DEFAULT '[]'`, the same physical type as `conditions`.
  * `pipelines_versions`, `compiled_pipeline_modules` and
    `pipeline_compilation_status` are the generated creates (empty). The
    `(version_source_id, version_inserted_at)` index on `pipelines_versions` was
    added by hand, as `20260411090000` did for the old table.
  * `pipeline_executions` is raw DDL (`PARTITION BY LIST (tenant_id)`, primary
    key `(tenant_id, id)`, no foreign keys, default partition
    `pipeline_exec_default`), modelled on `20260321171500`, replacing the
    generated plain `create table`.
  * `rule_executions` (with every `rule_exec_*` partition),
    `compiled_rule_modules`, `rule_compilation_status` and
    `routing_rules_versions` are dropped with CASCADE. Their history is gone.
  * The eight column renames of D14 replace the generated add/remove pairs, so
    data is kept. Pins to compiled rule versions that no longer exist are
    cleared.

  `down/0` renames everything back, rebuilds the three old columns from `steps`
  (transform settings to the two lists, configuration settings to `metadata`)
  and recreates the four other tables EMPTY. Dropped history is not restored.
  """

  use Ecto.Migration

  def up do
    # Tables that are discarded. CASCADE removes every rule_exec_* partition.
    execute "DROP TABLE IF EXISTS rule_executions CASCADE"
    execute "DROP TABLE IF EXISTS compiled_rule_modules CASCADE"
    execute "DROP TABLE IF EXISTS rule_compilation_status CASCADE"
    execute "DROP TABLE IF EXISTS routing_rules_versions CASCADE"

    # routing_rules -> pipelines, in place
    rename table(:routing_rules), to: table(:pipelines)

    # Postgres keeps index and constraint names (the primary key, the
    # foreign key, named NOT NULL constraints) under the old table name.
    execute rename_relations("routing_rules", "pipelines")

    # A database built from the migrations carries two unique (tenant_id,
    # name) indexes: `20250920104011`'s unnamed one and the identity's
    # `unique_name_per_tenant` from `20251020165456`. Postgres reports the
    # first one it trips, and Ash maps only the identity's name to a `name`
    # field error; the other surfaced as an unknown error (a 500 through the
    # JSON:API). The duplicate goes; `down/0` does not bring it back.
    execute "DROP INDEX IF EXISTS pipelines_tenant_id_name_index"

    # A row inserted without `conditions` holds the column default `{}` (an
    # object), which Ash cannot load as an array of maps.
    execute "UPDATE pipelines SET conditions = '[]'::jsonb WHERE conditions = '{}'::jsonb"

    execute "ALTER TABLE pipelines ADD COLUMN steps jsonb NOT NULL DEFAULT '[]'::jsonb"

    execute """
    DO $$
    DECLARE
      r record;
      req jsonb;
      resp jsonb;
      has_t boolean;
      has_o boolean;
      new_steps jsonb;
      settings jsonb;
      extra_count bigint := 0;
    BEGIN
      FOR r IN SELECT id, request_transformations, response_transformations, metadata FROM pipelines LOOP
        -- normalise each transformation column to a jsonb array
        FOREACH req IN ARRAY ARRAY[r.request_transformations, r.response_transformations] LOOP
          IF req IS NOT NULL AND jsonb_typeof(req) = 'object' AND req <> '{}'::jsonb THEN
            RAISE EXCEPTION 'pipelines migration: rule % holds a transformation column in the old map form (a non-empty jsonb object); convert it to a list of transformations and migrate again', r.id;
          END IF;
          IF req IS NOT NULL AND jsonb_typeof(req) NOT IN ('object', 'array', 'null') THEN
            RAISE EXCEPTION 'pipelines migration: rule % holds a transformation column of unexpected json type %', r.id, jsonb_typeof(req);
          END IF;
        END LOOP;

        req := CASE WHEN jsonb_typeof(r.request_transformations) = 'array' THEN r.request_transformations ELSE '[]'::jsonb END;
        resp := CASE WHEN jsonb_typeof(r.response_transformations) = 'array' THEN r.response_transformations ELSE '[]'::jsonb END;
        has_t := jsonb_array_length(req) > 0 OR jsonb_array_length(resp) > 0;

        settings := '{}'::jsonb;
        IF r.metadata IS NOT NULL AND jsonb_typeof(r.metadata) = 'object' THEN
          SELECT COALESCE(jsonb_object_agg(k, v), '{}'::jsonb) INTO settings
          FROM jsonb_each(r.metadata) AS e(k, v)
          WHERE k IN ('retry_policy', 'timeout_ms', 'protocol_preference')
            AND jsonb_typeof(v) <> 'null';

          IF EXISTS (SELECT 1 FROM jsonb_object_keys(r.metadata) AS k
                     WHERE k NOT IN ('retry_policy', 'timeout_ms', 'protocol_preference')) THEN
            extra_count := extra_count + 1;
          END IF;
        END IF;
        has_o := settings <> '{}'::jsonb;

        new_steps := '[]'::jsonb;
        IF has_t THEN
          new_steps := new_steps || jsonb_build_array(jsonb_build_object(
            'plugin', 'transform',
            'settings', jsonb_build_object('request', req, 'response', resp)));
        END IF;
        IF has_o THEN
          new_steps := new_steps || jsonb_build_array(jsonb_build_object(
            'plugin', 'configuration', 'settings', settings));
        END IF;

        UPDATE pipelines SET steps = new_steps WHERE id = r.id;
      END LOOP;

      RAISE NOTICE 'pipelines migration: % rule(s) had metadata keys other than retry_policy, timeout_ms and protocol_preference; those keys are dropped', extra_count;
    END
    $$
    """

    alter table(:pipelines) do
      remove :request_transformations
      remove :response_transformations
      remove :metadata
    end

    # Generated creates (empty tables)

    create table(:compiled_pipeline_modules, primary_key: false) do
      add :id, :uuid, null: false, default: fragment("gen_random_uuid()"), primary_key: true

      add :tenant_id,
          references(:tenants,
            column: :id,
            name: "compiled_pipeline_modules_tenant_id_fkey",
            type: :uuid,
            prefix: "public",
            on_delete: :delete_all,
            on_update: :update_all
          ),
          null: false

      add :module_name, :text, null: false
      add :version, :bigint, null: false
    end

    create unique_index(:compiled_pipeline_modules, [:tenant_id, :version],
             name: "compiled_pipeline_modules_unique_tenant_version_index"
           )

    alter table(:compiled_pipeline_modules) do
      add :beam_bytecode, :binary, null: false
      add :source_code, :text
      add :metadata, :map, default: %{}

      add :inserted_at, :utc_datetime_usec,
        null: false,
        default: fragment("(now() AT TIME ZONE 'utc')")
    end

    create table(:pipelines_versions, primary_key: false) do
      add :id, :uuid, null: false, default: fragment("gen_random_uuid()"), primary_key: true
      add :version_action_type, :text, null: false
      add :version_action_name, :text, null: false
      add :tenant_id, :uuid, null: false
      add :version_source_id, :uuid, null: false
      add :changes, :map

      add :version_inserted_at, :utc_datetime_usec,
        null: false,
        default: fragment("(now() AT TIME ZONE 'utc')")

      add :version_updated_at, :utc_datetime_usec,
        null: false,
        default: fragment("(now() AT TIME ZONE 'utc')")

      add :user_id,
          references(:users,
            column: :id,
            name: "pipelines_versions_user_id_fkey",
            type: :uuid,
            prefix: "public",
            on_delete: :nothing,
            on_update: :update_all
          )
    end

    create table(:pipeline_compilation_status, primary_key: false) do
      add :id, :uuid, null: false, default: fragment("gen_random_uuid()"), primary_key: true

      add :tenant_id,
          references(:tenants,
            column: :id,
            name: "pipeline_compilation_status_tenant_id_fkey",
            type: :uuid,
            prefix: "public",
            on_delete: :delete_all,
            on_update: :update_all
          ),
          null: false
    end

    create unique_index(:pipeline_compilation_status, [:tenant_id],
             name: "pipeline_compilation_status_unique_tenant_index"
           )

    alter table(:pipeline_compilation_status) do
      add :status, :text, null: false, default: "idle"
      add :compiled_at, :utc_datetime
      add :compilation_time_us, :bigint
      add :error_message, :text
      add :pipelines_hash, :text
      add :module_version, :bigint, null: false, default: 0
      add :active_version, :bigint
      add :available_versions, {:array, :bigint}, default: []

      add :inserted_at, :utc_datetime_usec,
        null: false,
        default: fragment("(now() AT TIME ZONE 'utc')")

      add :updated_at, :utc_datetime_usec,
        null: false,
        default: fragment("(now() AT TIME ZONE 'utc')")
    end

    create index(:pipelines_versions, [:version_source_id, :version_inserted_at],
             name: :pipelines_versions_source_id_inserted_at_index,
             comment: "Efficient lookup of pipeline versions by source"
           )

    # Hand-written: partitioned, no foreign keys (see 20260321171500).
    execute """
    CREATE TABLE pipeline_executions (
      id uuid DEFAULT uuidv7() NOT NULL,
      pipeline_id uuid NOT NULL,
      tenant_id uuid NOT NULL,
      exchange_id uuid,
      request_id text,
      method text,
      original_url text,
      transformed_url text,
      conditions_matched boolean,
      summary jsonb DEFAULT '{}'::jsonb,
      execution_time_us bigint,
      success boolean,
      error_message text,
      inserted_at timestamp without time zone DEFAULT (now() AT TIME ZONE 'utc') NOT NULL,
      PRIMARY KEY (tenant_id, id)
    ) PARTITION BY LIST (tenant_id)
    """

    execute "CREATE TABLE pipeline_exec_default PARTITION OF pipeline_executions DEFAULT"

    execute "CREATE INDEX pipeline_executions_exchange_id_index ON pipeline_executions (exchange_id)"

    execute "CREATE INDEX pipeline_executions_request_id_index ON pipeline_executions (request_id)"

    # Column renames (data kept; metadata-only on the partitioned parent)
    rename table(:http_exchanges), :rules_applied, to: :pipelines_applied
    rename table(:http_exchanges), :applied_rule_ids, to: :applied_pipeline_ids
    rename table(:http_exchanges), :compiled_rules_version, to: :compiled_pipelines_version
    rename table(:http_exchanges), :rule_evaluation_time_us, to: :pipeline_evaluation_time_us
    rename table(:http_exchanges), :rule_evaluation_mode, to: :pipeline_evaluation_mode
    rename table(:proxy_users), :rule_version, to: :compiled_pipelines_version
    rename table(:tenants), :rule_executions_retention, to: :pipeline_executions_retention
    rename table(:cleanup_stats), :rule_executions_deleted, to: :pipeline_executions_deleted

    # The compiled versions a pin names are deleted; 0 (forced interpreted) stays.
    execute "UPDATE proxy_users SET compiled_pipelines_version = NULL WHERE compiled_pipelines_version > 0"
  end

  def down do
    rename table(:cleanup_stats), :pipeline_executions_deleted, to: :rule_executions_deleted
    rename table(:tenants), :pipeline_executions_retention, to: :rule_executions_retention
    rename table(:proxy_users), :compiled_pipelines_version, to: :rule_version
    rename table(:http_exchanges), :pipeline_evaluation_mode, to: :rule_evaluation_mode
    rename table(:http_exchanges), :pipeline_evaluation_time_us, to: :rule_evaluation_time_us
    rename table(:http_exchanges), :compiled_pipelines_version, to: :compiled_rules_version
    rename table(:http_exchanges), :applied_pipeline_ids, to: :applied_rule_ids
    rename table(:http_exchanges), :pipelines_applied, to: :rules_applied

    execute "DROP TABLE IF EXISTS pipeline_executions CASCADE"
    execute "DROP TABLE IF EXISTS pipelines_versions CASCADE"
    execute "DROP TABLE IF EXISTS compiled_pipeline_modules CASCADE"
    execute "DROP TABLE IF EXISTS pipeline_compilation_status CASCADE"

    execute """
    CREATE TABLE rule_executions (
      id uuid DEFAULT uuidv7() NOT NULL,
      routing_rule_id uuid NOT NULL,
      tenant_id uuid NOT NULL,
      exchange_id uuid,
      request_id text,
      method text,
      original_url text,
      transformed_url text,
      conditions_matched boolean,
      transformations_applied jsonb DEFAULT '{}'::jsonb,
      execution_time_us bigint,
      success boolean,
      error_message text,
      inserted_at timestamp without time zone DEFAULT (now() AT TIME ZONE 'utc') NOT NULL,
      PRIMARY KEY (tenant_id, id)
    ) PARTITION BY LIST (tenant_id)
    """

    execute "CREATE TABLE rule_exec_default PARTITION OF rule_executions DEFAULT"
    execute "CREATE INDEX rule_executions_exchange_id_index ON rule_executions (exchange_id)"
    execute "CREATE INDEX rule_executions_request_id_index ON rule_executions (request_id)"

    execute """
    CREATE TABLE compiled_rule_modules (
      id uuid DEFAULT gen_random_uuid() NOT NULL PRIMARY KEY,
      tenant_id uuid NOT NULL CONSTRAINT compiled_rule_modules_tenant_id_fkey
        REFERENCES tenants(id) ON UPDATE CASCADE ON DELETE CASCADE,
      module_name text NOT NULL,
      version bigint NOT NULL,
      beam_bytecode bytea NOT NULL,
      source_code text,
      metadata jsonb DEFAULT '{}'::jsonb,
      inserted_at timestamp without time zone DEFAULT (now() AT TIME ZONE 'utc') NOT NULL
    )
    """

    execute "CREATE UNIQUE INDEX compiled_rule_modules_unique_tenant_version_index ON compiled_rule_modules (tenant_id, version)"

    execute """
    CREATE TABLE rule_compilation_status (
      id uuid DEFAULT gen_random_uuid() NOT NULL PRIMARY KEY,
      tenant_id uuid NOT NULL CONSTRAINT rule_compilation_status_tenant_id_fkey
        REFERENCES tenants(id) ON UPDATE CASCADE ON DELETE CASCADE,
      status text DEFAULT 'idle' NOT NULL,
      compiled_at timestamp(0) without time zone,
      compilation_time_us bigint,
      error_message text,
      rules_hash text,
      module_version bigint DEFAULT 0 NOT NULL,
      active_version bigint,
      available_versions bigint[] DEFAULT ARRAY[]::bigint[],
      inserted_at timestamp without time zone DEFAULT (now() AT TIME ZONE 'utc') NOT NULL,
      updated_at timestamp without time zone DEFAULT (now() AT TIME ZONE 'utc') NOT NULL
    )
    """

    execute "CREATE UNIQUE INDEX rule_compilation_status_unique_tenant_index ON rule_compilation_status (tenant_id)"

    execute """
    CREATE TABLE routing_rules_versions (
      id uuid DEFAULT gen_random_uuid() NOT NULL PRIMARY KEY,
      version_action_type text NOT NULL,
      version_action_name text NOT NULL,
      tenant_id uuid NOT NULL,
      version_source_id uuid NOT NULL,
      changes jsonb,
      version_inserted_at timestamp without time zone DEFAULT (now() AT TIME ZONE 'utc') NOT NULL,
      version_updated_at timestamp without time zone DEFAULT (now() AT TIME ZONE 'utc') NOT NULL,
      user_id uuid CONSTRAINT routing_rules_versions_user_id_fkey
        REFERENCES users(id) ON UPDATE CASCADE
    )
    """

    execute "CREATE INDEX routing_rules_versions_source_id_inserted_at_index ON routing_rules_versions (version_source_id, version_inserted_at)"

    # pipelines -> routing_rules: rebuild the three old columns from steps
    execute "ALTER TABLE pipelines ADD COLUMN request_transformations jsonb DEFAULT '{}'::jsonb"
    execute "ALTER TABLE pipelines ADD COLUMN response_transformations jsonb DEFAULT '{}'::jsonb"
    execute "ALTER TABLE pipelines ADD COLUMN metadata jsonb DEFAULT '{}'::jsonb"

    execute """
    UPDATE pipelines p SET
      request_transformations = COALESCE((
        SELECT s -> 'settings' -> 'request'
        FROM jsonb_array_elements(p.steps) AS s
        WHERE s ->> 'plugin' = 'transform' AND jsonb_typeof(s -> 'settings' -> 'request') = 'array'
        LIMIT 1), '[]'::jsonb),
      response_transformations = COALESCE((
        SELECT s -> 'settings' -> 'response'
        FROM jsonb_array_elements(p.steps) AS s
        WHERE s ->> 'plugin' = 'transform' AND jsonb_typeof(s -> 'settings' -> 'response') = 'array'
        LIMIT 1), '[]'::jsonb),
      metadata = COALESCE((
        SELECT s -> 'settings'
        FROM jsonb_array_elements(p.steps) AS s
        WHERE s ->> 'plugin' = 'configuration' AND jsonb_typeof(s -> 'settings') = 'object'
        LIMIT 1), '{}'::jsonb)
    """

    execute "ALTER TABLE pipelines DROP COLUMN steps"

    execute rename_relations("pipelines", "routing_rules")

    rename table(:pipelines), to: table(:routing_rules)
  end

  # Renames every index, then every constraint, of `pipelines` whose name
  # contains `from`, replacing it with `to`. By what the table has rather
  # than by a list: databases that grew over time carry indexes a fresh one
  # lacks and the other way round (one dev database has an
  # `idx_routing_rules_compilation` and no `routing_rules_tenant_id_name_index`),
  # and Postgres 18 names NOT NULL constraints where older servers have none.
  # Renaming the primary key's index renames its constraint with it, so the
  # constraint pass finds it done.
  defp rename_relations(from, to) do
    """
    DO $$
    DECLARE r record;
    BEGIN
      FOR r IN SELECT c.relname AS name FROM pg_index i
               JOIN pg_class c ON c.oid = i.indexrelid
               WHERE i.indrelid = 'pipelines'::regclass AND strpos(c.relname, '#{from}') > 0 LOOP
        EXECUTE format('ALTER INDEX %I RENAME TO %I', r.name, replace(r.name, '#{from}', '#{to}'));
      END LOOP;

      FOR r IN SELECT conname AS name FROM pg_constraint
               WHERE conrelid = 'pipelines'::regclass AND strpos(conname, '#{from}') > 0 LOOP
        EXECUTE format('ALTER TABLE pipelines RENAME CONSTRAINT %I TO %I', r.name, replace(r.name, '#{from}', '#{to}'));
      END LOOP;
    END $$;
    """
  end
end
