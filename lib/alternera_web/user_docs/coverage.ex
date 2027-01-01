defmodule AlterneraWeb.UserDocs.Coverage do
  @moduledoc """
  The registry of user-facing surfaces and the help topic each one carries.

  A surface is a routed LiveView page (`:page`), a `<:tab>` of a tab bar
  (`:tab`), a tenant settings group (`:settings_group`) or a panel no
  registry finds (`:section`, such as the pipeline editor's Tests
  panel). Every surface
  names the template that holds its `<.help_link topic={…} />` and the
  topic (an atom of `AlterneraWeb.UserDocs.Help`).
  `test/alternera_web/user_docs_coverage_test.exs` derives the
  expected set from the router, the `<:tab id="…">` literals and
  `Alternera.Accounts.Tenant.settings_field_groups/0`, and fails when
  this list is missing a surface or lists one that no longer exists — so a
  new page, tab or settings group cannot ship undocumented. Contract:
  `specs/039-user-guide-full/contracts/help-and-coverage.md`.

  `where` is informational (a route, a tab, a settings group). Placement
  convention: the link sits in the surface's heading (page `h1`, tab
  panel's first heading, settings card `h2`), beside a button, never
  inside one.

  `undocumented/0` is the other half of the registry: the surfaces the guide
  deliberately leaves out. A surface is in exactly one of the two lists, and
  the coverage test subtracts the blacklist before comparing — so "we chose
  not to document this" is a recorded decision with a reason, not a silent
  gap. Deleting a page without blacklisting its surfaces fails the test,
  which is the point.
  """

  alias AlterneraWeb.UserDocs.Help

  @web "lib/alternera_web/live/"
  @workbench "lib/alternera_web/workbench/"

  @type surface :: %{
          required(:id) => atom(),
          required(:kind) => :page | :tab | :settings_group | :section,
          required(:where) => String.t(),
          required(:topic) => atom(),
          required(:template) => Path.t(),
          optional(:module) => module(),
          optional(:tab_bar) => Path.t(),
          optional(:tab) => String.t(),
          optional(:group) => atom()
        }

  # Anonymous functions: the list below is built while the module compiles,
  # where a defp of this module is not callable yet.
  page = fn id, module, where, topic, template ->
    %{id: id, kind: :page, module: module, where: where, topic: topic, template: @web <> template}
  end

  tab = fn id, bar, tab, where, topic, template ->
    %{
      id: id,
      kind: :tab,
      tab_bar: @web <> bar,
      tab: tab,
      where: where,
      topic: topic,
      template: @web <> template
    }
  end

  group = fn id, group, where, topic, template ->
    %{
      id: id,
      kind: :settings_group,
      group: group,
      where: where,
      topic: topic,
      template: @web <> template
    }
  end

  # Derived from no registry (the test cannot find a new one on its own),
  # so listing it here is the whole contract: a topic and a help link in
  # the template.
  section = fn id, where, topic, template ->
    %{id: id, kind: :section, where: where, topic: topic, template: @web <> template}
  end

  # A section drawn by a Workbench item (`lib/alternera_web/workbench/`).
  workbench_section = fn id, where, topic, template ->
    %{id: id, kind: :section, where: where, topic: topic, template: @workbench <> template}
  end

  @monitor_bar "proxy_monitor_live.html.heex"
  @search_bar "search_live.html.heex"
  @pipelines_bar "pipelines_live/index.html.heex"
  @tests_bar "tests_live.html.heex"
  @simulation_bar "tests/simulation_frame.ex"
  @settings_bar "settings_live.html.heex"
  @admin_bar "admin_live.html.heex"
  @tenant_bar "tenant_show_live.html.heex"
  @observatory_bar "observatory_live.ex"

  @surfaces [
    # ── pages ──────────────────────────────────────────────────────────
    page.(
      :monitor,
      AlterneraWeb.ProxyMonitorLive,
      "/monitor",
      :monitor,
      "proxy_monitor_live.html.heex"
    ),
    page.(:search, AlterneraWeb.SearchLive, "/search", :search, "search_live.html.heex"),
    # ── search traffic types (the strip above the timeline) ────────────
    tab.(
      :search_http,
      @search_bar,
      "http",
      "/search?search_type=http",
      :search_http,
      @search_bar
    ),
    tab.(
      :search_websocket_sessions,
      @search_bar,
      "websocket_sessions",
      "/search?search_type=websocket_sessions",
      :search_websocket_sessions,
      @search_bar
    ),
    tab.(
      :search_websocket_messages,
      @search_bar,
      "websocket_messages",
      "/search?search_type=websocket_messages",
      :search_websocket_messages,
      @search_bar
    ),
    tab.(
      :search_inbound_connections,
      @search_bar,
      "inbound_connections",
      "/search?search_type=inbound_connections",
      :search_inbound_connections,
      @search_bar
    ),
    tab.(
      :search_outbound_connections,
      @search_bar,
      "outbound_connections",
      "/search?search_type=outbound_connections",
      :search_outbound_connections,
      @search_bar
    ),
    tab.(
      :search_ssl_errors,
      @search_bar,
      "ssl_errors",
      "/search?search_type=ssl_errors",
      :search_ssl_errors,
      @search_bar
    ),
    tab.(
      :search_pipeline_executions,
      @search_bar,
      "pipeline_executions",
      "/search?search_type=pipeline_executions",
      :search_pipeline_executions,
      @search_bar
    ),
    page.(
      :settings,
      AlterneraWeb.SettingsLive,
      "/settings",
      :settings_page,
      "settings_live.html.heex"
    ),
    page.(:admin, AlterneraWeb.AdminLive, "/admin", :admin, "admin_live.html.heex"),
    page.(
      :database_outage,
      AlterneraWeb.DatabaseOutageLive,
      "/database-outage",
      :database_outage,
      "database_outage_live.ex"
    ),
    page.(
      :resources,
      AlterneraWeb.ResourcesLive,
      "/resources, /resources/:resource and /resources/:package/pages/:page",
      :resources,
      "resources_live.html.heex"
    ),
    page.(:systems, AlterneraWeb.SystemsLive, "/systems", :systems, "systems_live.html.heex"),
    page.(
      :system_page,
      AlterneraWeb.SystemsLive.Show,
      "/systems/:id",
      :system_page,
      "systems_live/show.html.heex"
    ),
    tab.(
      :system_about,
      "systems_live/show.html.heex",
      "about",
      "/systems/:id?tab=about",
      :system_page,
      "systems_live/show.html.heex"
    ),
    tab.(
      :system_connected,
      "systems_live/show.html.heex",
      "connected",
      "/systems/:id?tab=connected",
      :system_page,
      "systems_live/show.html.heex"
    ),
    tab.(
      :system_people,
      "systems_live/show.html.heex",
      "people",
      "/systems/:id?tab=people",
      :system_page,
      "systems_live/show.html.heex"
    ),
    tab.(
      :system_connections,
      "systems_live/show.html.heex",
      "connections",
      "/systems/:id?tab=connections",
      :system_page,
      "systems_live/show.html.heex"
    ),
    tab.(
      :system_traffic,
      "systems_live/show.html.heex",
      "traffic",
      "/systems/:id?tab=traffic",
      :system_page,
      "systems_live/show.html.heex"
    ),
    page.(:people, AlterneraWeb.PeopleLive, "/people", :people, "people_live.html.heex"),
    page.(
      :quantum_readiness,
      AlterneraWeb.QuantumReadinessLive,
      "/quantum-readiness",
      :quantum_readiness,
      "quantum_readiness_live.html.heex"
    ),
    page.(:home, AlterneraWeb.HomeLive, "/home", :home, "home_live.html.heex"),
    page.(
      :person_page,
      AlterneraWeb.PeopleLive.Show,
      "/people/:id",
      :person_page,
      "people_live/show.html.heex"
    ),
    tab.(
      :person_about,
      "people_live/show.html.heex",
      "about",
      "/people/:id?tab=about",
      :person_page,
      "people_live/show.html.heex"
    ),
    tab.(
      :person_roles,
      "people_live/show.html.heex",
      "roles",
      "/people/:id?tab=roles",
      :person_page,
      "people_live/show.html.heex"
    ),
    tab.(
      :person_access,
      "people_live/show.html.heex",
      "access",
      "/people/:id?tab=access",
      :person_page,
      "people_live/show.html.heex"
    ),
    tab.(
      :system_requests,
      "systems_live/show.html.heex",
      "requests",
      "/systems/:id?tab=requests",
      :system_page,
      "systems_live/show.html.heex"
    ),
    tab.(
      :system_conversation,
      "systems_live/show.html.heex",
      "conversation",
      "/systems/:id?tab=conversation",
      :system_page,
      "systems_live/show.html.heex"
    ),
    tab.(
      :system_tasks,
      "systems_live/show.html.heex",
      "tasks",
      "/systems/:id?tab=tasks",
      :entity_tasks,
      "systems_live/show.html.heex"
    ),
    tab.(
      :system_documents,
      "systems_live/show.html.heex",
      "documents",
      "/systems/:id?tab=documents",
      :system_page,
      "systems_live/show.html.heex"
    ),
    tab.(
      :person_requests,
      "people_live/show.html.heex",
      "requests",
      "/people/:id?tab=requests",
      :person_page,
      "people_live/show.html.heex"
    ),
    tab.(
      :person_conversation,
      "people_live/show.html.heex",
      "conversation",
      "/people/:id?tab=conversation",
      :person_page,
      "people_live/show.html.heex"
    ),
    tab.(
      :person_tasks,
      "people_live/show.html.heex",
      "tasks",
      "/people/:id?tab=tasks",
      :entity_tasks,
      "people_live/show.html.heex"
    ),
    tab.(
      :person_documents,
      "people_live/show.html.heex",
      "documents",
      "/people/:id?tab=documents",
      :person_page,
      "people_live/show.html.heex"
    ),
    page.(:document, AlterneraWeb.DocumentLive, "/documents/:id", :documents, "document_live.ex"),
    page.(:alerts, AlterneraWeb.AlertsLive, "/alerts", :alerts, "alerts_live.ex"),
    page.(
      :alert_rules,
      AlterneraWeb.AlertRulesLive,
      "/alerts/rules",
      :alert_rules,
      "alert_rules_live.ex"
    ),
    page.(
      :alert_page,
      AlterneraWeb.AlertsLive.Show,
      "/alerts/:id",
      :alert_page,
      "alerts_live/show.html.heex"
    ),
    tab.(
      :alert_happening,
      "alerts_live/show.html.heex",
      "happening",
      "/alerts/:id?tab=happening",
      :alert_page,
      "alerts_live/show.html.heex"
    ),
    tab.(
      :alert_todo,
      "alerts_live/show.html.heex",
      "todo",
      "/alerts/:id?tab=todo",
      :alert_page,
      "alerts_live/show.html.heex"
    ),
    tab.(
      :alert_told,
      "alerts_live/show.html.heex",
      "told",
      "/alerts/:id?tab=told",
      :alert_page,
      "alerts_live/show.html.heex"
    ),
    tab.(
      :alert_before,
      "alerts_live/show.html.heex",
      "before",
      "/alerts/:id?tab=before",
      :alert_page,
      "alerts_live/show.html.heex"
    ),
    page.(
      :solved_before,
      AlterneraWeb.SolvedBeforeLive,
      "/alerts/kb",
      :solved_before,
      "solved_before_live.ex"
    ),
    page.(
      :solved_before_entry,
      AlterneraWeb.SolvedBeforeLive.Entry,
      "/alerts/kb/:id",
      :solved_before_entry,
      "solved_before_live/entry.html.heex"
    ),
    tab.(
      :solved_before_text,
      "solved_before_live/entry.html.heex",
      "entry",
      "/alerts/kb/:id?tab=entry",
      :solved_before_entry,
      "solved_before_live/entry.html.heex"
    ),
    tab.(
      :solved_before_used,
      "solved_before_live/entry.html.heex",
      "used",
      "/alerts/kb/:id?tab=used",
      :solved_before_entry,
      "solved_before_live/entry.html.heex"
    ),
    tab.(
      :solved_before_changed,
      "solved_before_live/entry.html.heex",
      "changed",
      "/alerts/kb/:id?tab=changed",
      :solved_before_entry,
      "solved_before_live/entry.html.heex"
    ),
    tab.(
      :system_alerts,
      "systems_live/show.html.heex",
      "alerts",
      "/systems/:id?tab=alerts",
      :system_alerts,
      # Drawn by the shared alerts view, whose summary carries the link.
      "../alerts_here.ex"
    ),
    page.(
      :migrations,
      AlterneraWeb.MigrationsLive,
      "/migrations",
      :migrations,
      "migrations_live.ex"
    ),
    page.(
      :migration_page,
      AlterneraWeb.MigrationsLive.Show,
      "/migrations/:id",
      :migration_page,
      "migrations_live/show.ex"
    ),
    tab.(
      :spec_migrations,
      "specs_live/show.html.heex",
      "migrations",
      "/specs/:id",
      :migrations,
      "migrations_live/section.ex"
    ),
    tab.(
      :request_migrations,
      "request_live/show.html.heex",
      "migrations",
      "/requests/:id",
      :migrations,
      "migrations_live/section.ex"
    ),
    tab.(
      :migration_open,
      "migrations_live/show.ex",
      "open",
      "/migrations/:id",
      :migration_page,
      "migrations_live/show.ex"
    ),
    tab.(
      :migration_accepted,
      "migrations_live/show.ex",
      "accepted",
      "/migrations/:id",
      :migration_page,
      "migrations_live/show.ex"
    ),
    tab.(
      :migration_ignored,
      "migrations_live/show.ex",
      "ignored",
      "/migrations/:id",
      :migration_page,
      "migrations_live/show.ex"
    ),
    tab.(
      :migration_fixed,
      "migrations_live/show.ex",
      "fixed",
      "/migrations/:id",
      :migration_page,
      "migrations_live/show.ex"
    ),
    page.(:specs, AlterneraWeb.SpecsLive, "/specs", :specs, "specs_live.ex"),
    page.(
      :spec_page,
      AlterneraWeb.SpecsLive.Show,
      "/specs/:id",
      :spec_page,
      "specs_live/show.html.heex"
    ),
    # The four sections of a spec's side menu; Landscape is the landing one.
    tab.(
      :spec_landscape,
      "specs_live/show.html.heex",
      "landscape",
      "/specs/:id",
      :spec_landscape,
      "specs_live/show.html.heex"
    ),
    tab.(
      :spec_features,
      "specs_live/show.html.heex",
      "features",
      "/specs/:id?section=features",
      :spec_page,
      "specs_live/show.html.heex"
    ),
    tab.(
      :spec_requests,
      "specs_live/show.html.heex",
      "requests",
      "/specs/:id?section=requests",
      :spec_requests,
      "specs_live/show.html.heex"
    ),
    tab.(
      :spec_history,
      "specs_live/show.html.heex",
      "history",
      "/specs/:id?section=history",
      :spec_history,
      "specs_live/show.html.heex"
    ),
    # The section's one tab bar, drawn on /specs and on /work.
    tab.(:specs_specs, "specs_live/components.ex", "specs", "/specs", :specs, "specs_live.ex"),
    page.(:work, AlterneraWeb.WorkLive, "/work", :requests, "work_live.ex"),
    tab.(
      :work_requests,
      "specs_live/components.ex",
      "requests",
      "/work",
      :requests,
      "work_live.ex"
    ),
    tab.(
      :work_tasks,
      "specs_live/components.ex",
      "tasks",
      "/work?list=tasks",
      :tasks,
      "work_live.ex"
    ),
    page.(
      :request_new,
      AlterneraWeb.RequestLive.New,
      "/requests/new",
      :requests,
      "request_live/new.ex"
    ),
    page.(
      :request_page,
      AlterneraWeb.RequestLive.Show,
      "/requests/:id",
      :request_page,
      "request_live/show.html.heex"
    ),
    tab.(
      :request_check,
      "request_live/show.html.heex",
      "check",
      "/requests/:id?tab=check",
      :building,
      "request_live/show.html.heex"
    ),
    tab.(
      :request_plan,
      "request_live/show.html.heex",
      "plan",
      "/requests/:id?tab=plan",
      :request_plan,
      "request_live/show.html.heex"
    ),
    tab.(
      :request_drafts,
      "request_live/show.html.heex",
      "draft",
      "/requests/:id?tab=draft",
      :request_drafts,
      "request_live/drafts.ex"
    ),
    tab.(
      :request_work,
      "request_live/show.html.heex",
      "work",
      "/requests/:id?tab=work",
      :request_work,
      "request_live/show.html.heex"
    ),
    tab.(
      :request_features,
      "request_live/show.html.heex",
      "features",
      "/requests/:id?tab=features",
      :request_features,
      "request_live/features.ex"
    ),
    tab.(
      :request_the_request,
      "request_live/show.html.heex",
      "request",
      "/requests/:id?tab=request",
      :request_page,
      "request_live/show.html.heex"
    ),
    tab.(
      :request_systems,
      "request_live/show.html.heex",
      "systems",
      "/requests/:id?tab=systems",
      :request_page,
      "request_live/show.html.heex"
    ),
    tab.(
      :request_technical,
      "request_live/show.html.heex",
      "technical",
      "/requests/:id?tab=technical",
      :request_page,
      "request_live/show.html.heex"
    ),
    tab.(
      :request_conversation,
      "request_live/show.html.heex",
      "conversation",
      "/requests/:id?tab=conversation",
      :request_page,
      "request_live/show.html.heex"
    ),
    tab.(
      :request_documents,
      "request_live/show.html.heex",
      "documents",
      "/requests/:id?tab=documents",
      :request_page,
      "request_live/show.html.heex"
    ),
    tab.(
      :request_result,
      "request_live/show.html.heex",
      "result",
      "/requests/:id?tab=result",
      :request_page,
      "request_live/show.html.heex"
    ),
    tab.(
      :request_pipelines,
      "request_live/show.html.heex",
      "pipelines",
      "/requests/:id?tab=pipelines",
      :request_page,
      "request_live/show.html.heex"
    ),
    tab.(
      :request_changes,
      "request_live/show.html.heex",
      "changes",
      "/requests/:id?tab=changes",
      :request_changes,
      "request_live/changes.ex"
    ),
    tab.(
      :request_brief,
      "request_live/show.html.heex",
      "brief",
      "/requests/:id?tab=brief",
      :request_page,
      "request_live/show.html.heex"
    ),
    page.(
      :request_types,
      AlterneraWeb.RequestLive.Types,
      "/requests/types",
      :request_types,
      "request_live/types.ex"
    ),
    page.(
      :tenant,
      AlterneraWeb.TenantShowLive,
      "/tenants/:id",
      :tenant,
      "tenant_show_live.html.heex"
    ),
    page.(
      :admin_user,
      AlterneraWeb.UserShowLive,
      "/users/:id",
      :admin_user,
      "user_show_live.html.heex"
    ),
    page.(
      :pipelines,
      AlterneraWeb.PipelinesLive.Index,
      "/pipelines",
      :pipelines,
      "pipelines_live/index.html.heex"
    ),
    section.(
      :parallel_layout,
      "/pipelines/:id/flow (the Parallel and Text layouts)",
      :parallel_layout,
      "pipelines_live/editor/heading.ex"
    ),
    page.(
      :api_docs_page,
      AlterneraWeb.PipelinesLive.ApiDocsLive,
      "/pipelines/apis/:id/docs",
      :api_docs_page,
      "pipelines_live/api_docs_live.ex"
    ),
    page.(
      :item_page,
      AlterneraWeb.ItemLive,
      "/exchanges/:id",
      :item_page,
      "item_live.ex"
    ),
    page.(
      :pipeline_flow,
      AlterneraWeb.PipelinesLive.Flow,
      "/pipelines/:id/flow",
      :pipeline_flow,
      "pipelines_live/flow.ex"
    ),
    page.(
      :import_export,
      AlterneraWeb.ImportLive,
      "/import",
      :import_export,
      "import_live.ex"
    ),
    page.(
      :export,
      AlterneraWeb.ExportLive,
      "/export",
      :import_export,
      "export_live.ex"
    ),
    page.(:tests, AlterneraWeb.TestsLive, "/tests", :tests, "tests_live.html.heex"),
    page.(
      :test_editor,
      AlterneraWeb.ItemLive,
      "/tests/:id/edit",
      :test_editor,
      "tests_live/editor.html.heex"
    ),

    # ── monitor tabs ───────────────────────────────────────────────────
    tab.(
      :monitor_http,
      @monitor_bar,
      "http",
      "/monitor?tab=http",
      :exchange_filters,
      "proxy_monitor/http_tab.html.heex"
    ),
    tab.(
      :monitor_websocket,
      @monitor_bar,
      "websocket",
      "/monitor?tab=websocket",
      :monitor_websocket,
      "proxy_monitor/web_socket_tab.html.heex"
    ),
    tab.(
      :monitor_websocket_messages,
      @monitor_bar,
      "websocket_messages",
      "/monitor?tab=websocket_messages",
      :monitor_websocket_messages,
      "proxy_monitor/web_socket_messages_tab.html.heex"
    ),
    tab.(
      :monitor_connections,
      @monitor_bar,
      "connections",
      "/monitor?tab=connections",
      :monitor_connections,
      "proxy_monitor/connections_tab.html.heex"
    ),
    tab.(
      :monitor_passthrough,
      @monitor_bar,
      "passthrough",
      "/monitor?tab=passthrough",
      :monitor_passthrough,
      "proxy_monitor/passthrough_tab.html.heex"
    ),
    tab.(
      :monitor_ssl_errors,
      @monitor_bar,
      "ssl_errors",
      "/monitor?tab=ssl_errors",
      :monitor_ssl_errors,
      "proxy_monitor/ssl_errors_tab.html.heex"
    ),
    tab.(
      :monitor_metrics,
      @monitor_bar,
      "metrics",
      "/monitor?tab=metrics",
      :monitor_metrics,
      "proxy_monitor/metrics_tab_content.html.heex"
    ),

    # ── pipelines tabs ──────────────────────────────────────────────────
    tab.(
      :pipelines_list,
      @pipelines_bar,
      "pipelines",
      "/pipelines?tab=pipelines",
      :pipelines_list,
      "pipelines_live/index.html.heex"
    ),
    tab.(
      :pipelines_executions,
      @pipelines_bar,
      "executions",
      "/pipelines?tab=executions",
      :pipelines_executions,
      "pipelines_live/executions_tab.html.heex"
    ),
    tab.(
      :stores,
      @pipelines_bar,
      "stores",
      "/pipelines?pipelines_tab=stores",
      :stores,
      "pipelines_live/stores_tab.html.heex"
    ),
    tab.(
      :pipeline_triggers,
      @pipelines_bar,
      "triggers",
      "/pipelines?pipelines_tab=triggers",
      :pipeline_triggers,
      "pipelines_live/triggers_tab.ex"
    ),
    tab.(
      :pipeline_apis,
      @pipelines_bar,
      "apis",
      "/pipelines?pipelines_tab=apis",
      :pipeline_apis,
      "pipelines_live/api_definitions_tab.ex"
    ),
    tab.(
      :pipeline_releases,
      @pipelines_bar,
      "releases",
      "/pipelines?pipelines_tab=releases",
      :pipeline_releases,
      "pipelines_live/releases_tab.ex"
    ),

    # ── tests tabs ─────────────────────────────────────────────────────
    tab.(
      :tests_mocks_spies,
      @tests_bar,
      "mocks_spies",
      "/tests?tab=mocks_spies",
      :mocks_spies,
      "tests/tests_list_tab.html.heex"
    ),
    tab.(
      :tests_executions,
      @tests_bar,
      "executions",
      "/tests?tab=executions",
      :tests_executions,
      "tests/executions_tab.html.heex"
    ),
    tab.(
      :tests_saved_requests,
      @tests_bar,
      "saved_requests",
      "/tests?tab=saved_requests",
      :tests_saved_requests,
      "tests/saved_requests_tab.ex"
    ),
    tab.(
      :tests_simulations,
      @tests_bar,
      "simulations",
      "/tests?tests_tab=simulations",
      :tests_simulations,
      "tests/simulations_tab.ex"
    ),
    page.(
      :simulation,
      AlterneraWeb.SimulationLive,
      "/tests/simulations/:id",
      :simulation,
      "simulation_live.ex"
    ),
    tab.(
      :simulation_setup,
      @simulation_bar,
      "setup",
      "/tests/simulations/:id",
      :simulation,
      "simulation_live.ex"
    ),
    tab.(
      :simulation_runs,
      @simulation_bar,
      "runs",
      "/tests/simulations/:id?simulation_tab=runs",
      :simulation,
      "simulation_live.ex"
    ),
    # The two tabs of the page's Add saved request dialog.
    tab.(
      :simulation_requests_saved,
      "simulation_live/components.ex",
      "saved",
      "/tests/simulations/:id",
      :simulation,
      "simulation_live.ex"
    ),
    tab.(
      :simulation_requests_recorded,
      "simulation_live/components.ex",
      "recorded",
      "/tests/simulations/:id",
      :simulation,
      "simulation_live.ex"
    ),
    page.(
      :simulation_run,
      AlterneraWeb.SimulationRunLive,
      "/tests/simulations/:id/runs/:run_id",
      :simulation_run,
      "simulation_run_live.ex"
    ),

    # ── personal settings pages (the Settings page's side navigation) ──
    tab.(
      :settings_preferences,
      @settings_bar,
      "preferences",
      "/settings?settings_tab=preferences",
      :settings_preferences,
      "settings/user_tab.html.heex"
    ),
    tab.(
      :settings_assistant_personal,
      @settings_bar,
      "assistant",
      "/settings?settings_tab=assistant",
      :settings_assistant_personal,
      "settings/user_tab.html.heex"
    ),
    tab.(
      :settings_email,
      @settings_bar,
      "email",
      "/settings?settings_tab=email",
      :settings_email,
      "settings/security_tab.html.heex"
    ),
    tab.(
      :settings_password,
      @settings_bar,
      "password",
      "/settings?settings_tab=password",
      :settings_password,
      "settings/security_tab.html.heex"
    ),
    tab.(
      :settings_api,
      @settings_bar,
      "api",
      "/settings?settings_tab=api",
      :settings_api,
      "tenant_show/user_api_tab.html.heex"
    ),
    tab.(
      :settings_certificates,
      @settings_bar,
      "certificates",
      "/settings?settings_tab=certificates",
      :settings_certificates,
      "settings/certificates_tab.html.heex"
    ),

    # ── admin pages (the Admin page's side navigation) ─────────────────
    tab.(
      :admin_tenants,
      @admin_bar,
      "tenants",
      "/admin?admin_tab=tenants",
      :admin_tenants,
      "admin/tenants_tab.html.heex"
    ),
    tab.(
      :admin_users,
      @admin_bar,
      "users",
      "/admin?admin_tab=users",
      :admin_users,
      "admin/users_tab.html.heex"
    ),
    tab.(
      :admin_trusted_roots,
      @admin_bar,
      "trusted_roots",
      "/admin?admin_tab=trusted_roots",
      :admin_trusted_roots,
      "admin/trusted_roots_tab.html.heex"
    ),
    tab.(
      :admin_allowed_addresses,
      @admin_bar,
      "allowed_addresses",
      "/admin?admin_tab=allowed_addresses",
      :admin_system_ssrf_allowlist,
      "admin/allowed_addresses_page.html.heex"
    ),
    tab.(
      :admin_email,
      @admin_bar,
      "email",
      "/admin?admin_tab=email",
      :admin_email,
      "admin/email_page.html.heex"
    ),
    tab.(
      :admin_assistant,
      @admin_bar,
      "assistant",
      "/admin?admin_tab=assistant",
      :admin_system_assistant,
      "admin/assistant_card.html.heex"
    ),
    tab.(
      :admin_offline_mode,
      @admin_bar,
      "offline_mode",
      "/admin?admin_tab=offline_mode",
      :admin_offline_mode,
      "admin/offline_mode_page.html.heex"
    ),
    tab.(
      :admin_plugins,
      @admin_bar,
      "plugins",
      "/admin?admin_tab=plugins",
      :admin_plugins,
      "admin/plugins_tab.ex"
    ),
    tab.(
      :admin_resource_packages,
      @admin_bar,
      "resource_packages",
      "/admin?admin_tab=resource_packages",
      :admin_resource_packages,
      "admin/resource_packages_tab.ex"
    ),
    tab.(
      :admin_notifications,
      @admin_bar,
      "notifications",
      "/admin?admin_tab=notifications",
      :admin_notifications,
      "admin/notifications_tab.html.heex"
    ),
    tab.(
      :admin_license,
      @admin_bar,
      "license",
      "/admin?admin_tab=license",
      :admin_license,
      "admin_live.html.heex"
    ),

    # ── tenant tabs ────────────────────────────────────────────────────
    tab.(
      :tenant_overview,
      @tenant_bar,
      "overview",
      "/tenants/:id?tenants_tab=overview",
      :settings_basic,
      "tenant_show/settings_tab.html.heex"
    ),
    tab.(
      :tenant_settings,
      @tenant_bar,
      "settings",
      "/tenants/:id?tenants_tab=settings",
      :settings_protocol,
      "tenant_show/settings_tab.html.heex"
    ),
    tab.(
      :tenant_privacy,
      @tenant_bar,
      "privacy",
      "/tenants/:id?tenants_tab=privacy",
      :masking,
      "tenant_show/settings_tab.html.heex"
    ),
    tab.(
      :tenant_rate_limits,
      @tenant_bar,
      "rate_limits",
      "/tenants/:id?tenants_tab=rate_limits",
      :settings_rate_limits,
      "tenant_show/settings_tab.html.heex"
    ),
    tab.(
      :tenant_automock,
      @tenant_bar,
      "automock",
      "/tenants/:id?tenants_tab=automock",
      :settings_testing,
      "tenant_show/settings_tab.html.heex"
    ),
    tab.(
      :tenant_performance,
      @tenant_bar,
      "performance",
      "/tenants/:id?tenants_tab=performance",
      :settings_pool,
      "tenant_show/settings_tab.html.heex"
    ),
    tab.(
      :tenant_display,
      @tenant_bar,
      "display",
      "/tenants/:id?tenants_tab=display",
      :settings_monitor,
      "tenant_show/settings_tab.html.heex"
    ),
    tab.(
      :tenant_tokens,
      @tenant_bar,
      "tokens",
      "/tenants/:id?tenants_tab=tokens",
      :tokens,
      "tenant_show/trusted_issuers_tab.html.heex"
    ),
    tab.(
      :tenant_usage_plans,
      @tenant_bar,
      "usage_plans",
      "/tenants/:id?tenants_tab=usage_plans",
      :usage_plans,
      "tenant_show/usage_plans_tab.html.heex"
    ),
    tab.(
      :tenant_simulator,
      @tenant_bar,
      "simulator",
      "/tenants/:id?tenants_tab=simulator",
      :simulator_hosts,
      "tenant_show/simulator_tab.ex"
    ),
    tab.(
      :tenant_api,
      @tenant_bar,
      "api",
      "/tenants/:id?tenants_tab=api",
      :tenant_api,
      "tenant_show/api_tab.html.heex"
    ),
    tab.(
      :tenant_members,
      @tenant_bar,
      "members",
      "/tenants/:id?tenants_tab=members",
      :tenant_members,
      "tenant_show/members_tab.html.heex"
    ),
    tab.(
      :tenant_clients,
      @tenant_bar,
      "clients",
      "/tenants/:id?tenants_tab=clients",
      :clients,
      "tenant_show/clients_tab.html.heex"
    ),
    tab.(
      :tenant_certificates,
      @tenant_bar,
      "certificates",
      "/tenants/:id?tenants_tab=certificates",
      :tenant_certificates,
      "tenant_show/certificates_tab.html.heex"
    ),
    tab.(
      :tenant_ssl_verification,
      @tenant_bar,
      "ssl_verification",
      "/tenants/:id?tenants_tab=ssl_verification",
      :ssl_verification,
      "tenant_show/ssl_verification_tab.html.heex"
    ),
    tab.(
      :tenant_key_exchange,
      @tenant_bar,
      "key_exchange",
      "/tenants/:id?tenants_tab=key_exchange",
      :key_exchange,
      "tenant_show/key_exchange_tab.html.heex"
    ),
    tab.(
      :tenant_client_certificates,
      @tenant_bar,
      "client_certificates",
      "/tenants/:id?tenants_tab=client_certificates",
      :upstream_client_certificates,
      "tenant_show/client_certificates_tab.html.heex"
    ),
    tab.(
      :tenant_reverse_sites,
      @tenant_bar,
      "reverse_sites",
      "/tenants/:id?tenants_tab=reverse_sites",
      :reverse_sites,
      "tenant_show/reverse_sites_tab.html.heex"
    ),
    tab.(
      :tenant_features,
      @tenant_bar,
      "features",
      "/tenants/:id?tenants_tab=features",
      :features,
      "tenant_show/features_tab.html.heex"
    ),
    tab.(
      :tenant_environments,
      @tenant_bar,
      "environments",
      "/tenants/:id?tenants_tab=environments",
      :environments,
      "tenant_show/environments_tab.html.heex"
    ),
    tab.(
      :tenant_git_repository,
      @tenant_bar,
      "git_repository",
      "/tenants/:id?tenants_tab=git_repository",
      :git_repository,
      "tenant_show/git_connection_section.html.heex"
    ),
    tab.(
      :tenant_variables,
      @tenant_bar,
      "variables",
      "/tenants/:id?tenants_tab=variables",
      :variables,
      "tenant_show/variables_tab.html.heex"
    ),
    tab.(
      :tenant_authorization,
      @tenant_bar,
      "authorization",
      "/tenants/:id?tenants_tab=authorization",
      :auth_profiles,
      "tenant_show/authorization_tab.html.heex"
    ),
    # The Assistant group. Settings is the tenant's Assistant card, whose
    # fields belong to `Assistant.TenantSettings`, not a Tenant settings
    # group.
    tab.(
      :tenant_assistant_settings,
      @tenant_bar,
      "assistant",
      "/tenants/:id?tenants_tab=assistant",
      :settings_assistant,
      "tenant_show/assistant_section.html.heex"
    ),
    tab.(
      :tenant_assistant_conventions,
      @tenant_bar,
      "assistant_conventions",
      "/tenants/:id?tenants_tab=assistant_conventions",
      :conventions,
      "tenant_show/conventions_section.html.heex"
    ),
    tab.(
      :tenant_assistant_context,
      @tenant_bar,
      "assistant_context",
      "/tenants/:id?tenants_tab=assistant_context",
      :assistant_context,
      "tenant_show/context_section.html.heex"
    ),
    tab.(
      :tenant_assistant_recipes,
      @tenant_bar,
      "assistant_recipes",
      "/tenants/:id?tenants_tab=assistant_recipes",
      :assistant_recipes,
      "tenant_show/recipes_section.html.heex"
    ),
    tab.(
      :tenant_notifications,
      @tenant_bar,
      "notifications",
      "/tenants/:id?tenants_tab=notifications",
      :tenant_notifications,
      "tenant_show/notifications_tab.ex"
    ),
    tab.(
      :tenant_plugins,
      @tenant_bar,
      "plugins",
      "/tenants/:id?tenants_tab=plugins",
      :tenant_plugins,
      "admin/plugins_tab.ex"
    ),
    tab.(
      :tenant_storage,
      @tenant_bar,
      "storage",
      "/tenants/:id?tenants_tab=storage",
      :storage,
      "tenant_show/storage_tab.html.heex"
    ),
    tab.(
      :tenant_history,
      @tenant_bar,
      "history",
      "/tenants/:id?tenants_tab=history",
      :version_history,
      "tenant_show_live.html.heex"
    ),

    # ── tenant settings groups (Tenant.settings_field_groups/0) ────────
    # The settings pages' cards do not map one-to-one onto the groups: the
    # Settings page's cards edit protocol and recording fields, the redaction
    # fields belong to the masking group, retention is edited on the
    # Storage page, the reverse-proxy switch on the Sites page, and
    # `max_concurrent_connections` (connection_quota) is API-only — its
    # link sits on the closest card.
    group.(
      :group_basic,
      :basic,
      "tenant.settings.basic",
      :settings_basic,
      "tenant_show/settings_tab.html.heex"
    ),
    group.(
      :group_masking,
      :masking,
      "tenant.settings.masking",
      :masking,
      "tenant_show/settings_tab.html.heex"
    ),
    group.(
      :group_redaction,
      :masking,
      "tenant.settings.masking (redaction card)",
      :redaction,
      "tenant_show/settings_tab.html.heex"
    ),
    group.(
      :group_recording,
      :recording,
      "tenant.settings.recording",
      :settings_recording,
      "tenant_show/settings_tab.html.heex"
    ),
    group.(
      :group_protocol,
      :protocol,
      "tenant.settings.protocol",
      :settings_protocol,
      "tenant_show/settings_tab.html.heex"
    ),
    group.(
      :group_retention,
      :retention,
      "tenant.settings.retention (Storage page)",
      :settings_retention,
      "tenant_show/storage_tab.html.heex"
    ),
    group.(
      :group_rate_limits,
      :rate_limits,
      "tenant.settings.rate_limits",
      :settings_rate_limits,
      "tenant_show/settings_tab.html.heex"
    ),
    group.(
      :group_pool,
      :pool,
      "tenant.settings.pool",
      :settings_pool,
      "tenant_show/settings_tab.html.heex"
    ),
    group.(
      :group_storage,
      :storage,
      "tenant.settings.storage",
      :settings_storage,
      "tenant_show/settings_tab.html.heex"
    ),
    group.(
      :group_monitor,
      :monitor,
      "tenant.settings.monitor",
      :settings_monitor,
      "tenant_show/settings_tab.html.heex"
    ),
    group.(
      :group_store,
      :store,
      "tenant.settings.store",
      :settings_store,
      "tenant_show/settings_tab.html.heex"
    ),
    group.(
      :group_triggers,
      :triggers,
      "tenant.settings.triggers",
      :settings_triggers,
      "tenant_show/settings_tab.html.heex"
    ),
    group.(
      :group_async,
      :async,
      "tenant.settings.async",
      :settings_async,
      "tenant_show/settings_tab.html.heex"
    ),
    group.(
      :group_connection_quota,
      :connection_quota,
      "tenant.settings.connection_quota (API only)",
      :settings_connection_quota,
      "tenant_show/settings_tab.html.heex"
    ),
    group.(
      :group_testing,
      :testing,
      "tenant.settings.testing",
      :settings_testing,
      "tenant_show/settings_tab.html.heex"
    ),
    group.(
      :group_tree_views,
      :tree_views,
      "tenant.settings.tree_views",
      :settings_tree_views,
      "tenant_show/settings_tab.html.heex"
    ),
    group.(
      :group_reverse_proxy,
      :reverse_proxy,
      "tenant.settings.reverse_proxy (Sites page)",
      :settings_reverse_proxy,
      "tenant_show/reverse_sites_tab.html.heex"
    ),

    # ── the flow's History, a step picked: the revision and the step ────
    tab.(
      :tab_pipeline_flow_history_revision,
      "pipelines_live/flow_components.ex",
      "revision",
      "/pipelines/:id/flow (History, a step picked: the revision)",
      :pipeline_flow,
      "pipelines_live/flow_history_panel.ex"
    ),
    tab.(
      :tab_pipeline_flow_history_selection,
      "pipelines_live/flow_components.ex",
      "selection",
      "/pipelines/:id/flow (History, a step picked: its details)",
      :pipeline_flow_step,
      "pipelines_live/flow_components.ex"
    ),

    # ── the flow's Configuration, a step picked: the pipeline ──────────
    # Its `selection` tab is the same id as History's, listed above.
    tab.(
      :tab_pipeline_flow_pipeline,
      "pipelines_live/flow_components.ex",
      "pipeline",
      "/pipelines/:id/flow (Configuration, a step picked: the pipeline)",
      :pipeline_flow,
      "pipelines_live/flow_pipeline_panel.ex"
    ),

    # ── the flow's Tests, a step picked: the test ──────────────────────
    tab.(
      :tab_pipeline_flow_test,
      "pipelines_live/flow_components.ex",
      "test",
      "/pipelines/:id/flow (Tests, a step picked: the test)",
      :pipeline_test_editor,
      # Drawn by the test editor, whose section heading carries the link.
      "../workbench/pipeline_test_editor_view.ex"
    ),

    # ── the flow's Alerts section (`FlowFrame.sections/1`, no `<:tab>`) ────────────
    section.(
      :section_pipeline_flow_alerts,
      "/pipelines/:id/flow (Alerts)",
      :pipeline_alerts,
      "../alerts_here.ex"
    ),
    section.(
      :section_request_draft_tokens,
      "/requests/:id?tab=draft (Call it from outside)",
      :draft_tokens,
      "request_live/draft_tokens.ex"
    ),

    # ── the flow's Executions section (`FlowFrame.sections/1`, no `<:tab>`) ────────
    section.(
      :section_pipeline_flow_executions,
      "/pipelines/:id/flow (Executions)",
      :pipeline_flow,
      "pipelines_live/flow_executions_panel.ex"
    ),
    # Its `selection` tab is the same bar and id as History's, listed above.
    tab.(
      :tab_pipeline_flow_execution,
      "pipelines_live/flow_components.ex",
      "execution",
      "/pipelines/:id/flow (Executions, a step picked: the execution)",
      :pipeline_flow,
      "pipelines_live/flow_executions_panel.ex"
    ),

    # ── the Context page's Migration guides group (no `<:tab>`) ─────────
    section.(
      :section_assistant_migration_guides,
      "/tenants/:id?tenants_tab=assistant_context (Migration guides)",
      :assistant_migration_guides,
      "tenant_show/context_section.html.heex"
    ),

    # ── editor panels ───────────────────────────────────────────────────
    section.(
      :section_pipeline_tests,
      "PipelinesLive.Editor (Tests panel, spec 067; not drawn by an embedded editor)",
      :pipeline_tests,
      "pipelines_live/tests_panel.ex"
    ),
    workbench_section.(
      :section_flow_comparison,
      "Workbench tab: a recorded request compared with a pipeline",
      :flow_comparison,
      "flow_compare_item.ex"
    ),
    workbench_section.(
      :section_flow_comparison_many,
      "Workbench tab: many recorded requests compared with a pipeline",
      :flow_comparison_many,
      "flow_batch_item.ex"
    ),
    # A Workbench item's sub-tab: the tab-bar scan reads `live/` only, so
    # it is listed here by hand, as a section.
    workbench_section.(
      :section_api_definition_schemas,
      "Workbench API definition tab (Schemas)",
      :api_definition_schemas,
      "api_definition_item.ex"
    ),
    workbench_section.(
      :section_api_definition_examples,
      "Workbench API definition tab (Examples)",
      :api_definition_examples,
      "api_definition_item.ex"
    ),
    # The docs panel the editor's Docs sub-tab, the Docs tab and the Docs
    # page share: its heading carries the link.
    %{
      id: :section_api_definition_docs,
      kind: :section,
      where: "Workbench API definition tab (Docs)",
      topic: :api_definition_docs,
      template: "lib/alternera_web/components/api_docs_panel.ex"
    },
    workbench_section.(
      :section_api_definition_releases,
      "Workbench API definition tab (Releases)",
      :api_definition_releases,
      "api_definition_item.ex"
    )
  ]

  ids = Enum.map(@surfaces, & &1.id)
  duplicates = ids -- Enum.uniq(ids)
  if duplicates != [], do: raise(ArgumentError, "duplicate coverage ids: #{inspect(duplicates)}")

  for surface <- @surfaces, surface.topic not in Help.topics() do
    raise ArgumentError,
          "coverage surface #{surface.id}: help topic #{inspect(surface.topic)} is not registered"
  end

  # Surfaces the user guide deliberately does not cover. Every entry carries
  # the reason, because a blacklist without one rots into "nobody remembers
  # why". Shapes mirror the registry: `{:page, module}`,
  # `{:tab, tab_bar_template, tab_id}`, `{:settings_group, group}`.
  @undocumented [
    # Not product surfaces — authentication and the guide's own viewer.
    {{:page, AlterneraWeb.SignInLive}, "sign-in is not a feature to document"},
    {{:page, AlterneraWeb.SetupLive}, "first-run setup is a one-time wizard"},
    {{:page, AlterneraWeb.ChangePasswordLive}, "reached from the sign-in flow"},
    {{:page, AlterneraWeb.TurnedOffLive},
     "stands in for a page of a feature that is off; tenant-settings.md describes Features"},
    {{:page, AlterneraWeb.WelcomeLive}, "a guest's invitation link, part of signing in"},
    {{:page, AlterneraWeb.SignInLinkLive}, "a sign-in link by mail, part of signing in"},
    {{:page, AlterneraWeb.GuestLive.Home},
     "a guest's own page: a guest cannot open the guide; people.md describes the login for the admin"},
    {{:page, AlterneraWeb.GuestLive.System},
     "a guest's own page: a guest cannot open the guide; people.md describes it"},
    {{:page, AlterneraWeb.GuestLive.Client},
     "a guest's own page: a guest cannot open the guide; people.md describes it"},
    {{:page, AlterneraWeb.GuestLive.Requests},
     "a guest's own page: a guest cannot open the guide; people.md describes it"},
    {{:page, AlterneraWeb.GuestLive.Request},
     "a guest's own page: a guest cannot open the guide; people.md describes it"},
    {{:page, AlterneraWeb.GuestLive.SignIn},
     "a guest's own page: a guest cannot open the guide; people.md describes it"},
    {{:page, AlterneraWeb.GuestLive.Mail},
     "a guest's own page: a guest cannot open the guide; people.md describes it"},
    {{:page, AlterneraWeb.GuestLive.TurnedOff},
     "a guest's own page: a guest cannot open the guide"},
    {{:tab, @web <> "guest_live/request.ex", "decide"},
     "a guest's own page: a guest cannot open the guide"},
    {{:tab, @web <> "guest_live/request.ex", "request"},
     "a guest's own page: a guest cannot open the guide"},
    {{:tab, @web <> "guest_live/request.ex", "talk"},
     "a guest's own page: a guest cannot open the guide"},
    {{:tab, @web <> "guest_live/system.ex", "about"},
     "a guest's own page: a guest cannot open the guide"},
    {{:tab, @web <> "guest_live/system.ex", "requests"},
     "a guest's own page: a guest cannot open the guide"},
    {{:tab, @web <> "guest_live/system.ex", "alerts"},
     "a guest's own page: a guest cannot open the guide"},
    {{:page, AlterneraWeb.DocsLive}, "the guide renders itself"},

    # Off by default and aimed at whoever operates the proxy's own test
    # infrastructure, not at someone using the proxy. Gated by the
    # :observatory_enabled feature flag; see Alternera.Features.
    {{:page, AlterneraWeb.ObservatoryLive}, "Observatory: not documented for users"},
    {{:page, AlterneraWeb.ObservatoryLive.Show}, "Observatory: not documented for users"},
    {{:page, AlterneraWeb.ObservatoryLive.Compare}, "Observatory: not documented for users"},
    {{:tab, @web <> @observatory_bar, "system"}, "Observatory: not documented for users"},
    {{:tab, @web <> @observatory_bar, "load"}, "Observatory: not documented for users"},
    {{:tab, @web <> @observatory_bar, "conformance"}, "Observatory: not documented for users"},
    {{:tab, @web <> @observatory_bar, "download"}, "Observatory: not documented for users"},
    {{:tab, @web <> @observatory_bar, "config"}, "Observatory: not documented for users"},

    # Scenarios and probes shared one page; both are off by default
    # (:scenarios_enabled, :probes_enabled).
    {{:tab, @web <> @tests_bar, "scenarios"}, "Scenarios: not documented for users"},
    {{:tab, @web <> @tests_bar, "probes"}, "Probes: shared the scenarios page, dropped with it"}
  ]

  # Step kinds without a page of their own, by id, each with the reason: the
  # plugins and the pipeline constructs (`Pipelines.StepKinds.documented/0`).
  # The core plugins stay in the proxy, and the constructs are the pipeline
  # language, so their prose stays in the page that explains the pipeline
  # around them. The test in `user_docs_plugin_pages_test.exs` compares
  # this with the kinds that bring no page, so a new plugin cannot ship
  # without one.
  @core "core plugin, documented in pipelines.md"
  @construct "pipeline construct, documented in pipelines.md"
  @plugins_without_page %{
    "close" => @construct,
    "configuration" => @core,
    "continue" => @construct,
    "rewrite" => @core,
    "transform" => @core,
    "upstream" => @construct
  }

  @doc "Every registered surface."
  @spec surfaces() :: [surface()]
  def surfaces, do: @surfaces

  @doc "The plugins without a page of their own, by plugin id, with the reason."
  @spec plugins_without_page() :: %{String.t() => String.t()}
  def plugins_without_page, do: @plugins_without_page

  @doc """
  Surfaces the guide deliberately omits, as `{shape, reason}`. The coverage
  test subtracts these from what it derives from the router, the tab bars
  and the settings groups.
  """
  @spec undocumented() :: [{tuple(), String.t()}]
  def undocumented, do: @undocumented
end
