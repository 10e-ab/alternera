defmodule ReactiveProxyWeb.TenantShow.StorageTab do
  @moduledoc """
  LiveComponent for managing storage retention and cleanup in tenant page.
  Handles retention policies, storage cleanup, and data deletion operations.
  """

  use ReactiveProxyWeb, :live_component
  require Logger
  require Ash.Query
  import Ash.Expr

  alias ReactiveProxy.Accounts.Tenant
  alias ReactiveProxy.Proxy.CertificateError
  alias ReactiveProxy.Proxy.{HttpExchange, PassthroughStats, WebSocketMessage, WebSocketSession}
  alias ReactiveProxy.RoutingRules.RuleExecution
  alias ReactiveProxy.Settings
  alias ReactiveProxy.Settings.Defaults
  alias ReactiveProxy.Testing.TestExecution
  alias ReactiveProxy.Workers.DataCleanupWorker

  @impl true
  def mount(socket) do
    socket =
      socket
      |> assign(:editing_section, nil)
      |> assign(:form_data, %{})
      |> assign(:error, nil)
      |> assign(:data_stats, nil)
      |> assign(:data_stats_loading, true)
      |> assign(:storage_stats, %{})
      |> assign(:show_cleanup_confirmation, false)
      |> assign(:show_delete_exchanges_modal, false)
      |> assign(:exchanges_count, 0)
      |> assign(:retention_min_weeks, Defaults.retention_min_weeks())
      |> assign(:retention_max_weeks, Defaults.retention_max_weeks())
      |> assign(:default_partition_rows, nil)

    {:ok, socket}
  end

  @impl true
  def update(%{tenant: tenant, current_user: current_user} = assigns, socket) do
    # Check if we need to trigger async data loading
    needs_data_load =
      socket.assigns[:data_stats] == nil and
        assigns[:data_stats] == nil and
        Map.get(socket.assigns, :tenant_id) != tenant.id

    # Trigger async load if needed (parent will handle this)
    if needs_data_load do
      send(self(), {:load_storage_tab_data, tenant.id})
    end

    # Use data_stats from parent if provided
    data_stats = assigns[:data_stats] || socket.assigns[:data_stats]
    data_stats_loading = is_nil(data_stats)

    default_partition_rows =
      assigns[:default_partition_rows] || socket.assigns[:default_partition_rows]

    socket =
      socket
      |> assign(:tenant, tenant)
      |> assign(:tenant_id, tenant.id)
      |> assign(:current_user, current_user)
      |> assign(:is_super_admin, assigns[:is_super_admin] || false)
      |> assign(:data_stats, data_stats)
      |> assign(:data_stats_loading, data_stats_loading)
      |> assign(:default_partition_rows, default_partition_rows)

    # Load storage stats (file stats - this is fast)
    socket =
      if Map.get(socket.assigns, :storage_stats) == %{} do
        load_storage_stats(socket)
      else
        socket
      end

    {:ok, socket}
  end

  @impl true
  def handle_event("edit_section", %{"section" => section}, socket) do
    form_data = build_section_form_data(section, socket.assigns.tenant)

    socket =
      socket
      |> assign(:editing_section, section)
      |> assign(:form_data, form_data)
      |> assign(:error, nil)

    {:noreply, socket}
  end

  def handle_event("cancel_edit", _params, socket) do
    socket =
      socket
      |> assign(:editing_section, nil)
      |> assign(:form_data, %{})
      |> assign(:error, nil)

    {:noreply, socket}
  end

  def handle_event("save_retention_policies", params, socket) do
    tenant = socket.assigns.tenant
    current_user = socket.assigns.current_user

    update_params = %{
      http_exchanges_retention_weeks:
        parse_integer_field(params["http_exchanges_retention_weeks"]),
      websocket_sessions_retention_weeks:
        parse_integer_field(params["websocket_sessions_retention_weeks"]),
      rule_executions_retention_weeks:
        parse_integer_field(params["rule_executions_retention_weeks"]),
      test_executions_retention_weeks:
        parse_integer_field(params["test_executions_retention_weeks"]),
      passthrough_stats_retention_weeks:
        parse_integer_field(params["passthrough_stats_retention_weeks"]),
      certificate_errors_retention_weeks:
        parse_integer_field(params["certificate_errors_retention_weeks"]),
      performance_metrics_retention_weeks:
        parse_integer_field(params["performance_metrics_retention_weeks"]),
      inbound_connections_retention_weeks:
        parse_integer_field(params["inbound_connections_retention_weeks"]),
      outbound_connections_retention_weeks:
        parse_integer_field(params["outbound_connections_retention_weeks"]),
      cleanup_interval_hours: parse_integer_field(params["cleanup_interval_hours"])
    }

    case Tenant.update(tenant, update_params, actor: current_user) do
      {:ok, updated_tenant} ->
        Settings.update_tenant_settings(updated_tenant.id, updated_tenant)

        socket =
          socket
          |> assign(:editing_section, nil)
          |> assign(:form_data, %{})
          |> assign(:error, nil)

        notify_parent({:tenant_updated, updated_tenant})
        notify_parent({:success, "Retention policies updated successfully"})
        {:noreply, socket}

      {:error, changeset} ->
        error_message = format_changeset_errors(changeset)
        {:noreply, assign(socket, :error, error_message)}
    end
  end

  def handle_event("trigger_cleanup_job", _params, socket) do
    tenant = socket.assigns.tenant

    case DataCleanupWorker.new(
           %{tenant_id: tenant.id, manual_trigger: true},
           unique: [period: 60]
         )
         |> Oban.insert() do
      {:ok, job} ->
        Logger.info("Manually triggered cleanup job #{job.id} for tenant #{tenant.id}")
        notify_parent({:success, "Cleanup job has been queued and will run shortly"})
        {:noreply, socket}

      {:error, changeset} ->
        Logger.error(
          "Failed to enqueue cleanup job for tenant #{tenant.id}: #{inspect(changeset)}"
        )

        notify_parent({:error, "Failed to queue cleanup job. Please try again."})
        {:noreply, socket}
    end
  end

  def handle_event("refresh_data_stats", _params, socket) do
    # Trigger async reload from parent
    send(self(), {:load_storage_tab_data, socket.assigns.tenant.id})

    socket =
      socket
      |> assign(:data_stats, nil)
      |> assign(:data_stats_loading, true)

    notify_parent({:success, "Refreshing data statistics..."})
    {:noreply, socket}
  end

  def handle_event("refresh_storage_stats", _params, socket) do
    socket = load_storage_stats(socket)
    notify_parent({:success, "Storage stats refreshed"})
    {:noreply, socket}
  end

  def handle_event("show_cleanup_confirmation", _params, socket) do
    {:noreply, assign(socket, :show_cleanup_confirmation, true)}
  end

  def handle_event("cancel_cleanup", _params, socket) do
    {:noreply, assign(socket, :show_cleanup_confirmation, false)}
  end

  def handle_event("confirm_cleanup", _params, socket) do
    tenant = socket.assigns.tenant

    tenant_id =
      case tenant.id do
        <<_::128>> = uuid -> Ecto.UUID.cast!(uuid)
        id when is_binary(id) -> id
        _ -> to_string(tenant.id)
      end

    case ReactiveProxy.BodyStorage.cleanup_tenant_files(tenant_id) do
      {:ok, file_count} ->
        Logger.info("Successfully cleaned up #{file_count} files for tenant #{tenant_id}")

        socket =
          socket
          |> assign(:show_cleanup_confirmation, false)
          |> load_storage_stats()

        notify_parent({:success, "Cleaned up #{file_count} files successfully"})
        {:noreply, socket}

      {:error, reason} ->
        Logger.error("Failed to cleanup storage for tenant #{tenant_id}: #{inspect(reason)}")

        socket = assign(socket, :show_cleanup_confirmation, false)
        notify_parent({:error, "Failed to cleanup storage: #{inspect(reason)}"})
        {:noreply, socket}
    end
  end

  def handle_event("show_delete_exchanges_modal", _params, socket) do
    tenant = socket.assigns.tenant
    current_user = socket.assigns.current_user

    query = HttpExchange |> Ash.Query.new()

    case Ash.count(query, tenant: tenant.id, actor: current_user) do
      {:ok, count} ->
        {:noreply,
         socket
         |> assign(:exchanges_count, count)
         |> assign(:show_delete_exchanges_modal, true)}

      {:error, error} ->
        Logger.error("Failed to count exchanges for tenant #{tenant.id}: #{inspect(error)}")
        notify_parent({:error, "Failed to count exchanges"})
        {:noreply, socket}
    end
  end

  def handle_event("cancel_delete_exchanges", _params, socket) do
    {:noreply, assign(socket, :show_delete_exchanges_modal, false)}
  end

  def handle_event("confirm_delete_exchanges", _params, socket) do
    tenant = socket.assigns.tenant
    current_user = socket.assigns.current_user

    if current_user.is_super_admin do
      query = HttpExchange |> Ash.Query.new()

      case Ash.bulk_destroy(query, :destroy, %{},
             tenant: tenant.id,
             actor: current_user,
             return_errors?: true,
             return_records?: false
           ) do
        %Ash.BulkResult{status: :success} ->
          Logger.info("Successfully deleted exchanges for tenant #{tenant.id}")

          send(self(), {:load_storage_tab_data, tenant.id, analyze: true})

          socket =
            socket
            |> assign(:show_delete_exchanges_modal, false)
            |> assign(:exchanges_count, 0)
            |> zero_data_stats_for(:http_exchanges)

          notify_parent({:success, "All HTTP exchanges have been deleted successfully"})
          {:noreply, socket}

        result ->
          Logger.error("Failed to delete exchanges: #{inspect(result)}")

          socket = assign(socket, :show_delete_exchanges_modal, false)
          notify_parent({:error, "Failed to delete exchanges: #{inspect(result.errors)}"})
          {:noreply, socket}
      end
    else
      notify_parent({:error, "You must be a super admin to delete exchanges"})
      {:noreply, socket}
    end
  end

  def handle_event("delete_all_websocket_sessions", _params, socket) do
    tenant = socket.assigns.tenant
    current_user = socket.assigns.current_user

    if current_user.is_super_admin do
      query = WebSocketSession |> Ash.Query.new()

      case Ash.bulk_destroy(query, :destroy, %{},
             tenant: tenant.id,
             actor: current_user,
             return_errors?: true,
             return_records?: false
           ) do
        %Ash.BulkResult{status: :success} ->
          Logger.info("Successfully deleted WebSocket sessions for tenant #{tenant.id}")
          send(self(), {:load_storage_tab_data, tenant.id, analyze: true})
          socket = zero_data_stats_for(socket, :websocket_sessions)
          notify_parent({:success, "All WebSocket sessions have been deleted successfully"})
          {:noreply, socket}

        result ->
          Logger.error("Failed to delete WebSocket sessions: #{inspect(result)}")
          notify_parent({:error, "Failed to delete WebSocket sessions"})
          {:noreply, socket}
      end
    else
      notify_parent({:error, "You must be a super admin to delete WebSocket sessions"})
      {:noreply, socket}
    end
  end

  def handle_event("delete_all_websocket_messages", _params, socket) do
    tenant = socket.assigns.tenant
    current_user = socket.assigns.current_user

    if current_user.is_super_admin do
      # WebSocket messages need to be deleted via sessions relationship
      query =
        WebSocketMessage
        |> Ash.Query.filter(expr(session.tenant_id == ^tenant.id))

      case Ash.bulk_destroy(query, :destroy, %{},
             actor: current_user,
             return_errors?: true,
             return_records?: false
           ) do
        %Ash.BulkResult{status: :success} ->
          Logger.info("Successfully deleted WebSocket messages for tenant #{tenant.id}")
          send(self(), {:load_storage_tab_data, tenant.id, analyze: true})
          socket = zero_data_stats_for(socket, :websocket_messages)
          notify_parent({:success, "All WebSocket messages have been deleted successfully"})
          {:noreply, socket}

        result ->
          Logger.error("Failed to delete WebSocket messages: #{inspect(result)}")
          notify_parent({:error, "Failed to delete WebSocket messages"})
          {:noreply, socket}
      end
    else
      notify_parent({:error, "You must be a super admin to delete WebSocket messages"})
      {:noreply, socket}
    end
  end

  def handle_event("delete_all_rule_executions", _params, socket) do
    tenant = socket.assigns.tenant
    current_user = socket.assigns.current_user

    if current_user.is_super_admin do
      query = RuleExecution |> Ash.Query.new()

      case Ash.bulk_destroy(query, :destroy, %{},
             tenant: tenant.id,
             actor: current_user,
             return_errors?: true,
             return_records?: false
           ) do
        %Ash.BulkResult{status: :success} ->
          Logger.info("Successfully deleted rule executions for tenant #{tenant.id}")
          send(self(), {:load_storage_tab_data, tenant.id, analyze: true})
          socket = zero_data_stats_for(socket, :rule_executions)
          notify_parent({:success, "All rule executions have been deleted successfully"})
          {:noreply, socket}

        result ->
          Logger.error("Failed to delete rule executions: #{inspect(result)}")
          notify_parent({:error, "Failed to delete rule executions"})
          {:noreply, socket}
      end
    else
      notify_parent({:error, "You must be a super admin to delete rule executions"})
      {:noreply, socket}
    end
  end

  def handle_event("delete_all_passthrough_stats", _params, socket) do
    tenant = socket.assigns.tenant
    current_user = socket.assigns.current_user

    if current_user.is_super_admin do
      query = PassthroughStats |> Ash.Query.new()

      case Ash.bulk_destroy(query, :destroy, %{},
             tenant: tenant.id,
             actor: current_user,
             return_errors?: true,
             return_records?: false
           ) do
        %Ash.BulkResult{status: :success} ->
          Logger.info("Successfully deleted passthrough stats for tenant #{tenant.id}")
          send(self(), {:load_storage_tab_data, tenant.id, analyze: true})
          socket = zero_data_stats_for(socket, :passthrough_stats)
          notify_parent({:success, "All passthrough statistics have been deleted successfully"})
          {:noreply, socket}

        result ->
          Logger.error("Failed to delete passthrough stats: #{inspect(result)}")
          notify_parent({:error, "Failed to delete passthrough statistics"})
          {:noreply, socket}
      end
    else
      notify_parent({:error, "You must be a super admin to delete passthrough statistics"})
      {:noreply, socket}
    end
  end

  def handle_event("delete_all_certificate_errors", _params, socket) do
    tenant = socket.assigns.tenant
    current_user = socket.assigns.current_user

    if current_user.is_super_admin do
      query = CertificateError |> Ash.Query.new()

      case Ash.bulk_destroy(query, :destroy, %{},
             tenant: tenant.id,
             actor: current_user,
             return_errors?: true,
             return_records?: false
           ) do
        %Ash.BulkResult{status: :success} ->
          Logger.info("Successfully deleted certificate errors for tenant #{tenant.id}")
          send(self(), {:load_storage_tab_data, tenant.id, analyze: true})
          socket = zero_data_stats_for(socket, :certificate_errors)
          notify_parent({:success, "All certificate errors have been deleted successfully"})
          {:noreply, socket}

        result ->
          Logger.error("Failed to delete certificate errors: #{inspect(result)}")
          notify_parent({:error, "Failed to delete certificate errors"})
          {:noreply, socket}
      end
    else
      notify_parent({:error, "You must be a super admin to delete certificate errors"})
      {:noreply, socket}
    end
  end

  def handle_event("delete_all_test_executions", _params, socket) do
    tenant = socket.assigns.tenant
    current_user = socket.assigns.current_user

    if current_user.is_super_admin do
      query = TestExecution |> Ash.Query.new()

      case Ash.bulk_destroy(query, :destroy, %{},
             tenant: tenant.id,
             actor: current_user,
             return_errors?: true,
             return_records?: false
           ) do
        %Ash.BulkResult{status: :success} ->
          Logger.info("Successfully deleted test executions for tenant #{tenant.id}")
          send(self(), {:load_storage_tab_data, tenant.id, analyze: true})
          socket = zero_data_stats_for(socket, :test_executions)
          notify_parent({:success, "All test executions have been deleted successfully"})
          {:noreply, socket}

        result ->
          Logger.error("Failed to delete test executions: #{inspect(result)}")
          notify_parent({:error, "Failed to delete test executions"})
          {:noreply, socket}
      end
    else
      notify_parent({:error, "You must be a super admin to delete test executions"})
      {:noreply, socket}
    end
  end

  def handle_event("delete_all_inbound_connections", _params, socket) do
    tenant = socket.assigns.tenant
    current_user = socket.assigns.current_user

    if current_user.is_super_admin do
      import Ecto.Query
      tenant_uuid = Ecto.UUID.dump!(tenant.id)

      {count, _} =
        from(c in "inbound_connections", where: c.tenant_id == ^tenant_uuid)
        |> ReactiveProxy.TrafficRepo.delete_all()

      Logger.info("Deleted #{count} inbound connections for tenant #{tenant.id}")
      send(self(), {:load_storage_tab_data, tenant.id, analyze: true})
      socket = zero_data_stats_for(socket, :inbound_connections)
      notify_parent({:success, "Deleted #{count} inbound connections"})
      {:noreply, socket}
    else
      notify_parent({:error, "You must be a super admin to delete inbound connections"})
      {:noreply, socket}
    end
  rescue
    error ->
      Logger.error("Failed to delete inbound connections: #{inspect(error)}")
      notify_parent({:error, "Failed to delete inbound connections"})
      {:noreply, socket}
  end

  def handle_event("delete_all_outbound_connections", _params, socket) do
    tenant = socket.assigns.tenant
    current_user = socket.assigns.current_user

    if current_user.is_super_admin do
      import Ecto.Query
      tenant_uuid = Ecto.UUID.dump!(tenant.id)

      {count, _} =
        from(c in "outbound_connections", where: c.tenant_id == ^tenant_uuid)
        |> ReactiveProxy.TrafficRepo.delete_all()

      Logger.info("Deleted #{count} outbound connections for tenant #{tenant.id}")
      send(self(), {:load_storage_tab_data, tenant.id, analyze: true})
      socket = zero_data_stats_for(socket, :outbound_connections)
      notify_parent({:success, "Deleted #{count} outbound connections"})
      {:noreply, socket}
    else
      notify_parent({:error, "You must be a super admin to delete outbound connections"})
      {:noreply, socket}
    end
  rescue
    error ->
      Logger.error("Failed to delete outbound connections: #{inspect(error)}")
      notify_parent({:error, "Failed to delete outbound connections"})
      {:noreply, socket}
  end

  # Private helpers

  defp notify_parent(msg) do
    send(self(), {:storage_tab_notify, msg})
  end

  defp build_section_form_data("retention_policies", tenant) do
    retention_fields = [
      :http_exchanges_retention_weeks,
      :websocket_sessions_retention_weeks,
      :rule_executions_retention_weeks,
      :test_executions_retention_weeks,
      :passthrough_stats_retention_weeks,
      :certificate_errors_retention_weeks,
      :performance_metrics_retention_weeks,
      :inbound_connections_retention_weeks,
      :outbound_connections_retention_weeks,
      :cleanup_interval_hours
    ]

    Map.new(retention_fields, fn field ->
      {to_string(field), to_string(Map.get(tenant, field) || "")}
    end)
  end

  defp build_section_form_data(_section, _tenant), do: %{}

  defp load_storage_stats(socket) do
    tenant = socket.assigns.tenant
    {:ok, stats} = ReactiveProxy.BodyStorage.get_tenant_storage_stats(tenant.id)
    assign(socket, :storage_stats, stats)
  end

  defp parse_integer_field(nil), do: nil
  defp parse_integer_field(""), do: nil

  defp parse_integer_field(value) when is_binary(value) do
    case Integer.parse(value) do
      {int, _} -> int
      :error -> nil
    end
  end

  defp parse_integer_field(value) when is_integer(value), do: value

  defp format_changeset_errors(%Ash.Changeset{errors: errors}) when errors != [] do
    Enum.map_join(errors, ", ", fn error ->
      case error do
        %{field: field, message: message} -> "#{field}: #{message}"
        %{message: message} -> message
        _ -> "Unknown error"
      end
    end)
  end

  defp format_changeset_errors(_), do: "Unknown error"

  defp format_number(n) when is_integer(n) do
    n |> Integer.to_string() |> insert_commas()
  end

  defp format_number(_), do: "0"

  # Insert commas into a number string (e.g., "1234567" -> "1,234,567")
  defp insert_commas(str) when byte_size(str) <= 3, do: str

  defp insert_commas(str) do
    # Split from the right, taking groups of 3
    len = byte_size(str)
    first_chunk_size = rem(len, 3)
    first_chunk_size = if first_chunk_size == 0, do: 3, else: first_chunk_size

    <<first::binary-size(first_chunk_size), rest::binary>> = str
    first <> do_insert_commas(rest)
  end

  defp do_insert_commas(<<>>), do: ""

  defp do_insert_commas(<<chunk::binary-size(3), rest::binary>>),
    do: "," <> chunk <> do_insert_commas(rest)

  defp zero_data_stats_for(socket, key) do
    case socket.assigns[:data_stats] do
      nil ->
        socket

      data_stats when is_map(data_stats) ->
        updated =
          case Map.get(data_stats, key) do
            nil -> data_stats
            entry -> Map.put(data_stats, key, %{entry | total: 0, old: 0, total_bytes: 0})
          end

        assign(socket, :data_stats, updated)
    end
  end

  defp format_disk_size(nil), do: "—"
  defp format_disk_size(bytes) when not is_integer(bytes), do: "—"
  defp format_disk_size(bytes) when bytes < 1024, do: "#{bytes} B"
  defp format_disk_size(bytes) when bytes < 1_048_576, do: "#{Float.round(bytes / 1024, 1)} KB"

  defp format_disk_size(bytes) when bytes < 1_073_741_824,
    do: "#{Float.round(bytes / 1_048_576, 1)} MB"

  defp format_disk_size(bytes), do: "#{Float.round(bytes / 1_073_741_824, 2)} GB"
end
