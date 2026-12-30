defmodule AlterneraWeb.ExportController do
  use AlterneraWeb, :controller

  require Logger

  alias Alternera.ExportImport.{
    AlertRecords,
    Archive,
    ConversationRecords,
    Exporter,
    IntakeRecords,
    Picks,
    ResourceRecords,
    SpecRecords,
    TenantResources,
    WorkRecords
  }

  alias Alternera.MaskingAccess
  alias Alternera.Pipelines.ApiDefinition
  alias Alternera.Pipelines.Pipeline
  alias Alternera.Pipelines.Recipes
  alias Alternera.Pipelines.Schema
  alias Alternera.Testing.Test, as: TestResource

  # Every action exports, so a log viewer reaches none of them.
  plug AlterneraWeb.Plugs.AuthorizeTenant, browser_redirect: "/tests", export: true

  # API-authenticated actions (tenant API key auth handled by pipeline)

  @doc """
  Export one record (`ExportImport.Picks.record/4`), `id` its id or its
  name: YAML for a pipeline, test, recipe, schema, API definition or spec,
  ZIP for a request, system or person. The route names the `kind`.

  A name no record has, or one the actor may not read, is a 404; a name
  several have is a 422 that lists their ids.
  """
  def export_record(conn, %{"tenant_id" => tenant_id, "id" => ref}) do
    kind = conn.private.export_kind

    case Picks.record(tenant_id, get_actor(conn), kind, ref) do
      {:ok, {:yaml, name, yaml}} ->
        send_yaml(conn, yaml, "#{file_word(kind)}-#{sanitize(name)}.yaml")

      {:ok, {:zip, name, zip}} ->
        send_zip(conn, zip, "#{file_word(kind)}-#{sanitize(name)}.zip")

      {:error, reason} ->
        refuse(conn, tenant_id, reason)
    end
  end

  defp file_word("people"), do: "person"
  defp file_word("api_definitions"), do: "api-definition"
  defp file_word(kind), do: String.trim_trailing(kind, "s")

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
             clients: Picks.reads_clients?(actor, tenant_id),
             trusted_issuers: Picks.reads_trusted_issuers?(actor, tenant_id)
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
        clients: Picks.reads_clients?(actor, tenant_id),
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
  Export chosen records as ZIP (`ExportImport.Picks`), the body a JSON
  object: `pipelines`, `tests`, `recipes`, `schemas`, `api_definitions`,
  `specs`, `requests`, `systems` and `people`, each a list of ids or names;
  `groups`, the groups exported whole (`Picks.groups/0`); `settings`, the
  tenant settings' sections, or `true` for all of them; `variable_values:
  false` to leave the plain variables' values out of `requires`; and
  `linked_pipelines: false` to leave out the pipelines the chosen ones call
  and the chosen requests link to.

  Unlike the Export page's form, it refuses what it cannot follow: 400 for
  a key, group or section that does not exist and for an empty selection,
  404 for a record that is not found, 422 for a name several records have,
  403 for a group the role may not read.
  """
  def export_selection(conn, %{"tenant_id" => tenant_id}) do
    actor = get_actor(conn)

    case Picks.resolve(tenant_id, actor, conn.body_params) do
      {:ok, picks} -> send_picks(conn, tenant_id, picks)
      {:error, reason} -> refuse(conn, tenant_id, reason)
    end
  end

  defp send_picks(conn, tenant_id, picks) do
    actor = get_actor(conn)

    with {:ok, tenant} <- Ash.get(Alternera.Accounts.Tenant, tenant_id, actor: actor),
         {:ok, zip} <- Picks.export(tenant_id, actor, picks) do
      send_zip(conn, zip, "export-#{sanitize(tenant.name)}.zip")
    else
      {:error, reason} -> refuse(conn, tenant_id, reason)
    end
  end

  @statuses %{invalid: 400, forbidden: 403, not_found: 404, ambiguous: 422, too_large: 422}

  defp refuse(conn, tenant_id, {reason, message}) when is_map_key(@statuses, reason) do
    Logger.warning("Export refused for tenant #{tenant_id} (#{conn.request_path}): #{message}")
    conn |> put_status(@statuses[reason]) |> json(%{error: message})
  end

  defp refuse(conn, tenant_id, error) do
    Logger.error(
      "Export failed for tenant #{tenant_id} (#{conn.request_path}): #{inspect(error)}"
    )

    conn |> put_status(500) |> json(%{error: "Failed to load data for export"})
  end

  # Browser-authenticated actions (use current_user from session)

  @doc """
  Export what the Export page (`ExportLive`) ticked as ZIP: ids by kind
  (`pipelines[]`, `requests[]`, …), `groups[]`, `settings[]` and
  `variable_values=false`. The page already added the pipelines the ticked
  ones call, and showed which records there are, so an id that names
  nothing is left out rather than refused.
  """
  def export_selection_browser(conn, params) do
    tenant_id = get_tenant_id(conn)

    picks =
      Map.new(Picks.kinds() ++ ["groups", "settings"], fn key ->
        {key, params |> Map.get(key, []) |> List.wrap() |> Enum.filter(&is_binary/1)}
      end)

    picks = Map.put(picks, "variable_values", params["variable_values"] != "false")

    send_picks(conn, tenant_id, picks)
  end

  def export_all_browser(conn, params) do
    export_all(conn, Map.put(params, "tenant_id", get_tenant_id(conn)))
  end

  def export_tests_browser(conn, _params) do
    export_tests(conn, %{"tenant_id" => get_tenant_id(conn)})
  end

  def export_test_browser(conn, %{"id" => id}) do
    export_record(conn, %{"tenant_id" => get_tenant_id(conn), "id" => id})
  end

  def export_pipelines_browser(conn, _params) do
    export_pipelines(conn, %{"tenant_id" => get_tenant_id(conn)})
  end

  def export_pipeline_browser(conn, %{"id" => id}) do
    export_record(conn, %{"tenant_id" => get_tenant_id(conn), "id" => id})
  end

  def export_settings_browser(conn, _params) do
    export_settings(conn, %{"tenant_id" => get_tenant_id(conn)})
  end

  defp get_actor(conn), do: conn.assigns.current_user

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
end
