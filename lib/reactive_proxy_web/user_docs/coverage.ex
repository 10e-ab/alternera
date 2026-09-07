defmodule ReactiveProxyWeb.UserDocs.Coverage do
  @moduledoc """
  The registry of user-facing surfaces and the help topic each one carries.

  A surface is a routed LiveView page (`:page`), a `<:tab>` of a tab bar
  (`:tab`) or a tenant settings group (`:settings_group`). Every surface
  names the template that holds its `<.help_link topic={…} />` and the
  topic (an atom of `ReactiveProxyWeb.UserDocs.Help`).
  `test/reactive_proxy_web/user_docs_coverage_test.exs` derives the
  expected set from the router, the `<:tab id="…">` literals and
  `ReactiveProxy.Accounts.Tenant.settings_field_groups/0`, and fails when
  this list is missing a surface or lists one that no longer exists — so a
  new page, tab or settings group cannot ship undocumented. Contract:
  `specs/039-user-guide-full/contracts/help-and-coverage.md`.

  `where` is informational (a route, a tab, a settings group). Placement
  convention: the link sits in the surface's heading (page `h1`, tab
  panel's first heading, settings card `h2`), beside a button, never
  inside one.
  """

  alias ReactiveProxyWeb.UserDocs.Help

  @web "lib/reactive_proxy_web/live/"

  @type surface :: %{
          required(:id) => atom(),
          required(:kind) => :page | :tab | :settings_group,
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

  @monitor_bar "proxy_monitor_live.html.heex"
  @rules_bar "routing_rules_live/index.html.heex"
  @tests_bar "tests_live.html.heex"
  @settings_bar "settings_live.html.heex"
  @admin_bar "admin_live.html.heex"
  @tenant_bar "tenant_show_live.html.heex"
  @observatory_bar "observatory_live.ex"

  @surfaces [
    # ── pages ──────────────────────────────────────────────────────────
    page.(
      :monitor,
      ReactiveProxyWeb.ProxyMonitorLive,
      "/monitor",
      :monitor,
      "proxy_monitor_live.html.heex"
    ),
    page.(:search, ReactiveProxyWeb.SearchLive, "/search", :search, "search_live.html.heex"),
    page.(
      :settings,
      ReactiveProxyWeb.SettingsLive,
      "/settings",
      :settings_page,
      "settings_live.html.heex"
    ),
    page.(:admin, ReactiveProxyWeb.AdminLive, "/admin", :admin, "admin_live.html.heex"),
    page.(
      :tenant,
      ReactiveProxyWeb.TenantShowLive,
      "/tenants/:id",
      :tenant,
      "tenant_show_live.html.heex"
    ),
    page.(
      :admin_user,
      ReactiveProxyWeb.UserShowLive,
      "/users/:id",
      :admin_user,
      "user_show_live.html.heex"
    ),
    page.(
      :rules,
      ReactiveProxyWeb.RoutingRulesLive.Index,
      "/routing-rules",
      :rules,
      "routing_rules_live/index.html.heex"
    ),
    page.(
      :rule_editor,
      ReactiveProxyWeb.RoutingRulesLive.Index,
      "/routing-rules/:id/edit",
      :rule_editor,
      "routing_rules_live/editor.ex"
    ),
    page.(
      :import_export,
      ReactiveProxyWeb.ImportLive,
      "/import",
      :import_export,
      "import_live.ex"
    ),
    page.(:tests, ReactiveProxyWeb.TestsLive, "/tests", :tests, "tests_live.html.heex"),
    page.(
      :test_editor,
      ReactiveProxyWeb.TestsLive,
      "/tests/:id/edit",
      :test_editor,
      "tests_live/editor.html.heex"
    ),
    page.(
      :observatory,
      ReactiveProxyWeb.ObservatoryLive,
      "/observatory",
      :observatory,
      "observatory_live.ex"
    ),
    page.(
      :observatory_run,
      ReactiveProxyWeb.ObservatoryLive.Show,
      "/observatory/runs/:id",
      :observatory_run,
      "observatory_live/show.ex"
    ),
    page.(
      :observatory_compare,
      ReactiveProxyWeb.ObservatoryLive.Compare,
      "/observatory/compare",
      :observatory_compare,
      "observatory_live/compare.ex"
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
      "proxy_monitor/metrics_tab.html.heex"
    ),

    # ── rules tabs ─────────────────────────────────────────────────────
    tab.(
      :rules_list,
      @rules_bar,
      "rules",
      "/routing-rules?tab=rules",
      :rules_list,
      "routing_rules_live/index.html.heex"
    ),
    tab.(
      :rules_executions,
      @rules_bar,
      "executions",
      "/routing-rules?tab=executions",
      :rules_executions,
      "routing_rules_live/executions_tab.html.heex"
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
      :tests_probes,
      @tests_bar,
      "probes",
      "/tests?tab=probes",
      :probes,
      "tests/tests_list_tab.html.heex"
    ),
    tab.(
      :tests_scenarios,
      @tests_bar,
      "scenarios",
      "/tests?tab=scenarios",
      :scenarios,
      "tests/scenarios_tab.html.heex"
    ),
    tab.(
      :tests_executions,
      @tests_bar,
      "executions",
      "/tests?tab=executions",
      :tests_executions,
      "tests/executions_tab.html.heex"
    ),

    # ── personal settings tabs (rendered from SettingsLive.tabs/0) ────
    tab.(
      :settings_user,
      @settings_bar,
      "user",
      "/settings?settings_tab=user",
      :settings_user,
      "settings/user_tab.html.heex"
    ),
    tab.(
      :settings_security,
      @settings_bar,
      "security",
      "/settings?settings_tab=security",
      :settings_security,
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

    # ── admin tabs ─────────────────────────────────────────────────────
    tab.(
      :admin_users,
      @admin_bar,
      "users",
      "/admin?tab=users",
      :admin_users,
      "admin/users_tab.html.heex"
    ),
    tab.(
      :admin_tenants,
      @admin_bar,
      "tenants",
      "/admin?tab=tenants",
      :admin_tenants,
      "admin/tenants_tab.html.heex"
    ),
    tab.(
      :admin_notifications,
      @admin_bar,
      "notifications",
      "/admin?tab=notifications",
      :admin_notifications,
      "admin/notifications_tab.html.heex"
    ),

    # ── tenant tabs ────────────────────────────────────────────────────
    tab.(
      :tenant_settings,
      @tenant_bar,
      "settings",
      "/tenants/:id?tenants_tab=settings",
      :tenant_settings,
      "tenant_show_live.html.heex"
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
      :tenant_proxy_users,
      @tenant_bar,
      "proxy",
      "/tenants/:id?tenants_tab=proxy",
      :proxy_users,
      "tenant_show/proxy_users_tab.html.heex"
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
    tab.(
      :tenant_notifications,
      @tenant_bar,
      "notifications",
      "/tenants/:id?tenants_tab=notifications",
      :tenant_notifications,
      "tenant_show/notifications_tab.ex"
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

    # ── observatory tabs ───────────────────────────────────────────────
    tab.(
      :observatory_system,
      @observatory_bar,
      "system",
      "/observatory?tab=system",
      :observatory_system,
      "observatory_live.ex"
    ),
    tab.(
      :observatory_load,
      @observatory_bar,
      "load",
      "/observatory?tab=load",
      :observatory_load,
      "observatory_live.ex"
    ),
    tab.(
      :observatory_conformance,
      @observatory_bar,
      "conformance",
      "/observatory?tab=conformance",
      :observatory_conformance,
      "observatory_live.ex"
    ),
    tab.(
      :observatory_download,
      @observatory_bar,
      "download",
      "/observatory?tab=download",
      :observatory_download,
      "observatory_live.ex"
    ),
    tab.(
      :observatory_config,
      @observatory_bar,
      "config",
      "/observatory?tab=config",
      :observatory_config,
      "observatory_live.ex"
    ),

    # ── tenant settings groups (Tenant.settings_field_groups/0) ────────
    # The Configuration tab's cards do not map one-to-one onto the groups:
    # "Proxy Settings" edits protocol and recording fields, the redaction
    # fields belong to the masking group, retention is edited on the
    # Storage tab, the reverse-proxy switch on the Reverse Sites tab, and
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
      "tenant.settings.retention (Storage tab)",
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
      :group_reverse_proxy,
      :reverse_proxy,
      "tenant.settings.reverse_proxy (Reverse Sites tab)",
      :settings_reverse_proxy,
      "tenant_show/reverse_sites_tab.html.heex"
    )
  ]

  ids = Enum.map(@surfaces, & &1.id)
  duplicates = ids -- Enum.uniq(ids)
  if duplicates != [], do: raise(ArgumentError, "duplicate coverage ids: #{inspect(duplicates)}")

  for surface <- @surfaces, surface.topic not in Help.topics() do
    raise ArgumentError,
          "coverage surface #{surface.id}: help topic #{inspect(surface.topic)} is not registered"
  end

  @doc "Every registered surface."
  @spec surfaces() :: [surface()]
  def surfaces, do: @surfaces
end
