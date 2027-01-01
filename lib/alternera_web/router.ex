defmodule AlterneraWeb.Router do
  use AlterneraWeb, :router

  use AshAuthentication.Phoenix.Router

  import AshAuthentication.Plug.Helpers

  require Logger

  alias Alternera.Accounts.{GuestLogins, User}
  alias AlterneraWeb.Plugs.CachedApiKeyAuth

  pipeline :mcp do
    plug AlterneraWeb.Plugs.CachedApiKeyAuth,
      resource: Alternera.Accounts.User,
      strategy: :api_key,
      required?: true

    plug :refuse_pending_password_change
    plug AlterneraWeb.Plugs.McpSessionTenant
  end

  # API key authentication for system/admin operations
  pipeline :tenant_api do
    plug :accepts, ["json"]
    plug AlterneraWeb.Plugs.DatabaseOffline

    plug AlterneraWeb.Plugs.CachedApiKeyAuth,
      resource: Alternera.Accounts.User,
      strategy: :api_key,
      required?: true,
      cache?: false

    plug :refuse_pending_password_change
    plug AlterneraWeb.Plugs.RefuseConversationKey
    plug AlterneraWeb.Plugs.RequireEnabledKeyTenant
  end

  pipeline :browser do
    plug :accepts, ["html"]
    plug :fetch_session
    plug AlterneraWeb.Plugs.ReturnTo
    plug :fetch_live_flash
    plug :put_root_layout, html: {AlterneraWeb.Layouts, :root}
    plug :protect_from_forgery
    plug :put_secure_browser_headers
    plug AlterneraWeb.Plugs.PutCspHeaders
    plug AlterneraWeb.Plugs.LoadSessionUser
    plug :require_password_changed
    plug AlterneraWeb.Plugs.EmailChangeByOwner
  end

  pipeline :api_public do
    plug :accepts, ["json"]
    plug :put_secure_browser_headers
  end

  # The Swagger UI page embeds a CSRF token in every call it makes; the
  # session and forgery plugs store that token in the session, so the
  # JSON:API can check it when the call is authenticated by the session
  # (AlterneraWeb.Plugs.ApiSessionAuth). The page loads Swagger UI from
  # our own /assets/swagger-ui, under the browser pages' CSP.
  pipeline :swagger_ui do
    plug :fetch_session
    plug :protect_from_forgery
    plug :put_secure_browser_headers
    plug AlterneraWeb.Plugs.PutCspHeaders
  end

  # /api/json alone: a call with no Authorization header may use the browser
  # session (the Swagger UI's "Try it out") if it carries the session's CSRF
  # token; a bearer token or API key always wins. Runs before :api.
  pipeline :api_session do
    plug AlterneraWeb.Plugs.ApiSessionAuth
  end

  # Bearer-token gate for the external-monitoring health endpoint
  # (fails closed when :health_check_token is unset)
  pipeline :health_api do
    plug :accepts, ["json"]
    plug AlterneraWeb.Plugs.HealthToken
  end

  # A call that is answered from the database, and has no other pipeline that
  # says so.
  pipeline :needs_database do
    plug AlterneraWeb.Plugs.DatabaseOffline
  end

  pipeline :api do
    plug :accepts, ["json"]
    plug AlterneraWeb.Plugs.DatabaseOffline
    plug :load_from_bearer
    plug :set_actor, :user

    plug AlterneraWeb.Plugs.CachedApiKeyAuth,
      resource: Alternera.Accounts.User,
      strategy: :api_key,
      required?: false,
      on_error: &CachedApiKeyAuth.passthrough_on_error/2

    plug :require_authenticated_actor
    plug :refuse_pending_password_change
    plug AlterneraWeb.Plugs.RefuseConversationKey
    plug :refuse_guest_actor
  end

  # Unfinished features (Probes, Scenarios) read as absent from the JSON:API
  # while their Alternera.Features flags are off, and so do the features the
  # path's tenant turned off (Alternera.TenantFeatures).
  pipeline :hide_disabled_features do
    plug AlterneraWeb.FeatureFlagRoutes
  end

  pipeline :browser_authenticated do
    plug :accepts, ["html"]
    plug :fetch_session
    plug :fetch_live_flash
    plug :put_root_layout, html: {AlterneraWeb.Layouts, :root}
    plug :protect_from_forgery
    plug :put_secure_browser_headers
    plug AlterneraWeb.Plugs.PutCspHeaders
    plug AlterneraWeb.Plugs.LoadSessionUser
    plug AlterneraWeb.Plugs.RequireAuthenticatedUser
    plug :require_password_changed
    plug AlterneraWeb.Plugs.FeatureDownloads
  end

  pipeline :browser_super_admin do
    plug :accepts, ["html"]
    plug :fetch_session
    plug AlterneraWeb.Plugs.ReturnTo
    plug :fetch_live_flash
    plug :put_root_layout, html: {AlterneraWeb.Layouts, :root}
    plug :protect_from_forgery
    plug :put_secure_browser_headers
    plug AlterneraWeb.Plugs.PutCspHeaders
    plug AlterneraWeb.Plugs.LoadSessionUser
    plug AlterneraWeb.Plugs.RequireSuperAdmin
    plug :require_password_changed
  end

  # Like :browser_super_admin, but without the PRO licensing check —
  # operator infrastructure tooling stays reachable on the Free tier.
  pipeline :browser_operator do
    plug :accepts, ["html"]
    plug :fetch_session
    plug AlterneraWeb.Plugs.ReturnTo
    plug :fetch_live_flash
    plug :put_root_layout, html: {AlterneraWeb.Layouts, :root}
    plug :protect_from_forgery
    plug :put_secure_browser_headers
    plug AlterneraWeb.Plugs.PutCspHeaders
    plug AlterneraWeb.Plugs.LoadSessionUser
    plug AlterneraWeb.Plugs.RequireOperator
    plug :require_password_changed
  end

  # Runtime kill switches for the operator dashboards. Checked before auth
  # so a disabled dashboard is indistinguishable from a missing route (404).
  pipeline :live_dashboard_flag do
    plug :require_dashboard_enabled, :live_dashboard_enabled
  end

  pipeline :oban_dashboard_flag do
    plug :require_dashboard_enabled, :oban_dashboard_enabled
  end

  defp require_dashboard_enabled(conn, flag) do
    if Application.get_env(:alternera, flag, false) do
      conn
    else
      conn
      |> send_resp(404, "Not Found")
      |> halt()
    end
  end

  # Public browser routes (no authentication required)
  # Authenticated browser routes (requires login)
  scope "/", AlterneraWeb do
    pipe_through :browser_authenticated

    # Tenant-specific certificate downloads (require authentication)
    get "/api/certificates/tenant/:id/download", CertificateController, :download_tenant_ca

    # Secure forward-proxy endpoint certificate (public PEM, for client
    # pinning — feature 029 amendment 4). Installation-wide, so no :id.
    get "/api/certificates/endpoint/download", CertificateController, :download_endpoint_cert

    get "/api/certificates/tenant/:tenant_id/domain-bundle",
        CertificateController,
        :download_domain_bundle

    get "/api/certificates/tenant/:tenant_id/domain/:domain",
        CertificateController,
        :download_domain_cert

    get "/api/certificates/tenant/:tenant_id/all-bundle",
        CertificateController,
        :download_all_certs_bundle

    get "/api/certificates/tenant/:tenant_id/cert/:cert_id/bundle",
        CertificateController,
        :download_cert_bundle

    # File-backed mock response body, served as an attachment. Session-
    # authenticated; the controller scopes the lookup to the user's current
    # tenant and refuses paths outside the body storage root.
    get "/tests/:id/response-body", TestBodyController, :download_response_body

    # A file attached to a message to the assistant, for the sidebar's
    # transcript. Only the conversation's own user may read it (the
    # resource's read policy).
    get "/assistant/attachments/:id", AssistantAttachmentController, :show

    # Promotes a tenant to the user's stored default. POST, not GET: it writes
    # `user.current_tenant_id`, so it must not be reachable by navigation, and
    # this pipeline's `protect_from_forgery` is what covers it. The switcher
    # footer submits a real form to it; there is deliberately no GET companion.
    post "/switch-tenant/:tenant_id", TenantSwitchController, :switch

    # Pages that moved: the old address answers with a redirect to the new
    # one, so bookmarks and links in old notes keep working.
    get "/stores", MovedPageController, :stores

    # A resource's records of the current tenant as CSV (spec 069); the
    # controller checks the licence and the read role.
    get "/resources/:resource/export.csv", ResourceExportController, :export

    # One intake as a Markdown document (spec 071, FR-019); read under the
    # intake's own policy as the signed-in user.
    get "/requests/:id/markdown", IntakeMarkdownController, :show
    get "/documents/:id/download", DocumentController, :download

    # The uploaded picture of a system or a person; the digest names the
    # version, so a new upload has a new address.
    get "/pictures/:owner/:id/:digest", PictureController, :show
  end

  # Browser-authenticated export routes (session auth, not API key)
  scope "/export", AlterneraWeb do
    pipe_through [:browser_authenticated]

    get "/all", ExportController, :export_all_browser
    get "/tests", ExportController, :export_tests_browser
    get "/tests/:id", ExportController, :export_test_browser, private: %{export_kind: "tests"}
    get "/pipelines", ExportController, :export_pipelines_browser

    get "/pipelines/:id", ExportController, :export_pipeline_browser,
      private: %{export_kind: "pipelines"}

    get "/settings", ExportController, :export_settings_browser
    # The Export page's choice: a form post, its ids too many for a URL.
    post "/selection", ExportController, :export_selection_browser
  end

  # LiveView routes with Ash authentication session
  scope "/", AlterneraWeb do
    pipe_through :browser

    # `ash_authentication_live_session`, but the dead render takes the user
    # `Plugs.LoadSessionUser` already verified instead of checking the token
    # again (AlterneraWeb.LiveSessionAuth).
    live_session :authenticated_routes,
                 AlterneraWeb.LiveSessionAuth.opts(
                   on_mount: [
                     {AlterneraWeb.OfflineGuard, :default},
                     {AlterneraWeb.StaticVersion, :default},
                     {AlterneraWeb.AlertsCount, :default},
                     {AlterneraWeb.FeatureGate, :default}
                   ]
                 ) do
      # in each liveview, add one of the following at the top of the module:
      #
      # If an authenticated user must be present:
      # on_mount {AlterneraWeb.LiveUserAuth, :live_user_required}
      #
      # If an authenticated user *may* be present:
      # on_mount {AlterneraWeb.LiveUserAuth, :live_user_optional}
      #
      # If an authenticated user must *not* be present:
      # on_mount {AlterneraWeb.LiveUserAuth, :live_no_user}

      live "/", ProxyMonitorLive, :index
      live "/change-password", ChangePasswordLive, :index
      live "/setup", SetupLive, :index
      live "/monitor", ProxyMonitorLive, :index
      live "/search", SearchLive, :index

      # Items of the Workbench as pages: the action is the item's type
      live "/exchanges/:id", ItemLive, :exchange
      live "/exchanges/:id/trace", ItemLive, :trace
      live "/exchanges/:id/pipelines", ItemLive, :"pipeline-executions"
      live "/exchanges/:id/compare", ItemLive, :"flow-compare"
      live "/exchanges/:id/compare-many", ItemLive, :"flow-compare-many"
      live "/tests/executions/:id", ItemLive, :"test-execution"
      live "/pipelines/releases/compare", ItemLive, :"release-compare"
      live "/pipelines/schemas/:id/history", ItemLive, :"schema-history"
      live "/pipelines/apis/:id/history", ItemLive, :"api-definition-history"
      # Those that are edited; `new` in place of an id is one not saved yet
      live "/clients/:id", ItemLive, :client
      live "/reverse-sites/:id", ItemLive, :"reverse-site"
      live "/pipelines/triggers/:id", ItemLive, :"pipeline-trigger"
      live "/pipelines/schemas/:id", ItemLive, :schema
      live "/pipelines/examples/:id", ItemLive, :example
      live "/pipelines/apis/:id", ItemLive, :"api-definition"
      live "/pipelines/tests/:id", ItemLive, :"pipeline-test"
      live "/replay/:id", ItemLive, :replay
      live "/replay/:source/:id", ItemLive, :replay
      live "/resources/items/:owner/:id", ItemLive, :"resource-ui"

      live "/settings", SettingsLive, :index

      live "/admin", AdminLive, :index
      live "/tenants/:id", TenantShowLive, :show
      live "/users/:id", UserShowLive, :show

      # Pipelines
      live "/pipelines", PipelinesLive.Index, :index
      live "/pipelines/:id/flow", PipelinesLive.Flow, :show
      live "/pipelines/apis/:id/docs", PipelinesLive.ApiDocsLive, :show

      # Resources (spec 069): `:resource` is the full name, `finance.currency`
      live "/resources", ResourcesLive, :index
      live "/resources/:resource", ResourcesLive, :show
      # A resource package's own page (`page` in its domain's `alternera_ui`).
      live "/resources/:package/pages/:page", ResourcesLive, :page

      # The system registry (spec 070): `:id` is a system's id or key
      live "/systems", SystemsLive, :index
      live "/systems/:id", SystemsLive.Show, :show
      # Home for one person (plan 072 phase 9): what waits for them
      live "/home", HomeLive, :index
      live "/people", PeopleLive, :index
      live "/quantum-readiness", QuantumReadinessLive, :index
      live "/people/:id", PeopleLive.Show, :show
      # Specs: what everything does today. Requests and tasks (`/work`,
      # plan 072 phase 3) are the section's other two tabs.
      live "/specs", SpecsLive, :index
      live "/specs/:id", SpecsLive.Show, :show
      live "/work", WorkLive, :index

      # Integrations on their way here from another platform.
      live "/migrations", MigrationsLive, :index
      live "/migrations/:id", MigrationsLive.Show, :show

      live "/requests/new", RequestLive.New, :new
      live "/requests/types", RequestLive.Types, :index
      live "/requests/types/:id", RequestLive.Types, :edit
      live "/requests/:id", RequestLive.Show, :show
      live "/documents/:id", DocumentLive, :show
      # Alerts (plan 072 phase 6): the list, what raises them, one alert
      live "/alerts", AlertsLive, :index
      live "/alerts/rules", AlertRulesLive, :index
      live "/alerts/kb", SolvedBeforeLive, :index
      live "/alerts/kb/new", SolvedBeforeLive.Entry, :new
      live "/alerts/kb/:id", SolvedBeforeLive.Entry, :show
      live "/alerts/:id", AlertsLive.Show, :show

      # Import and the Export page
      live "/import", ImportLive, :index
      live "/export", ExportLive, :index

      # Tests
      live "/tests", TestsLive, :index
      live "/tests/new", ItemLive, :test
      # A simulation (`new` for one not saved yet) and one run of it
      live "/tests/simulations/:id", SimulationLive, :show
      live "/tests/simulations/:id/runs/:run_id", SimulationRunLive, :show
      live "/tests/:id/edit", ItemLive, :test
      live "/tests/:id/history", TestsLive, :history

      # Observatory
      live "/observatory", ObservatoryLive, :index
      live "/observatory/runs/:id", ObservatoryLive.Show, :show
      live "/observatory/compare", ObservatoryLive.Compare, :index

      # What a page of a feature the tenant turned off shows (FeatureGate)
      live "/turned-off/:feature", TurnedOffLive, :show

      # What works while the database is away
      live "/database-outage", DatabaseOutageLive, :index

      # User guide
      live "/docs", DocsLive, :index
      live "/docs/:slug", DocsLive, :show
    end
  end

  scope "/mcp" do
    pipe_through :mcp

    forward "/", AlterneraWeb.Plugs.McpNormalizeInput,
      tools: [
        # Proxy monitoring tools
        :search_http_proxy_logs,
        :get_http_traffic_timeline,
        :get_http_exchange_body,
        # Testing tools
        :list_tests,
        :get_test,
        :get_test_guide,
        :create_test,
        :update_test,
        :delete_test,
        :list_test_executions,
        :create_test_from_exchange,
        :grep_tests,
        :find_test_references,
        :lint_tests,
        :check_test_changes,
        :rename_in_tests,
        :replace_in_tests,
        :replay_test_changes,
        :save_test_changes,
        # Scenario tools
        :list_scenarios,
        :get_scenario,
        :create_scenario,
        :update_scenario,
        :delete_scenario,
        :run_scenario,
        :list_scenario_executions,
        # Pipelines tools
        :list_pipelines,
        :get_pipeline,
        :get_pipeline_responses,
        :grep_pipelines,
        :find_pipeline_references,
        :lint_pipelines,
        :explain_exchange_performance,
        :get_pipeline_performance,
        :find_costly_exchanges,
        :compare_traffic_with_pipeline,
        :list_migrations,
        :get_migration,
        :create_migration,
        :update_migration,
        :compare_migration,
        :decide_migration_differences,
        :switch_migration,
        :list_simulations,
        :get_simulation,
        :save_simulation,
        :start_simulation,
        :stop_simulation_run,
        :list_simulation_runs,
        :get_simulation_run,
        :list_saved_requests,
        :check_pipeline_changes,
        :rename_in_pipelines,
        :replace_in_pipelines,
        :extract_pipeline,
        :inline_pipeline,
        :save_pipeline_changes,
        :create_pipeline_tests_from_traffic,
        :create_pipeline,
        :create_pipeline_from_exchange,
        :update_pipeline,
        :delete_pipeline,
        :list_pipeline_executions,
        :validate_pipeline,
        :preview_pipeline,
        :run_pipeline_step,
        :forget_pipeline_step_output,
        :use_recorded_pipeline_call,
        :match_test_pipelines,
        :describe_pipelines,
        :list_pipeline_plugins,
        :get_pipeline_guide,
        :get_pipeline_text,
        :check_pipeline_text,
        :save_pipeline_text,
        :list_recipes,
        :save_recipe,
        :delete_recipe,
        # Pipeline releases tools
        :list_pipeline_releases,
        :create_pipeline_release,
        :activate_pipeline_release,
        :promote_pipeline_release,
        :roll_back_pipeline_release,
        :list_environments,
        :discard_pipeline_release,
        :export_pipeline_release,
        :set_pipeline_release_control,
        # Pipeline tests tools
        :list_pipeline_tests,
        :get_pipeline_test,
        :create_pipeline_test,
        :update_pipeline_test,
        :delete_pipeline_test,
        :pipeline_test_history,
        :run_pipeline_tests,
        :run_pipeline_tests_on_draft,
        :accept_pipeline_test_result,
        :pipeline_test_ignorable,
        :ignore_pipeline_test_field,
        :pipeline_test_updates,
        :check_pipeline_test_staleness,
        :update_pipeline_test_answer,
        :ignore_pipeline_test_update_field,
        :dismiss_pipeline_test_update,
        :list_pipeline_test_runs,
        :get_pipeline_test_run,
        :list_pipeline_test_schedules,
        :set_pipeline_test_schedule,
        :update_pipeline_test_schedule,
        :delete_pipeline_test_schedule,
        :list_editing_sessions,
        :join_editing_session,
        :get_editing_changes,
        :apply_editing_ops,
        :apply_editing_text,
        :commit_editing_session,
        :leave_editing_session,
        :focus_editing_session,
        :preview_editing_draft,
        :preview_editing_draft_outcomes,
        :list_review_items,
        :join_review_session,
        :get_review_changes,
        :focus_review_item,
        :get_review_item,
        :propose_review_verdict,
        :apply_review_verdict,
        :leave_review_session,
        :list_dismissed_changes,
        :restore_dismissed_change,
        # Pipeline compilation tools
        :compile_pipelines,
        :get_pipelines_compilation_status,
        :activate_compiled_pipelines,
        :deactivate_compiled_pipelines,
        # Admin tools - User Management
        :search_users,
        :create_user,
        :update_user_admin_status,
        # Admin tools - Clients
        :list_clients,
        :create_client,
        :update_client,
        :delete_client,
        :regenerate_client,
        :list_client_api_keys,
        :create_client_api_key,
        :add_client_secret,
        :update_client_api_key,
        :delete_client_api_key,
        :list_client_jwt_subjects,
        :create_client_jwt_subject,
        :delete_client_jwt_subject,
        :list_trusted_issuers,
        :create_trusted_issuer,
        :update_trusted_issuer,
        :delete_trusted_issuer,
        :list_pipeline_triggers,
        :get_pipeline_trigger,
        :save_pipeline_trigger,
        :delete_pipeline_trigger,
        :run_pipeline_trigger_now,
        :list_schemas,
        :get_schema,
        :save_schema,
        :format_yaml,
        :delete_schema,
        :list_api_definitions,
        :get_api_definition,
        :save_api_definition,
        :import_api_definition,
        :generate_api_definition,
        :infer_api_definition,
        :get_api_definition_drift,
        :check_api_definition_traffic,
        :get_api_definition_drift_fixes,
        :check_api_definition_drift_fixes,
        :apply_api_definition_drift_fixes,
        :add_pipeline_to_api_definition,
        :list_api_definition_releases,
        :release_api_definition,
        :make_api_definition_version_active,
        :delete_api_definition,
        :list_api_examples,
        :get_api_example,
        :generate_api_example,
        :save_api_example,
        :delete_api_example,
        :list_systems,
        :get_system,
        :get_system_traffic,
        :list_unassigned_hosts,
        :create_system,
        :update_system,
        :delete_system,
        :add_system_endpoint,
        :update_system_endpoint,
        :delete_system_endpoint,
        :dismiss_hosts,
        :restore_hosts,
        :list_specs,
        :get_spec,
        :save_spec,
        :save_spec_scenario,
        :remove_spec_scenario,
        :ask_about_spec_scenario,
        :get_spec_history,
        :undo_spec_change,
        :link_spec,
        :unlink_spec,
        :save_spec_flow,
        :remove_spec_flow,
        :save_spec_data,
        :remove_spec_data,
        :delete_spec,
        :link_scenario_test,
        :unlink_scenario_test,
        :list_people,
        :get_person,
        :create_person,
        :update_person,
        :delete_person,
        :set_person_part,
        :list_request_types,
        :get_request_type,
        :save_request_type,
        :archive_request_type,
        :copy_request_type,
        :list_requests,
        :get_request,
        :create_request,
        :update_request,
        :submit_request,
        :delete_request,
        :list_request_changes,
        :change_request_status,
        :create_pipeline_draft,
        :discard_pipeline_draft,
        :assign_request,
        :link_request,
        :unlink_request,
        :list_messages,
        :add_message,
        :suggest_answers,
        :list_documents,
        :read_document,
        :write_page,
        :list_tasks,
        :add_task,
        :update_task,
        :start_task,
        :finish_task,
        :list_pipeline_changes,
        :link_pipeline_change,
        :unlink_pipeline_change,
        :plan_request,
        :list_alerts,
        :get_alert,
        :raise_alert,
        :update_alert,
        :alert_rules,
        :own_alert_rules,
        :save_own_alert_rule,
        :search_solved_before,
        :get_solved_before,
        :draft_solved_before,
        :list_usage_plans,
        :create_usage_plan,
        :update_usage_plan,
        :delete_usage_plan,
        :get_client_usage,
        :reset_client_usage,
        :get_token_signing_keys,
        :rotate_token_signing_key,
        # Admin tools - Tenant Members
        :list_tenant_members,
        :add_tenant_member,
        :update_member_role,
        :remove_tenant_member,
        # Resource tools (spec 069)
        :list_resources,
        :query_resource_records,
        :get_resource_record,
        :create_resource_record,
        :update_resource_record,
        :delete_resource_record,
        :list_resource_changes,
        :run_resource_calculation,
        :describe_resource_search_fields,
        :list_resource_saved_searches,
        :get_resource_saved_search,
        :create_resource_saved_search,
        :update_resource_saved_search,
        :delete_resource_saved_search,
        :run_resource_saved_search,
        # Pipeline store tools (spec 062)
        :list_stores,
        :get_store_entry,
        :list_store_keys,
        :delete_store_entry,
        :clear_store,
        :update_store_config,
        # Admin tools - Variables
        :list_variables,
        :get_variable,
        :create_variable,
        :update_variable,
        :delete_variable,
        # Admin tools - Auth Profiles
        :list_auth_profiles,
        :get_auth_profile,
        :create_auth_profile,
        :update_auth_profile,
        :delete_auth_profile,
        :set_auth_profile_token,
        :fetch_auth_profile_token,
        # Settings tools
        :get_tenant_settings,
        :update_tenant_basic,
        :update_tenant_masking,
        :update_tenant_recording,
        :update_tenant_protocol,
        :update_tenant_retention,
        :update_tenant_rate_limits,
        :update_tenant_pool,
        :update_tenant_storage,
        :update_tenant_connection_quota,
        :update_tenant_reverse_proxy,
        :update_tenant_testing,
        :update_tenant_tree_views,
        :update_tenant_monitor,
        :update_tenant_store,
        :update_tenant_triggers,
        :update_tenant_async,
        # Certificate tools
        :list_tenant_certificates,
        :get_tenant_certificate,
        :activate_tenant_certificate,
        :deactivate_tenant_certificate,
        :delete_tenant_certificate,
        :list_upstream_ca_certs,
        :create_upstream_ca_cert,
        :delete_upstream_ca_cert,
        :list_upstream_client_certs,
        :create_upstream_client_cert,
        :delete_upstream_client_cert,
        :activate_upstream_client_cert,
        :deactivate_upstream_client_cert,
        :list_proxy_client_certs,
        :create_proxy_client_cert,
        :generate_proxy_client_cert,
        :delete_proxy_client_cert,
        :activate_proxy_client_cert,
        :deactivate_proxy_client_cert,
        # Reverse-proxy tools
        :list_reverse_sites,
        :get_reverse_site,
        :create_reverse_site,
        :update_reverse_site,
        :delete_reverse_site,
        :list_server_certificates,
        :get_server_certificate,
        :upload_server_certificate,
        :generate_server_certificate,
        :delete_server_certificate,
        # Trusted roots and blocked certificates
        :list_trusted_roots,
        :set_trusted_root_status,
        :set_trusted_roots_options,
        :list_blocked_certificates,
        :block_certificate,
        :unblock_certificate,
        :review_removed_roots,
        :check_trusted_roots_update,
        :apply_trusted_roots_update,
        :get_tenant_trust,
        :set_tenant_root_trusted,
        :set_tenant_trust_options,
        :block_certificate_for_tenant,
        :unblock_certificate_for_tenant,
        # Super admin tools
        :list_tenants,
        :create_tenant,
        :delete_tenant,
        # Observability tools
        :search_websocket_sessions,
        :search_websocket_messages,
        :search_pipeline_executions,
        :search_certificate_errors,
        :get_passthrough_stats,
        :search_inbound_connections,
        :search_outbound_connections,
        :list_notifications,
        :acknowledge_notification,
        # Saved-search tools
        :describe_search_fields,
        :list_saved_searches,
        :get_saved_search,
        :create_saved_search,
        :update_saved_search,
        :delete_saved_search,
        :run_saved_search,
        # Metrics & Storage tools
        :get_pool_stats,
        :get_system_memory,
        :get_stream_budget,
        :get_partition_stats,
        :trigger_data_cleanup,
        # User guide tools
        :list_user_docs,
        :get_user_doc,
        :search_user_docs,
        # Observatory tools
        :list_system_test_files,
        :run_system_tests,
        :list_conformance_suites,
        :run_conformance_tests,
        :run_download_test,
        :list_load_test_options,
        :run_load_test,
        :list_observatory_targets,
        :list_observatory_schedules,
        :list_test_runs,
        :get_test_run,
        :get_test_run_failures,
        :get_test_run_metrics,
        # Session tools
        :list_my_tenants,
        :get_current_tenant,
        :switch_tenant,
        # Version history & export/import tools
        :list_test_versions,
        :list_pipeline_versions,
        :list_schema_versions,
        :list_api_definition_versions,
        :list_settings_versions,
        :compare_versions,
        :export_test,
        :export_pipeline,
        :export_record,
        :export_settings,
        :export_all,
        :import_validate,
        :import_apply,
        # The assistant's permission prompt (spec 057), form proposal
        # (spec 058) and picture proposal; McpNormalizeInput offers them to
        # conversation keys only.
        :assistant_permission,
        :propose_form_values,
        :propose_picture
        # The tools plugins add (`Pipelines.PluginTools`) are not listed:
        # McpNormalizeInput adds those of the plugins installed now.
      ],
      protocol_version_statement: "2024-11-05",
      otp_app: :alternera
  end

  # Swagger UI and OpenAPI spec - no auth required (documentation). Its
  # "Try it out" calls run as the signed-in user, by the session cookie.
  scope "/api/json" do
    pipe_through [:swagger_ui]

    get "/swaggerui", OpenApiSpex.Plug.SwaggerUI,
      path: "/api/json/open_api",
      default_model_expand_depth: 4,
      swagger_ui_js_bundle_url: "/assets/swagger-ui/swagger-ui-bundle.js",
      swagger_ui_js_standalone_preset_url: "/assets/swagger-ui/swagger-ui-standalone-preset.js",
      swagger_ui_css_url: "/assets/swagger-ui/swagger-ui.css",
      csp_nonce_assign_key: :csp_nonce
  end

  scope "/api/json" do
    pipe_through [:api_public]

    # OpenAPI spec served without auth for SwaggerUI to fetch
    forward "/open_api", AlterneraWeb.OpenApiPlug
  end

  # JSON:API - authenticated
  scope "/api/json" do
    pipe_through [:api_session, :api, :hide_disabled_features]

    forward "/", AlterneraWeb.AshJsonApiRouter
  end

  # Deep health check for an external monitoring system (bearer-token gated).
  # NOT a load-balancer probe — see HealthController's moduledoc. The trivial
  # liveness ping used by system tests lives at /api/system/health.
  scope "/", AlterneraWeb do
    pipe_through :health_api

    get "/health", HealthController, :show
  end

  # Load-balancer readiness probe: unauthenticated, no DB, no session.
  # Deliberately NOT in a pipeline — an LB probe should traverse as little as
  # possible, and every plug is another way for the check to answer something
  # other than the node's actual readiness. Excluded from force_ssl in
  # config/prod.exs so a plain-HTTP probe is not answered with a 301.
  scope "/", AlterneraWeb do
    get "/up", UpController, :show
  end

  # Asked by the web server in front of the UI before it issues a certificate
  # for a name during a handshake (deploy/Caddyfile, `on_demand_tls { ask }`):
  # 200 for a name this installation answers to, 403 otherwise. Caddy calls
  # it on http://127.0.0.1:4000 with no session, so it is outside every
  # pipeline, like /up (OnDemandTlsController).
  scope "/", AlterneraWeb do
    get "/on-demand-tls", OnDemandTlsController, :show
  end

  # A tenant's client-identity-token keys, fetched by upstreams with no session
  # and any Accept, so outside every pipeline (TokenKeysController).
  scope "/.well-known/alternera", AlterneraWeb do
    get "/:tenant_id/jwks.json", TokenKeysController, :show
  end

  # A tenant's token endpoint (client credentials): clients call it with no
  # session or CSRF token, so it sits outside every pipeline as the key set
  # does (TokenController).
  scope "/oauth", AlterneraWeb do
    post "/:tenant_id/token", TokenController, :create
  end

  # Webhook routes: the `:api` pipeline requires an API key (or session
  # user); the scenario token in the path is then resolved only inside the
  # client's tenants — see WebhookController.
  scope "/api/webhooks", AlterneraWeb do
    pipe_through [:api]

    post "/scenarios/:token", WebhookController, :trigger_scenario
  end

  # Mail forwarded to Alternera (plan 072 phase 8): the mail server hands a
  # raw message on, authenticated by the installation's shared secret in the
  # Alternera-Mail-Secret header, not by a session or key (MailInboundController).
  scope "/api/mail", AlterneraWeb do
    pipe_through [:needs_database]

    post "/inbound", MailInboundController, :create
  end

  # System API routes (tenant API key authentication)
  # Used by system tests and maintenance scripts
  # NOTE: Must come BEFORE the catch-all AshJsonApiRouter
  scope "/api/system", AlterneraWeb do
    pipe_through [:tenant_api]

    post "/refresh-settings", SystemController, :refresh_settings, private: %{saves_nothing: true}
    get "/health", SystemController, :health, private: %{works_offline: true}
    get "/pool-stats", SystemController, :pool_stats, private: %{works_offline: true}
    patch "/tenants/:id", SystemController, :update_tenant

    # Cache invalidation endpoints (used by system tests)
    post "/invalidate-pipelines-cache", SystemController, :invalidate_pipelines_cache,
      private: %{saves_nothing: true}

    post "/invalidate-tests-cache", SystemController, :invalidate_tests_cache,
      private: %{saves_nothing: true}

    post "/invalidate-all-caches", SystemController, :invalidate_all_caches,
      private: %{saves_nothing: true}

    # Tenant-specific operations
    post "/invalidate-settings-cache", SystemController, :invalidate_settings_cache,
      private: %{saves_nothing: true}

    post "/reset-rate-limits", SystemController, :reset_rate_limits,
      private: %{saves_nothing: true}

    post "/reset-connection-count", SystemController, :reset_connection_count,
      private: %{saves_nothing: true}

    get "/tenant-connection-stats/:tenant_id", SystemController, :tenant_connection_stats,
      private: %{works_offline: true}
  end

  # Trades an email and password for an API key: the command-line client's
  # `login` (ApiKeySignInController). No session, no key: the sign-in is the
  # credential, throttled as the web form is.
  scope "/api/auth", AlterneraWeb do
    pipe_through [:api_public, :needs_database]

    post "/api-keys", ApiKeySignInController, :create
  end

  # What the JSON:API cannot do for the command-line client: tenants and
  # users (super admin), a tenant key from an installation key, members by
  # email (AdminApiController).
  scope "/api/admin", AlterneraWeb do
    pipe_through [:tenant_api]

    post "/tenants", AdminApiController, :create_tenant
    post "/users", AdminApiController, :create_user
    get "/users", AdminApiController, :list_users
    post "/api-keys", AdminApiController, :create_api_key
    get "/api-keys", AdminApiController, :list_api_keys
  end

  # Export/Import API routes (tenant API key authentication)
  scope "/api/tenants/:tenant_id", AlterneraWeb do
    pipe_through [:tenant_api, :hide_disabled_features]

    # Members by email (AdminApiController)
    get "/members", AdminApiController, :list_members
    put "/members/:email", AdminApiController, :put_member
    delete "/members/:email", AdminApiController, :delete_member

    # Export
    get "/export", ExportController, :export_all
    get "/tests/export", ExportController, :export_tests
    get "/pipelines/export", ExportController, :export_pipelines
    get "/settings/export", ExportController, :export_settings
    post "/export/selection", ExportController, :export_selection, private: %{saves_nothing: true}

    # One record, `:id` its id or its name
    for {path, kind} <- [
          {"pipelines", "pipelines"},
          {"tests", "tests"},
          {"recipes", "recipes"},
          {"schemas", "schemas"},
          {"api-definitions", "api_definitions"},
          {"specs", "specs"},
          {"requests", "requests"},
          {"systems", "systems"},
          {"people", "people"}
        ] do
      get "/#{path}/:id/export", ExportController, :export_record, private: %{export_kind: kind}
    end

    # Import
    get "/import/groups", ImportController, :groups
    post "/import/validate", ImportController, :validate, private: %{saves_nothing: true}
    post "/import/apply", ImportController, :apply_import
  end

  # Test API endpoints for remote system testing.
  # Disabled by default (test_mode_enabled: false). All requests return 403
  # unless the flag is explicitly set to true. Additionally requires API key auth.
  # See TestController moduledoc for security details.
  scope "/api/test", AlterneraWeb do
    pipe_through [:tenant_api]

    # Tenant configuration
    post "/tenants/:id/configure", TestController, :configure_tenant
    post "/tenants/:id/reset", TestController, :reset_tenant
    post "/tenants/:id/passthrough", TestController, :configure_passthrough
    post "/tenants/:id/passthrough/clear", TestController, :clear_passthrough

    # Portable test identities (027, FR-050): mint/rotate basic-auth
    # clients for the tenant; credentials returned once, never persisted
    post "/tenants/:id/test-identities", TestController, :mint_test_identities

    # The tenant's active interception CA, so a containerised test client can
    # trust the certificates the proxy mints (037).
    get "/tenants/:id/ca", TestController, :tenant_ca

    # Client-certificate test identity (029): register the client's public
    # certificate against a fresh cert-authenticated client, so load and
    # system tests can exercise the secure ingress. The caller keeps the
    # private key — it is never sent here.
    post "/tenants/:id/test-client-certs", TestController, :mint_test_client_cert

    # Performance metrics
    post "/metrics/enable", TestController, :enable_metrics
    post "/metrics/disable", TestController, :disable_metrics
    get "/metrics/report", TestController, :get_metrics

    # Exchange queries
    get "/exchanges", TestController, :list_exchanges
    get "/exchanges/:id", TestController, :get_exchange

    # Pipelines compilation & evaluation
    post "/pipelines/compile-and-activate", TestController, :compile_and_activate
    post "/pipelines/deactivate-compiled", TestController, :deactivate_compiled
    get "/pipelines/evaluation-mode", TestController, :get_evaluation_mode
    get "/pipelines/compilation-status", TestController, :get_compilation_status
    get "/pipelines/engine-stats", TestController, :get_engine_stats

    # Auth & rate limiting
    post "/auth/clear-rate-limit", TestController, :clear_auth_rate_limit
    post "/auth/invalidate-client-cache", TestController, :invalidate_client_cache
    post "/auth/force-refresh-ip-cache", TestController, :force_refresh_ip_cache
    post "/rate-limiting/pause", TestController, :pause_rate_limiting
    post "/rate-limiting/resume", TestController, :resume_rate_limiting
    get "/rate-limiting/stats", TestController, :get_rate_limit_stats

    # Other test utilities
    post "/passthrough-stats/flush", TestController, :flush_passthrough_stats
    get "/pipeline-executions", TestController, :list_pipeline_executions
  end

  scope "/api" do
    pipe_through [:api, :hide_disabled_features]

    forward "/", AlterneraWeb.AshJsonApiRouter
  end

  scope "/", AlterneraWeb do
    pipe_through :browser

    auth_routes AuthController, Alternera.Accounts.User, path: "/auth"
    sign_out_route AuthController
    post "/sign-in/offline", AuthController, :sign_in_offline

    # Remove these if you'd like to use your own authentication views
    # Note: register_path is intentionally omitted to hide registration link
    # The custom live_view renders the stock page for PRO installations and a
    # single-user "admin" username form in Free mode (see SignInLive).
    sign_in_route live_view: AlterneraWeb.SignInLive,
                  reset_path: "/reset",
                  auth_routes_prefix: "/auth",
                  on_mount:
                    AlterneraWeb.runtime_aliases([
                      {AlterneraWeb.StaticVersion, :default},
                      {AlterneraWeb.LiveUserAuth, :live_no_user}
                    ]),
                  overrides: [
                    AlterneraWeb.AuthOverrides,
                    AshAuthentication.Phoenix.Overrides.Default
                  ]

    # Remove this if you do not want to use the reset password feature
    reset_route auth_routes_prefix: "/auth",
                overrides: [
                  AlterneraWeb.AuthOverrides,
                  AshAuthentication.Phoenix.Overrides.Default
                ]

    # Remove this if you do not use the confirmation strategy
    confirm_route Alternera.Accounts.User, :confirm_new_user,
      auth_routes_prefix: "/auth",
      overrides: [AlterneraWeb.AuthOverrides, AshAuthentication.Phoenix.Overrides.Default]

    # Self-service email change confirmation (see the confirm_change add-on
    # and :change_email action on Alternera.Accounts.User). `as:` must
    # differ from the :confirm_new_user route above — both otherwise build
    # the same `:auth_confirm` live_session name and collide.
    confirm_route Alternera.Accounts.User, :confirm_change,
      as: :auth_change,
      auth_routes_prefix: "/auth",
      overrides: [AlterneraWeb.AuthOverrides, AshAuthentication.Phoenix.Overrides.Default]

    # A guest's way in (plan 072 phase 9). The magic_link strategy's own
    # routes come with `auth_routes`; these are the pages around them: the
    # invitation's link, and a sign-in link from the mail (one click, so a
    # mail scanner does not use it up). Whoever is signed in, the token
    # decides who comes in, except for an account that could already sign
    # in, which accepts its invitation signed in as itself (`WelcomeLive`).
    live_session :guest_way_in,
                 AlterneraWeb.LiveSessionAuth.opts(
                   on_mount: [
                     {AlterneraWeb.OfflineGuard, :default},
                     {AlterneraWeb.StaticVersion, :default}
                   ]
                 ) do
      # Each page mounts `{LiveUserAuth, :live_user_optional}` itself: named
      # here, inside a call the router makes while compiling, it would be a
      # compile-time dependency (and a cycle through `~p`).
      live "/welcome/:token", WelcomeLive, :index
      live "/sign-in/link/:token", SignInLinkLive, :index
    end
  end

  # A guest's own pages: what the person's parts give them, read as the
  # system (AlterneraWeb.GuestAuth). Members are sent to `/`.
  scope "/", AlterneraWeb do
    pipe_through :browser

    live_session :guest_routes,
                 AlterneraWeb.LiveSessionAuth.opts(
                   on_mount: [
                     {AlterneraWeb.OfflineGuard, :default},
                     {AlterneraWeb.StaticVersion, :default}
                   ]
                 ) do
      live "/guest", GuestLive.Home, :index
      live "/guest/systems/:key", GuestLive.System, :show
      live "/guest/clients/:id", GuestLive.Client, :show
      live "/guest/requests", GuestLive.Requests, :index
      live "/guest/requests/new", GuestLive.Requests, :new
      live "/guest/requests/:id", GuestLive.Request, :show
      live "/guest/sign-in", GuestLive.SignIn, :index
      live "/guest/mail", GuestLive.Mail, :index
      live "/guest/turned-off", GuestLive.TurnedOff, :index
    end
  end

  # Other scopes may use custom stacks.
  # scope "/api", AlterneraWeb do
  #   pipe_through :api
  # end

  # Operator dashboards — always compiled, exposed at runtime via the
  # LIVE_DASHBOARD_ENABLED / OBAN_DASHBOARD_ENABLED env vars (default on in
  # dev, off elsewhere). Gated on the operator flag (is_super_admin) without
  # the PRO licensing check: infra tooling is available on every tier.
  import Phoenix.LiveDashboard.Router
  import Oban.Web.Router

  scope "/dev" do
    pipe_through [:live_dashboard_flag, :browser_operator]

    # Both dashboards render inline scripts; they carry the nonce
    # PutCspHeaders draws. Styles stay on 'unsafe-inline', so only the
    # script key is given.
    live_dashboard "/dashboard",
      metrics: AlterneraWeb.Telemetry,
      csp_nonce_assign_key: %{script: :csp_nonce}
  end

  scope "/dev" do
    pipe_through [:oban_dashboard_flag, :browser_operator]

    oban_dashboard("/oban", csp_nonce_assign_key: %{img: nil, style: nil, script: :csp_nonce})
  end

  # Swoosh mailbox preview in development
  if Application.compile_env(:alternera, :dev_routes) do
    scope "/dev" do
      pipe_through :browser_super_admin

      forward "/mailbox", Plug.Swoosh.MailboxPreview
    end
  end

  # Bootstrap/console-reset passwords must be replaced before anything else
  # is reachable (see User.must_change_password). Covers the dead render and
  # controller routes; LiveUserAuth enforces the same gate on live mounts.
  defp require_password_changed(conn, _opts) do
    user = conn.assigns[:current_user]

    # Exact path or true sub-path only — a plain prefix match would silently
    # exempt future routes like /sign-in-history from this security gate.
    exempt? =
      Enum.any?(
        ["/change-password", "/auth", "/sign-in", "/sign-out"],
        fn prefix ->
          conn.request_path == prefix or String.starts_with?(conn.request_path, prefix <> "/")
        end
      )

    if user && user.must_change_password && not exempt? do
      conn
      |> Phoenix.Controller.redirect(to: "/change-password")
      |> Plug.Conn.halt()
    else
      conn
    end
  end

  # The API pipelines' side of the same gate. A browser is sent to the change
  # form; an API client cannot follow it, so it gets a 403 saying why. Without
  # this, the session token (readable in the signed cookie) or an API key used
  # the account while the temporary password stayed in place.
  defp refuse_pending_password_change(conn, _opts) do
    actor = Ash.PlugHelpers.get_actor(conn) || conn.assigns[:current_user]

    if actor && Map.get(actor, :must_change_password) == true do
      Logger.warning(
        "[Router] refused #{conn.method} #{conn.request_path} for user #{inspect(actor.id)}: " <>
          "the account's password must be changed first"
      )

      conn
      |> Plug.Conn.put_resp_content_type("application/json")
      |> Plug.Conn.send_resp(403, ~s({"error":"Password change required"}))
      |> Plug.Conn.halt()
    else
      conn
    end
  end

  # A guest (plan 072 phase 9) has their pages under `/guest` and no API,
  # whatever the credential: the session token in their signed LiveView
  # session works as a bearer token, so `ApiSessionAuth`'s refusal of a
  # guest's cookie is not enough. API keys refuse guests in
  # `:sign_in_with_api_key` (`Preparations.RejectGuestOnlyUsers`), which
  # covers the MCP and tenant API doors.
  defp refuse_guest_actor(conn, _opts) do
    actor = Ash.PlugHelpers.get_actor(conn)

    if match?(%User{}, actor) and GuestLogins.guest_only?(actor) do
      Logger.warning(
        "[Router] refused #{conn.method} #{conn.request_path} for user #{actor.id}: a guest has no API"
      )

      conn
      |> Plug.Conn.put_resp_content_type("application/json")
      |> Plug.Conn.send_resp(403, ~s({"error":"Guests have no API"}))
      |> Plug.Conn.halt()
    else
      conn
    end
  end

  defp require_authenticated_actor(conn, _opts) do
    if Ash.PlugHelpers.get_actor(conn) do
      conn
    else
      conn
      |> Plug.Conn.put_status(:unauthorized)
      |> Plug.Conn.put_resp_content_type("application/json")
      |> Plug.Conn.send_resp(401, ~s({"error":"Unauthorized"}))
      |> Plug.Conn.halt()
    end
  end

  if Application.compile_env(:alternera, :dev_routes) do
    import AshAdmin.Router

    scope "/admin" do
      pipe_through :browser_super_admin

      ash_admin "/", domains: [Alternera.Accounts, Alternera.Proxy]
    end
  end
end
