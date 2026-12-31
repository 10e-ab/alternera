defmodule AlterneraWeb.TenantShow.StorageTab do
  @moduledoc """
  LiveComponent for managing storage retention and cleanup in tenant page.
  Handles retention policies, storage cleanup, and data deletion operations.
  """

  use AlterneraWeb, :live_component
  require Logger
  alias Alternera.Accounts.EffectiveRole
  alias Alternera.Accounts.Tenant
  alias Alternera.Partition.FileCleanup
  alias Alternera.Partition.Manager, as: PartitionManager
  alias Alternera.Partition.Naming, as: PartitionNaming
  alias Alternera.Partition.Period
  alias Alternera.Policies.SuperAdminCheck
  alias Alternera.Settings
  alias Alternera.Settings.Defaults
  alias Alternera.StorageLimits
  alias Alternera.StorageUsage
  alias Alternera.Workers.DataCleanupWorker
  alias Alternera.Workers.StorageReport
  alias AlterneraWeb.ProxyMonitor.Shared.FormatHelpers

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
      |> assign(:storage_usage, [])
      |> assign(:show_cleanup_confirmation, false)
      |> assign(:default_partition_rows, nil)
      |> assign(:expanded_tables, MapSet.new())
      |> assign(:editing_partition_interval, nil)
      |> assign(:interval_transition, nil)
      |> assign(:interval_transition_banner, nil)

    {:ok, socket}
  end

  @impl true
  def update(%{tenant: tenant, current_user: current_user} = assigns, socket) do
    # Check if we need to trigger async data loading
    tenant_changed = Map.get(socket.assigns, :tenant_id) != tenant.id

    needs_data_load =
      socket.assigns[:data_stats] == nil and
        assigns[:data_stats] == nil and
        tenant_changed

    # Trigger async load if needed (parent will handle this)
    if needs_data_load do
      send(self(), {:load_storage_tab_data, tenant.id})
    end

    # The parent owns and caches :interval_transition (loaded in the same async
    # path as data_stats) — the component just reads it from assigns.
    interval_transition =
      Map.get(assigns, :interval_transition, socket.assigns[:interval_transition])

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
      |> assign(:can_manage_tenant_data, assigns[:can_manage_tenant_data] || false)
      |> assign(:can_set_storage_limits, SuperAdminCheck.user?(current_user))
      |> assign(:data_stats, data_stats)
      |> assign(:data_stats_loading, data_stats_loading)
      |> assign(:default_partition_rows, default_partition_rows)
      |> assign(:current_week, PartitionNaming.current_week())
      |> assign(
        :advanced_retention,
        Alternera.Licensing.feature_enabled?(:advanced_retention)
      )
      |> assign(:interval_transition, interval_transition)
      |> assign(
        :interval_transition_banner,
        interval_transition_banner(interval_transition, tenant)
      )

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
      |> assign(:editing_partition_interval, nil)

    {:noreply, socket}
  end

  def handle_event("update_retention_form", params, socket) do
    new_interval =
      case params["partition_interval"] do
        "hour" -> :hour
        "day" -> :day
        "month" -> :month
        _ -> :week
      end

    old_interval =
      socket.assigns.editing_partition_interval || socket.assigns.tenant.partition_interval

    # Auto-convert retention values when interval changes
    form_data =
      if new_interval != old_interval do
        convert_retention_values(params, old_interval, new_interval)
      else
        socket.assigns.form_data
      end

    socket =
      socket
      |> assign(:editing_partition_interval, new_interval)
      |> assign(:form_data, form_data)

    {:noreply, socket}
  end

  def handle_event("save_retention_policies", params, socket) do
    # Guarded server-side, not only by hiding the section: a LiveView event can
    # be pushed by anything holding the socket, so template-only gating is not
    # an authorization boundary.
    if manage_tenant_data?(socket) do
      do_save_retention_policies(params, socket)
    else
      notify_parent({:error, "You don't have permission to change retention policies"})
      {:noreply, socket}
    end
  end

  # The update's policies refuse anyone but a super admin.
  def handle_event("save_storage_limits", params, socket) do
    %{tenant: tenant, current_user: user} = socket.assigns

    with {:ok, limits} <- parse_storage_limits(params, tenant),
         {:ok, updated} <-
           Ash.update(tenant, limits, action: :update_storage_limits, actor: user) do
      Settings.update_tenant_settings(updated.id, updated)
      notify_parent({:tenant_updated, updated})
      notify_parent({:success, "Storage limits updated"})

      {:noreply,
       socket
       |> assign(tenant: updated, editing_section: nil, form_data: %{}, error: nil)
       |> load_storage_stats()}
    else
      {:error, message} when is_binary(message) ->
        {:noreply, assign(socket, error: message, form_data: params)}

      {:error, error} ->
        Logger.error("Failed to update the storage limits of #{tenant.id}: #{inspect(error)}")
        {:noreply, assign(socket, error: format_changeset_errors(error), form_data: params)}
    end
  end

  def handle_event("trigger_cleanup_job", _params, socket) do
    if manage_tenant_data?(socket) do
      do_trigger_cleanup_job(socket)
    else
      notify_parent({:error, "You don't have permission to run cleanup for this tenant"})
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
    StorageUsage.measure(socket.assigns.tenant.id)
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
    if manage_tenant_data?(socket) do
      do_confirm_cleanup(socket)
    else
      notify_parent({:error, "You don't have permission to delete stored files for this tenant"})
      {:noreply, assign(socket, :show_cleanup_confirmation, false)}
    end
  end

  @expandable_tables MapSet.new([
                       :http_exchanges,
                       :websocket_sessions,
                       :websocket_messages,
                       :pipeline_executions,
                       :passthrough_stats,
                       :certificate_errors,
                       :performance_metrics,
                       :test_executions,
                       :pipeline_test_runs,
                       :pipeline_test_results,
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
    if manage_tenant_data?(socket) do
      case PartitionNaming.parse_partition_name(partition_name) do
        {:ok, %{table_type: table_type, period: %Period{} = period}} ->
          if partition_droppable?(partition_name, socket.assigns.current_week) do
            tenant = socket.assigns.tenant

            case PartitionManager.drop_time_partition(table_type, tenant.id, period) do
              :ok ->
                Logger.info("Dropped partition #{partition_name} for tenant #{tenant.id}")
                files = FileCleanup.delete_period_files(table_type, tenant.id, period)

                socket =
                  update_partition_in_stats(socket, table_type, partition_name, :remove)

                send(self(), {:load_storage_tab_data, tenant.id, analyze: true})
                notify_parent(partition_action_result("dropped", partition_name, files))
                {:noreply, socket}

              {:error, reason} ->
                Logger.error("Failed to drop partition #{partition_name}: #{inspect(reason)}")
                notify_parent({:error, "Failed to drop partition — see server logs for details"})
                {:noreply, socket}
            end
          else
            notify_parent(
              {:error, "Cannot drop current or future partitions — use truncate instead"}
            )

            {:noreply, socket}
          end

        {:ok, %{period: nil}} ->
          notify_parent({:error, "Cannot drop the default partition"})
          {:noreply, socket}

        :error ->
          notify_parent({:error, "Invalid partition name"})
          {:noreply, socket}
      end
    else
      notify_parent({:error, "You don't have permission to drop partitions for this tenant"})
      {:noreply, socket}
    end
  end

  def handle_event("truncate_partition", %{"partition" => partition_name}, socket) do
    if manage_tenant_data?(socket) do
      case PartitionNaming.parse_partition_name(partition_name) do
        {:ok, %{table_type: table_type, period: %Period{} = period}} ->
          if partition_truncatable?(partition_name, socket.assigns.current_week) do
            tenant = socket.assigns.tenant

            case PartitionManager.truncate_time_partition(table_type, tenant.id, period) do
              :ok ->
                Logger.info("Truncated partition #{partition_name} for tenant #{tenant.id}")

                # The rows are gone, so their body files are unreachable —
                # reclaim them here as dropping the partition does.
                files = FileCleanup.delete_period_files(table_type, tenant.id, period)

                socket =
                  update_partition_in_stats(socket, table_type, partition_name, :zero)

                send(self(), {:load_storage_tab_data, tenant.id, analyze: true})
                notify_parent(partition_action_result("truncated", partition_name, files))
                {:noreply, socket}

              {:error, reason} ->
                Logger.error("Failed to truncate partition #{partition_name}: #{inspect(reason)}")

                notify_parent(
                  {:error, "Failed to truncate partition — see server logs for details"}
                )

                {:noreply, socket}
            end
          else
            notify_parent({:error, "Cannot truncate past partitions — use drop instead"})

            {:noreply, socket}
          end

        {:ok, %{period: nil}} ->
          notify_parent({:error, "Cannot truncate the default partition"})
          {:noreply, socket}

        :error ->
          notify_parent({:error, "Invalid partition name"})
          {:noreply, socket}
      end
    else
      notify_parent({:error, "You don't have permission to truncate partitions for this tenant"})
      {:noreply, socket}
    end
  end

  # Private helpers

  # The assign says what the page offered when it mounted; the role is read
  # again here because these events drop partitions and delete body files,
  # and a page opened before a demotion is still connected until it reloads.
  defp manage_tenant_data?(socket) do
    %{can_manage_tenant_data: offered?, current_user: user, tenant: tenant} = socket.assigns

    offered? and EffectiveRole.at_least?(user, tenant.id, :tenant_admin)
  end

  defp do_confirm_cleanup(socket) do
    tenant = socket.assigns.tenant

    tenant_id =
      case tenant.id do
        <<_::128>> = uuid -> Ecto.UUID.cast!(uuid)
        id when is_binary(id) -> id
        _ -> to_string(tenant.id)
      end

    case Alternera.BodyStorage.cleanup_tenant_files(tenant_id) do
      :ok ->
        Logger.info("Successfully cleaned up stored files for tenant #{tenant_id}")

        socket =
          socket
          |> assign(:show_cleanup_confirmation, false)
          |> load_storage_stats()

        notify_parent({:success, "Stored body files deleted"})
        {:noreply, socket}

      {:error, reason} ->
        Logger.error(
          "Failed to delete stored body files for tenant #{tenant_id}: #{inspect(reason)}"
        )

        socket = assign(socket, :show_cleanup_confirmation, false)
        notify_parent({:error, "Failed to delete stored body files: #{inspect(reason)}"})
        {:noreply, socket}
    end
  end

  # Pro (advanced_retention): per-table retention + cleanup cadence + partition
  # interval.
  defp build_retention_update_params(params, true = _advanced) do
    retention_table_configs()
    |> Enum.reduce(%{}, fn {key, _label}, acc ->
      field = :"#{key}_retention"
      Map.put(acc, field, parse_integer_field(params["#{key}_retention"]))
    end)
    |> Map.put(:cleanup_interval_hours, parse_integer_field(params["cleanup_interval_hours"]))
    |> put_compiled_versions_to_keep(params)
    |> maybe_put_partition_interval(params)
  end

  # Free: a single retention value (weeks, 0 = keep forever) that the cleanup
  # worker applies to every table. Only http_exchanges_retention is written;
  # the partition interval stays weekly and cleanup cadence stays default —
  # both are the licensed :advanced_retention feature.
  defp build_retention_update_params(params, false = _advanced) do
    %{http_exchanges_retention: parse_integer_field(params["http_exchanges_retention"])}
    |> put_compiled_versions_to_keep(params)
  end

  # Not part of :advanced_retention — a storage cap, like the body limits.
  # An empty input means "leave unchanged" (the attribute is not nullable).
  defp put_compiled_versions_to_keep(update_params, params) do
    case parse_integer_field(params["compiled_versions_to_keep"]) do
      nil -> update_params
      n -> Map.put(update_params, :compiled_versions_to_keep, n)
    end
  end

  defp maybe_put_partition_interval(update_params, params) do
    case params["partition_interval"] do
      interval when interval in ["hour", "day", "week", "month"] ->
        Map.put(update_params, :partition_interval, String.to_existing_atom(interval))

      _ ->
        update_params
    end
  end

  defp do_save_retention_policies(params, socket) do
    tenant = socket.assigns.tenant
    current_user = socket.assigns.current_user

    update_params = build_retention_update_params(params, socket.assigns.advanced_retention)

    case Tenant.update(tenant, update_params, actor: current_user) do
      {:ok, updated_tenant} ->
        Settings.update_tenant_settings(updated_tenant.id, updated_tenant)

        # Only recompute the pending transition when the partition interval
        # actually changed (compared before the tenant assign is overwritten).
        interval_changed? =
          updated_tenant.partition_interval != socket.assigns.tenant.partition_interval

        socket =
          socket
          |> assign(:editing_section, nil)
          |> assign(:form_data, %{})
          |> assign(:error, nil)
          |> assign(:editing_partition_interval, nil)
          |> assign(:tenant, updated_tenant)

        socket =
          if interval_changed? do
            transition =
              PartitionManager.pending_interval_transition(
                updated_tenant.id,
                updated_tenant.partition_interval || :week
              )

            # Keep the parent's cached :interval_transition in sync
            notify_parent({:interval_transition_updated, transition})

            socket
            |> assign(:interval_transition, transition)
            |> assign(
              :interval_transition_banner,
              interval_transition_banner(transition, updated_tenant)
            )
          else
            socket
          end

        notify_parent({:tenant_updated, updated_tenant})
        notify_parent({:success, "Retention policies updated successfully"})
        {:noreply, socket}

      {:error, changeset} ->
        error_message = format_changeset_errors(changeset)
        {:noreply, assign(socket, :error, error_message)}
    end
  end

  defp do_trigger_cleanup_job(socket) do
    tenant = socket.assigns.tenant

    case tenant.id |> DataCleanupWorker.manual_job() |> Oban.insert() do
      {:ok, %Oban.Job{conflict?: true}} ->
        Logger.info("Cleanup job for tenant #{tenant.id} is already waiting or running")
        notify_parent({:info, "A cleanup is already running — its result will show here"})
        {:noreply, socket}

      {:ok, job} ->
        Logger.info("Manually triggered cleanup job #{job.id} for tenant #{tenant.id}")
        notify_parent({:info, "Cleanup started — the result will show here when it finishes"})
        {:noreply, socket}

      {:error, changeset} ->
        Logger.error(
          "Failed to enqueue cleanup job for tenant #{tenant.id}: #{inspect(changeset)}"
        )

        notify_parent({:error, "Failed to queue cleanup job. Please try again."})
        {:noreply, socket}
    end
  end

  # The partition itself is gone either way — that statement committed — so a
  # file failure is a partial success. Say so rather than reporting a clean
  # run: leaving stored bodies behind without a word is the exact failure mode
  # this cleanup path exists to end. FileCleanup has already logged the reason.
  defp partition_action_result(verb, partition_name, :ok),
    do: {:success, "Partition #{partition_name} #{verb} successfully"}

  defp partition_action_result(verb, partition_name, {:error, _reason}),
    do:
      {:error,
       "Partition #{partition_name} #{verb}, but some body files could not be deleted — " <>
         "see server logs for details"}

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

  @doc """
  The flash for a finished manual cleanup
  (`DataCleanupWorker`'s `{:manual_cleanup_finished, _, result}`): what it
  removed, and at warning or error level when part of it failed.
  """
  @spec cleanup_result_message({:ok, map()} | {:error, String.t()}) ::
          {:success | :warning | :error, String.t()}
  def cleanup_result_message({:error, message}), do: {:error, message}

  def cleanup_result_message({:ok, stats}) do
    removed =
      [
        {Map.get(stats, :partitions_dropped, 0), "expired partition"},
        {Map.get(stats, :notifications_deleted, 0), "old notification"},
        {Map.get(stats, :simulation_copies_deleted, 0), "simulation's recorded window"},
        {Map.get(stats, :compiled_versions_deleted, 0), "old compiled version"},
        {Map.get(stats, :source_versions_deleted, 0),
         {"version of a deleted pipeline, mock or spy",
          "versions of deleted pipelines, mocks and spies"}},
        {Map.get(stats, :plugin_files_deleted, 0),
         {"uploaded step file nothing used", "uploaded step files nothing used"}}
      ]
      |> Enum.filter(fn {count, _} -> count > 0 end)
      |> Enum.map(fn {count, noun} -> pluralize(count, noun) end)

    summary =
      case removed do
        [] -> "Cleanup finished: nothing had expired."
        parts -> "Cleanup finished: removed #{Enum.join(parts, ", ")}."
      end

    failed = Map.get(stats, :partitions_failed, 0)
    files_failed = Map.get(stats, :partitions_with_file_failures, 0)

    cond do
      failed > 0 ->
        {:error,
         summary <>
           " #{pluralize(failed, "expired partition")} could not be dropped; " <>
           "the error log has the reason."}

      files_failed > 0 ->
        {:warning,
         summary <>
           " Some stored bodies of #{pluralize(files_failed, "dropped partition")} " <>
           "could not be deleted; the error log has the reason."}

      true ->
        {:success, summary}
    end
  end

  defp pluralize(1, {one, _many}), do: "1 #{one}"
  defp pluralize(count, {_one, many}), do: "#{count} #{many}"
  defp pluralize(1, noun), do: "1 #{noun}"
  defp pluralize(count, noun), do: "#{count} #{noun}s"

  defp notify_parent(msg) do
    send(self(), {:storage_tab_notify, msg})
  end

  defp build_section_form_data("retention_policies", tenant) do
    retention_fields =
      retention_table_configs()
      |> Enum.map(fn {key, _label} -> :"#{key}_retention" end)

    settings = Map.take(tenant, [:cleanup_interval_hours, :compiled_versions_to_keep])

    retention_fields
    |> Map.new(&{&1, Tenant.effective_retention(tenant, &1)})
    |> Map.merge(settings)
    |> Map.new(fn {field, value} -> {to_string(field), to_string(value)} end)
  end

  defp build_section_form_data("storage_limits", tenant) do
    Map.new(StorageLimits.kinds(), fn kind ->
      field = StorageLimits.field(kind)
      {to_string(field), in_gb(Map.get(tenant, field))}
    end)
  end

  defp build_section_form_data(_section, _tenant), do: %{}

  @gib 1_073_741_824

  # The limits are bytes, given in GB: 0.5 is half of one. Empty is the
  # installation's default. A box left as it was is not saved: it shows a
  # limit set in bytes over the API rounded.
  defp parse_storage_limits(params, tenant) do
    Enum.reduce_while(StorageLimits.kinds(), {:ok, %{}}, fn kind, {:ok, limits} ->
      field = StorageLimits.field(kind)
      text = params |> Map.get(to_string(field), "") |> String.trim()

      case text != in_gb(Map.get(tenant, field)) && parse_gb(text) do
        false ->
          {:cont, {:ok, limits}}

        {:ok, bytes} ->
          {:cont, {:ok, Map.put(limits, field, bytes)}}

        :error ->
          {:halt, {:error, "#{storage_kind_label(kind)}: give a number of GB, 0 or more."}}
      end
    end)
  end

  defp parse_gb(""), do: {:ok, nil}

  # A petabyte is as good as no limit, and keeps the bytes in the column.
  # Only 0 itself is no limit, not a number that rounds to it.
  defp parse_gb(text) do
    case Float.parse(text) do
      {gb, ""} when gb == 0 -> {:ok, 0}
      {gb, ""} when gb > 0 and gb <= 1_048_576 -> {:ok, max(round(gb * @gib), 1)}
      _other -> :error
    end
  end

  defp in_gb(nil), do: ""

  defp in_gb(bytes) when rem(bytes, @gib) == 0, do: to_string(div(bytes, @gib))
  defp in_gb(bytes), do: to_string(Float.round(bytes / @gib, 3))

  defp storage_kind_label(:recorded_files), do: "Recorded body files"
  defp storage_kind_label(:documents), do: "Uploaded documents"
  defp storage_kind_label(:simulation_copies), do: "Simulations' recorded windows"

  defp when_storage_full(:recorded_files), do: "large bodies are cut short"
  defp when_storage_full(:documents), do: "new uploads are refused"
  defp when_storage_full(:simulation_copies), do: "no new window is copied"

  defp load_storage_stats(socket) do
    tenant = socket.assigns.tenant
    {:ok, stats} = Alternera.BodyStorage.get_tenant_storage_stats(tenant.id)

    socket
    |> assign(:storage_stats, stats)
    |> assign(:storage_usage, StorageReport.usage(tenant.id))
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

  # `Tenant.update/3` returns an `Ash.Error.Invalid`, never a changeset;
  # ErrorMessage renders its inner errors with their field names.
  defp format_changeset_errors(error), do: Alternera.ErrorMessage.human(error)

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

    <<first::binary-size(^first_chunk_size), rest::binary>> = str
    first <> do_insert_commas(rest)
  end

  defp do_insert_commas(<<>>), do: ""

  defp do_insert_commas(<<chunk::binary-size(3), rest::binary>>),
    do: "," <> chunk <> do_insert_commas(rest)

  defp format_partition_label(name) do
    case PartitionNaming.parse_partition_name(name) do
      {:ok, %{period: %Period{interval: :hour, start_at: start_at}}} ->
        Calendar.strftime(start_at, "%Y-%m-%d %H:00 UTC")

      {:ok, %{period: %Period{interval: :day, start_date: date}}} ->
        Calendar.strftime(date, "%Y-%m-%d")

      {:ok, %{period: %Period{interval: :month, start_date: date}}} ->
        Calendar.strftime(date, "%Y-%m")

      {:ok, %{year: y, week: w}} when not is_nil(y) ->
        "#{y}-W#{String.pad_leading(Integer.to_string(w), 2, "0")}"

      {:ok, %{period: %Period{interval: :week} = p}} ->
        case Period.to_year_week(p) do
          {y, w} -> "#{y}-W#{String.pad_leading(Integer.to_string(w), 2, "0")}"
          nil -> name
        end

      _ ->
        if String.ends_with?(name, "_default"), do: "default", else: name
    end
  end

  defp partition_droppable?(name, current_week) do
    case partition_period(name) do
      %Period{} = period ->
        Period.compare(period, Period.current(period.interval)) == :lt

      nil ->
        case partition_week(name) do
          {y, w} -> {y, w} < current_week
          nil -> false
        end
    end
  end

  defp partition_truncatable?(name, current_week) do
    case partition_period(name) do
      %Period{} = period ->
        Period.compare(period, Period.current(period.interval)) != :lt

      nil ->
        case partition_week(name) do
          {y, w} -> {y, w} >= current_week
          nil -> false
        end
    end
  end

  defp partition_period(name) do
    case PartitionNaming.parse_partition_name(name) do
      {:ok, %{period: %Period{} = period}} -> period
      _ -> nil
    end
  end

  defp partition_week(name) do
    case PartitionNaming.parse_partition_name(name) do
      {:ok, %{year: y, week: w}} when not is_nil(y) -> {y, w}
      _ -> nil
    end
  end

  # The pill, the retention units and the partition labels follow the
  # interval that is actually in force: weekly without advanced_retention,
  # whatever the stored value says.
  defp effective_interval(tenant), do: Tenant.effective_partition_interval(tenant)

  defp format_partition_interval(:hour), do: "Hourly"
  defp format_partition_interval(:day), do: "Daily"
  defp format_partition_interval(:week), do: "Weekly"
  defp format_partition_interval(:month), do: "Monthly"
  defp format_partition_interval(_), do: "Weekly"

  defp interval_pill(:hour), do: "alternera-pill-teal"
  defp interval_pill(:day), do: "alternera-pill-blue"
  defp interval_pill(:month), do: "alternera-pill-purple"
  defp interval_pill(_), do: "alternera-pill-gray"

  # Derives the banner display strings from a pending interval transition, or
  # nil when no banner should be shown. Single place for the staleness guard
  # and the formatted labels the template interpolates.
  defp interval_transition_banner(nil, _tenant), do: nil

  defp interval_transition_banner(transition, tenant) do
    if show_interval_transition?(transition, tenant) do
      configured_label = format_partition_interval(transition.configured_interval)

      %{
        configured_label: configured_label,
        old_label: format_old_intervals(transition.old_intervals),
        begins_on: format_transition_date(transition.effective_date),
        covers_through: format_transition_date(Date.add(transition.effective_date, -1))
      }
    else
      nil
    end
  end

  # Staleness guards: the cached transition must not be rendered when
  # (a) its effective date has already passed (long-lived session crossed it —
  #     the transition has completed), or
  # (b) it describes a different configured interval than the tenant's current
  #     setting (the setting changed out-of-band).
  defp show_interval_transition?(transition, tenant) do
    Date.after?(transition.effective_date, Date.utc_today()) and
      transition.configured_interval == (tenant.partition_interval || :week)
  end

  defp format_old_intervals(intervals) do
    Enum.map_join(intervals, "/", &format_partition_interval/1)
  end

  defp format_transition_date(%Date{} = date) do
    Calendar.strftime(date, "%b %-d, %Y")
  end

  defp retention_unit(:hour), do: "hours"
  defp retention_unit(:day), do: "days"
  defp retention_unit(:month), do: "months"
  defp retention_unit(_), do: "weeks"

  # Without a licence: the one number, in weeks, that applies to all data.
  defp free_retention(tenant), do: Tenant.effective_retention(tenant, :http_exchanges_retention)

  defp retention_bounds(interval), do: Defaults.retention_bounds(interval)

  # Convert retention values when interval changes in the edit form.
  # Normalizes to days first, then converts to the target unit.
  defp convert_retention_values(params, from_interval, to_interval) do
    retention_table_configs()
    |> Enum.reduce(%{}, fn {key, _label}, acc ->
      raw = params["#{key}_retention"]

      converted =
        case parse_integer_field(raw) do
          nil -> nil
          value -> convert_retention(value, from_interval, to_interval)
        end

      Map.put(acc, "#{key}_retention", if(converted, do: to_string(converted), else: ""))
    end)
    |> Map.put(
      "cleanup_interval_hours",
      params["cleanup_interval_hours"] || ""
    )
    |> maybe_carry("compiled_versions_to_keep", params)
  end

  # Keep what the user typed in a box the conversion does not touch;
  # without the key the template falls back to the stored tenant value.
  defp maybe_carry(form_data, key, params) do
    case params do
      %{^key => value} -> Map.put(form_data, key, value)
      _ -> form_data
    end
  end

  # Convert a retention value between intervals via days as intermediate unit
  defp convert_retention(value, same, same), do: value

  # 0 is "keep forever" in every unit and must survive the conversion.
  defp convert_retention(0, _from, _to), do: 0

  defp convert_retention(value, from, to) do
    days = to_days(value, from)
    from_days(days, to)
  end

  # Up to whole days, so that no conversion from hours keeps less than before.
  defp to_days(value, :hour), do: ceil(value / 24)
  defp to_days(value, :day), do: value
  defp to_days(value, :week), do: value * 7
  defp to_days(value, :month), do: value * 30

  defp from_days(days, :hour), do: max(1, days * 24)
  defp from_days(days, :day), do: max(1, round(days))
  defp from_days(days, :week), do: max(1, round(days / 7))
  defp from_days(days, :month), do: max(1, round(days / 30))

  defp retention_table_configs do
    [
      {"http_exchanges", "HTTP Exchanges"},
      {"websocket_sessions", "WebSocket Sessions & Messages"},
      {"pipeline_executions", "Pipeline Executions"},
      {"passthrough_stats", "Passthrough Stats"},
      {"certificate_errors", "Certificate Errors"},
      {"performance_metrics", "Performance Metrics"},
      {"test_executions", "Test Executions"},
      {"inbound_connections", "Inbound Connections"},
      {"outbound_connections", "Outbound Connections"}
    ]
  end
end
