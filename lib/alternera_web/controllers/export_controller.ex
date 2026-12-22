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
    StepFiles,
    TenantResources,
    WorkRecords
  }

  alias Alternera.MaskingAccess
  alias Alternera.Pipelines.ApiDefinition
  alias Alternera.Pipelines.Pipeline
  alias Alternera.Pipelines.Recipes
  alias Alternera.Pipelines.Schema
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

      case Archive.create_archive(tests, [], tenant, include_settings: false, scope: scope) do
        {:ok, zip} -> send_zip(conn, zip, "tests-export.zip")
        {:error, reason} -> conn |> put_status(500) |> json(%{error: reason})
      end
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
      case Archive.create_archive([], pipelines, tenant, include_settings: false) do
        {:ok, zip} -> send_zip(conn, zip, "pipelines-export.zip")
        {:error, reason} -> conn |> put_status(500) |> json(%{error: reason})
      end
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
  variables (secrets without their values), reverse sites and clients
  (without their credentials; only for a tenant admin or test admin, whom
  the clients' own read policy admits), by name
  (`ExportImport.TenantResources`),
  and the resource packages' records, read with the system actor, none
  without the resources licence (`ExportImport.ResourceRecords`). The
  intake types travel with every version of their fields, and the intakes,
  with their answers, history and links, only with `intakes=true`
  (`ExportImport.IntakeRecords`).
  """
  def export_all(conn, %{"tenant_id" => tenant_id} = params) do
    actor = get_actor(conn)

    with {:ok, tests} <- Ash.read(TestResource, actor: actor, tenant: tenant_id),
         {:ok, pipelines} <- Ash.read(Pipeline, actor: actor, tenant: tenant_id),
         {:ok, tenant} <- Ash.get(Alternera.Accounts.Tenant, tenant_id, actor: actor),
         {:ok, recipes} <- Recipes.list(tenant_id),
         {:ok, schemas} <- Schema.list_for_tenant(tenant_id, actor: actor, tenant: tenant_id),
         {:ok, definitions} <-
           ApiDefinition.list_for_tenant(tenant_id, actor: actor, tenant: tenant_id),
         {:ok, resources} <-
           TenantResources.export(tenant_id, clients: reads_clients?(actor, tenant_id)),
         {:ok, records} <- ResourceRecords.export(tenant_id),
         with_requests = params["intakes"] in ["true", true],
         {:ok, intake_records} <- IntakeRecords.export(tenant_id, intakes: with_requests),
         {:ok, conversations} <- conversations(tenant_id, with_requests),
         # The rules' settings always, the alerts with the requests (format 24).
         {:ok, alerts} <- AlertRecords.export(tenant_id, alerts: with_requests) do
      intake_records = intake_records |> Map.merge(conversations) |> Map.merge(alerts)
      scope = MaskingAccess.scope(actor, tenant_id)

      tests
      |> Archive.create_archive(pipelines, tenant,
        scope: scope,
        recipes: recipes,
        schemas: schemas,
        api_definitions: definitions,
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
  """
  def export_selection(conn, %{"tenant_id" => tenant_id} = params) do
    actor = get_actor(conn)
    ids = fn key -> params |> Map.get(key, []) |> List.wrap() |> Enum.filter(&is_binary/1) end

    with {:ok, tenant} <- Ash.get(Alternera.Accounts.Tenant, tenant_id, actor: actor),
         {:ok, pipelines} <- read_ids(Pipeline, ids.("pipelines"), actor, tenant_id),
         {:ok, tests} <- read_ids(TestResource, ids.("tests"), actor, tenant_id),
         {:ok, recipes} <- selected_recipes(tenant_id, ids.("recipes")),
         {:ok, schemas} <- read_ids(Schema, ids.("schemas"), actor, tenant_id),
         {:ok, definitions} <-
           read_ids(ApiDefinition, ids.("api_definitions"), actor, tenant_id) do
      sections = ids.("settings")
      scope = MaskingAccess.scope(actor, tenant_id)

      opts = [
        scope: scope,
        recipes: recipes,
        schemas: schemas,
        api_definitions: definitions,
        include_settings: sections != [],
        settings_sections: sections,
        variable_values: params["variable_values"] != "false"
      ]

      tests |> Archive.create_archive(pipelines, tenant, opts) |> send_archive(conn, tenant)
    else
      {:error, error} ->
        Logger.error("Failed to export a selection for tenant #{tenant_id}: #{inspect(error)}")
        conn |> put_status(500) |> json(%{error: "Failed to load data for export"})
    end
  end

  defp read_ids(_resource, [], _actor, _tenant_id), do: {:ok, []}

  defp read_ids(resource, ids, actor, tenant_id) do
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
  defp conversations(_tenant_id, false), do: {:ok, %{}}

  defp conversations(tenant_id, true) do
    # Tasks (format 23) go with them too.
    with {:ok, conversations} <- ConversationRecords.export(tenant_id),
         {:ok, tasks} <- WorkRecords.export(tenant_id) do
      {:ok, Map.merge(conversations, tasks)}
    end
  end

  defp send_archive({:ok, zip}, conn, tenant),
    do: send_zip(conn, zip, "export-#{sanitize(tenant.name)}.zip")

  defp send_archive({:error, reason}, conn, tenant) do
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
  # (`Accounts.Client`: tenant_admin or test_admin).
  defp reads_clients?(actor, tenant_id),
    do: EffectiveRole.one_of?(actor, tenant_id, [:tenant_admin, :test_admin])
end
