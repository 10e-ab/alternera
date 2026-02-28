defmodule ReactiveProxyWeb.TenantShowLive do
  @moduledoc """
  LiveView for displaying and editing a single tenant's details and settings.
  Uses a tabbed interface similar to the settings page.
  """

  use ReactiveProxyWeb, :live_view
  require Logger
  alias ReactiveProxy.Accounts.ApiKey
  alias ReactiveProxy.Accounts.{ProxyUser, Tenant, UserTenantMembership}
  alias ReactiveProxy.Partition.Manager, as: PartitionManager
  alias ReactiveProxy.Proxy.HttpExchange
  alias ReactiveProxy.Settings.Defaults
  alias ReactiveProxy.SSL.{TenantCertificate, UpstreamCaCertificate}
  alias ReactiveProxy.Testing.Environment
  alias ReactiveProxy.Testing.Test
  alias ReactiveProxy.Testing.Variable

  # Tab components
  alias ReactiveProxyWeb.TenantShow.{
    ApiTab,
    CertificatesTab,
    NotificationsTab,
    ProxyUsersTab,
    SettingsTab,
    SslVerificationTab,
    StorageTab,
    UsersTab,
    VariablesTab
  }

  alias ReactiveProxyWeb.Live.Hooks.VisibilityHook
  import ReactiveProxyWeb.NotificationHelpers
  require Ash.Query

  on_mount {ReactiveProxyWeb.LiveUserAuth, :live_user_required}

  # Memory check interval (5 seconds)
  @memory_check_interval 30_000

  @impl true
  def mount(%{"id" => tenant_id} = params, _session, socket) do
    current_user = socket.assigns.current_user
    current_uri = build_tenant_uri(tenant_id, params)

    # Check if user is a super admin or tenant admin for this specific tenant
    cond do
      current_user.is_super_admin ->
        mount_tenant_page(tenant_id, current_user, socket, true, current_uri, params)

      tenant_admin_for?(current_user, tenant_id) ->
        mount_tenant_page(tenant_id, current_user, socket, false, current_uri, params)

      true ->
        socket =
          socket
          |> notify_error("You don't have permission to access this tenant page")
          |> redirect(to: ~p"/")

        {:ok, socket}
    end
  end

  defp mount_tenant_page(tenant_id, current_user, socket, is_super_admin, current_uri, params) do
    case load_tenant(tenant_id, current_user) do
      {:ok, tenant} ->
        mount_tenant_success(socket, tenant, current_user, is_super_admin, current_uri, params)

      {:error, error} ->
        mount_tenant_error(socket, tenant_id, error, is_super_admin)
    end
  end

  defp mount_tenant_success(socket, tenant, current_user, is_super_admin, current_uri, params) do
    {show_extract_form, extract_form_data} = extract_mount_cert_form_state(params)
    active_tab = params["tenants_tab"] || "settings"

    # Attach visibility hook for hibernation support
    socket =
      if connected?(socket) do
        socket
        |> VisibilityHook.attach(restart_timer: {:update_memory, @memory_check_interval})
        |> then(fn s ->
          if Application.get_env(:reactive_proxy, :show_navbar_memory, false) do
            Process.send_after(self(), :update_memory, @memory_check_interval)
          end

          s
        end)
      else
        socket
        |> assign(:tab_hidden, false)
        |> assign(:woke_from_hibernation, false)
      end

    socket =
      socket
      |> assign(:memory_usage, format_memory(get_memory()))
      |> assign_base_tenant_state(tenant, current_user, is_super_admin, current_uri, active_tab)
      |> assign_modal_states()
      |> assign_cert_form_states(show_extract_form, extract_form_data)
      # Initialize empty data assigns (will be populated by async load)
      |> assign_initial_data_states()
      # Load data asynchronously to improve mount performance
      |> load_tenant_data_async(tenant, active_tab)

    {:ok, socket}
  end

  defp mount_tenant_error(socket, tenant_id, error, is_super_admin) do
    Logger.error("Failed to load tenant #{tenant_id}: #{inspect(error)}")
    redirect_path = if is_super_admin, do: ~p"/admin", else: ~p"/"

    socket =
      socket
      |> notify_error("Tenant not found")
      |> redirect(to: redirect_path)

    {:ok, socket}
  end

  defp extract_mount_cert_form_state(params) do
    case {params["extract_host"], params["extract_port"]} do
      {host, port} when is_binary(host) and is_binary(port) ->
        {true, %{"host" => host, "port" => port}}

      {host, nil} when is_binary(host) ->
        {true, %{"host" => host, "port" => "443"}}

      _ ->
        {false, %{}}
    end
  end

  defp assign_base_tenant_state(
         socket,
         tenant,
         current_user,
         is_super_admin,
         current_uri,
         active_tab
       ) do
    socket
    |> assign(:page_title, "Tenant: #{tenant.name}")
    |> assign(:current_scope, current_user)
    |> assign(:current_user, current_user)
    |> assign(:current_uri, current_uri)
    |> assign(:query_string, get_query_string(current_uri))
    |> assign(:tenant, tenant)
    |> assign(:is_super_admin, is_super_admin)
    |> assign(:active_tab, active_tab)
    |> assign(:editing_section, nil)
    |> assign(:form_data, %{})
    |> assign(:error, nil)
    |> assign(:timezone, current_user.timezone || "UTC")
    |> assign(:defaults, Defaults.all())
  end

  defp assign_modal_states(socket) do
    socket
    |> assign(:editing_member_id, nil)
    |> assign(:editing_member_role, nil)
    |> assign(:show_add_member_modal, false)
    |> assign(:add_member_form, %{"email" => "", "role" => "log_viewer"})
    |> assign(:add_member_error, nil)
    |> assign(:show_create_proxy_user_modal, false)
    |> assign(:create_proxy_user_form, %{"display_name" => "", "auth_mode" => "basic"})
    |> assign(:create_proxy_user_error, nil)
    |> assign(:new_proxy_user, nil)
    |> assign(:show_proxy_password, false)
    |> assign(:managing_ip_user, nil)
    |> assign(:managing_ip_addresses, [])
    |> assign(:show_add_api_key_modal, false)
    |> assign(:add_api_key_form, %{"name" => "", "expires_in_days" => "30"})
    |> assign(:add_api_key_error, nil)
    |> assign(:api_key_credentials, nil)
    |> assign(:editing_proxy_user_id, nil)
    |> assign(:show_proxy_ip_modal, false)
    |> assign(:selected_proxy_user, nil)
    |> assign(:proxy_ip_addresses, [])
    |> assign(:add_ip_form, %{"ip_address" => "", "description" => ""})
    |> assign(:add_ip_error, nil)
    |> assign(:show_delete_exchanges_modal, false)
    |> assign(:exchanges_count, 0)
    |> assign(:data_stats, nil)
    |> assign(:storage_stats, %{file_count: 0, total_size_bytes: 0, total_size_mb: 0})
    |> assign(:show_cleanup_confirmation, false)
    # Environment modal state
    |> assign(:show_environment_modal, false)
    |> assign(:editing_environment, nil)
    |> assign(:environment_form, %{"name" => "", "description" => "", "color" => "#6B7280"})
    |> assign(:environment_form_error, nil)
    # Variable modal state
    |> assign(:show_variable_modal, false)
    |> assign(:editing_variable, nil)
    |> assign(:variable_form, %{
      "key" => "",
      "value" => "",
      "description" => "",
      "is_secret" => "false",
      "is_global" => "false",
      "environment_id" => nil
    })
    |> assign(:variable_form_error, nil)
  end

  defp assign_cert_form_states(socket, show_extract_form, extract_form_data) do
    socket
    |> assign(:certificates, [])
    |> assign(:has_certificates, false)
    |> assign(:show_generate_cert_form, false)
    |> assign(:show_upload_cert_form, false)
    |> assign(:selected_certificate, nil)
    |> assign(:ca_certificates, [])
    |> assign(:show_ca_cert_modal, false)
    |> assign(:selected_ca_cert, nil)
    |> assign(:show_extract_cert_form, show_extract_form)
    |> assign(:extract_form_data, extract_form_data)
    |> assign(:extracted_cert_info, nil)
    |> assign(:show_extracted_cert_review, false)
  end

  # Initialize data assigns with empty/loading states for async loading
  defp assign_initial_data_states(socket) do
    socket
    |> assign(:members, [])
    |> assign(:api_keys, [])
    |> assign(:stats, %{member_count: 0, proxy_user_count: 0, exchange_count: 0, mock_count: 0})
    |> assign(:environments, [])
    |> assign(:global_variables, [])
    |> assign(:env_variables, [])
    |> assign(:selected_env_id, nil)
    |> assign(:tenant_data_loading, true)
    |> assign(:default_partition_rows, nil)
  end

  # Load tenant data asynchronously to improve mount performance
  defp load_tenant_data_async(socket, tenant, active_tab) do
    # Only trigger async load when connected (not during static render)
    if connected?(socket) do
      send(self(), {:load_tenant_data, tenant, active_tab})
    end

    socket
    |> maybe_load_storage_stats(active_tab)
  end

  # Fetch functions that return data without socket (for async loading)
  defp fetch_tenant_users(tenant, current_user) do
    query =
      UserTenantMembership
      |> Ash.Query.filter(tenant_id == ^tenant.id)
      |> Ash.Query.select([:id, :tenant_id, :user_id, :role, :disabled, :joined_at])
      |> Ash.Query.load(user: Ash.Query.select(ReactiveProxy.Accounts.User, [:id, :email, :name]))

    case Ash.read(query, actor: current_user) do
      {:ok, results} ->
        Enum.map(results, fn member -> Map.put_new(member, :disabled, false) end)

      {:error, error} ->
        Logger.error("Failed to load tenant users: #{inspect(error)}")
        []
    end
  end

  defp fetch_api_keys(tenant, current_user) do
    query =
      ApiKey
      |> Ash.Query.filter(tenant_id == ^tenant.id)
      |> Ash.Query.select([
        :id,
        :tenant_id,
        :user_id,
        :name,
        :disabled,
        :expires_at,
        :inserted_at
      ])
      |> Ash.Query.load(user: Ash.Query.select(ReactiveProxy.Accounts.User, [:id, :email, :name]))
      |> Ash.Query.sort(inserted_at: :desc)

    case Ash.read(query, actor: current_user, tenant: tenant.id) do
      {:ok, results} ->
        results

      {:error, error} ->
        Logger.error("Failed to load API keys: #{inspect(error)}")
        []
    end
  end

  defp fetch_certificates(tenant, current_user) do
    query =
      TenantCertificate
      |> Ash.Query.for_read(:read)
      |> Ash.Query.sort(inserted_at: :desc)

    case Ash.read(query, actor: current_user, tenant: tenant.id) do
      {:ok, certs} ->
        certs

      {:error, error} ->
        Logger.error("Failed to load certificates: #{inspect(error)}")
        []
    end
  end

  defp fetch_ca_certificates(tenant, current_user) do
    query =
      UpstreamCaCertificate
      |> Ash.Query.filter(tenant_id == ^tenant.id)
      |> Ash.Query.sort(inserted_at: :desc)

    case Ash.read(query,
           domain: ReactiveProxy.SSL,
           actor: current_user,
           tenant: tenant.id
         ) do
      {:ok, certs} ->
        certs

      {:error, error} ->
        Logger.error("Failed to load CA certificates: #{inspect(error)}")
        []
    end
  end

  defp fetch_storage_stats(tenant) do
    {:ok, stats} = ReactiveProxy.BodyStorage.get_tenant_storage_stats(tenant.id)
    stats
  end

  # Async data stats loading for storage tab - runs count queries in parallel
  defp load_data_stats_async(tenant, current_user) do
    alias ReactiveProxy.Proxy.CertificateError
    alias ReactiveProxy.Proxy.PassthroughStats
    alias ReactiveProxy.Proxy.WebSocketMessage
    alias ReactiveProxy.Proxy.WebSocketSession
    alias ReactiveProxy.RoutingRules.RuleExecution
    alias ReactiveProxy.Testing.TestExecution
    import Ash.Expr

    # Define all resources to count with their configurations
    http_exchanges_retention_days =
      if tenant.http_exchanges_retention_weeks,
        do: tenant.http_exchanges_retention_weeks * 7,
        else: nil

    websocket_retention_days =
      if tenant.websocket_sessions_retention_weeks,
        do: tenant.websocket_sessions_retention_weeks * 7,
        else: nil

    rule_executions_retention_days =
      if tenant.rule_executions_retention_weeks,
        do: tenant.rule_executions_retention_weeks * 7,
        else: nil

    passthrough_stats_retention_days =
      if tenant.passthrough_stats_retention_weeks,
        do: tenant.passthrough_stats_retention_weeks * 7,
        else: nil

    certificate_errors_retention_days =
      if tenant.certificate_errors_retention_weeks,
        do: tenant.certificate_errors_retention_weeks * 7,
        else: nil

    resources = [
      {:http_exchanges, HttpExchange, http_exchanges_retention_days, :requested_at,
       tenant.http_exchanges_retention_weeks},
      {:websocket_sessions, WebSocketSession, websocket_retention_days, :connected_at,
       tenant.websocket_sessions_retention_weeks},
      {:websocket_messages, WebSocketMessage, websocket_retention_days, :timestamp,
       tenant.websocket_sessions_retention_weeks},
      {:rule_executions, RuleExecution, rule_executions_retention_days, :inserted_at,
       tenant.rule_executions_retention_weeks},
      {:passthrough_stats, PassthroughStats, passthrough_stats_retention_days, :period_start,
       tenant.passthrough_stats_retention_weeks},
      {:certificate_errors, CertificateError, certificate_errors_retention_days, :occurred_at,
       tenant.certificate_errors_retention_weeks},
      {:test_executions, TestExecution,
       if(tenant.test_executions_retention_weeks,
         do: tenant.test_executions_retention_weeks * 7,
         else: nil
       ), :inserted_at, tenant.test_executions_retention_weeks}
    ]

    # Run all count queries in parallel for better performance
    ash_stats =
      resources
      |> Task.async_stream(
        fn {key, module, retention_days, timestamp_field, retention_weeks} ->
          result =
            count_resource_stats_async(
              module,
              tenant,
              retention_days,
              timestamp_field,
              current_user
            )

          result =
            if retention_weeks do
              Map.put(result, :retention_weeks, retention_weeks)
            else
              result
            end

          {key, result}
        end,
        max_concurrency: 7,
        timeout: 30_000,
        on_timeout: :kill_task
      )
      |> Enum.reduce(%{}, fn
        {:ok, {key, result}}, acc ->
          Map.put(acc, key, result)

        {:exit, _reason}, acc ->
          acc
      end)

    # Add connection stats via raw SQL (not Ash resources)
    connection_stats =
      count_connection_stats(tenant)

    Map.merge(ash_stats, connection_stats)
  rescue
    error ->
      Logger.error("Failed to load data stats async: #{inspect(error)}")
      %{}
  end

  defp count_resource_stats_async(
         resource_module,
         tenant,
         retention_days,
         timestamp_field,
         current_user
       ) do
    alias ReactiveProxy.Proxy.WebSocketMessage
    import Ash.Expr

    is_websocket_message = resource_module == WebSocketMessage

    total_query =
      if is_websocket_message do
        resource_module
        |> Ash.Query.filter(expr(session.tenant_id == ^tenant.id))
      else
        resource_module |> Ash.Query.new()
      end

    total_count =
      if is_websocket_message do
        Ash.count!(total_query, actor: current_user)
      else
        Ash.count!(total_query, actor: current_user, tenant: tenant.id)
      end

    old_count =
      if is_nil(retention_days) || retention_days == 0 do
        0
      else
        cutoff_date =
          Date.utc_today() |> Date.add(-retention_days) |> DateTime.new!(~T[00:00:00])

        old_query =
          if is_websocket_message do
            resource_module
            |> Ash.Query.filter(
              expr(session.tenant_id == ^tenant.id and ^ref(timestamp_field) < ^cutoff_date)
            )
          else
            resource_module
            |> Ash.Query.filter(expr(^ref(timestamp_field) < ^cutoff_date))
          end

        if is_websocket_message do
          Ash.count!(old_query, actor: current_user)
        else
          Ash.count!(old_query, actor: current_user, tenant: tenant.id)
        end
      end

    %{total: total_count, old: old_count, retention_days: retention_days}
  rescue
    error ->
      Logger.warning(
        "Failed to count #{inspect(resource_module)} for tenant #{tenant.id}: #{inspect(error)}"
      )

      %{total: 0, old: 0, retention_days: retention_days}
  end

  defp count_connection_stats(tenant) do
    import Ecto.Query
    tenant_uuid = Ecto.UUID.dump!(tenant.id)

    connection_tables = [
      {:inbound_connections, :connected_at, tenant.inbound_connections_retention_weeks},
      {:outbound_connections, :connected_at, tenant.outbound_connections_retention_weeks}
    ]

    connection_tables
    |> Enum.reduce(%{}, fn {table_type, timestamp_col, retention_weeks}, acc ->
      table_name = Atom.to_string(table_type)

      total =
        from(c in table_name, where: c.tenant_id == ^tenant_uuid, select: count())
        |> ReactiveProxy.TrafficRepo.one()

      old =
        if retention_weeks && retention_weeks > 0 do
          cutoff =
            Date.utc_today()
            |> Date.add(-(retention_weeks * 7))
            |> DateTime.new!(~T[00:00:00])

          from(c in table_name,
            where: c.tenant_id == ^tenant_uuid and field(c, ^timestamp_col) < ^cutoff,
            select: count()
          )
          |> ReactiveProxy.TrafficRepo.one()
        else
          0
        end

      Map.put(acc, table_type, %{
        total: total || 0,
        old: old || 0,
        retention_weeks: retention_weeks
      })
    end)
  rescue
    error ->
      Logger.warning(
        "Failed to count connection stats for tenant #{tenant.id}: #{inspect(error)}"
      )

      %{}
  end

  defp fetch_environments_and_variables(tenant_id, current_user) do
    environments = load_environments(tenant_id, current_user)
    global_variables = load_global_variables(tenant_id, current_user)

    selected_env_id =
      case environments do
        [first | _] -> first.id
        _ -> nil
      end

    env_variables =
      if selected_env_id,
        do: load_env_variables(tenant_id, selected_env_id, current_user),
        else: []

    %{
      environments: environments,
      global_variables: global_variables,
      env_variables: env_variables,
      selected_env_id: selected_env_id
    }
  end

  defp fetch_tenant_stats(tenant, current_user) do
    exchange_count =
      try do
        HttpExchange
        |> Ash.Query.new()
        |> Ash.count!(actor: current_user, tenant: tenant.id)
      rescue
        _ -> 0
      end

    mock_count =
      try do
        Test
        |> Ash.Query.new()
        |> Ash.count!(actor: current_user, tenant: tenant.id)
      rescue
        _ -> 0
      end

    proxy_user_count =
      try do
        ProxyUser
        |> Ash.Query.filter(tenant_id == ^tenant.id)
        |> Ash.count!(actor: current_user, tenant: tenant.id)
      rescue
        _ -> 0
      end

    %{
      member_count: 0,
      proxy_user_count: proxy_user_count,
      exchange_count: exchange_count,
      mock_count: mock_count
    }
  end

  @impl true
  def handle_params(params, uri, socket) do
    active_tab = params["tenants_tab"] || socket.assigns.active_tab || "settings"
    {show_extract_form, extract_form_data} = extract_cert_form_state(params, socket)

    socket =
      socket
      |> assign(:active_tab, active_tab)
      |> assign(:current_uri, uri)
      |> assign(:show_extract_cert_form, show_extract_form)
      |> assign(:extract_form_data, extract_form_data)
      |> maybe_load_storage_stats(active_tab)

    {:noreply, socket}
  end

  defp extract_cert_form_state(params, socket) do
    case {params["extract_host"], params["extract_port"]} do
      {host, port} when is_binary(host) and is_binary(port) ->
        {true, %{"host" => host, "port" => port}}

      {host, nil} when is_binary(host) ->
        {true, %{"host" => host, "port" => "443"}}

      _ ->
        {socket.assigns[:show_extract_cert_form] || false,
         socket.assigns[:extract_form_data] || %{}}
    end
  end

  # Storage stats are loaded by the StorageTab component itself asynchronously
  # to avoid blocking the page load. The component uses Task.async_stream for
  # parallel counting. Do NOT load them here synchronously.
  defp maybe_load_storage_stats(socket, _active_tab), do: socket

  # Async data loading handler - loads tenant data in parallel after mount
  @impl true
  def handle_info({:load_tenant_data, tenant, _active_tab}, socket) do
    # Spawn parallel tasks for fast data fetches only
    tenant_id = tenant.id
    current_user = socket.assigns.current_user

    tasks = %{
      members: Task.async(fn -> fetch_tenant_users(tenant, current_user) end),
      api_keys: Task.async(fn -> fetch_api_keys(tenant, current_user) end),
      certificates: Task.async(fn -> fetch_certificates(tenant, current_user) end),
      ca_certificates: Task.async(fn -> fetch_ca_certificates(tenant, current_user) end),
      storage_stats: Task.async(fn -> fetch_storage_stats(tenant) end),
      env_data: Task.async(fn -> fetch_environments_and_variables(tenant_id, current_user) end),
      stats_base: Task.async(fn -> fetch_tenant_stats(tenant, current_user) end)
    }

    # Await all tasks with timeout
    results =
      Map.new(tasks, fn {key, task} ->
        {key, Task.await(task, 10_000)}
      end)

    # Update stats with loaded counts
    stats = %{results.stats_base | member_count: length(results.members)}

    socket =
      socket
      |> assign(:members, results.members)
      |> assign(:api_keys, results.api_keys)
      |> assign(:certificates, results.certificates)
      |> assign(:has_certificates, results.certificates != [])
      |> assign(:ca_certificates, results.ca_certificates)
      |> assign(:storage_stats, results.storage_stats)
      |> assign(:environments, results.env_data.environments)
      |> assign(:global_variables, results.env_data.global_variables)
      |> assign(:env_variables, results.env_data.env_variables)
      |> assign(:selected_env_id, results.env_data.selected_env_id)
      |> assign(:stats, stats)
      |> assign(:tenant_data_loading, false)

    {:noreply, socket}
  end

  # Component notification handlers
  def handle_info({:users_tab_notify, msg}, socket) do
    handle_component_notification(socket, msg)
  end

  def handle_info({:proxy_users_tab_notify, msg}, socket) do
    handle_component_notification(socket, msg)
  end

  def handle_info({:api_tab_notify, msg}, socket) do
    handle_component_notification(socket, msg)
  end

  def handle_info({:certificates_tab_notify, msg}, socket) do
    handle_component_notification(socket, msg)
  end

  def handle_info({:settings_tab_notify, msg}, socket) do
    handle_component_notification(socket, msg)
  end

  def handle_info({:ssl_verification_tab_notify, msg}, socket) do
    handle_component_notification(socket, msg)
  end

  def handle_info({:variables_tab_notify, msg}, socket) do
    handle_component_notification(socket, msg)
  end

  def handle_info({:storage_tab_notify, msg}, socket) do
    handle_component_notification(socket, msg)
  end

  # Async storage tab data loading - runs count queries in parallel
  def handle_info({:load_storage_tab_data, tenant_id}, socket) do
    # Verify we're still on the same tenant
    if socket.assigns.tenant.id == tenant_id do
      # Capture the LiveView PID before spawning the task
      liveview_pid = self()
      tenant = socket.assigns.tenant
      current_user = socket.assigns.current_user

      # Spawn a task to load data stats asynchronously
      Task.start(fn ->
        stats = load_data_stats_async(tenant, current_user)
        default_rows = PartitionManager.count_default_partition_rows(tenant_id)
        send(liveview_pid, {:storage_tab_data_loaded, tenant_id, stats, default_rows})
      end)
    end

    {:noreply, socket}
  end

  def handle_info({:storage_tab_data_loaded, tenant_id, stats, default_rows}, socket) do
    # Verify we're still on the same tenant before updating
    if socket.assigns.tenant.id == tenant_id do
      {:noreply,
       socket
       |> assign(:data_stats, stats)
       |> assign(:default_partition_rows, default_rows)}
    else
      {:noreply, socket}
    end
  end

  # Memory monitoring - don't reschedule if tab is hidden (allows hibernation)
  @impl true
  def handle_info(:update_memory, socket) do
    unless socket.assigns.tab_hidden do
      Process.send_after(self(), :update_memory, @memory_check_interval)
    end

    {:noreply, assign(socket, :memory_usage, format_memory(get_memory()))}
  end

  # Catch-all for unexpected messages - helps diagnose wake-up issues
  def handle_info(unexpected_msg, socket) do
    Logger.error(
      "[TenantShowLive] Received unexpected message: #{inspect(unexpected_msg, limit: 200)}"
    )

    {:noreply, socket}
  end

  defp handle_component_notification(socket, {:success, message}) do
    {:noreply, notify_success(socket, message)}
  end

  defp handle_component_notification(socket, {:error, message}) do
    {:noreply, notify_error(socket, message)}
  end

  defp handle_component_notification(socket, {:warning, message}) do
    {:noreply, notify_warning(socket, message)}
  end

  defp handle_component_notification(socket, {:tenant_updated, updated_tenant}) do
    {:noreply, assign(socket, :tenant, updated_tenant)}
  end

  defp handle_component_notification(socket, _msg) do
    {:noreply, socket}
  end

  @impl true
  def handle_event("switch_tab", %{"tab" => tab}, socket) do
    # Parse current URI to get existing query params
    uri = URI.parse(socket.assigns.current_uri)

    existing_params =
      case uri.query do
        nil -> %{}
        query -> URI.decode_query(query)
      end

    # Update tab parameter
    updated_params = Map.put(existing_params, "tenants_tab", tab)

    # Build new URI with tenant_id
    tenant_id = socket.assigns.tenant.id
    new_uri = build_tenant_uri(tenant_id, updated_params)

    {:noreply, push_patch(socket, to: new_uri)}
  end

  def handle_event("delete_tenant", _params, socket) do
    tenant = socket.assigns.tenant
    current_user = socket.assigns.current_user

    # Manual authorization check - only super admins can delete tenants
    if current_user.is_super_admin do
      # Check if tenant has any users
      query =
        UserTenantMembership
        |> Ash.Query.filter(tenant_id == ^tenant.id)
        |> Ash.Query.limit(1)

      case Ash.read(query, actor: socket.assigns.current_user) do
        {:ok, []} ->
          # No users, safe to delete
          case Ash.destroy(tenant, actor: socket.assigns.current_user) do
            :ok ->
              socket =
                socket
                |> notify_success("Tenant deleted successfully")
                |> redirect(to: ~p"/admin")

              {:noreply, socket}

            {:error, error} ->
              Logger.error("Failed to delete tenant #{tenant.id}: #{inspect(error)}")
              {:noreply, notify_error(socket, "Failed to delete tenant")}
          end

        _ ->
          {:noreply,
           notify_error(
             socket,
             "Cannot delete tenant with existing users. Remove all users first."
           )}
      end
    else
      {:noreply, notify_error(socket, "You must be a super admin to delete tenants")}
    end
  end

  def handle_event("toggle_tenant_disabled", _params, socket) do
    tenant = socket.assigns.tenant
    current_user = socket.assigns.current_user

    if current_user.is_super_admin do
      toggle_tenant_status(socket, tenant)
    else
      {:noreply, notify_error(socket, "You must be a super admin to perform this action")}
    end
  end

  def handle_event("run_gc", _params, socket) do
    :erlang.garbage_collect(self())
    {:noreply, assign(socket, :memory_usage, format_memory(get_memory()))}
  end

  # Private helper functions

  defp toggle_tenant_status(socket, tenant) do
    case Ash.update(tenant, %{disabled: !tenant.disabled},
           action: :update,
           actor: socket.assigns.current_user
         ) do
      {:ok, updated_tenant} -> handle_tenant_toggle_success(socket, tenant, updated_tenant)
      {:error, error} -> handle_tenant_toggle_error(socket, error)
    end
  end

  defp handle_tenant_toggle_success(socket, tenant, updated_tenant) do
    current_user = socket.assigns.current_user
    if updated_tenant.disabled, do: disable_tenant_cascade(updated_tenant.id, current_user)

    case load_tenant(updated_tenant.id, current_user) do
      {:ok, fresh_tenant} ->
        action = if tenant.disabled, do: "enabled", else: "disabled"

        socket =
          socket
          |> assign(:tenant, fresh_tenant)
          |> notify_success("Tenant #{action} successfully")
          |> load_api_keys(fresh_tenant)

        {:noreply, socket}

      {:error, error} ->
        Logger.error("Failed to reload tenant #{updated_tenant.id}: #{inspect(error)}")
        {:noreply, notify_error(socket, "Failed to reload tenant data")}
    end
  end

  defp handle_tenant_toggle_error(socket, error) do
    Logger.error("Failed to toggle tenant status: #{inspect(error)}")
    {:noreply, notify_error(socket, "Failed to update tenant status")}
  end

  defp load_tenant(tenant_id, current_user) do
    Ash.get(Tenant, tenant_id, actor: current_user)
  end

  defp tenant_admin_for?(user, tenant_id) do
    query =
      UserTenantMembership
      |> Ash.Query.filter(
        user_id == ^user.id and tenant_id == ^tenant_id and role == :tenant_admin
      )
      |> Ash.Query.limit(1)

    case Ash.read(query, actor: user) do
      {:ok, [_membership]} -> true
      _ -> false
    end
  end

  defp disable_tenant_cascade(tenant_id, current_user) do
    require Logger

    try do
      # Disable all API keys for this tenant using bulk_update (single query instead of N+1)
      api_key_query =
        ApiKey
        |> Ash.Query.filter(tenant_id == ^tenant_id)

      case Ash.bulk_update(api_key_query, :update, %{disabled: true},
             actor: current_user,
             return_errors?: true
           ) do
        %Ash.BulkResult{status: :success, records: records} ->
          Logger.info("Bulk disabled #{length(records || [])} API keys for tenant #{tenant_id}")

        %Ash.BulkResult{status: :error, errors: errors} ->
          Logger.error(
            "Failed to bulk disable API keys for tenant #{tenant_id}: #{inspect(errors)}"
          )

        result ->
          Logger.warning("Unexpected bulk update result for API keys: #{inspect(result)}")
      end

      # Disable all proxy users for this tenant using bulk_update (single query instead of N+1)
      proxy_user_query =
        ProxyUser
        |> Ash.Query.filter(tenant_id == ^tenant_id)

      case Ash.bulk_update(proxy_user_query, :update, %{active: false},
             actor: current_user,
             return_errors?: true
           ) do
        %Ash.BulkResult{status: :success, records: records} ->
          Logger.info(
            "Bulk disabled #{length(records || [])} proxy users for tenant #{tenant_id}"
          )

        %Ash.BulkResult{status: :error, errors: errors} ->
          Logger.error(
            "Failed to bulk disable proxy users for tenant #{tenant_id}: #{inspect(errors)}"
          )

        result ->
          Logger.warning("Unexpected bulk update result for proxy users: #{inspect(result)}")
      end
    rescue
      error ->
        Logger.error("Error in disable_tenant_cascade: #{inspect(error)}")
    end
  end

  defp load_api_keys(socket, tenant) do
    current_user = socket.assigns.current_user
    Logger.info("Loading API keys for tenant: #{tenant.id}")

    # Select only fields needed for display (exclude token hash and sensitive data)
    query =
      ApiKey
      |> Ash.Query.filter(tenant_id == ^tenant.id)
      |> Ash.Query.select([
        :id,
        :tenant_id,
        :user_id,
        :name,
        :disabled,
        :expires_at,
        :inserted_at
      ])
      |> Ash.Query.load(user: Ash.Query.select(ReactiveProxy.Accounts.User, [:id, :email, :name]))
      |> Ash.Query.sort(inserted_at: :desc)

    api_keys =
      case Ash.read(query, actor: current_user, tenant: tenant.id) do
        {:ok, results} ->
          Logger.info("Found #{length(results)} API keys")
          results

        {:error, error} ->
          Logger.error("Error loading API keys: #{inspect(error)}")
          []
      end

    assign(socket, :api_keys, api_keys)
  end

  defp build_tenant_uri(tenant_id, params) do
    # Filter out routing params (like "id") but keep other query params
    query_params =
      params
      |> Map.drop(["id"])
      |> Enum.filter(fn
        {_key, list} when is_list(list) -> list != []
        {_key, ""} -> false
        {_key, nil} -> false
        {_key, _value} -> true
      end)
      |> Enum.flat_map(fn
        {key, values} when is_list(values) ->
          Enum.map(values, fn v -> {"#{key}[]", v} end)

        {key, value} ->
          [{key, value}]
      end)

    if query_params != [] do
      "/tenants/#{tenant_id}?" <> URI.encode_query(query_params)
    else
      "/tenants/#{tenant_id}"
    end
  end

  # Helper function to extract query string from current_uri for use in navigation links
  defp get_query_string(current_uri) when is_binary(current_uri) do
    uri = URI.parse(current_uri)
    if uri.query, do: "?" <> uri.query, else: ""
  end

  defp get_query_string(_), do: ""

  # Environment and Variable loading helpers (used by async fetch)
  defp load_environments(tenant_id, current_user) do
    case Environment.by_tenant(tenant_id,
           tenant: tenant_id,
           actor: current_user
         ) do
      {:ok, environments} ->
        environments

      {:error, error} ->
        Logger.warning("Failed to load environments for tenant #{tenant_id}: #{inspect(error)}")
        []
    end
  end

  defp load_global_variables(tenant_id, current_user) do
    case Variable.by_tenant(tenant_id, tenant: tenant_id, actor: current_user) do
      {:ok, variables} ->
        Enum.filter(variables, & &1.is_global)

      {:error, error} ->
        Logger.warning(
          "Failed to load global variables for tenant #{tenant_id}: #{inspect(error)}"
        )

        []
    end
  end

  defp load_env_variables(tenant_id, environment_id, current_user) do
    case Variable.list_by_environment(environment_id,
           tenant: tenant_id,
           actor: current_user
         ) do
      {:ok, variables} ->
        variables

      {:error, error} ->
        Logger.warning(
          "Failed to load environment variables for env #{environment_id}: #{inspect(error)}"
        )

        []
    end
  end

  defp get_memory do
    {:memory, memory} = Process.info(self(), :memory)
    memory
  end

  defp format_memory(bytes) when bytes < 1024, do: "#{bytes} B"
  defp format_memory(bytes) when bytes < 1_048_576, do: "#{Float.round(bytes / 1024, 1)} KB"
  defp format_memory(bytes), do: "#{Float.round(bytes / 1_048_576, 2)} MB"
end
