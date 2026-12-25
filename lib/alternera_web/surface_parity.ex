defmodule AlterneraWeb.SurfaceParity do
  @moduledoc """
  The rule that what a program does over MCP it does over the HTTP API too,
  and the list that holds it: every MCP tool has a JSON:API route of its own
  action (`Alternera.Mcp.ApiRoutes`), or an entry here.

    * `covered/0`: another route does the same, a record's own JSON:API route
      or a controller's.
    * `excluded/0`: the API does without it, with the reason.

  `gaps/0` is what is left, and `test/alternera_web/surface_parity_test.exs`
  fails while it is not empty, while an entry names a tool or a route there
  is not, and while a tool with its own route is listed as well. A new tool
  therefore gets its route in its module's `json_api` block, or a sentence
  here saying why it has none.
  """

  alias Alternera.Mcp
  alias AlterneraWeb.SurfaceInventory

  @t "/tenants/:tenant_id"
  @api "/api/tenants/:tenant_id"

  # tool => the route that does the same: a JSON:API route as declared, or a
  # controller's path from `/api`.
  @covered %{
    # Accounts and clients
    search_users: "GET /users/search",
    create_user: "POST /api/admin/users",
    list_clients: "GET #{@t}/clients",
    create_client: "POST #{@t}/clients",
    update_client: "PATCH #{@t}/clients/:id",
    delete_client: "DELETE #{@t}/clients/:id",
    regenerate_client: "PATCH #{@t}/clients/:id/regenerate",
    list_tenant_members: "GET #{@t}/memberships",
    add_tenant_member: "PUT #{@api}/members/:email",
    update_member_role: "PATCH #{@t}/memberships/:id",
    remove_tenant_member: "DELETE #{@api}/members/:email",
    list_variables: "GET #{@t}/variables",
    get_variable: "GET #{@t}/variables/:id",
    create_variable: "POST #{@t}/variables",
    update_variable: "PATCH #{@t}/variables/:id",
    delete_variable: "DELETE #{@t}/variables/:id",
    list_tenants: "GET /tenants",
    create_tenant: "POST /api/admin/tenants",
    delete_tenant: "DELETE /tenants/:id",
    # Certificates
    list_tenant_certificates: "GET #{@t}/certificates",
    get_tenant_certificate: "GET #{@t}/certificates/:id",
    activate_tenant_certificate: "PATCH #{@t}/certificates/:id/activate",
    deactivate_tenant_certificate: "PATCH #{@t}/certificates/:id/deactivate",
    delete_tenant_certificate: "DELETE #{@t}/certificates/:id",
    list_upstream_ca_certs: "GET #{@t}/upstream-ca-certificates",
    create_upstream_ca_cert: "POST #{@t}/upstream-ca-certificates",
    delete_upstream_ca_cert: "DELETE #{@t}/upstream-ca-certificates/:id",
    list_upstream_client_certs: "GET #{@t}/upstream-client-certificates",
    create_upstream_client_cert: "POST #{@t}/upstream-client-certificates",
    delete_upstream_client_cert: "DELETE #{@t}/upstream-client-certificates/:id",
    activate_upstream_client_cert: "PATCH #{@t}/upstream-client-certificates/:id/activate",
    deactivate_upstream_client_cert: "PATCH #{@t}/upstream-client-certificates/:id/deactivate",
    list_proxy_client_certs: "GET #{@t}/proxy-client-certificates",
    create_proxy_client_cert: "POST #{@t}/proxy-client-certificates",
    generate_proxy_client_cert: "POST #{@t}/proxy-client-certificates/generate",
    delete_proxy_client_cert: "DELETE #{@t}/proxy-client-certificates/:id",
    activate_proxy_client_cert: "PATCH #{@t}/proxy-client-certificates/:id/activate",
    deactivate_proxy_client_cert: "PATCH #{@t}/proxy-client-certificates/:id/deactivate",
    # Trusted roots
    list_trusted_roots: "GET /trusted-roots",
    set_trusted_root_status: "POST /trusted-roots/status",
    set_trusted_roots_options: "PATCH /trusted-roots/options",
    list_blocked_certificates: "GET /trusted-roots/blocked",
    block_certificate: "POST /trusted-roots/blocked",
    unblock_certificate: "DELETE /trusted-roots/blocked/:id",
    review_removed_roots: "POST /trusted-roots/review",
    check_trusted_roots_update: "POST /trusted-roots/check-update",
    apply_trusted_roots_update: "POST /trusted-roots/apply-update",
    get_tenant_trust: "GET #{@t}/trusted-roots",
    set_tenant_root_trusted: "POST #{@t}/trusted-roots/trust",
    set_tenant_trust_options: "PATCH #{@t}/trusted-roots/options",
    block_certificate_for_tenant: "POST #{@t}/trusted-roots/blocked",
    unblock_certificate_for_tenant: "DELETE #{@t}/trusted-roots/blocked/:id",
    # Reverse sites
    list_reverse_sites: "GET #{@t}/reverse-sites",
    get_reverse_site: "GET #{@t}/reverse-sites/:id",
    create_reverse_site: "POST #{@t}/reverse-sites",
    update_reverse_site: "PATCH #{@t}/reverse-sites/:id",
    delete_reverse_site: "DELETE #{@t}/reverse-sites/:id",
    list_server_certificates: "GET #{@t}/server-certificates",
    get_server_certificate: "GET #{@t}/server-certificates/:id",
    upload_server_certificate: "POST #{@t}/server-certificates",
    generate_server_certificate: "POST #{@t}/server-certificates/generate",
    delete_server_certificate: "DELETE #{@t}/server-certificates/:id",
    # Settings
    update_tenant_basic: "PATCH /tenants/:id/basic",
    update_tenant_masking: "PATCH /tenants/:id/masking",
    update_tenant_recording: "PATCH /tenants/:id/recording",
    update_tenant_protocol: "PATCH /tenants/:id/protocol",
    update_tenant_retention: "PATCH /tenants/:id/retention",
    update_tenant_rate_limits: "PATCH /tenants/:id/rate-limits",
    update_tenant_pool: "PATCH /tenants/:id/pool",
    update_tenant_storage: "PATCH /tenants/:id/storage",
    update_tenant_connection_quota: "PATCH /tenants/:id/connection-quota",
    update_tenant_reverse_proxy: "PATCH /tenants/:id/reverse-proxy",
    update_tenant_testing: "PATCH /tenants/:id/testing",
    update_tenant_monitor: "PATCH /tenants/:id/monitor",
    # Pipelines and their tests
    list_pipelines: "GET #{@t}/pipelines",
    get_pipeline: "GET #{@t}/pipelines/:id",
    create_pipeline: "POST #{@t}/pipelines",
    update_pipeline: "PATCH #{@t}/pipelines/:id",
    delete_pipeline: "DELETE #{@t}/pipelines/:id",
    create_pipeline_from_exchange: "POST #{@t}/pipelines/from-exchange",
    validate_pipeline: "POST #{@t}/pipelines/validate",
    preview_pipeline: "POST #{@t}/pipelines/preview",
    run_pipeline_step: "POST #{@t}/pipelines/run-step",
    forget_pipeline_step_output: "POST #{@t}/pipelines/forget-step-output",
    use_recorded_pipeline_call: "POST #{@t}/pipelines/use-recorded-call",
    describe_pipelines: "GET #{@t}/pipelines/describe",
    match_test_pipelines: "POST #{@t}/pipelines/match-test",
    list_pipeline_executions: "GET #{@t}/pipeline-executions",
    get_pipelines_compilation_status: "GET #{@t}/pipeline-compilation-status",
    list_pipeline_releases: "GET #{@t}/pipeline-releases",
    create_pipeline_release: "POST #{@t}/pipeline-releases",
    activate_pipeline_release: "POST #{@t}/pipeline-releases/:id/activate",
    promote_pipeline_release: "POST #{@t}/pipeline-releases/:id/promote",
    roll_back_pipeline_release: "POST #{@t}/pipeline-releases/:id/rollback",
    list_environments: "GET #{@t}/pipeline-releases/environments",
    discard_pipeline_release: "DELETE #{@t}/pipeline-releases/:id",
    export_pipeline_release: "GET #{@t}/pipeline-releases/:id/export",
    set_pipeline_release_control: "POST #{@t}/pipeline-releases/control",
    list_pipeline_tests: "GET #{@t}/pipeline-tests",
    get_pipeline_test: "GET #{@t}/pipeline-tests/:id",
    create_pipeline_test: "POST #{@t}/pipeline-tests/from-exchange",
    update_pipeline_test: "PATCH #{@t}/pipeline-tests/:id",
    delete_pipeline_test: "DELETE #{@t}/pipeline-tests/:id",
    pipeline_test_history: "GET #{@t}/pipeline-tests/:id/history",
    run_pipeline_tests: "POST #{@t}/pipeline-tests/run",
    run_pipeline_tests_on_draft: "POST #{@t}/pipeline-tests/run-draft",
    accept_pipeline_test_result: "POST #{@t}/pipeline-tests/:id/accept",
    pipeline_test_ignorable: "GET #{@t}/pipeline-tests/:id/ignorable",
    ignore_pipeline_test_field: "POST #{@t}/pipeline-tests/:id/ignore",
    pipeline_test_updates: "GET #{@t}/pipeline-tests/:id/updates",
    check_pipeline_test_staleness: "POST #{@t}/pipeline-tests/:id/check-staleness",
    update_pipeline_test_answer: "POST #{@t}/pipeline-tests/updates/:candidate_id/update-answer",
    ignore_pipeline_test_update_field: "POST #{@t}/pipeline-tests/updates/:candidate_id/ignore",
    dismiss_pipeline_test_update: "POST #{@t}/pipeline-tests/updates/:candidate_id/dismiss",
    list_pipeline_test_runs: "GET #{@t}/pipeline-test-runs",
    get_pipeline_test_run: "GET #{@t}/pipeline-test-runs/:id",
    list_pipeline_test_schedules: "GET #{@t}/pipeline-test-schedules",
    set_pipeline_test_schedule: "POST #{@t}/pipeline-test-schedules",
    update_pipeline_test_schedule: "PATCH #{@t}/pipeline-test-schedules/:id",
    delete_pipeline_test_schedule: "DELETE #{@t}/pipeline-test-schedules/:id",
    list_api_definitions: "GET #{@t}/api-definitions",
    delete_api_definition: "DELETE #{@t}/api-definitions/:id",
    # Tests and scenarios
    list_tests: "GET #{@t}/tests",
    get_test: "GET #{@t}/tests/:id",
    create_test: "POST #{@t}/tests",
    update_test: "PATCH #{@t}/tests/:id",
    delete_test: "DELETE #{@t}/tests/:id",
    list_test_executions: "GET #{@t}/test-executions",
    create_test_from_exchange: "POST #{@t}/tests/from-exchange",
    list_scenarios: "GET #{@t}/scenarios",
    get_scenario: "GET #{@t}/scenarios/:id",
    create_scenario: "POST #{@t}/scenarios",
    update_scenario: "PATCH #{@t}/scenarios/:id",
    delete_scenario: "DELETE #{@t}/scenarios/:id",
    list_scenario_executions: "GET #{@t}/scenario-executions",
    # Traffic
    search_websocket_sessions: "GET #{@t}/websocket-sessions",
    search_websocket_messages: "GET #{@t}/websocket-messages",
    search_certificate_errors: "GET #{@t}/certificate-errors",
    get_passthrough_stats: "GET #{@t}/passthrough-stats",
    search_inbound_connections: "GET #{@t}/inbound-connections",
    search_outbound_connections: "GET #{@t}/outbound-connections",
    list_notifications: "GET #{@t}/notifications",
    acknowledge_notification: "PATCH #{@t}/notifications/:id",
    # Records
    list_schemas: "GET #{@t}/schemas",
    list_specs: "GET #{@t}/specs",
    list_systems: "GET #{@t}/systems",
    list_people: "GET #{@t}/people",
    # Versions, export and import
    list_test_versions: "GET #{@t}/test-versions",
    list_pipeline_versions: "GET #{@t}/pipeline-versions",
    export_test: "GET #{@api}/tests/:id/export",
    export_pipeline: "GET #{@api}/pipelines/:id/export",
    # One route per kind; any of them stands for the seven.
    export_record: "GET #{@api}/specs/:id/export",
    export_settings: "GET #{@api}/settings/export",
    export_all: "GET #{@api}/export",
    import_validate: "POST #{@api}/import/validate",
    import_apply: "POST #{@api}/import/apply",
    # The operator's test runs
    list_test_runs: "GET /observatory/test-runs",
    get_test_run: "GET /observatory/test-runs/:id",
    get_test_run_failures: "GET /observatory/test-results",
    get_test_run_metrics: "GET /observatory/performance-metrics"
  }

  @live "A person and the assistant share a live session with a lease on it; a program writes the record itself."
  @protocol "The assistant's own protocol with the page it is open on."
  @guide "Text for an agent. The same guide is at /docs."
  @operator "The operator starts these from the Observatory; what a run found has its read routes."
  @package "A resource package opens its records on the API itself (its `api:` routes under /tenants/:tenant_id/resources), apart from what it opens to MCP."

  # A module's tools, or one tool, with the reason the API has none.
  @excluded_modules %{
    Mcp.AssistantTools => @protocol,
    Mcp.EditingTools => @live,
    Mcp.ReviewTools => @live,
    Mcp.UserGuideTools => @guide
  }

  @excluded_tools %{
    get_pipeline_guide: @guide,
    get_test_guide: @guide,
    list_my_tenants:
      "GET /tenants lists the tenants a key may read; this words them for an agent.",
    get_current_tenant: "An API path names its tenant.",
    switch_tenant: "An API path names its tenant.",
    run_scenario:
      "A program starts a scenario by its webhook, POST /api/webhooks/scenarios/:token.",
    query_resource_records: @package,
    get_resource_record: @package,
    create_resource_record: @package,
    update_resource_record: @package,
    delete_resource_record: @package,
    run_resource_calculation: @package,
    list_system_test_files: @operator,
    run_system_tests: @operator,
    list_conformance_suites: @operator,
    run_conformance_tests: @operator,
    run_download_test: @operator,
    list_load_test_options: @operator,
    run_load_test: @operator,
    list_observatory_targets: @operator,
    list_observatory_schedules: @operator
  }

  @doc "Tool => the route of another resource or controller that does the same."
  @spec covered() :: %{atom() => String.t()}
  def covered, do: @covered

  @doc "Tool => why the API does without it."
  @spec excluded() :: %{atom() => String.t()}
  def excluded do
    for %{name: name, module: module} <- SurfaceInventory.tools(),
        reason = @excluded_modules[module],
        into: @excluded_tools,
        do: {name, reason}
  end

  @doc "The routes there are, as `METHOD /path`: the JSON:API's as declared, a controller's from `/api`."
  @spec routes() :: MapSet.t(String.t())
  def routes do
    json_api =
      for domain <- SurfaceInventory.routed_domains(),
          resource <- Ash.Domain.Info.resources(domain),
          AshJsonApi.Resource in Spark.extensions(resource),
          route <- AshJsonApi.Resource.Info.routes(resource),
          do: "#{route.method |> to_string() |> String.upcase()} #{route.route}"

    controllers =
      for {verb, path, _module, _action} <- SurfaceInventory.controller_routes(),
          do: "#{verb} #{path}"

    MapSet.new(json_api ++ controllers)
  end

  @doc "The tools whose own action has a route."
  @spec routed() :: MapSet.t(atom())
  def routed do
    for %{name: name, module: module, action: action} <- SurfaceInventory.tools(),
        SurfaceInventory.routes(module, action) != [],
        into: MapSet.new(),
        do: name
  end

  @doc "The tools with no route of their own and no entry here."
  @spec gaps() :: [atom()]
  def gaps do
    routed = routed()
    listed = Map.merge(covered(), excluded())

    for %{name: name} <- SurfaceInventory.tools(),
        name not in routed,
        not is_map_key(listed, name),
        do: name
  end
end
