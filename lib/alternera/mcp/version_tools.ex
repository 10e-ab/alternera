defmodule Alternera.Mcp.VersionTools do
  @moduledoc """
  MCP tools for version history, export, and import operations.
  """

  use Ash.Resource, domain: Alternera.Mcp, authorizers: [Ash.Policy.Authorizer]

  alias Alternera.Accounts.EffectiveRole

  alias Alternera.ExportImport.{
    AlertRecords,
    Archive,
    ConversationRecords,
    Exporter,
    Importer,
    IntakeRecords,
    ResourceRecords,
    SpecRecords,
    StepFiles,
    TenantResources,
    VersionCompare,
    WorkRecords
  }

  alias Alternera.MaskingAccess
  alias Alternera.Pipelines.ApiDefinition
  alias Alternera.Pipelines.Pipeline
  alias Alternera.Pipelines.Recipes
  alias Alternera.Pipelines.Schema
  alias Alternera.Testing.Test
  alias Alternera.Testing.TestDisplayMasking
  alias Alternera.Testing.TestMasking
  require Ash.Query
  require Logger

  # Shared by import_validate and import_apply, so the two read alike.
  @leave_out_schemas "Names of the file's registry schemas not to import; a preview still " <>
                       "lists each, marked left_out. A pipeline or definition referring to " <>
                       "one then needs the tenant to have it"
  @leave_out_api_definitions "Names of the file's API definitions not to import; a preview " <>
                               "still lists each, marked left_out"

  actions do
    action :list_test_versions, :map do
      description "List version history for a specific test."

      argument :test_id, :uuid do
        allow_nil? false
        description "UUID of the test"
      end

      argument :limit, :integer do
        default 20
        constraints max: 100, min: 1
      end

      run fn input, context ->
        if version_history_licensed?() do
          list_versions(
            Alternera.Testing.Test.Version,
            input.arguments.test_id,
            context.tenant,
            input.arguments.limit,
            context.actor
          )
        else
          version_history_unlicensed()
        end
      end
    end

    action :list_pipeline_versions, :map do
      description "List version history for a specific pipeline."

      argument :pipeline_id, :uuid do
        allow_nil? false
        description "UUID of the pipeline"
      end

      argument :limit, :integer do
        default 20
        constraints max: 100, min: 1
      end

      run fn input, context ->
        if version_history_licensed?() do
          list_versions(
            Alternera.Pipelines.Pipeline.Version,
            input.arguments.pipeline_id,
            context.tenant,
            input.arguments.limit
          )
        else
          version_history_unlicensed()
        end
      end
    end

    action :list_schema_versions, :map do
      description "List version history for a registry schema."

      argument :schema_id, :uuid do
        allow_nil? false
        description "UUID of the schema"
      end

      argument :limit, :integer do
        default 20
        constraints max: 100, min: 1
      end

      run fn input, context ->
        if version_history_licensed?() do
          list_versions(
            Alternera.Pipelines.Schema.Version,
            input.arguments.schema_id,
            context.tenant,
            input.arguments.limit
          )
        else
          version_history_unlicensed()
        end
      end
    end

    action :list_api_definition_versions, :map do
      description "List version history for an API definition."

      argument :api_definition_id, :uuid do
        allow_nil? false
        description "UUID of the API definition"
      end

      argument :limit, :integer do
        default 20
        constraints max: 100, min: 1
      end

      run fn input, context ->
        if version_history_licensed?() do
          list_versions(
            Alternera.Pipelines.ApiDefinition.Version,
            input.arguments.api_definition_id,
            context.tenant,
            input.arguments.limit
          )
        else
          version_history_unlicensed()
        end
      end
    end

    action :list_settings_versions, :map do
      description "List version history for the current tenant's settings."

      argument :limit, :integer do
        default 20
        constraints max: 100, min: 1
      end

      run fn input, context ->
        if version_history_licensed?() do
          list_versions(
            Alternera.Accounts.Tenant.Version,
            context.tenant,
            nil,
            input.arguments.limit
          )
        else
          version_history_unlicensed()
        end
      end
    end

    action :compare_versions, :map do
      description "Compare two version records and return their diff."

      argument :version_a_id, :uuid do
        allow_nil? false
        description "UUID of the first version (older)"
      end

      argument :version_b_id, :uuid do
        allow_nil? false
        description "UUID of the second version (newer)"
      end

      argument :resource_type, :string do
        allow_nil? false
        description "Resource type: test, pipeline, schema, api_definition or settings"
      end

      run fn input, context ->
        if version_history_licensed?() do
          version_module =
            case input.arguments.resource_type do
              "test" -> Alternera.Testing.Test.Version
              "pipeline" -> Alternera.Pipelines.Pipeline.Version
              "schema" -> Alternera.Pipelines.Schema.Version
              "api_definition" -> Alternera.Pipelines.ApiDefinition.Version
              "settings" -> Alternera.Accounts.Tenant.Version
              _ -> nil
            end

          if version_module do
            compare_versions(
              version_module,
              input.arguments.version_a_id,
              input.arguments.version_b_id,
              context.tenant,
              context.actor
            )
          else
            {:error,
             "Invalid resource_type. Use 'test', 'pipeline', 'schema', 'api_definition' or 'settings'."}
          end
        else
          version_history_unlicensed()
        end
      end
    end

    action :export_test, :map do
      description "Export a single test as YAML."

      argument :test_id, :uuid do
        allow_nil? false
      end

      run fn input, context ->
        tenant_id = context.tenant

        case Ash.get(Test, input.arguments.test_id,
               authorize?: false,
               tenant: tenant_id
             ) do
          {:ok, test} ->
            # Masked for an actor who may not see this tenant's recorded data
            # unmasked (Alternera.MaskingAccess); a permitted actor's
            # export is unchanged.
            scope = MaskingAccess.scope(Map.get(context, :actor), tenant_id)
            masked_test = mask_test(test, scope)
            yaml = masked_test |> Exporter.export_test(scope: scope) |> Exporter.to_yaml()
            {:ok, %{yaml: yaml, name: test.name}}

          {:error, error} ->
            Logger.error("MCP export_test failed: #{inspect(error)}")
            {:error, "Test not found"}
        end
      end
    end

    action :export_pipeline, :map do
      description "Export a single pipeline as YAML. The uploaded files its steps pin (WebAssembly modules) are not in the text: files_left_out names them by digest, and export_all carries them."

      argument :pipeline_id, :uuid do
        allow_nil? false
      end

      run fn input, context ->
        tenant_id = context.tenant

        case Ash.get(Pipeline, input.arguments.pipeline_id,
               authorize?: false,
               tenant: tenant_id
             ) do
          {:ok, rule} ->
            # Its tests hold recorded values: masked as a test's export is.
            scope = MaskingAccess.scope(Map.get(context, :actor), tenant_id)

            yaml =
              rule
              |> Exporter.export_pipeline(nil, nil, scope: scope, triggers: :read)
              |> Exporter.to_yaml()

            # The files its steps pin stay out of a text meant to be read
            # (`StepFiles`): named, so an import elsewhere knows what it
            # needs. Export all's archive carries them.
            {:ok, %{yaml: yaml, name: rule.name, files_left_out: StepFiles.digests([rule])}}

          {:error, error} ->
            Logger.error("MCP export_pipeline failed: #{inspect(error)}")
            {:error, "Pipeline not found"}
        end
      end
    end

    action :export_settings, :map do
      description "Export the current tenant's settings as YAML."

      run fn _input, context ->
        tenant_id = context.tenant

        case Ash.get(Alternera.Accounts.Tenant, tenant_id, authorize?: false) do
          {:ok, tenant} ->
            yaml = tenant |> Exporter.export_settings() |> Exporter.to_yaml()
            {:ok, %{yaml: yaml}}

          {:error, error} ->
            Logger.error("MCP export_settings failed: #{inspect(error)}")
            {:error, "Tenant not found"}
        end
      end
    end

    action :export_all, :map do
      description "Export all tests, pipelines, recipes, registry schemas, API definitions, settings, environments, variables (secrets without their values), usage plans, trusted issuers and clients' JWT subjects (only for a tenant_admin key), reverse sites, clients (without their credentials; only for a tenant_admin or developer key), systems, people, request types, requests with their tasks, conversations and documents, alerts, specs (with their scenarios, links and proving tests) and resource records as a base64-encoded ZIP archive, as the HTTP API's export does."

      run fn _input, context ->
        tenant_id = context.tenant

        with {:ok, tenant} <-
               Ash.get(Alternera.Accounts.Tenant, tenant_id, authorize?: false),
             {:ok, tests} <- Ash.read(Test, authorize?: false, tenant: tenant_id),
             {:ok, rules} <- Ash.read(Pipeline, authorize?: false, tenant: tenant_id),
             {:ok, recipes} <- Recipes.list(tenant_id),
             {:ok, schemas} <-
               Schema.list_for_tenant(tenant_id, authorize?: false, tenant: tenant_id),
             {:ok, definitions} <-
               ApiDefinition.list_for_tenant(tenant_id,
                 authorize?: false,
                 tenant: tenant_id
               ),
             {:ok, resources} <-
               TenantResources.export(tenant_id,
                 clients: reads_clients?(Map.get(context, :actor), tenant_id),
                 trusted_issuers: reads_trusted_issuers?(Map.get(context, :actor), tenant_id)
               ),
             {:ok, records} <- ResourceRecords.export(tenant_id),
             {:ok, intake_records} <- IntakeRecords.export(tenant_id, requests: true),
             {:ok, conversations} <- ConversationRecords.export(tenant_id),
             {:ok, tasks} <- WorkRecords.export(tenant_id),
             {:ok, alerts} <- AlertRecords.export(tenant_id, alerts: true),
             {:ok, specs} <- SpecRecords.export(tenant_id) do
          intake_records =
            intake_records
            |> Map.merge(conversations)
            |> Map.merge(tasks)
            |> Map.merge(alerts)
            |> Map.merge(specs)

          scope = MaskingAccess.scope(Map.get(context, :actor), tenant_id)

          case Archive.create_archive(tests, rules, tenant,
                 scope: scope,
                 recipes: recipes,
                 schemas: schemas,
                 api_definitions: definitions,
                 clients: reads_clients?(Map.get(context, :actor), tenant_id),
                 tenant_resources: resources,
                 resource_records: records,
                 intake_records: intake_records
               ) do
            {:ok, zip_binary} ->
              {:ok,
               %{
                 data: Base.encode64(zip_binary),
                 tests: length(tests),
                 pipelines: length(rules),
                 recipes: length(recipes),
                 schemas: length(schemas),
                 api_definitions: length(definitions),
                 tenant_resources:
                   Map.new(resources, fn {group, docs} -> {group, length(docs)} end),
                 resource_records: records |> Enum.map(&length(&1["records"])) |> Enum.sum(),
                 request_types: length(intake_records.request_types),
                 requests: length(intake_records.requests)
               }}

            {:error, {:too_large, message}} ->
              {:error, "Export failed: #{message}"}

            {:error, reason} ->
              {:error, "Export failed: #{reason}"}
          end
        else
          {:error, error} ->
            Logger.error("MCP export_all failed: #{inspect(error)}")
            {:error, "Failed to load data for export"}
        end
      end
    end

    action :import_validate, :map do
      description "Validate an import and return a preview of the changes that mode would make. The same file previews differently per mode (create_only skips a record the tenant already has, overwrite_all resets what the file leaves unstated), so pass the mode you intend to apply."

      argument :data, :string do
        allow_nil? false
        description "Base64-encoded YAML or ZIP content to import"
      end

      argument :mode, :string do
        allow_nil? false

        description "What to do with a test or pipeline the file matches (new records are created in every mode): 'create_only' skips it, 'update_existing' merges only the fields the file states into it, 'overwrite_all' replaces it with the file's version (a field the file does not state is reset to its default or cleared, bodies included)"

        default "create_only"
      end

      # The same choices as `import_apply`, so the preview is of that import.
      # Absent means yes.
      argument :include_tests, :boolean do
        default true
        description "Preview the tests the file contains (default true)"
      end

      argument :include_pipelines, :boolean do
        default true
        description "Preview the pipelines the file contains (default true)"
      end

      argument :include_settings, :boolean do
        default true
        description "Preview the tenant settings the file contains (default true)"
      end

      argument :include_recipes, :boolean do
        default true
        description "Preview the pipeline recipes the file contains (default true)"
      end

      argument :include_schemas, :boolean do
        default true

        description "Preview the registry schemas the file contains (default true); they are written before the pipelines that refer to them"
      end

      argument :include_api_definitions, :boolean do
        default true

        description "Preview the file's API definitions (default true)"
      end

      argument :include_resources, :boolean do
        default true
        description "Preview the file's resource records (default true)"
      end

      argument :include_alerts, :boolean do
        default true
        description "Preview the file's alerts and Solved before entries (default true)"
      end

      argument :include_alert_rules, :boolean do
        default true

        description "Preview the file's alert rules: the watched rules' settings and the own rules (default true). They are written only for a tenant admin; for anyone else they are skipped with a warning"
      end

      argument :include_specs, :boolean do
        default true

        description "Preview the file's specs with their scenarios, links and proving tests (default true). They are written only for a tenant admin or a developer; for anyone else they are skipped with a warning"
      end

      argument :leave_out_schemas, {:array, :string} do
        default []
        description @leave_out_schemas
      end

      argument :leave_out_api_definitions, {:array, :string} do
        default []
        description @leave_out_api_definitions
      end

      run fn input, context ->
        tenant_id = context.tenant

        case Base.decode64(input.arguments.data) do
          {:ok, data} ->
            Importer.validate(
              data,
              tenant_id,
              [mode: import_mode(input.arguments.mode), actor: Map.get(context, :actor)] ++
                import_choices(input.arguments)
            )

          :error ->
            {:error, "Invalid base64-encoded data"}
        end
      end
    end

    action :import_apply, :map do
      description "Apply an import with the specified mode."

      argument :data, :string do
        allow_nil? false
        description "Base64-encoded YAML or ZIP content to import"
      end

      argument :mode, :string do
        allow_nil? false

        description "What to do with a test or pipeline the file matches (new records are created in every mode): 'create_only' skips it, 'update_existing' merges only the fields the file states into it, 'overwrite_all' replaces it with the file's version (a field the file does not state is reset to its default or cleared, bodies included)"

        default "create_only"
      end

      # Absent means yes: apply whatever the file contains.
      argument :include_tests, :boolean do
        default true
        description "Apply the tests the file contains (default true)"
      end

      argument :include_pipelines, :boolean do
        default true
        description "Apply the pipelines the file contains (default true)"
      end

      argument :include_settings, :boolean do
        default true
        description "Apply the tenant settings the file contains (default true)"
      end

      argument :include_recipes, :boolean do
        default true
        description "Apply the pipeline recipes the file contains (default true)"
      end

      argument :include_schemas, :boolean do
        default true

        description "Apply the registry schemas the file contains (default true); they are written before the pipelines that refer to them"
      end

      argument :include_api_definitions, :boolean do
        default true

        description "Apply the file's API definitions (default true)"
      end

      argument :include_resources, :boolean do
        default true
        description "Apply the file's resource records (default true)"
      end

      argument :include_alerts, :boolean do
        default true
        description "Apply the file's alerts and Solved before entries (default true)"
      end

      argument :include_alert_rules, :boolean do
        default true

        description "Apply the file's alert rules: the watched rules' settings and the own rules (default true). They are written only for a tenant admin; for anyone else they are skipped with a warning"
      end

      argument :include_specs, :boolean do
        default true

        description "Apply the file's specs with their scenarios, links and proving tests (default true). They are written only for a tenant admin or a developer; for anyone else they are skipped with a warning"
      end

      argument :leave_out_schemas, {:array, :string} do
        default []
        description @leave_out_schemas
      end

      argument :leave_out_api_definitions, {:array, :string} do
        default []
        description @leave_out_api_definitions
      end

      argument :variables, :map do
        description "Tenant variables to fill in from the preview's `variables`: " <>
                      ~s({"NAME": {"value": "...", "update": "true"}}; `update` only for a ) <>
                      "differing plain one. An empty value leaves it missing."
      end

      run fn input, context ->
        tenant_id = context.tenant

        mode = import_mode(input.arguments.mode)
        actor = Map.get(context, :actor)

        case Base.decode64(input.arguments.data) do
          {:ok, data} ->
            Importer.apply_import(
              data,
              tenant_id,
              mode,
              [actor: actor, variables: input.arguments[:variables]] ++
                import_choices(input.arguments)
            )

          :error ->
            {:error, "Invalid base64-encoded data"}
        end
      end
    end
  end

  policies do
    # Same shape as every sibling `Mcp.*Tools` resource. None of these tools is
    # in the router's MCP allowlist today; this is what keeps allowlisting one
    # from handing export/import and version history to every authenticated
    # key regardless of role. `ApiKeyRole` lets super_admin through everything.
    bypass actor_attribute_equals(:system, true) do
      authorize_if always()
    end

    # Reads (history, diffs, exports, archive validation): any tenant role.
    policy action([
             :list_test_versions,
             :list_pipeline_versions,
             :list_schema_versions,
             :list_api_definition_versions,
             :list_settings_versions,
             :compare_versions,
             :export_test,
             :export_pipeline,
             :export_settings,
             :export_all,
             :import_validate
           ]) do
      authorize_if {Alternera.Checks.ApiKeyRole, roles: [:tenant_admin, :developer, :log_viewer]}
    end

    # The only write: applying an import. The importer writes each record
    # as the caller, under the record's own policy, so a developer's import
    # writes what a developer may (pipelines, schemas, API definitions,
    # systems, tests, variables) and reports the rest (settings,
    # environments, reverse sites, people, resource records) as refused.
    policy action([:import_apply]) do
      authorize_if {Alternera.Checks.ApiKeyRole, roles: [:tenant_admin, :developer]}
    end
  end

  # Helpers

  # What of the file an import takes, the same for `import_validate` and
  # `import_apply`: a preview made with other choices than the apply is of
  # another import.
  @import_choices ~w(include_tests include_pipelines include_settings include_recipes
                     include_schemas include_api_definitions include_resources include_alerts
                     include_alert_rules include_specs leave_out_schemas leave_out_api_definitions)a

  defp import_choices(arguments), do: Enum.map(@import_choices, &{&1, Map.get(arguments, &1)})

  # Clients go into an export only for an actor their own read policy
  # admits (`Accounts.Client`: tenant_admin or developer), since
  # `TenantResources.export/2` reads without policies. The system actor
  # passes as it does every policy here.
  defp reads_clients?(%{system: true}, _tenant_id), do: true

  defp reads_clients?(actor, tenant_id),
    do: EffectiveRole.one_of?(actor, tenant_id, [:tenant_admin, :developer])

  # The trusted issuers and the clients' JWT subjects likewise, for a
  # tenant admin alone (`Accounts.TrustedIssuer`).
  defp reads_trusted_issuers?(%{system: true}, _tenant_id), do: true

  defp reads_trusted_issuers?(actor, tenant_id),
    do: EffectiveRole.one_of?(actor, tenant_id, [:tenant_admin])

  defp mask_test(test, :unmasked), do: test
  defp mask_test(test, scope), do: TestMasking.mask(test, scope)

  defp version_history_licensed? do
    Alternera.Licensing.feature_enabled?(:version_history)
  end

  defp version_history_unlicensed do
    {:error, "feature_not_licensed: version history requires a PRO license"}
  end

  # A test's versions hold what it stored, recorded values included: shown
  # as the test is shown, masked under the caller's scope (as the web
  # application's version history masks them,
  # `Testing.TestDisplayMasking.version_changes/2`). The other resources'
  # versions hold configuration only.
  defp shown_changes(version_module, changes, tenant_id, actor) do
    if TestDisplayMasking.test_versions?(version_module),
      do: TestDisplayMasking.version_changes(changes, MaskingAccess.scope(actor, tenant_id)),
      else: changes
  end

  defp list_versions(version_module, source_id, tenant_id, limit, actor \\ nil) do
    query =
      version_module
      |> Ash.Query.filter(version_source_id == ^source_id)
      |> Ash.Query.sort(version_inserted_at: :desc)
      |> Ash.Query.limit(limit)

    read_opts =
      if tenant_id,
        do: [authorize?: false, tenant: tenant_id],
        else: [authorize?: false]

    case Ash.read(query, read_opts) do
      {:ok, versions} ->
        formatted =
          Enum.map(versions, fn v ->
            %{
              id: v.id,
              action_type: v.version_action_type,
              action_name: v.version_action_name,
              changes: shown_changes(version_module, v.changes, tenant_id, actor),
              user_id: v.user_id,
              timestamp: v.version_inserted_at
            }
          end)

        {:ok, %{versions: formatted, count: length(formatted)}}

      {:error, error} ->
        Logger.error("Failed to list versions: #{inspect(error)}")
        {:error, "Failed to list versions"}
    end
  end

  defp compare_versions(version_module, id_a, id_b, tenant_id, actor) do
    read_opts =
      if tenant_id,
        do: [authorize?: false, tenant: tenant_id],
        else: [authorize?: false]

    with {:ok, version_a} <- Ash.get(version_module, id_a, read_opts),
         {:ok, version_b} <- Ash.get(version_module, id_b, read_opts),
         :ok <- validate_same_source(version_a, version_b),
         :ok <- validate_own_settings(version_module, version_a, tenant_id, actor) do
      diff =
        VersionCompare.compare(
          %{
            version_a
            | changes: shown_changes(version_module, version_a.changes, tenant_id, actor)
          },
          %{
            version_b
            | changes: shown_changes(version_module, version_b.changes, tenant_id, actor)
          }
        )

      {:ok,
       %{
         version_a: %{id: version_a.id, timestamp: version_a.version_inserted_at},
         version_b: %{id: version_b.id, timestamp: version_b.version_inserted_at},
         changed: diff.changed,
         unchanged: diff.unchanged
       }}
    else
      {:error, error} ->
        Logger.error("MCP compare_versions failed: #{inspect(error)}")
        {:error, "Version not found"}
    end
  end

  # Unknown text falls back to the safest mode rather than refusing: the
  # argument carries a default, so this only sees a caller that invented a
  # name, and create_only never overwrites anything.
  defp import_mode("update_existing"), do: :update_existing
  defp import_mode("overwrite_all"), do: :overwrite_all
  defp import_mode(_mode), do: :create_only

  # `Tenant.Version` is not multitenant, so the `tenant:` read option filters
  # nothing for it: a settings version is the caller's only when its source IS
  # the caller's tenant. Without this, two version ids of another tenant
  # returned that tenant's settings diff, masking patterns and host lists
  # included.
  defp validate_own_settings(Alternera.Accounts.Tenant.Version, version, tenant_id, actor) do
    own? = tenant_id && to_string(version.version_source_id) == to_string(tenant_id)

    # A super admin's effective role reads every tenant's settings, with a
    # tenant selected or without one.
    if own? ||
         EffectiveRole.fetch(actor, tenant_id) == {:ok, :super_admin} do
      :ok
    else
      {:error, "Settings versions of another tenant"}
    end
  end

  defp validate_own_settings(_version_module, _version, _tenant_id, _actor), do: :ok

  defp validate_same_source(version_a, version_b) do
    if version_a.version_source_id == version_b.version_source_id do
      :ok
    else
      {:error, "Cannot compare versions from different resources"}
    end
  end
end
