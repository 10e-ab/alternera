defmodule Alternera.Assistant.ToolScope do
  @moduledoc """
  Which of the proxy's MCP tools the assistant's conversation key may use
  (spec 057, D1 and FR-020).

  `AlterneraWeb.Plugs.McpNormalizeInput` calls `narrow/3` for every MCP
  request after its feature gates. Any other key only loses the assistant's
  own tools (`own_tools/0`: `assistant_permission`,
  `propose_form_values` and `propose_picture`). A conversation key (an `Accounts.ApiKey` with
  `conversation_id`) gets an allowlist, because the agent's proxy tools run
  without a permission card:

  * `offered/0` — configuration work at the user's role: pipelines, tests,
    settings, variables, auth profiles, certificates, reverse sites, drafts,
    and reading the user guide. Always offered.
  * `traffic_tools/0` — everything that reads recorded traffic, execution
    history, connection logs or per-host statistics, or makes a live
    upstream call and returns its answer. Offered at the tenant's
    `assistant_data_access` levels `:masked` and `:unmasked`, not at
    `:config_only`; what they show is decided by `Alternera.MaskingAccess`.
  * `needs_card/0` — offered, but the agent asks the user first in the
    sidebar: every delete, every tenant settings update, the tools that
    change trust or routing, every pipeline save and test or variable
    write, and the tools that send a real request from the proxy.
  * `never_for_assistant/0` — never offered: tools that return a secret or a
    bundle not checked for secrets, that would widen what the assistant may
    read, that change who may do what, or that act on the installation
    rather than the conversation's tenant.

  A tool in none of the lists is not offered to a conversation key at all:
  a new tool stays with people until someone classifies it, and
  `test/alternera/assistant/tool_scope_test.exs` fails until then. A
  dropped tool is missing from `tools/list` and `tools/call` answers it as
  an unknown tool.
  """

  alias Alternera.Pipelines.PluginTools

  @traffic_tools [
    # Per-host connection and byte counts, by system or unclaimed.
    :get_system_traffic,
    :list_unassigned_hosts,
    :search_http_proxy_logs,
    # Counts only, but filtered by the same URL, header and body text.
    :get_http_traffic_timeline,
    :get_http_exchange_body,
    :search_websocket_sessions,
    :search_websocket_messages,
    :search_inbound_connections,
    :search_outbound_connections,
    :search_certificate_errors,
    # Runs a saved search over recorded traffic.
    :run_saved_search,
    # An API definition inferred from, or checked against, the recorded
    # requests to its hosts: their paths, query names, statuses and the
    # types of their bodies, and the ids of the exchanges a check faults.
    :infer_api_definition,
    :check_api_definition_traffic,
    # Recorded requests run through a pipeline: the values that differ.
    :compare_traffic_with_pipeline,
    # A migration's differences, found in recorded requests the same way.
    :get_migration,
    :compare_migration,
    :decide_migration_differences,
    # A run's failures in words, a script's own message among them.
    :get_simulation_run,
    # The pipeline store's keys and values hold what pipelines kept of
    # requests and responses.
    :get_store_entry,
    :list_store_keys,
    :list_pipeline_executions,
    :search_pipeline_executions,
    :list_test_executions,
    # Matches mock and spy changes against recorded requests: which test a
    # request reaches is a fact about the request.
    :replay_test_changes,
    :list_scenario_executions,
    :get_passthrough_stats,
    :get_pool_stats,
    :get_partition_stats,
    :get_test_run_failures,
    :get_test_run_metrics,
    :use_recorded_pipeline_call,
    :create_pipeline_from_exchange,
    :create_test_from_exchange,
    # Runs a pipeline against a recorded exchange and returns what it saw.
    :preview_pipeline,
    :preview_editing_draft,
    # A review item's diffs and assertion results: recorded values.
    :get_review_item,
    # Calls the real upstream and returns its answer, which may echo a
    # credential back.
    :run_pipeline_step,
    # Sends a scenario's requests and returns what came back.
    :run_scenario,
    # Pipeline tests (spec 067): a test's input, stubs and expectations, a
    # run's failing values and an update's diff are recorded values.
    :get_pipeline_test,
    :create_pipeline_test,
    # The same, for every untested pipeline, from the exchanges it ran on.
    :create_pipeline_tests_from_traffic,
    :update_pipeline_test,
    :run_pipeline_tests,
    :run_pipeline_tests_on_draft,
    :accept_pipeline_test_result,
    :pipeline_test_ignorable,
    :ignore_pipeline_test_field,
    :pipeline_test_updates,
    :get_pipeline_test_run
  ]

  @never_for_assistant [
    # A pipeline as JSON: the assistant reads and writes the same pipeline
    # as text (get_pipeline_text, check_pipeline_text, save_pipeline_text),
    # the only form whose check runs its tests and its callers' tests and
    # says what a save would remove. Offering both had models pick the
    # JSON read (the assistant eval) and cost four definitions in every
    # list. External MCP clients keep them.
    :get_pipeline,
    :create_pipeline,
    :update_pipeline,
    :validate_pipeline,
    # The tenant's recipes reach the assistant through get_pipeline_guide
    # (the recipes topic and its query), and deleting one is a person's
    # call, in the tenant's Recipes tab: two tools fewer in every list.
    :list_recipes,
    :delete_recipe,
    # The cap on a tenant's trigger runs: a person's call, on the
    # Settings tab, and one tool fewer in every list.
    :update_tenant_triggers,
    # The cap on a tenant's async runs: likewise.
    :update_tenant_async,
    # Releases per environment (listing them, promoting and rolling back):
    # not offered until the tool budget (`Assistant.ContextBudget`) is
    # raised for them. External MCP clients have them.
    :list_environments,
    :promote_pipeline_release,
    :roll_back_pipeline_release,
    # Pipeline triggers: not offered until the tool budget
    # (`Assistant.ContextBudget`) is raised for them. External MCP clients
    # have them.
    :list_pipeline_triggers,
    :get_pipeline_trigger,
    :save_pipeline_trigger,
    :delete_pipeline_trigger,
    :run_pipeline_trigger_now,
    # The whole file of a release, recorded values with it.
    :export_pipeline_release,
    # Suggestions on a message wait for a person; the assistant changes a
    # request itself (update_request), and every change is kept in its
    # history. External MCP clients still suggest.
    :suggest_answers,
    :fetch_auth_profile_token,
    :export_all,
    :export_settings,
    :export_pipeline,
    :export_record,
    :export_test,
    # Return a credential in their answer (update_client mints a
    # password when it turns the password method on for a user without one).
    :create_client,
    :regenerate_client,
    :update_client,
    :create_client_api_key,
    # Takes a secret, which the assistant should never be told.
    :add_client_secret,
    :generate_proxy_client_cert,
    # Would widen what the assistant may read: its own tenant's
    # assistant_data_access and the mask and redaction lists, or a settings
    # import carrying them (Validations.NotByAssistant refuses those writes
    # as well, whatever the path).
    :update_tenant_masking,
    :import_validate,
    :import_apply,
    # Change who may do what: memberships, roles, accounts, tenants. The
    # agent's tools are pre-approved (no card), so these stay with people.
    :add_tenant_member,
    :update_member_role,
    :remove_tenant_member,
    :create_user,
    :update_user_admin_status,
    :create_tenant,
    :delete_tenant,
    # Installation-wide, beyond the conversation's tenant: the user
    # directory and the tenant list, the Observatory's runs of the proxy's
    # own system, load and conformance suites.
    :search_users,
    :list_tenants,
    # The installation's trusted roots and blocklist: every tenant's
    # upstream trust.
    :list_trusted_roots,
    :set_trusted_root_status,
    :set_trusted_roots_options,
    :list_blocked_certificates,
    :block_certificate,
    :unblock_certificate,
    :review_removed_roots,
    :check_trusted_roots_update,
    :apply_trusted_roots_update,
    :run_system_tests,
    :run_load_test,
    :run_conformance_tests,
    :run_download_test,
    # Deletes recorded data at once, past the tenant's own schedule.
    :trigger_data_cleanup,
    # The conversation's tenant changes only from the sidebar (the key is
    # pinned and the server re-mints it).
    :switch_tenant
  ]

  # The assistant's own tools: the permission prompt, the form proposal
  # (spec 058) and the picture proposal, which write nothing and fill a
  # form or the picture dialog only on the user's click. Never offered to
  # any other key: a client outside the browser cannot use them.
  @own_tools [:assistant_permission, :propose_form_values, :propose_picture]

  # Configuration work at the user's role, offered at every level.
  @offered [
    # Prepares a settings form for the user to check and save (spec 058).
    :propose_form_values,
    # Prepares a system's or a person's picture the same way.
    :propose_picture,
    # Pipelines, drafts and their versions
    :list_pipelines,
    # Search and references across every pipeline: configuration, and
    # tests as get_pipeline_text shows them (no recorded answer).
    :grep_pipelines,
    :find_pipeline_references,
    :lint_pipelines,
    # Where pipelines spend time and reductions, per step: counts, times,
    # step ids and exchange ids, never a recorded value.
    :explain_exchange_performance,
    :get_pipeline_performance,
    :find_costly_exchanges,
    # Several pipelines as one: previews save nothing; the save asks.
    :check_pipeline_changes,
    :rename_in_pipelines,
    :replace_in_pipelines,
    :extract_pipeline,
    :inline_pipeline,
    :save_pipeline_changes,
    # Migrations: who answers where, with counts and no recorded value.
    :list_migrations,
    :create_migration,
    :update_migration,
    :switch_migration,
    # Simulations: what is sent by name, method and host, and counts. A stop
    # is its user's own run alone.
    :list_simulations,
    :get_simulation,
    :list_saved_requests,
    :save_simulation,
    :start_simulation,
    :stop_simulation_run,
    :list_simulation_runs,
    # Pipeline tests (spec 067) that answer no recorded value.
    :list_pipeline_tests,
    :list_pipeline_releases,
    :create_pipeline_release,
    :activate_pipeline_release,
    :discard_pipeline_release,
    :set_pipeline_release_control,
    :delete_pipeline_test,
    :pipeline_test_history,
    :check_pipeline_test_staleness,
    :update_pipeline_test_answer,
    :ignore_pipeline_test_update_field,
    :dismiss_pipeline_test_update,
    :list_pipeline_test_runs,
    :list_pipeline_test_schedules,
    :set_pipeline_test_schedule,
    :update_pipeline_test_schedule,
    :delete_pipeline_test_schedule,
    :delete_pipeline,
    :describe_pipelines,
    :list_pipeline_plugins,
    :get_pipeline_guide,
    :get_pipeline_text,
    :check_pipeline_text,
    :save_pipeline_text,
    # What a pipeline, its wrappers and the proxy may answer: statuses,
    # step ids and reasons, never a recorded value.
    :get_pipeline_responses,
    :save_recipe,
    :match_test_pipelines,
    :forget_pipeline_step_output,
    :compile_pipelines,
    :get_pipelines_compilation_status,
    :activate_compiled_pipelines,
    :deactivate_compiled_pipelines,
    :list_editing_sessions,
    :join_editing_session,
    :get_editing_changes,
    :apply_editing_ops,
    :apply_editing_text,
    :focus_editing_session,
    :commit_editing_session,
    :leave_editing_session,
    # A draft's preview without a recorded value: the match, each step's
    # outcome and error type, how each phase stopped.
    :preview_editing_draft_outcomes,
    # The tenant's shared test review. Proposing only leaves a suggestion
    # for a person to take; applying writes at once, so it asks first.
    :list_review_items,
    :join_review_session,
    :get_review_changes,
    :focus_review_item,
    :propose_review_verdict,
    :apply_review_verdict,
    :leave_review_session,
    :list_dismissed_changes,
    :restore_dismissed_change,
    :list_pipeline_versions,
    :list_test_versions,
    # The schema registry and the API definitions: their texts, the
    # pipelines that use them and the drift between the two (no recorded
    # traffic). Generate writes a document from the pipelines and saves
    # nothing.
    :list_schemas,
    :get_schema,
    :list_schema_versions,
    # Formats the text it is given; reads and writes nothing.
    :format_yaml,
    :list_api_definitions,
    :get_api_definition,
    :get_api_definition_drift,
    :get_api_definition_drift_fixes,
    :check_api_definition_drift_fixes,
    :generate_api_definition,
    :list_api_definition_versions,
    :list_api_definition_releases,
    :list_api_examples,
    :get_api_example,
    # Makes text from the schemas; writes nothing.
    :generate_api_example,
    # Their writes ask first (`card_groups/0`, writes and deletes).
    :save_schema,
    :delete_schema,
    :save_api_definition,
    :import_api_definition,
    :add_pipeline_to_api_definition,
    :apply_api_definition_drift_fixes,
    :release_api_definition,
    :make_api_definition_version_active,
    :delete_api_definition,
    :save_api_example,
    :delete_api_example,
    :list_settings_versions,
    :compare_versions,
    # Tests and scenarios
    :list_tests,
    :get_test,
    :get_test_guide,
    :create_test,
    :update_test,
    :delete_test,
    # Search, references and lint across every mock and spy, as get_test
    # shows them (masked); lint reads execution counts, not executions.
    :grep_tests,
    :find_test_references,
    :lint_tests,
    # Several tests as one: previews save nothing; the save asks.
    :check_test_changes,
    :rename_in_tests,
    :replace_in_tests,
    :save_test_changes,
    :list_scenarios,
    :get_scenario,
    :create_scenario,
    :update_scenario,
    :delete_scenario,
    # Tenant settings (masking is in the never list)
    :get_tenant_settings,
    :update_tenant_basic,
    :update_tenant_connection_quota,
    :update_tenant_monitor,
    :update_tenant_store,
    :update_tenant_pool,
    :update_tenant_protocol,
    :update_tenant_rate_limits,
    :update_tenant_recording,
    :update_tenant_retention,
    :update_tenant_reverse_proxy,
    :update_tenant_storage,
    :update_tenant_testing,
    :update_tenant_tree_views,
    # The pipeline store (spec 062): settings and housekeeping; reading
    # keys and values is a traffic tool
    :list_stores,
    :delete_store_entry,
    :clear_store,
    :update_store_config,
    # Variables, auth profiles and clients (secrets masked in reads)
    :list_variables,
    :get_variable,
    # Resource packages' reference data (spec 069): configuration, not
    # traffic; the writes ask first (`@card_groups`).
    :list_resources,
    :query_resource_records,
    :get_resource_record,
    :create_resource_record,
    :update_resource_record,
    :delete_resource_record,
    :list_resource_changes,
    :run_resource_calculation,
    # The Resources page's searches over those records: the fields, and
    # its saved searches (own and shared, as the traffic ones are).
    :describe_resource_search_fields,
    :list_resource_saved_searches,
    :get_resource_saved_search,
    :create_resource_saved_search,
    :update_resource_saved_search,
    :delete_resource_saved_search,
    :run_resource_saved_search,
    :create_variable,
    :update_variable,
    :delete_variable,
    :list_auth_profiles,
    :get_auth_profile,
    :create_auth_profile,
    :update_auth_profile,
    :delete_auth_profile,
    :set_auth_profile_token,
    :list_clients,
    :delete_client,
    :list_client_api_keys,
    :update_client_api_key,
    :delete_client_api_key,
    :list_trusted_issuers,
    :create_trusted_issuer,
    :update_trusted_issuer,
    :delete_trusted_issuer,
    :list_usage_plans,
    :create_usage_plan,
    :update_usage_plan,
    :delete_usage_plan,
    # The system registry (spec 070): the configuration around the
    # tenant's pipelines, read and written at the user's role. Nothing of it
    # reaches live traffic; its deletes ask first.
    :list_systems,
    :get_system,
    :create_system,
    :update_system,
    :delete_system,
    :add_system_endpoint,
    :update_system_endpoint,
    :delete_system_endpoint,
    :dismiss_hosts,
    :restore_hosts,
    # Specs: what the tenant's integrations do today, read and written at
    # the user's role. The assistant asks a scenario's question, links
    # tests and links what a spec points at on its own; what changes or
    # removes what a spec says asks first (the card groups below).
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
    # People and their parts in systems (plan 072 phase 2).
    :list_people,
    :get_person,
    :create_person,
    :update_person,
    :delete_person,
    :set_person_part,
    # Requests (spec 071, plan 072 phase 3): types and the requests filed
    # against them, read and written at the user's role (the resources'
    # policies). Nothing of it reaches live traffic, and none of them deletes.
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
    # Conversation and documents of requests, systems and people (plan 072
    # phase 4): any member reads and adds.
    :list_messages,
    :add_message,
    :list_documents,
    :read_document,
    :write_page,
    # Tasks and the builder's plan (plan 072 phase 5): any member keeps the
    # task list; plan_request is the request's builder's or an admin's.
    :list_tasks,
    :add_task,
    :update_task,
    :start_task,
    :finish_task,
    # The pipeline revisions made for a task: any member reads; linking
    # and unlinking are a tenant admin's (`Work.PipelineChange`).
    :list_pipeline_changes,
    :link_pipeline_change,
    :unlink_pipeline_change,
    :plan_request,
    # Alerts (plan 072 phase 6): any member reads, raises and works on
    # them; alert_rules, own_alert_rules and save_own_alert_rule change
    # what raises alerts only for a tenant admin.
    :list_alerts,
    :get_alert,
    :raise_alert,
    :update_alert,
    :alert_rules,
    :own_alert_rules,
    :save_own_alert_rule,
    # Solved before (plan 072 phase 7): the assistant searches and drafts;
    # what it drafts waits for a person's check.
    :search_solved_before,
    :get_solved_before,
    :draft_solved_before,
    :get_client_usage,
    :reset_client_usage,
    :list_client_jwt_subjects,
    :create_client_jwt_subject,
    :delete_client_jwt_subject,
    :get_token_signing_keys,
    :rotate_token_signing_key,
    :list_tenant_members,
    # Certificates and reverse sites (key material is write-only)
    :list_tenant_certificates,
    :get_tenant_certificate,
    :activate_tenant_certificate,
    :deactivate_tenant_certificate,
    :delete_tenant_certificate,
    :list_proxy_client_certs,
    :create_proxy_client_cert,
    :activate_proxy_client_cert,
    :deactivate_proxy_client_cert,
    :delete_proxy_client_cert,
    :list_upstream_ca_certs,
    :create_upstream_ca_cert,
    :delete_upstream_ca_cert,
    # The tenant's own narrowing of the installation's trusted roots
    :get_tenant_trust,
    :set_tenant_root_trusted,
    :set_tenant_trust_options,
    :block_certificate_for_tenant,
    :unblock_certificate_for_tenant,
    :list_upstream_client_certs,
    :create_upstream_client_cert,
    :activate_upstream_client_cert,
    :deactivate_upstream_client_cert,
    :delete_upstream_client_cert,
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
    # The Search page's saved searches (own and shared; running one is a
    # traffic tool)
    :describe_search_fields,
    :list_saved_searches,
    :get_saved_search,
    :create_saved_search,
    :update_saved_search,
    :delete_saved_search,
    # Session, notices, the machine and the Observatory's read side
    :get_current_tenant,
    :list_my_tenants,
    :list_notifications,
    :acknowledge_notification,
    :get_stream_budget,
    :get_system_memory,
    :list_test_runs,
    :get_test_run,
    :list_system_test_files,
    :list_load_test_options,
    :list_conformance_suites,
    :list_observatory_targets,
    :list_observatory_schedules,
    # The user guide: the same for everyone, no tenant data
    :list_user_docs,
    :get_user_doc,
    :search_user_docs
  ]

  # Offered, but asked first through the permission card, in the groups a
  # tenant admin and a member may let run without one (`card_groups/0`,
  # `Alternera.Assistant.AutoApprove`). An explicit list, not a name
  # match: tool_scope_test.exs fails for a new delete-like or settings tool
  # that is not on it, and for a card tool in no group or in two.
  @card_groups [
    # Saves that take effect on live traffic, or that later conversations
    # copy.
    writes: [
      # Pipeline saves: while the tenant runs interpreted (the default) a
      # saved pipeline serves traffic at once. Edits inside a draft
      # (apply_editing_ops) stay pre-approved; only the save goes live.
      :save_pipeline_text,
      :save_pipeline_changes,
      :commit_editing_session,
      :create_pipeline_release,
      :activate_pipeline_release,
      # A tenant recipe is what the assistant copies in every conversation
      # of the tenant after it: the user sees it before it is kept.
      :save_recipe,
      # Live at once as well: an enabled mock or spy answers real clients, and
      # a variable is read by live pipelines and auth profiles.
      :create_test,
      :update_test,
      :save_test_changes,
      # A review verdict is the save: no draft, and a dismissal hides the
      # change from later checks. Restoring one writes at once too.
      :apply_review_verdict,
      :restore_dismissed_change,
      :create_variable,
      :update_variable,
      # A resource record: pipelines and API clients read it at once.
      :create_resource_record,
      :update_resource_record,
      # A schema or an API definition: live pipelines' Validate JSON and
      # Validate API definition steps read the saved one at once.
      :save_schema,
      :save_api_definition,
      :release_api_definition,
      :make_api_definition_version_active,
      :import_api_definition,
      :add_pipeline_to_api_definition,
      :apply_api_definition_drift_fixes,
      # An example: steps that serve the stored definition read it at once.
      :save_api_example,
      # The same, made from a recorded exchange: both create enabled records.
      :create_test_from_exchange,
      :create_pipeline_from_exchange,
      # Pipeline test writes (spec 067): a test, its verdicts, its saved
      # answers and its schedules. A run only stores its result: no card.
      :create_pipeline_test,
      :create_pipeline_tests_from_traffic,
      :update_pipeline_test,
      :accept_pipeline_test_result,
      :ignore_pipeline_test_field,
      :update_pipeline_test_answer,
      :ignore_pipeline_test_update_field,
      :dismiss_pipeline_test_update,
      :set_pipeline_test_schedule,
      :update_pipeline_test_schedule,
      # A person's decision about their request (submit it, start building):
      # the assistant asks before it moves one.
      :submit_request,
      :change_request_status,
      # A spec says what a pipeline must keep doing: a person sees a
      # change to what it says before it is kept, and a test taken off a
      # scenario (or a pipeline off a spec, its tests with it) takes proof
      # away.
      :save_spec,
      :save_spec_scenario,
      :save_spec_flow,
      :save_spec_data,
      :undo_spec_change,
      # A migration's pipeline answers no client until the switch, so tying
      # one to it takes it from live traffic; a decision hides a difference.
      :create_migration,
      :update_migration,
      :decide_migration_differences,
      # What the next run sends, and to which systems.
      :save_simulation,
      :unlink_spec,
      :unlink_scenario_test
    ],
    # Deletes: none can be taken back.
    deletes: [
      :discard_pipeline_release,
      :delete_pipeline,
      :delete_test,
      :delete_scenario,
      :remove_spec_scenario,
      :remove_spec_flow,
      :remove_spec_data,
      :delete_spec,
      :delete_request,
      :discard_pipeline_draft,
      :delete_variable,
      :delete_resource_record,
      :delete_auth_profile,
      :delete_client,
      :delete_client_api_key,
      :delete_trusted_issuer,
      :delete_usage_plan,
      :delete_system,
      :delete_system_endpoint,
      :delete_person,
      :delete_client_jwt_subject,
      :delete_tenant_certificate,
      :delete_proxy_client_cert,
      :delete_upstream_ca_cert,
      :delete_upstream_client_cert,
      :delete_reverse_site,
      :delete_server_certificate,
      :delete_saved_search,
      :delete_resource_saved_search,
      :delete_schema,
      :delete_api_definition,
      :delete_api_example,
      :delete_store_entry,
      :clear_store,
      :delete_pipeline_test,
      :delete_pipeline_test_schedule
    ],
    # Tenant settings
    settings: [
      :update_store_config,
      :update_tenant_basic,
      :update_tenant_connection_quota,
      :update_tenant_monitor,
      :update_tenant_store,
      :update_tenant_pool,
      :update_tenant_protocol,
      :update_tenant_rate_limits,
      :update_tenant_recording,
      :update_tenant_retention,
      :update_tenant_reverse_proxy,
      :update_tenant_storage,
      :update_tenant_testing,
      :update_tenant_tree_views
    ],
    # Trust, access and routing: which certificates and CAs are trusted or
    # presented, which clients get in and how far, which hostnames the
    # proxy answers, which compiled version serves traffic, which token an
    # auth profile sends upstream.
    trust: [
      # Release control decides whether a save is live at once
      :set_pipeline_release_control,
      # Who answers clients, asked each time (`RequestWork.always_asks?/3`)
      :switch_migration,
      :update_client_api_key,
      # A new issuer's tokens, or a subject mapped to a client, sign
      # clients in; a new plan sets their limits
      :create_trusted_issuer,
      :update_trusted_issuer,
      :create_usage_plan,
      :update_usage_plan,
      :create_client_jwt_subject,
      :reset_client_usage,
      :rotate_token_signing_key,
      :create_upstream_ca_cert,
      :create_upstream_client_cert,
      # Turning a root back on, unblocking, or letting removed roots be
      # trusted again widens what the tenant trusts
      :set_tenant_root_trusted,
      :set_tenant_trust_options,
      :unblock_certificate_for_tenant,
      # Blocking narrows it, but an intermediate's or a root's fingerprint
      # stops the tenant's calls to every host under it
      :block_certificate_for_tenant,
      # A client certificate that may then authenticate to the proxy
      :create_proxy_client_cert,
      :upload_server_certificate,
      :generate_server_certificate,
      :activate_tenant_certificate,
      :deactivate_tenant_certificate,
      :activate_proxy_client_cert,
      :deactivate_proxy_client_cert,
      :activate_upstream_client_cert,
      :deactivate_upstream_client_cert,
      :create_reverse_site,
      :update_reverse_site,
      :activate_compiled_pipelines,
      :deactivate_compiled_pipelines,
      :set_auth_profile_token,
      # These set the same token, and also the hosts it is sent to and where
      # it is fetched from: pre-approving them would bypass the card above.
      :create_auth_profile,
      :update_auth_profile
    ],
    # Real outbound calls from the proxy's position on the network, whose
    # answer goes back to the agent: the agent can set their target without
    # a card, so these ask before anything is sent.
    # And what ends in a mail to someone: an alert or a message goes, in the
    # agent's words, to the people with a part in the system it is about,
    # and a person's address and parts say who that is.
    outbound: [
      # Where the pipeline answers, it sends copies of clients' requests to
      # the old platform.
      :compare_migration,
      # A load, asked each time (`RequestWork.always_asks?/3`)
      :start_simulation,
      :run_scenario,
      :run_pipeline_step,
      :raise_alert,
      :update_alert,
      :add_message,
      :create_person,
      :update_person,
      :set_person_part
    ]
  ]

  @needs_card Enum.flat_map(@card_groups, &elem(&1, 1))

  # What plugins add (`Plugin.Provisional.Tools`, `Pipelines.PluginTools`),
  # placed by the access each declares: `:config` and `:editing` offered,
  # `:data` with the traffic tools, `:card` offered and in the writes group. Read when called,
  # not into the lists above, so this module does not recompile with every
  # plugin.
  defp plugin(access), do: PluginTools.names(access)

  # The verbs of the tools that only read: everything else may write.
  @read_prefixes ~w(list_ get_ search_ query_ check_ describe_ lint_ grep_ explain_ preview_
                    find_ export_ format_ compare_ validate_ match_ fetch_ infer_ focus_ join_
                    leave_ propose_ pipeline_test_history)

  # Tools named like a read that store something a page shows: the pending
  # updates a staleness check finds, the token state a forced fetch leaves.
  @writes_named_as_reads ~w(check_pipeline_test_staleness fetch_auth_profile_token)
  # And the other way round: a resource calculation reads the records and
  # changes nothing (`Mcp.ResourceTools` runs only read-only actions), and
  # neither does running a saved resource search.
  @reads_named_as_writes ~w(run_resource_calculation run_resource_saved_search)

  @doc """
  Whether the tool `name` may change what a page shows: any tool but the
  ones that only read (`list_`, `get_`, `search_` and the like). `name` may
  carry the MCP server's prefix (`mcp__alternera__create_pipeline`). The
  assistant's sidebar refreshes the page after a turn that ran one
  (`AlterneraWeb.Live.Hooks.AssistantHook`); a tool wrongly taken for a
  write only costs a refresh.
  """
  @spec write_tool?(String.t() | atom() | nil) :: boolean()
  def write_tool?(nil), do: false
  def write_tool?(name) when is_atom(name), do: write_tool?(Atom.to_string(name))

  def write_tool?(name) when is_binary(name) do
    tool = name |> String.split("__") |> List.last()

    tool in @writes_named_as_reads or
      (tool not in Enum.map(@own_tools, &Atom.to_string/1) and
         tool not in @reads_named_as_writes and
         String.match?(tool, ~r/^[a-z][a-z0-9_]*$/) and
         not String.starts_with?(tool, @read_prefixes))
  end

  @doc "Tools that read recorded traffic or make a live upstream call."
  @spec traffic_tools() :: [atom()]
  def traffic_tools, do: @traffic_tools ++ plugin(:data)

  @doc "Tools never offered to the assistant, whatever the tenant's level."
  @spec never_for_assistant() :: [atom()]
  def never_for_assistant, do: @never_for_assistant

  @doc """
  Offered tools that still ask the user first, through the permission card:
  every delete, every update of the tenant's settings, the tools that
  change trust or routing (certificates and CAs, reverse sites, the active
  compiled pipelines, auth profiles and their tokens), every pipeline,
  test and variable write that takes effect on live traffic, the tools
  that send a real request from the proxy, and those that end in a mail to
  someone. A delete cannot be
  taken back; the others change how the tenant's traffic is handled or
  whom it trusts, or reach other hosts from the proxy's position on the
  network. Recorded traffic the agent reads could try to talk it into any
  of them. The launcher pre-approves every other offered or traffic tool
  (`Alternera.Assistant.Agent.Claude`).
  """
  @spec needs_card() :: [atom()]
  def needs_card, do: @needs_card ++ plugin(:card)

  @doc """
  `needs_card/0` in its groups, in order: `:writes` (saves that go live),
  `:deletes`, `:settings` (the tenant's settings), `:trust` (trust, access
  and routing) and `:outbound` (requests sent from the proxy, and what mails someone). Each card
  tool is in exactly one. `Alternera.Assistant.AutoApprove` lets a
  group run without a card.
  """
  @spec card_groups() :: [{atom(), [atom()]}]
  def card_groups,
    do: Keyword.update!(@card_groups, :writes, &(&1 ++ plugin(:card)))

  @doc "The group of a card tool, or nil for a tool that needs no card."
  @spec card_group(atom()) :: atom() | nil
  for {group, tools} <- @card_groups, tool <- tools do
    def card_group(unquote(tool)), do: unquote(group)
  end

  def card_group(tool), do: if(tool in plugin(:card), do: :writes)

  # Allowed without a card but for one argument (`RequestWork.always_asks?/3`:
  # `pipeline_itself`, `without_plan`), so the conversation's server is asked
  # about every call and answers the others at once.
  @asks_by_argument [
    :create_pipeline_draft,
    :join_editing_session,
    :apply_editing_ops,
    :apply_editing_text
  ]

  @doc "The tools that need a card only for what a call's arguments say."
  @spec asks_by_argument() :: [atom()]
  def asks_by_argument, do: @asks_by_argument

  @doc "The offered and traffic tools that run without a card, whatever a call says."
  @spec pre_approved() :: [atom()]
  def pre_approved, do: (offered() ++ traffic_tools()) -- (needs_card() ++ asks_by_argument())

  @doc "Configuration tools offered to the assistant at every level."
  @spec offered() :: [atom()]
  def offered, do: @offered ++ plugin(:config) ++ plugin(:editing) ++ plugin(:card)

  @doc "The assistant's own tools, which no other key is offered."
  @spec own_tools() :: [atom()]
  def own_tools, do: @own_tools

  @doc """
  Narrows `tools` for the authenticated `key` at the tenant's assistant
  data-access `level`. A conversation key keeps only `offered/0`, the
  traffic tools when the level allows traffic, and `assistant_permission`;
  any other key only loses the assistant's own tools (`own_tools/0`).
  """
  @spec narrow([atom()], struct() | nil, :config_only | :masked | :unmasked) :: [atom()]
  def narrow(tools, %{conversation_id: id}, level) when is_binary(id) and is_list(tools) do
    allowed =
      case level do
        :config_only -> [:assistant_permission | offered()]
        _masked_or_unmasked -> [:assistant_permission | offered() ++ traffic_tools()]
      end

    Enum.filter(tools, &(&1 in allowed))
  end

  def narrow(tools, _key, _level) when is_list(tools),
    do: tools -- @own_tools

  @doc "Whether `key` is a conversation key."
  @spec conversation_key?(struct() | nil) :: boolean()
  def conversation_key?(%{conversation_id: id}) when is_binary(id), do: true
  def conversation_key?(_key), do: false
end
