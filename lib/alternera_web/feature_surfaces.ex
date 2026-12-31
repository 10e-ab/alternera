defmodule AlterneraWeb.FeatureSurfaces do
  @moduledoc """
  Which API routes, MCP tools and Workbench tabs belong to which of a
  tenant's features (`Alternera.TenantFeatures`), for the doors that close
  them while the tenant has the feature off: `AlterneraWeb.FeatureFlagRoutes`,
  `AlterneraWeb.Plugs.McpNormalizeInput` and the Workbench. Pages are
  `TenantFeatures.of_page/1`.

  A surface of several features (messages are about requests and systems)
  is closed only when all of them are off. Settings, clients, certificates,
  sites, recorded traffic and the version history belong to none. Releases
  and Migrations are parts of Pipelines, so their surfaces are closed when
  either is off; the simulator's are closed with Tests the same way.
  """

  alias Alternera.TenantFeatures

  # The first segment under `/tenants/:tenant_id/` in the JSON:API and the
  # export routes.
  @segments %{
    "pipelines" => [:pipelines],
    "pipeline-releases" => [:releases],
    "migrations" => [:migrations],
    "simulations" => [:simulator],
    "simulation-runs" => [:simulator],
    "saved-requests" => [:simulator],
    "pipeline-triggers" => [:pipelines],
    "pipeline-executions" => [:pipelines],
    "pipeline-compilation-status" => [:pipelines],
    "compiled-pipeline-modules" => [:pipelines],
    "pipeline-tests" => [:pipelines],
    "pipeline-test-runs" => [:pipelines],
    "pipeline-test-schedules" => [:pipelines],
    "pipeline-versions" => [:pipelines],
    "plugin-tools" => [:pipelines],
    "recipes" => [:pipelines],
    "schemas" => [:pipelines],
    "api-definitions" => [:pipelines],
    "stores" => [:pipelines],
    "tests" => [:tests],
    "test-executions" => [:tests],
    "test-versions" => [:tests],
    "test-update-candidates" => [:tests],
    "scenarios" => [:tests],
    "scenario-executions" => [:tests],
    "resources" => [:resources],
    "resource-searches" => [:resources],
    "systems" => [:systems],
    "system-endpoints" => [:systems],
    "system-roles" => [:systems],
    "people" => [:systems],
    "specs" => [:specs],
    "spec-scenarios" => [:specs],
    "spec-scenario-tests" => [:specs],
    "spec-links" => [:specs],
    "requests" => [:requests],
    "request-events" => [:requests],
    "request-links" => [:requests],
    "request-types" => [:requests],
    "request-type-versions" => [:requests],
    "tasks" => [:requests],
    "task-entries" => [:requests],
    "time-entries" => [:requests],
    "pipeline-changes" => [:requests],
    "documents" => [:requests, :systems],
    "messages" => [:requests, :systems],
    "alerts" => [:alerts],
    "alert-events" => [:alerts],
    "alert-rules" => [:alerts],
    "own-alert-rules" => [:alerts],
    "solved-before" => [:alerts]
  }

  # A tool belongs to the features of its module, less what `@tools` says.
  @tool_modules %{
    Alternera.Mcp.TestingTools => [:tests],
    Alternera.Mcp.TestExploreTools => [:tests],
    Alternera.Mcp.TestRefactorTools => [:tests],
    Alternera.Mcp.ReviewTools => [:tests],
    Alternera.Mcp.EditingTools => [:pipelines, :tests],
    Alternera.Mcp.PipelinesTools => [:pipelines],
    Alternera.Mcp.PipelineExploreTools => [:pipelines],
    Alternera.Mcp.PipelinePerformanceTools => [:pipelines],
    Alternera.Mcp.FlowCompareTools => [:pipelines],
    Alternera.Mcp.MigrationTools => [:migrations],
    Alternera.Mcp.SimulationTools => [:simulator],
    Alternera.Mcp.PipelineRefactorTools => [:pipelines],
    Alternera.Mcp.ApiDefinitionTools => [:pipelines],
    Alternera.Mcp.ApiExampleTools => [:pipelines],
    Alternera.Mcp.SchemaTools => [:pipelines],
    Alternera.Mcp.StoreTools => [:pipelines],
    Alternera.Mcp.TriggerTools => [:pipelines],
    Alternera.Mcp.PluginTools => [:pipelines],
    Alternera.Mcp.ResourceTools => [:resources],
    Alternera.Mcp.ResourceSearchTools => [:resources],
    Alternera.Mcp.SystemTools => [:systems],
    Alternera.Mcp.PeopleTools => [:systems],
    Alternera.Mcp.SpecTools => [:specs],
    Alternera.Mcp.IntakeTools => [:requests],
    Alternera.Mcp.WorkTools => [:requests],
    Alternera.Mcp.ConversationTools => [:requests, :systems],
    Alternera.Mcp.AlertTools => [:alerts],
    Alternera.Mcp.ObservatoryTools => [:observatory]
  }

  # Tools whose module is not the whole answer; `[]` is of no feature.
  @tools %{
    list_environments: [],
    format_yaml: [],
    search_pipeline_executions: [:pipelines],
    list_pipeline_versions: [:pipelines],
    list_schema_versions: [:pipelines],
    list_api_definition_versions: [:pipelines],
    export_pipeline: [:pipelines],
    list_test_versions: [:tests],
    export_test: [:tests],
    list_pipeline_releases: [:releases],
    create_pipeline_release: [:releases],
    activate_pipeline_release: [:releases],
    promote_pipeline_release: [:releases],
    roll_back_pipeline_release: [:releases],
    discard_pipeline_release: [:releases],
    export_pipeline_release: [:releases],
    set_pipeline_release_control: [:releases]
  }

  # A Workbench tab's key type (`Workbench.parse_key/1`).
  @tabs %{
    "pipeline-flow" => :pipelines,
    "pipeline-executions" => :pipelines,
    "pipeline-test" => :pipelines,
    "pipeline-trigger" => :pipelines,
    "release-compare" => :releases,
    "flow-compare" => :pipelines,
    "flow-compare-many" => :pipelines,
    "schema" => :pipelines,
    "schema-history" => :pipelines,
    "example" => :pipelines,
    "api-definition" => :pipelines,
    "api-definition-history" => :pipelines,
    "api-docs" => :pipelines,
    "test" => :tests,
    "test-execution" => :tests,
    "resource-ui" => :resources
  }

  @doc """
  The feature a request path is closed by, because its tenant turned it
  off, or nil. Read as the API's router reads it: empty segments do not
  count, and the tenant's id may be in upper case, which the settings cache
  does not know.
  """
  @spec path_off(String.t()) :: TenantFeatures.id() | nil
  def path_off(path) when is_binary(path) do
    path |> String.split("/", trim: true) |> segments_off()
  end

  defp segments_off(["tenants", id, segment | _rest]) do
    case Ecto.UUID.cast(id) do
      {:ok, tenant_id} -> closed_by(tenant_id, Map.get(@segments, segment, []))
      # No tenant's: the route refuses it.
      :error -> nil
    end
  end

  defp segments_off([_prefix | rest]), do: segments_off(rest)
  defp segments_off([]), do: nil

  @doc "The MCP tools `tenant_id` has none of the features of, by name."
  @spec tools_off(String.t() | nil) :: MapSet.t(atom())
  def tools_off(tenant_id) do
    if TenantFeatures.off(tenant_id) == [] do
      MapSet.new()
    else
      for tool <- AshAi.Info.tools(Alternera.Mcp),
          closed_by(tenant_id, tool_features(tool)) != nil,
          into: MapSet.new(),
          do: tool.name
    end
  end

  @doc "The features a tool (`AshAi.Tool`) belongs to; `[]` for one of none."
  @spec tool_features(map()) :: [TenantFeatures.id()]
  def tool_features(%{name: name, resource: module}),
    do: Map.get(@tools, name) || Map.get(@tool_modules, module, [])

  @doc "The feature a Workbench tab's key is closed by for `tenant_id`, or nil."
  @spec tab_off(String.t() | nil, String.t()) :: TenantFeatures.id() | nil
  def tab_off(tenant_id, key) when is_binary(key) do
    [type | _id] = String.split(key, ":", parts: 2)
    closed_by(tenant_id, List.wrap(Map.get(@tabs, type)))
  end

  @doc "The API segments that belong to a feature."
  @spec segments() :: [String.t()]
  def segments, do: Map.keys(@segments)

  @doc "The Workbench key types that belong to a feature."
  @spec tabs() :: [String.t()]
  def tabs, do: Map.keys(@tabs)

  defp closed_by(_tenant_id, []), do: nil

  # A part of Pipelines: closed with it too.
  defp closed_by(tenant_id, [part]) when part in [:releases, :migrations],
    do: Enum.find([:pipelines, part], &TenantFeatures.off?(tenant_id, &1))

  # The Simulations tab stands on the Tests page: closed with it too.
  defp closed_by(tenant_id, [:simulator]),
    do: Enum.find([:tests, :simulator], &TenantFeatures.off?(tenant_id, &1))

  defp closed_by(tenant_id, [first | _] = features),
    do: if(Enum.all?(features, &TenantFeatures.off?(tenant_id, &1)), do: first)
end
