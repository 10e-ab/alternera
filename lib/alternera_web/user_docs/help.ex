defmodule AlterneraWeb.UserDocs.Help do
  @moduledoc """
  Contextual-help topics: the places in the UI that link into the user guide.

  A topic is an atom that resolves to a page (and optionally a heading) of
  `AlterneraWeb.UserDocs`. Templates reference the topic, never the
  slug or anchor, through `AlterneraWeb.Components.HelpLink`:

      <.help_link topic={:masking} />

  Every topic is checked while this module compiles: a slug that matches no
  page, or an anchor that matches no `h2`/`h3` of that page, fails the build.
  Renaming a heading in `docs/user/` therefore breaks here, at compile time,
  instead of producing a link that scrolls nowhere. Which surface carries
  which topic is `AlterneraWeb.UserDocs.Coverage`.
  """

  alias AlterneraWeb.UserDocs

  # topic => {page slug, heading id | nil}
  @topics %{
    # pages
    monitor: {"recording", "the-monitor"},
    search: {"search", nil},
    settings_page: {"your-account", nil},
    admin: {"admin-users-and-tenants", nil},
    tenant: {"tenant-settings", nil},
    admin_user: {"admin-users-and-tenants", "a-users-page"},
    assistant: {"assistant", nil},
    admin_system_assistant: {"admin-users-and-tenants", "assistant"},
    admin_system_ssrf_allowlist: {"admin-users-and-tenants", "allowed-upstream-addresses"},
    admin_offline_mode: {"database-offline-mode", nil},
    database_outage: {"database-offline-mode", "alternera-itself-during-an-outage"},
    admin_trusted_roots: {"admin-users-and-tenants", "trusted-roots"},
    pipelines: {"pipelines", nil},
    resources: {"resources", nil},
    systems: {"systems", nil},
    system_page: {"systems", "a-systems-page"},
    people: {"people", nil},
    quantum_readiness: {"quantum-readiness", nil},
    person_page: {"people", "a-persons-page"},
    seen_in_mail: {"people", "seen-in-mail"},
    home: {"people", "home"},
    specs: {"specs", nil},
    spec_page: {"specs", "a-specs-page"},
    spec_landscape: {"specs", "landscape"},
    spec_requests: {"specs", "open-requests"},
    spec_history: {"specs", "history"},
    requests: {"requests", nil},
    request_page: {"requests", "a-requests-page"},
    request_features: {"requests", "features"},
    request_types: {"requests", "request-types"},
    request_changes: {"requests", "when-a-request-changes"},
    markdown: {"requests", "writing-in-markdown"},
    conversation: {"conversation", nil},
    documents: {"conversation", "documents"},
    tasks: {"work", nil},
    building: {"work", "check-request"},
    request_plan: {"work", "plan"},
    request_drafts: {"work", "pipeline-drafts"},
    draft_tokens: {"work", "calling-a-draft-from-outside"},
    request_work: {"work", "tasks"},
    request_build: {"work", "build"},
    entity_tasks: {"work", "tasks-on-a-system-and-a-person"},
    alerts: {"alerts", nil},
    alert_page: {"alerts", "one-alert"},
    alert_rules: {"alerts", "rules"},
    system_alerts: {"alerts", "alerts-on-a-system"},
    pipeline_alerts: {"alerts", "alerts-on-a-pipeline"},
    solved_before: {"alerts", "solved-before"},
    solved_before_entry: {"alerts", "an-entry"},
    parallel_layout: {"pipelines", "the-parallel-layout"},
    pipeline_flow: {"pipelines", "the-flow-view"},
    pipeline_flow_step: {"pipelines", "configuration"},
    pipeline_variables: {"pipelines", "tenant-variables-and-secrets"},
    pipeline_context: {"pipelines", "context"},
    pipeline_tests: {"pipeline-tests", nil},
    flow_comparison: {"flow-comparison", nil},
    flow_comparison_many: {"flow-comparison", "comparing-many-requests"},
    migrations: {"migrations", nil},
    migration_page: {"migrations", "an-environment-at-a-time"},
    pipeline_test_editor: {"pipeline-tests", "editing-and-writing-tests"},
    stores: {"caching-and-store", "the-stores-tab"},
    pipeline_triggers: {"pipeline-triggers", "the-triggers-tab"},
    pipeline_trigger_editor: {"pipeline-triggers", "editing-a-trigger"},
    pipeline_trigger_source: {"pipeline-triggers", "setting-it-up"},
    pipeline_trigger_source_limits: {"pipeline-triggers", "polls-holds-and-pauses"},
    pipeline_apis: {"api-definitions", "the-apis-tab"},
    # An API definition's Schemas sub-tab (`Workbench.ApiDefinitionItem`).
    api_definition_schemas: {"api-definitions", "schemas"},
    api_definition_examples: {"api-definitions", "examples"},
    api_definition_docs: {"api-definitions", "docs"},
    # The Docs page (`PipelinesLive.ApiDocsLive`) and the Docs tab.
    api_docs_page: {"api-definitions", "the-docs-page"},
    # An item of the Workbench as a page (`ItemLive`).
    item_page: {"workbench", "an-item-as-a-page"},
    # Its Releases sub-tab.
    api_definition_releases: {"api-definitions", "releases"},
    import_export: {"import-export", nil},
    tests: {"tests", nil},
    test_editor: {"tests", "the-test-editor"},
    body_conditions: {"tests", "body-conditions"},
    # monitor tabs
    exchange_filters: {"recording", "filtering-exchanges"},
    monitor_websocket: {"monitor-tabs", "websocket-sessions"},
    monitor_websocket_messages: {"monitor-tabs", "websocket-messages"},
    monitor_connections: {"monitor-tabs", "connections"},
    monitor_passthrough: {"monitor-tabs", "passthrough"},
    monitor_ssl_errors: {"monitor-tabs", "ssl-errors"},
    monitor_metrics: {"monitor-tabs", "metrics"},
    # search traffic types (the type strip)
    search_http: {"search", "http-exchanges"},
    search_websocket_sessions: {"search", "websocket-sessions"},
    search_websocket_messages: {"search", "websocket-messages"},
    search_inbound_connections: {"search", "inbound-connections"},
    search_outbound_connections: {"search", "outbound-connections"},
    search_ssl_errors: {"search", "ssl-errors"},
    search_pipeline_executions: {"search", "pipeline-executions"},
    # search modes
    search_simple: {"search", "simple-search"},
    search_advanced: {"search", "advanced-search"},
    # pipelines tabs
    pipelines_list: {"pipelines", "the-pipelines-list"},
    pipelines_executions: {"pipelines", "executions"},
    pipeline_releases: {"pipelines", "releases"},
    # tests tabs
    mocks_spies: {"tests", "the-tests-list"},
    tests_executions: {"tests", "executions"},
    tests_saved_requests: {"tests", "saved-requests"},
    tests_simulations: {"simulations", nil},
    simulation: {"simulations", "setting-up-a-simulation"},
    simulation_run: {"simulations", "a-run"},
    simulator_hosts: {"simulations", "allowed-hosts"},
    # personal settings pages
    settings_preferences: {"your-account", "preferences"},
    settings_assistant_personal: {"your-account", "assistant"},
    settings_email: {"your-account", "email-address"},
    settings_password: {"your-account", "password"},
    settings_api: {"your-account", "your-api-keys"},
    settings_certificates: {"your-account", "certificates-to-install"},
    # admin pages
    admin_users: {"admin-users-and-tenants", "users"},
    admin_tenants: {"admin-users-and-tenants", "tenants"},
    admin_notifications: {"system-notifications", "installation-notifications"},
    admin_license: {"admin-users-and-tenants", "the-licence-key"},
    admin_email: {"admin-users-and-tenants", "email"},
    admin_resource_packages: {"resources", "packages-that-left-the-build"},
    admin_plugins: {"plugins", "turning-a-plugin-off-for-every-tenant"},
    # tenant tabs
    tenant_settings: {"tenant-settings", "settings-groups"},
    tenant_plugins: {"plugins", "turning-a-plugin-off-for-a-tenant"},
    # The tenant page's sidebar entries that are not one settings group.
    tokens: {"reverse-proxy", "asking-clients-to-sign-in"},
    usage_plans: {"reverse-proxy", "limiting-how-often-each-client-calls"},
    # The Assistant group's Conventions, Context and Recipes pages (its
    # Settings page is `settings_assistant`).
    conventions: {"assistant", "conventions"},
    assistant_context: {"assistant", "context-and-notes"},
    assistant_recipes: {"assistant", "recipes"},
    # The Migration guides group of the Context page.
    assistant_migration_guides: {"assistant", "migration-guides"},
    features: {"tenant-settings", "features"},
    tenant_api: {"api", "api-keys"},
    tenant_members: {"members-and-clients", "members-and-roles"},
    clients: {"members-and-clients", "clients"},
    access_certificates: {"members-and-clients", "access-certificates"},
    tenant_certificates: {"certificates", "tenant-ca"},
    ssl_verification: {"certificates", "ssl-verification"},
    key_exchange: {"certificates", "post-quantum-key-exchange"},
    ssl_trusted_roots: {"certificates", "trusted-roots-for-a-tenant"},
    upstream_client_certificates: {"certificates", "upstream-client-certificates"},
    reverse_sites: {"reverse-proxy", "sites"},
    server_certificates: {"reverse-proxy", "server-certificates"},
    environments: {"variables-and-auth-profiles", "environments"},
    environment_promotion: {"variables-and-auth-profiles", "promoting-through-the-environments"},
    git_repository: {"variables-and-auth-profiles", "git-repository"},
    variables: {"variables-and-auth-profiles", "variables"},
    auth_profiles: {"variables-and-auth-profiles", "auth-profiles"},
    tenant_notifications: {"notifications", "tenant-notifications"},
    storage: {"storage-and-retention", "the-storage-tab"},
    retention: {"recording", "retention"},
    version_history: {"tenant-settings", "history"},
    # tenant settings groups
    settings_basic: {"tenant-settings", "basic"},
    masking: {"recording", "masking"},
    redaction: {"recording", "redaction"},
    settings_recording: {"tenant-settings", "recording"},
    settings_protocol: {"tenant-settings", "protocol"},
    settings_body_matching: {"tenant-settings", "request-body-matching-and-inspection"},
    settings_retention: {"storage-and-retention", "retention-policies"},
    settings_rate_limits: {"tenant-settings", "rate-limits"},
    settings_pool: {"tenant-settings", "connection-pool"},
    settings_storage: {"tenant-settings", "storage"},
    settings_monitor: {"tenant-settings", "monitor-and-search"},
    settings_store: {"tenant-settings", "store-and-cache"},
    settings_triggers: {"tenant-settings", "pipeline-triggers"},
    settings_async: {"tenant-settings", "async-runs"},
    settings_connection_quota: {"tenant-settings", "connection-quota"},
    settings_testing: {"tenant-settings", "testing"},
    settings_tree_views: {"tenant-settings", "tree-views"},
    settings_reverse_proxy: {"tenant-settings", "reverse-proxy"},
    # The tenant's Assistant card (`TenantShow.AssistantSection`, the
    # Settings sub-tab of the tenant page's Assistant tab), whose settings
    # live in their own resource, not in a Tenant settings group.
    settings_assistant: {"assistant", "tenant-settings"},
    # monitor notes
    blocked_upstream_addresses:
      {"blocked-upstream-addresses", "why-the-proxy-refuses-these-addresses"}
  }

  for {topic, {slug, anchor}} <- @topics do
    page =
      case UserDocs.fetch(slug) do
        {:ok, page} ->
          page

        :error ->
          raise ArgumentError, "help topic #{inspect(topic)}: no docs page #{inspect(slug)}"
      end

    if anchor && not Enum.any?(page.toc, fn {_level, id, _text, _pro} -> id == anchor end) do
      raise ArgumentError,
            "help topic #{inspect(topic)}: docs page #{inspect(slug)} has no heading " <>
              "#{inspect(anchor)} (has: #{inspect(Enum.map(page.toc, &elem(&1, 1)))})"
    end
  end

  @doc "Every registered topic."
  @spec topics() :: [atom()]
  def topics, do: Map.keys(@topics)

  @doc "The in-app path a topic links to, e.g. `/docs/recording#masking`."
  @spec path(atom()) :: String.t()
  def path(topic) do
    case Map.fetch!(@topics, topic) do
      {slug, nil} -> "/docs/#{slug}"
      {slug, anchor} -> "/docs/#{slug}##{anchor}"
    end
  end

  @doc "The heading (or page title) a topic points at, for link titles."
  @spec title(atom()) :: String.t()
  def title(topic) do
    {slug, anchor} = Map.fetch!(@topics, topic)
    {:ok, page} = UserDocs.fetch(slug)

    case anchor && Enum.find(page.toc, fn {_level, id, _text, _pro} -> id == anchor end) do
      {_level, _id, text, _pro} -> text
      _ -> page.title
    end
  end
end
