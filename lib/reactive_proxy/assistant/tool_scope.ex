defmodule ReactiveProxy.Assistant.ToolScope do
  @moduledoc """
  Which of the proxy's MCP tools the assistant's conversation key may use
  (spec 057, D1 and FR-020).

  `ReactiveProxyWeb.Plugs.McpNormalizeInput` calls `narrow/3` for every MCP
  request after its feature gates. For an ordinary API key nothing changes.
  For a conversation key (an `Accounts.ApiKey` with `conversation_id`):

  * the tools in `never_for_assistant/0` are always dropped: they return a
    secret (a proxy user's password, a generated private key) or a bundle
    that has not been checked for secret content (the exports);
    `fetch_auth_profile_token` reaches out with a stored credential; the
    masking settings tool and the imports would let the assistant widen
    what it may read; and the membership, role, account and tenant tools
    change who may do what. The agent's proxy tools run without a
    permission card, so these stay with people;
  * at the tenant's `assistant_data_access` level `:config_only`, the tools
    in `traffic_tools/0` are dropped as well: everything that reads recorded
    traffic, execution history, connection logs, per-host statistics, or
    makes a live upstream call and returns its answer.

  A dropped tool is missing from `tools/list` and `tools/call` answers it as
  an unknown tool. At `:masked` and `:unmasked` the traffic tools stay;
  what they show is decided by `ReactiveProxy.MaskingAccess`, which reads
  the same level for a conversation key.

  Every declared MCP tool is classified here: traffic, never, or
  `not_traffic/0` with a reason when its name or module could suggest
  traffic. `test/reactive_proxy/assistant/tool_scope_test.exs` fails for a
  new tool that matches those patterns until it is put in one of the lists.
  """

  @traffic_tools [
    :search_http_proxy_logs,
    :get_http_exchange_body,
    :search_websocket_sessions,
    :search_websocket_messages,
    :search_inbound_connections,
    :search_outbound_connections,
    :search_certificate_errors,
    :list_pipeline_executions,
    :search_pipeline_executions,
    :list_test_executions,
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
    # Calls the real upstream and returns its answer, which may echo a
    # credential back.
    :run_pipeline_step
  ]

  @never_for_assistant [
    :fetch_auth_profile_token,
    :export_all,
    :export_settings,
    :export_pipeline,
    :export_test,
    # Return a credential in their answer (update_proxy_user mints a
    # password when it turns the password method on for a user without one).
    :create_proxy_user,
    :regenerate_proxy_user,
    :update_proxy_user,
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
    :delete_tenant
  ]

  # Tools whose name or module looks like traffic but which read none.
  @not_traffic [
    acknowledge_notification: "marks a system notice read",
    list_notifications: "system notices about the installation, not recorded traffic",
    get_stream_budget: "the HTTP/2 stream limits, configuration only",
    get_system_memory: "the machine's memory, no tenant data",
    trigger_data_cleanup: "applies retention; returns counts only",
    match_test_pipelines: "runs a request the caller writes, nothing recorded",
    get_test_run: "Observatory runs of the proxy's own test suites, not tenant traffic",
    list_test_runs: "Observatory runs of the proxy's own test suites, not tenant traffic",
    forget_pipeline_step_output: "drops a saved step output; returns nothing of it",
    get_pipelines_compilation_status: "compilation state, configuration only",
    update_tenant_connection_quota: "a settings write"
  ]

  @doc "Tools that read recorded traffic or make a live upstream call."
  @spec traffic_tools() :: [atom()]
  def traffic_tools, do: @traffic_tools

  @doc "Tools never offered to the assistant, whatever the tenant's level."
  @spec never_for_assistant() :: [atom()]
  def never_for_assistant, do: @never_for_assistant

  @doc "Tools that look like traffic tools but are not, each with the reason."
  @spec not_traffic() :: keyword(String.t())
  def not_traffic, do: @not_traffic

  @doc """
  Narrows `tools` for the authenticated `key` at the tenant's assistant
  data-access `level`. Any other key only loses `assistant_permission`,
  the assistant's own protocol tool.
  """
  @spec narrow([atom()], struct() | nil, :config_only | :masked | :unmasked) :: [atom()]
  def narrow(tools, %{conversation_id: id}, level) when is_binary(id) and is_list(tools) do
    dropped =
      case level do
        :config_only -> @never_for_assistant ++ @traffic_tools
        _masked_or_unmasked -> @never_for_assistant
      end

    Enum.reject(tools, &(&1 in dropped))
  end

  def narrow(tools, _key, _level) when is_list(tools),
    do: List.delete(tools, :assistant_permission)

  @doc "Whether `key` is a conversation key."
  @spec conversation_key?(struct() | nil) :: boolean()
  def conversation_key?(%{conversation_id: id}) when is_binary(id), do: true
  def conversation_key?(_key), do: false
end
