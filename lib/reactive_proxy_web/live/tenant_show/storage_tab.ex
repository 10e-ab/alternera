defmodule ReactiveProxyWeb.TenantShow.StorageTab do
  @moduledoc """
  LiveComponent for managing storage retention and cleanup in tenant page.
  Handles retention policies, storage cleanup, and data deletion operations.
  """

  use ReactiveProxyWeb, :live_component
  require Logger
  alias ReactiveProxy.Accounts.Tenant
  alias ReactiveProxy.Partition.FileCleanup
  alias ReactiveProxy.Partition.Manager, as: PartitionManager
  alias ReactiveProxy.Partition.Naming, as: PartitionNaming
  alias ReactiveProxy.Settings
  alias ReactiveProxy.Settings.Defaults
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
      |> assign(:retention_min_weeks, Defaults.retention_min_weeks())
      |> assign(:retention_max_weeks, Defaults.retention_max_weeks())
      |> assign(:default_partition_rows, nil)
      |> assign(:expanded_tables, MapSet.new())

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
      |> assign(:current_week, PartitionNaming.current_week())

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

  @expandable_tables MapSet.new([
                       :http_exchanges,
                       :websocket_sessions,
                       :websocket_messages,
                       :rule_executions,
                       :passthrough_stats,
                       :certificate_errors,
                       :test_executions,
                       :inbound_connections,
                       :outbound_connections
                     ])

  @expandable_table_strings MapSet.new(@expandable_tables, &Atom.to_string/1)

  def handle_event("toggle_partitions", %{"table" => table}, socket) do
    if MapSet.member?(@expandable_table_strings, table) do
      table_atom = String.to_existing_atom(table)
      expanded = socket.assigns.expanded_tables

      expanded =
        if MapSet.member?(expanded, table_atom) do
          MapSet.delete(expanded, table_atom)
        else
          MapSet.put(expanded, table_atom)
        end

      {:noreply, assign(socket, :expanded_tables, expanded)}
    else
      {:noreply, socket}
    end
  end

  def handle_event("drop_partition", %{"partition" => partition_name}, socket) do
    if socket.assigns.current_user.is_super_admin do
      case PartitionNaming.parse_partition_name(partition_name) do
        {:ok, %{table_type: table_type, year: year, week: week}} when not is_nil(year) ->
          {current_year, current_week} = socket.assigns.current_week

          if {year, week} >= {current_year, current_week} do
            notify_parent(
              {:error, "Cannot drop current or future partitions — use truncate instead"}
            )

            {:noreply, socket}
          else
            # table_type/year/week from parsed name; tenant.id from socket —
            # the actual partition operated on is always this tenant's.
            tenant = socket.assigns.tenant

            case PartitionManager.drop_partition(table_type, tenant.id, year, week) do
              :ok ->
                Logger.info("Dropped partition #{partition_name} for tenant #{tenant.id}")
                FileCleanup.delete_week_files(table_type, tenant.id, year, week)

                socket =
                  update_partition_in_stats(socket, table_type, partition_name, :remove)

                send(self(), {:load_storage_tab_data, tenant.id, analyze: true})
                notify_parent({:success, "Partition #{partition_name} dropped successfully"})
                {:noreply, socket}

              {:error, reason} ->
                Logger.error("Failed to drop partition #{partition_name}: #{inspect(reason)}")
                notify_parent({:error, "Failed to drop partition — see server logs for details"})
                {:noreply, socket}
            end
          end

        {:ok, %{year: nil}} ->
          notify_parent({:error, "Cannot drop the default partition"})
          {:noreply, socket}

        :error ->
          notify_parent({:error, "Invalid partition name"})
          {:noreply, socket}
      end
    else
      notify_parent({:error, "You must be a super admin to drop partitions"})
      {:noreply, socket}
    end
  end

  def handle_event("truncate_partition", %{"partition" => partition_name}, socket) do
    if socket.assigns.current_user.is_super_admin do
      case PartitionNaming.parse_partition_name(partition_name) do
        {:ok, %{table_type: table_type, year: year, week: week}} when not is_nil(year) ->
          {current_year, current_week} = socket.assigns.current_week

          if {year, week} < {current_year, current_week} do
            notify_parent({:error, "Cannot truncate past partitions — use drop instead"})

            {:noreply, socket}
          else
            tenant = socket.assigns.tenant

            case PartitionManager.truncate_partition(table_type, tenant.id, year, week) do
              :ok ->
                Logger.info("Truncated partition #{partition_name} for tenant #{tenant.id}")

                socket =
                  update_partition_in_stats(socket, table_type, partition_name, :zero)

                send(self(), {:load_storage_tab_data, tenant.id, analyze: true})
                notify_parent({:success, "Partition #{partition_name} truncated successfully"})
                {:noreply, socket}

              {:error, reason} ->
                Logger.error("Failed to truncate partition #{partition_name}: #{inspect(reason)}")

                notify_parent(
                  {:error, "Failed to truncate partition — see server logs for details"}
                )

                {:noreply, socket}
            end
          end

        {:ok, %{year: nil}} ->
          notify_parent({:error, "Cannot truncate the default partition"})
          {:noreply, socket}

        :error ->
          notify_parent({:error, "Invalid partition name"})
          {:noreply, socket}
      end
    else
      notify_parent({:error, "You must be a super admin to truncate partitions"})
      {:noreply, socket}
    end
  end

  # Private helpers

  defp update_partition_in_stats(socket, table_type, partition_name, mode) do
    with data_stats when is_map(data_stats) <- socket.assigns[:data_stats],
         entry when not is_nil(entry) <- Map.get(data_stats, table_type) do
      partitions = Map.get(entry, :partitions, [])
      target = Enum.find(partitions, &(&1.name == partition_name))
      delta_rows = if target, do: target.rows, else: 0
      delta_bytes = if target, do: target.bytes, else: 0

      updated_partitions =
        case mode do
          :remove ->
            Enum.reject(partitions, &(&1.name == partition_name))

          :zero ->
            Enum.map(
              partitions,
              &if(&1.name == partition_name, do: %{&1 | rows: 0, bytes: 0}, else: &1)
            )
        end

      updated_entry = %{
        entry
        | total: max(entry.total - delta_rows, 0),
          total_bytes: max(entry.total_bytes - delta_bytes, 0),
          partitions: updated_partitions
      }

      assign(socket, :data_stats, Map.put(data_stats, table_type, updated_entry))
    else
      _ -> socket
    end
  end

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

  defp format_partition_label(name) do
    case PartitionNaming.parse_partition_name(name) do
      {:ok, %{year: y, week: w}} when not is_nil(y) ->
        "#{y}-W#{String.pad_leading(Integer.to_string(w), 2, "0")}"

      _ ->
        if String.ends_with?(name, "_default"), do: "default", else: name
    end
  end

  defp partition_droppable?(name, current_week) do
    case partition_week(name) do
      {y, w} -> {y, w} < current_week
      nil -> false
    end
  end

  defp partition_truncatable?(name, current_week) do
    case partition_week(name) do
      {y, w} -> {y, w} >= current_week
      nil -> false
    end
  end

  defp partition_week(name) do
    case PartitionNaming.parse_partition_name(name) do
      {:ok, %{year: y, week: w}} when not is_nil(y) -> {y, w}
      _ -> nil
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
