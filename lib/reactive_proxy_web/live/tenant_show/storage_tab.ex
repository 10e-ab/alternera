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
      |> assign(:storage_stats, %{})
      |> assign(:show_cleanup_confirmation, false)
      |> assign(:show_delete_exchanges_modal, false)
      |> assign(:exchanges_count, 0)
      |> assign(:retention_min_weeks, Defaults.retention_min_weeks())
      |> assign(:retention_max_weeks, Defaults.retention_max_weeks())

    {:ok, socket}
  end

  @impl true
  def update(%{tenant: tenant, current_user: current_user} = assigns, socket) do
    socket =
      socket
      |> assign(:tenant, tenant)
      |> assign(:current_user, current_user)
      |> assign(:is_super_admin, assigns[:is_super_admin] || false)

    # Load data stats if not already loaded or if tenant changed
    socket =
      if socket.assigns[:data_stats] == nil ||
           Map.get(socket.assigns, :tenant_id) != tenant.id do
        socket
        |> assign(:tenant_id, tenant.id)
        |> load_data_stats()
        |> load_storage_stats()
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
    socket = load_data_stats(socket)
    notify_parent({:success, "Data statistics refreshed"})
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

          socket =
            socket
            |> assign(:show_delete_exchanges_modal, false)
            |> assign(:exchanges_count, 0)
            |> load_data_stats()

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
          socket = load_data_stats(socket)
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
          socket = load_data_stats(socket)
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
          socket = load_data_stats(socket)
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
          socket = load_data_stats(socket)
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
          socket = load_data_stats(socket)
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
          socket = load_data_stats(socket)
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

  # Private helpers

  defp notify_parent(msg) do
    send(self(), {:storage_tab_notify, msg})
  end

  defp build_section_form_data("retention_policies", tenant) do
    %{
      "http_exchanges_retention_weeks" => to_string(tenant.http_exchanges_retention_weeks || ""),
      "websocket_sessions_retention_weeks" =>
        to_string(tenant.websocket_sessions_retention_weeks || ""),
      "rule_executions_retention_weeks" =>
        to_string(tenant.rule_executions_retention_weeks || ""),
      "test_executions_retention_weeks" =>
        to_string(tenant.test_executions_retention_weeks || ""),
      "passthrough_stats_retention_weeks" =>
        to_string(tenant.passthrough_stats_retention_weeks || ""),
      "certificate_errors_retention_weeks" =>
        to_string(tenant.certificate_errors_retention_weeks || ""),
      "performance_metrics_retention_weeks" =>
        to_string(tenant.performance_metrics_retention_weeks || ""),
      "cleanup_interval_hours" => to_string(tenant.cleanup_interval_hours || "")
    }
  end

  defp build_section_form_data(_section, _tenant), do: %{}

  defp load_data_stats(socket) do
    tenant = socket.assigns.tenant
    current_user = socket.assigns.current_user

    case count_data_stats(tenant, current_user) do
      {:ok, stats} ->
        assign(socket, :data_stats, stats)

      {:error, error} ->
        Logger.error("Failed to load data stats: #{inspect(error)}")
        assign(socket, :data_stats, nil)
    end
  end

  defp load_storage_stats(socket) do
    tenant = socket.assigns.tenant
    {:ok, stats} = ReactiveProxy.BodyStorage.get_tenant_storage_stats(tenant.id)
    assign(socket, :storage_stats, stats)
  end

  defp count_data_stats(tenant, current_user) do
    # Define all resources to count with their configurations
    # HTTP exchanges, websocket sessions/messages use weeks (partition-based)
    # Others use days (row-based cleanup)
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
    stats =
      resources
      |> Task.async_stream(
        fn {key, module, retention_days, timestamp_field, retention_weeks} ->
          result =
            count_resource_stats(module, tenant, retention_days, timestamp_field, current_user)

          # For http_exchanges, use retention_weeks instead of retention_days in output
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
          # Task failed, skip this resource
          acc
      end)

    {:ok, stats}
  rescue
    error ->
      Logger.error("Failed to count data stats for tenant #{tenant.id}: #{inspect(error)}")
      {:error, error}
  end

  defp count_resource_stats(
         resource_module,
         tenant,
         retention_days,
         timestamp_field,
         current_user
       ) do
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

  defp format_bytes(bytes) when is_integer(bytes) do
    # Use Number.Delimit pattern - single pass with recursion
    bytes |> Integer.to_string() |> insert_commas()
  end

  defp format_bytes(_), do: "0"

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
end
