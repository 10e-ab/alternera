defmodule AlterneraWeb.ExportController do
  use AlterneraWeb, :controller

  require Logger

  require Ash.Query

  alias Alternera.Accounts.EffectiveRole

  alias Alternera.ExportImport.{
    AlertRecords,
    Archive,
    ConversationRecords,
    Exporter,
    IntakeRecords,
    ResourceRecords,
    SpecRecords,
    StepFiles,
    TenantResources,
    WorkRecords
  }

  alias Alternera.Intakes.Intake
  alias Alternera.Landscape.ExternalSystem
  alias Alternera.Landscape.Person
  alias Alternera.MaskingAccess
  alias Alternera.Pipelines.ApiDefinition
  alias Alternera.Pipelines.Pipeline
  alias Alternera.Pipelines.Recipes
  alias Alternera.Pipelines.Schema
  alias Alternera.Specs.Spec
  alias Alternera.Testing.Test, as: TestResource
  alias Alternera.Testing.TestMasking

  plug AlterneraWeb.Plugs.AuthorizeTenant, browser_redirect: "/tests"

  # API-authenticated actions (tenant API key auth handled by pipeline)

  @doc """
  Export a single test as YAML, masked
  (`Alternera.Testing.TestMasking.mask/2`) for an actor who may not see
  this tenant's recorded data unmasked (`Alternera.MaskingAccess`).
  """
  def export_test(conn, %{"tenant_id" => tenant_id, "id" => test_id}) do
    actor = get_actor(conn)

    case Ash.get(TestResource, test_id, actor: actor, tenant: tenant_id) do
      {:ok, test} ->
        scope = MaskingAccess.scope(actor, tenant_id)
        masked_test = mask_test(test, scope)
        yaml = masked_test |> Exporter.export_test(scope: scope) |> Exporter.to_yaml()
        send_yaml(conn, yaml, "test-#{sanitize(test.name)}.yaml")

      {:error, _} ->
        conn |> put_status(404) |> json(%{error: "Test not found"})
    end
  end

  @doc """
  Export all tests as ZIP (no settings.yaml: importing it leaves tenant
  settings alone), masked for an actor who may not see this tenant's
  recorded data unmasked.
  """
  def export_tests(conn, %{"tenant_id" => tenant_id}) do
    actor = get_actor(conn)

    with {:ok, tests} <- Ash.read(TestResource, actor: actor, tenant: tenant_id),
         {:ok, tenant} <- Ash.get(Alternera.Accounts.Tenant, tenant_id, actor: actor) do
      scope = MaskingAccess.scope(actor, tenant_id)

      tests
      |> Archive.create_archive([], tenant, include_settings: false, scope: scope)
      |> send_archive(conn, tenant, "tests-export.zip")
    else
      {:error, error} ->
        Logger.error("Failed to export tests for tenant #{tenant_id}: #{inspect(error)}")
        conn |> put_status(500) |> json(%{error: "Failed to load data for export"})
    end
  end

  @doc "Export a single pipeline as YAML."
  def export_pipeline(conn, %{"tenant_id" => tenant_id, "id" => pipeline_id}) do
    actor = get_actor(conn)

    case Ash.get(Pipeline, pipeline_id, actor: actor, tenant: tenant_id) do
      {:ok, pipeline} ->
        # Its tests hold recorded values: masked as a test's export is.
        scope = MaskingAccess.scope(actor, tenant_id)

        exported = Exporter.export_pipeline(pipeline, nil, nil, scope: scope, triggers: :read)

        yaml =
          exported
          |> Exporter.with_requires(Exporter.with_triggers([pipeline], [exported]), tenant_id)
          |> StepFiles.put_files([pipeline], tenant_id)
          |> Exporter.to_yaml()

        send_yaml(conn, yaml, "pipeline-#{sanitize(pipeline.name)}.yaml")

      {:error, error} ->
        Logger.warning("Pipeline export: #{pipeline_id} not readable: #{inspect(error)}")
        conn |> put_status(404) |> json(%{error: "Pipeline not found"})
    end
  end

  @doc "Export all pipelines as ZIP (no settings.yaml: importing it leaves tenant settings alone)."
  def export_pipelines(conn, %{"tenant_id" => tenant_id}) do
    actor = get_actor(conn)

    with {:ok, pipelines} <- Ash.read(Pipeline, actor: actor, tenant: tenant_id),
         {:ok, tenant} <- Ash.get(Alternera.Accounts.Tenant, tenant_id, actor: actor) do
      []
      |> Archive.create_archive(pipelines, tenant, include_settings: false)
      |> send_archive(conn, tenant, "pipelines-export.zip")
    else
      {:error, error} ->
        Logger.error("Failed to export pipelines for tenant #{tenant_id}: #{inspect(error)}")
        conn |> put_status(500) |> json(%{error: "Failed to load data for export"})
    end
  end

  @doc "Export tenant settings as YAML."
  def export_settings(conn, %{"tenant_id" => tenant_id}) do
    actor = get_actor(conn)

    case Ash.get(Alternera.Accounts.Tenant, tenant_id, actor: actor) do
      {:ok, tenant} ->
        yaml = tenant |> Exporter.export_settings() |> Exporter.to_yaml()
        send_yaml(conn, yaml, "settings.yaml")

      {:error, error} ->
        Logger.error("Failed to export settings for tenant #{tenant_id}: #{inspect(error)}")
        conn |> put_status(500) |> json(%{error: "Failed to load tenant for export"})
    end
  end

  @doc """
  Export everything as ZIP, the tests masked for an actor who may not see
  this tenant's recorded data unmasked. Pipelines, recipes and tenant
  settings hold no recorded values, so they export the same regardless of
  `scope`. The recipes are every one the tenant has, stale ones included
  (`Pipelines.Recipes.list/1`, which every member may read), and so are the
  registry schemas (`Pipelines.Schema`) and API definitions
  (`Pipelines.ApiDefinition`), read as the actor, and the environments,
  variables (secrets without their values), usage plans, trusted issuers
  (with the clients' JWT subjects only for a tenant admin, whom their
  read policy admits), reverse sites and clients
  (without their credentials; only for a tenant admin or developer, whom
  the clients' own read policy admits), by name
  (`ExportImport.TenantResources`),
  and the resource packages' records, read with the system actor, none
  without the resources licence (`ExportImport.ResourceRecords`). The
  request types travel with every version of their fields, and the requests
  with their answers, history and links (`ExportImport.IntakeRecords`),
  their conversations, documents and tasks, and the alerts with them.
  The specs travel with their scenarios, links and the tests that prove
  them, by name (`ExportImport.SpecRecords`).
  Export all leaves nothing out to ask for.
  """
  def export_all(conn, %{"tenant_id" => tenant_id}) do
    actor = get_actor(conn)

    with {:ok, tests} <- Ash.read(TestResource, actor: actor, tenant: tenant_id),
         {:ok, pipelines} <- Ash.read(Pipeline, actor: actor, tenant: tenant_id),
         {:ok, tenant} <- Ash.get(Alternera.Accounts.Tenant, tenant_id, actor: actor),
         {:ok, recipes} <- Recipes.list(tenant_id),
         {:ok, schemas} <- Schema.list_for_tenant(tenant_id, actor: actor, tenant: tenant_id),
         {:ok, definitions} <-
           ApiDefinition.list_for_tenant(tenant_id, actor: actor, tenant: tenant_id),
         {:ok, resources} <-
           TenantResources.export(tenant_id,
             clients: reads_clients?(actor, tenant_id),
             trusted_issuers: reads_trusted_issuers?(actor, tenant_id)
           ),
         {:ok, records} <- ResourceRecords.export(tenant_id),
         {:ok, intake_records} <- IntakeRecords.export(tenant_id, requests: true),
         {:ok, conversations} <- conversations(tenant_id),
         # The rules' settings always, the alerts with the requests (format 24).
         {:ok, alerts} <- AlertRecords.export(tenant_id, alerts: true),
         {:ok, specs} <- SpecRecords.export(tenant_id) do
      intake_records =
        intake_records |> Map.merge(conversations) |> Map.merge(alerts) |> Map.merge(specs)

      scope = MaskingAccess.scope(actor, tenant_id)

      tests
      |> Archive.create_archive(pipelines, tenant,
        scope: scope,
        recipes: recipes,
        schemas: schemas,
        api_definitions: definitions,
        clients: reads_clients?(actor, tenant_id),
        tenant_resources: resources,
        resource_records: records,
        intake_records: intake_records
      )
      |> send_archive(conn, tenant)
    else
      {:error, error} ->
        Logger.error("Failed to export all for tenant #{tenant_id}: #{inspect(error)}")
        conn |> put_status(500) |> json(%{error: "Failed to load data for export"})
    end
  end

  # The groups the Export page ticks as a whole (`groups[]`), by the name
  # it posts: `TenantResources`' groups, the resource packages' records,
  # every request type, the alerts with their Solved before entries, and
  # the alert rules' settings.
  @resource_groups %{
    "environments" => :environments,
    "variables" => :tenant_variables,
    "usage_plans" => :usage_plans,
    "trusted_issuers" => :trusted_issuers,
    "reverse_sites" => :reverse_sites,
    "clients" => :clients,
    "dismissed_hosts" => :dismissed_hosts
  }
  @selection_groups Map.keys(@resource_groups) ++
                      ~w(resources request_types other_tasks alerts alert_rules)

  @doc """
  Export what the Export page (`ExportLive`) ticked as ZIP: the pipelines,
  tests, recipes, registry schemas and API definitions by id
  (`pipelines[]`, `tests[]`, `recipes[]`, `schemas[]`,
  `api_definitions[]`), the
  settings sections by name (`settings[]`; none writes no
  `settings.yaml`), and `variable_values=false` to leave the plain
  variables' values out of `requires`. Each is read as the actor may read
  it: an id the actor cannot read, or that is not this tenant's, is not
  exported. The tests are masked as Export all masks them. The page
  already added the pipelines the ticked ones call; nothing is added here.

  The requests, systems and people travel by id too (`requests[]`,
  `systems[]`, `people[]`), each with what belongs to it and nothing
  else: a request with its conversation, documents, tasks and its request
  type (`IntakeRecords.export/2`, `ConversationRecords.export/2` and
  `WorkRecords.export/2` with `only:`), a system with its conversation,
  documents and the tasks set on the system itself, a person with their
  conversation and documents. A task, message or document on a record
  that is not ticked is not exported.

  The specs travel by id as well (`specs[]`), each with its scenarios,
  its links and the tests that prove its scenarios, all by name
  (`SpecRecords.export/2` with `only:`); what a spec links to is exported
  only when it is ticked itself.

  `groups[]` names the groups exported whole, gathered as Export all
  gathers them: `environments`, `variables`, `usage_plans`,
  `trusted_issuers` (only for a tenant admin, as the clients' JWT
  subjects), `reverse_sites`, `clients`
  (only for an actor who may read them), `dismissed_hosts`, `resources`
  (the resource packages' records), `request_types` (every type),
  `other_tasks` (the tasks on neither a request nor a system),
  `alerts` (the alerts and Solved before entries) and `alert_rules`. A
  name that is none of these is ignored.
  """
  def export_selection(conn, %{"tenant_id" => tenant_id} = params) do
    actor = get_actor(conn)
    ids = fn key -> params |> Map.get(key, []) |> List.wrap() |> Enum.filter(&is_binary/1) end
    groups = Enum.filter(ids.("groups"), &(&1 in @selection_groups))

    with {:ok, tenant} <- Ash.get(Alternera.Accounts.Tenant, tenant_id, actor: actor),
         {:ok, pipelines} <- read_ids(Pipeline, ids.("pipelines"), actor, tenant_id),
         {:ok, tests} <- read_ids(TestResource, ids.("tests"), actor, tenant_id),
         {:ok, recipes} <- selected_recipes(tenant_id, ids.("recipes")),
         {:ok, schemas} <- read_ids(Schema, ids.("schemas"), actor, tenant_id),
         {:ok, definitions} <-
           read_ids(ApiDefinition, ids.("api_definitions"), actor, tenant_id),
         {:ok, requests} <-
           read_ids(Ash.Query.select(Intake, [:id]), ids.("requests"), actor, tenant_id),
         {:ok, systems} <-
           read_ids(
             Ash.Query.select(ExternalSystem, [:id, :key]),
             ids.("systems"),
             actor,
             tenant_id
           ),
         {:ok, people} <-
           read_ids(Ash.Query.select(Person, [:id, :name]), ids.("people"), actor, tenant_id),
         {:ok, resources} <- selected_resources(tenant_id, groups, systems, people, actor),
         {:ok, records} <- selected_records(tenant_id, groups),
         {:ok, intake_records} <- selected_requests(tenant_id, groups, requests),
         {:ok, conversations} <-
           selected_conversations(tenant_id, requests, systems, people, groups),
         {:ok, alerts} <- selected_alerts(tenant_id, groups),
         {:ok, specs} <- read_ids(Ash.Query.select(Spec, [:id]), ids.("specs"), actor, tenant_id),
         {:ok, spec_records} <- selected_specs(tenant_id, specs) do
      sections = ids.("settings")
      scope = MaskingAccess.scope(actor, tenant_id)

      opts = [
        scope: scope,
        recipes: recipes,
        schemas: schemas,
        api_definitions: definitions,
        clients: reads_clients?(actor, tenant_id),
        include_settings: sections != [],
        settings_sections: sections,
        variable_values: params["variable_values"] != "false",
        tenant_resources: resources,
        resource_records: records,
        intake_records:
          intake_records
          |> Map.merge(conversations)
          |> Map.merge(alerts)
          |> Map.merge(spec_records)
      ]

      tests |> Archive.create_archive(pipelines, tenant, opts) |> send_archive(conn, tenant)
    else
      {:error, error} ->
        Logger.error("Failed to export a selection for tenant #{tenant_id}: #{inspect(error)}")
        conn |> put_status(500) |> json(%{error: "Failed to load data for export"})
    end
  end

  # The ticked groups of `TenantResources`, with the ticked systems (by
  # key) and people (by name, each unique in a tenant). The export reads
  # without policies, so the clients go in only for an actor who may read
  # them, and the systems and people are the ones read as the actor.
  defp selected_resources(tenant_id, groups, systems, people, actor) do
    picked = for name <- groups, group = @resource_groups[name], do: group

    if picked == [] and systems == [] and people == [] do
      {:ok, %{}}
    else
      clients = :clients in picked and reads_clients?(actor, tenant_id)
      keys = MapSet.new(systems, & &1.key)
      names = MapSet.new(people, & &1.name)

      with {:ok, resources} <-
             TenantResources.export(tenant_id,
               clients: clients,
               trusted_issuers: reads_trusted_issuers?(actor, tenant_id)
             ) do
        {:ok,
         resources
         |> Map.take(picked)
         |> Map.put(:systems, Enum.filter(resources.systems, &(&1["key"] in keys)))
         |> Map.put(:people, Enum.filter(resources.people, &(&1["name"] in names)))}
      end
    end
  end

  defp selected_records(tenant_id, groups) do
    if "resources" in groups, do: ResourceRecords.export(tenant_id), else: {:ok, []}
  end

  # The ticked requests, and their request types: every type when the
  # group is ticked, else the types of the ticked requests, since the
  # import refuses a request whose type the target lacks.
  defp selected_requests(tenant_id, groups, requests) do
    all_types = "request_types" in groups

    if requests == [] and not all_types do
      {:ok, %{}}
    else
      only = Enum.map(requests, & &1.id)

      with {:ok, records} <- IntakeRecords.export(tenant_id, requests: true, only: only) do
        used = MapSet.new(records.requests, & &1["type"])

        {:ok,
         if(all_types,
           do: records,
           else:
             Map.update!(records, :request_types, &Enum.filter(&1, fn t -> t["key"] in used end))
         )}
      end
    end
  end

  # What belongs to the ticked requests, systems and people: their
  # conversations and documents, and the tasks of the requests and of the
  # systems themselves.
  # The tasks on neither travel with the Other tasks group.
  defp selected_conversations(tenant_id, requests, systems, people, groups) do
    other? = "other_tasks" in groups

    if requests == [] and systems == [] and people == [] and not other? do
      {:ok, %{}}
    else
      selected_conversations(tenant_id, requests, systems, people, other?, :read)
    end
  end

  defp selected_conversations(tenant_id, requests, systems, people, other?, :read) do
    ids = fn records -> Enum.map(records, & &1.id) end

    only = %{
      requests: ids.(requests),
      systems: ids.(systems),
      people: ids.(people),
      other: other?
    }

    with {:ok, conversations} <- ConversationRecords.export(tenant_id, only: only),
         {:ok, tasks} <- WorkRecords.export(tenant_id, only: only) do
      {:ok, Map.merge(conversations, tasks)}
    end
  end

  # The alerts with their Solved before entries, and the rules' settings,
  # each only when ticked.
  defp selected_alerts(tenant_id, groups) do
    alerts? = "alerts" in groups
    rules? = "alert_rules" in groups

    if alerts? or rules? do
      with {:ok, records} <- AlertRecords.export(tenant_id, alerts: alerts?) do
        {:ok, if(rules?, do: records, else: Map.delete(records, :alert_rules))}
      end
    else
      {:ok, %{}}
    end
  end

  # The ticked specs, read as the actor above.
  defp selected_specs(_tenant_id, []), do: {:ok, %{}}

  defp selected_specs(tenant_id, specs),
    do: SpecRecords.export(tenant_id, only: Enum.map(specs, & &1.id))

  defp read_ids(_resource, [], _actor, _tenant_id), do: {:ok, []}

  defp read_ids(resource, ids, actor, tenant_id) do
    # A text that is no UUID names no record.
    valid = Enum.filter(ids, &match?({:ok, _uuid}, Ecto.UUID.cast(&1)))

    resource
    |> Ash.Query.filter(id in ^valid)
    |> Ash.read(actor: actor, tenant: tenant_id)
  end

  defp selected_recipes(_tenant_id, []), do: {:ok, []}

  defp selected_recipes(tenant_id, ids) do
    with {:ok, recipes} <- Recipes.list(tenant_id) do
      {:ok, Enum.filter(recipes, &(to_string(&1.id) in ids))}
    end
  end

  # Browser-authenticated actions (use current_user from session)

  def export_selection_browser(conn, params) do
    export_selection(conn, Map.put(params, "tenant_id", get_tenant_id(conn)))
  end

  def export_all_browser(conn, params) do
    export_all(conn, Map.put(params, "tenant_id", get_tenant_id(conn)))
  end

  def export_tests_browser(conn, _params) do
    export_tests(conn, %{"tenant_id" => get_tenant_id(conn)})
  end

  def export_test_browser(conn, %{"id" => id}) do
    export_test(conn, %{"tenant_id" => get_tenant_id(conn), "id" => id})
  end

  def export_pipelines_browser(conn, _params) do
    export_pipelines(conn, %{"tenant_id" => get_tenant_id(conn)})
  end

  def export_pipeline_browser(conn, %{"id" => id}) do
    export_pipeline(conn, %{"tenant_id" => get_tenant_id(conn), "id" => id})
  end

  def export_settings_browser(conn, _params) do
    export_settings(conn, %{"tenant_id" => get_tenant_id(conn)})
  end

  defp get_actor(conn), do: conn.assigns.current_user

  defp mask_test(test, :unmasked), do: test
  defp mask_test(test, scope), do: TestMasking.mask(test, scope)

  defp get_tenant_id(conn) do
    conn.params["tenant_id"] || conn.assigns.current_user.current_tenant_id
  end

  defp send_yaml(conn, yaml, filename) do
    conn
    |> put_resp_content_type("application/x-yaml")
    |> put_resp_header("content-disposition", ~s(attachment; filename="#{filename}"))
    |> send_resp(200, yaml)
  end

  # A request's conversation and documents go with the requests (format 22).
  defp conversations(tenant_id) do
    # Tasks (format 23) go with them too.
    with {:ok, conversations} <- ConversationRecords.export(tenant_id),
         {:ok, tasks} <- WorkRecords.export(tenant_id) do
      {:ok, Map.merge(conversations, tasks)}
    end
  end

  defp send_archive(result, conn, tenant),
    do: send_archive(result, conn, tenant, "export-#{sanitize(tenant.name)}.zip")

  defp send_archive({:ok, zip}, conn, _tenant, filename), do: send_zip(conn, zip, filename)

  # An export the import would refuse: the user can act on the reason.
  defp send_archive({:error, {:too_large, message}}, conn, tenant, _filename) do
    Logger.warning("Refused the export archive of tenant #{tenant.id}: #{message}")
    conn |> put_status(422) |> json(%{error: message})
  end

  defp send_archive({:error, reason}, conn, tenant, _filename) do
    Logger.error("Failed to build the export archive of tenant #{tenant.id}: #{inspect(reason)}")
    conn |> put_status(500) |> json(%{error: "Failed to build the export archive"})
  end

  defp send_zip(conn, zip, filename) do
    conn
    |> put_resp_content_type("application/zip")
    |> put_resp_header("content-disposition", ~s(attachment; filename="#{filename}"))
    |> send_resp(200, zip)
  end

  defp sanitize(nil), do: "unnamed"

  defp sanitize(name) do
    name
    |> String.replace(~r/[^\w\-.]/, "_")
    |> String.downcase()
  end

  # `TenantResources.export/2` reads without policies: the clients go
  # in only for an actor their own read policy admits
  # (`Accounts.Client`: tenant_admin or developer).
  defp reads_clients?(actor, tenant_id),
    do: EffectiveRole.one_of?(actor, tenant_id, [:tenant_admin, :developer])

  # The trusted issuers and the clients' JWT subjects likewise, for a
  # tenant admin alone (`Accounts.TrustedIssuer`, `Accounts.ClientJwtSubject`).
  defp reads_trusted_issuers?(actor, tenant_id),
    do: EffectiveRole.one_of?(actor, tenant_id, [:tenant_admin])
end
