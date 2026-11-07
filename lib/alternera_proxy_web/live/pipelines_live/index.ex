defmodule AlterneraProxyWeb.PipelinesLive.Index do
  use AlterneraProxyWeb, :live_view

  import AlterneraProxyWeb.Components.AlterneraDetailsView
  use AlterneraProxyWeb.PaletteAction
  import AlterneraProxyWeb.NotificationHelpers
  require Logger
  require Ash.Query

  @page_size 20

  @unlicensed_activation_message "Compiled pipelines are not covered by the current licence. " <>
                                   "Only None (Use Interpreted) can be activated."

  # Memory check interval (5 seconds)
  @memory_check_interval 30_000

  # Fields selected for list/table rows. Includes everything the expanded
  # details panel renders (labels, conditions, steps) so a
  # re-streamed row always has its data.
  @pipeline_list_fields [
    :id,
    :revision,
    :released_revision,
    :name,
    :description,
    :host_pattern,
    :priority,
    :enabled,
    :private,
    :labels,
    :conditions,
    :before,
    :implementation,
    :after,
    :on_error,
    :deadline_ms,
    :body_max_bytes,
    :over_limit,
    :failure_log_level,
    :access_groups,
    :access_proxy_users,
    :access_scopes,
    :source_exchange_id,
    :linked_exchange_snapshot_at,
    :inserted_at,
    :updated_at
  ]

  on_mount {AlterneraProxyWeb.LiveUserAuth, :live_user_required}

  alias AlterneraProxy.Assistant.Availability
  alias AlterneraProxy.Editing.Sessions
  alias AlterneraProxy.Matching
  alias AlterneraProxy.Pipelines
  alias AlterneraProxy.Pipelines.BodySteps
  alias AlterneraProxy.Pipelines.Calculations.NeedsRecompile
  alias AlterneraProxy.Pipelines.CompilationStatus
  alias AlterneraProxy.Pipelines.{CompilationSupervisor, Pipeline, Runtime, Storage}
  alias AlterneraProxy.Pipelines.Flow
  alias AlterneraProxy.Pipelines.PluginRegistry
  alias AlterneraProxy.Pipelines.Private
  alias AlterneraProxy.Pipelines.Step
  alias AlterneraProxy.Pipelines.Store.CacheKey
  alias AlterneraProxy.Plugins
  alias AlterneraProxy.Plugins.Configuration.Overrides
  alias AlterneraProxy.Settings
  alias AlterneraProxy.StreamTypes
  alias AlterneraProxy.Testing.PipelineTests
  alias AlterneraProxyWeb.Components.AlterneraExpandableTree
  alias AlterneraProxyWeb.Components.ReplayModal
  alias AlterneraProxyWeb.ListChanges
  alias AlterneraProxyWeb.Live.Hooks.VisibilityHook
  alias AlterneraProxyWeb.Live.Shared.CompiledVersions
  alias AlterneraProxyWeb.Live.Shared.ExpansionIds
  alias AlterneraProxyWeb.Live.Shared.FrozenWindow
  alias AlterneraProxyWeb.Live.Shared.ModalEditorNav
  alias AlterneraProxyWeb.Live.Shared.PipelineEditorHost
  alias AlterneraProxyWeb.Live.Shared.TreePaths
  alias AlterneraProxyWeb.Live.Shared.ViewerModalParam
  alias AlterneraProxyWeb.Periods
  alias AlterneraProxyWeb.PipelinesLive.ExecutionsTab
  alias AlterneraProxyWeb.PipelinesLive.FlowComponents
  alias AlterneraProxyWeb.PipelinesLive.GuardText
  alias AlterneraProxyWeb.PipelinesLive.ReplayHost
  alias AlterneraProxyWeb.PipelinesLive.ReplayPicker
  alias AlterneraProxyWeb.PipelinesLive.TestReview
  alias AlterneraProxyWeb.PipelinesLive.TestSchedule
  alias AlterneraProxyWeb.PipelinesLive.TestStatus
  alias AlterneraProxyWeb.PipelineWriteAccess
  alias AlterneraProxyWeb.ProxyMonitor.Shared.DatetimeHelpers
  alias AlterneraProxyWeb.TestWriteAccess
  alias AlterneraProxyWeb.Workbench
  alias AlterneraProxyWeb.Workbench.PipelineEditorItem

  import AlterneraProxyWeb.Components.AlterneraExpandableTree
  import AlterneraProxyWeb.Components.ListChangeChip, only: [list_change_chip: 1]

  import AlterneraProxyWeb.Components.ListView,
    only: [
      view_toggle: 1,
      label_filter_chips: 1,
      active_label_filters: 1,
      tree_leaf_row: 1,
      group_action_button: 1
    ]

  import AlterneraProxyWeb.AlterneraEmptyState, only: [alternera_empty_state: 1]

  @doc """
  What the assistant sidebar is told is selected here (spec 057, FR-014):
  the pipeline open in the editor. A new pipeline not saved yet is named by
  its draft's `"new:<uuid>"` (`{:pipeline_editor_new_draft, id}` from the
  editor), which the agent joins as it joins a saved one's. Read by
  `AlterneraProxyWeb.Live.Hooks.AssistantHook.page_context/1` at send time.
  """
  def assistant_page_context(assigns) do
    case {assigns[:selected_pipeline], assigns[:editor_new_draft]} do
      {%{id: id}, _} when is_binary(id) -> [page: :pipelines, pipeline_id: id]
      {%{id: nil}, "new:" <> _ = draft} -> [page: :pipelines, pipeline_id: draft]
      _ -> [page: :pipelines]
    end
  end

  @impl true
  def mount(params, session, socket) do
    # Get the current user from socket assigns (set by LiveUserAuth)
    current_user = socket.assigns[:current_user]
    tenant_id = get_tenant_id(session, current_user)

    # Attach visibility hook and start timers if connected
    socket =
      if connected?(socket) do
        # The tenant's topic carries compilation results and every committed
        # pipeline write, from any surface (ClearCacheAfterChange broadcasts it
        # after the transaction); the writes keep the "Pipelines changed" badge
        # honest, see handle_info below. A tenant switch resubscribes.
        if tenant_id do
          Phoenix.PubSub.subscribe(AlterneraProxy.PubSub, "pipelines:#{tenant_id}")
          # Stored pipeline test runs (spec 067 FR-033): the badges follow
          # every run, from this page or any other.
          Phoenix.PubSub.subscribe(AlterneraProxy.PubSub, "pipeline_tests:#{tenant_id}")

          # Live pipeline-execution updates for the Executions tab (batched via
          # StreamBuffer). handle_params activates/deactivates the stream
          # based on the visible tab.
          AlterneraProxy.StreamBuffer.subscribe([pipeline_executions_stream(tenant_id)], self())
        end

        socket
        |> VisibilityHook.attach(restart_timer: {:update_memory, @memory_check_interval})
        |> then(fn s ->
          if Application.get_env(:alternera_proxy, :show_navbar_memory, false) do
            Process.send_after(self(), :update_memory, @memory_check_interval)
          end

          s
        end)
      else
        socket
        |> assign(:tab_hidden, false)
        |> assign(:woke_from_hibernation, false)
      end

    # Build current_uri from params to preserve query params from other pages
    current_uri = build_pipelines_uri(params)

    # Initialize filters
    initial_filters = %{
      "enabled" => "all",
      "pivot" => "all",
      "name" => "",
      "pattern" => ""
    }

    socket =
      socket
      |> assign(:memory_usage, format_memory(get_memory()))
      |> assign(:tenant_id, tenant_id)
      |> assign_pipeline_write_access(socket.assigns[:mount_memberships])
      |> assign(:timezone, (current_user && current_user.timezone) || "UTC")
      # Tab navigation state - nil until handle_params resolves the pipelines_tab
      # param, so the first handle_params always syncs the active streams
      |> assign(:active_tab, nil)
      |> assign(:release_control, release_control?(tenant_id))
      |> assign(:page_title, "Pipelines")
      |> assign(:current_scope, current_user)
      |> assign(:current_uri, current_uri)
      |> assign(:selected_pipeline, nil)
      |> assign(:editor_session, nil)
      |> assign(:show_editor, false)
      # What the page knows of the editor shown (`PipelineEditorHost.state/0`):
      # unsaved changes, watching, the close question, the last save's warnings.
      |> assign(:editor_host, PipelineEditorHost.new_state())
      # The host's `new_draft`, for `assistant_page_context/1` (`put_editor_host/2`).
      |> assign(:editor_new_draft, nil)
      |> assign(:editor_preview, nil)
      |> assign(:editor_opened_exchange, nil)
      |> assign(:editor_reveal_step, nil)
      # The Pipeline Executions modal's URL parameter (spec 066), handed to
      # `PipelineExecutionsModal` as it is; only an :index URL carries it.
      |> assign(:pipeline_executions_param, nil)
      |> assign(:show_test, false)
      |> assign(:compilation_status, nil)
      |> assign(:available_versions, [])
      |> assign(:version_names, %{})
      |> assign(:active_version, nil)
      |> assign(:selected_version, nil)
      |> assign(:selected_version_options, %{})
      |> assign(:compiled_pipelines_licensed, compiled_pipelines_licensed?())
      |> assign(:compiling, false)
      # Set by `push_view_state_to_url/1` and read once by `apply_action/3`:
      # a patch that mirrors expansion state carries nothing the list is
      # loaded from.
      |> assign(:skip_list_reload, false)
      |> assign(:list_refreshing, false)
      |> assign(:show_compile_modal, false)
      |> assign(:compile_options, %{
        version_name: "",
        record_execution: true,
        record_exchanges: true,
        debug_mode: false
      })
      |> assign(:compilation_task, nil)
      |> assign(:enabled_pipelines_count, 0)
      |> assign(:pipeline_drafts, %{})
      |> assign(:pipeline_body_steps, %{})
      # Filter and pagination assigns
      |> assign(:filters, initial_filters)
      |> assign(:active_filter_count, 0)
      |> assign(:filters_collapsed, false)
      |> assign(:current_page, 1)
      |> assign(:per_page, @page_size)
      |> assign(:total_pages, 0)
      |> assign(:total_count, 0)
      |> assign(:displayed_count, 0)
      |> assign(:pipelines_changed_since_compilation, false)
      |> stream(:pipelines, [])
      # Sorting
      |> assign(:sort_field, :priority)
      |> assign(:sort_direction, :asc)
      # Tree view / labels state
      |> assign(:view_mode, :labels)
      # The send icon's popover, read on the click, and the Replay dialog.
      |> assign(:replay_picker, nil)
      |> assign(:replay, nil)
      # The list has not been read yet (start_initial_load/1).
      |> assign(:list_loading, true)
      |> assign(:group_by_keys, [])
      |> assign(:group_by_keys_initialized, false)
      |> assign(:available_label_keys, [])
      |> assign(:labels_tree, [])
      |> assign(:labels_view_pipelines, [])
      |> assign(:labels_expanded, MapSet.new())
      |> assign(:label_filters, %{})
      # Table row expansion + tree node bulk-action state
      |> assign(:expanded_ids, MapSet.new())
      |> assign(:node_bulk_running, MapSet.new())
      # Stored pipeline test runs (spec 067 FR-033): each pipeline's status,
      # the scopes running ("all" or a tree path) and their tasks by ref.
      |> assign(:pipeline_test_status, %{})
      # Spec 067 S7: how many of the tenant's tests have pending updates.
      |> assign(:pipeline_tests_with_updates, 0)
      |> assign(:pipeline_tests_running, MapSet.new())
      |> assign(:pipeline_test_tasks, %{})
      # Test schedules on tree nodes (spec 067 S8): the tenant's node
      # schedules by their labels, and the node whose schedule is open.
      |> assign(:node_schedules, %{})
      |> assign(:schedule_node, nil)
      |> assign(:schedule_node_form, nil)
      # Other people's writes, live (spec 061, `ListChanges`)
      |> assign(:page_pipeline_ids, MapSet.new())
      |> ListChanges.init()
      |> then(fn s ->
        cond do
          is_nil(tenant_id) ->
            s

          # `handle_params/3` loads the list for `:index` straight after, with
          # the URL's view, filters and tab applied; loading it here as well
          # read every pipeline of the tenant twice per render. The editor
          # actions do not load it there, so the list behind the editor is
          # loaded here.
          s.assigns.live_action == :index ->
            load_compilation_status(s)

          true ->
            s
            |> load_compilation_status()
            |> start_initial_load()
        end
      end)

    {:ok, socket}
  end

  @impl true
  def handle_params(params, url, socket) do
    # Check for tenant change from URL param (per-tab tenant support)
    socket = maybe_handle_tenant_change(socket, params)

    # Update current_uri to preserve query params
    current_uri = build_pipelines_uri(params)

    # Parse sort params from URL
    sort_field = parse_sort_field(params["sort_by"])
    sort_direction = parse_sort_direction(params["sort_dir"])

    # Parse filters_collapsed from URL params
    filters_collapsed = params["pipelines_filters_collapsed"] == "true"

    # Parse tree view params from URL (only override assigns when params are present)
    view_mode = if params["pipelines_view"] == "table", do: :table, else: :labels

    socket =
      socket
      |> assign(:current_uri, current_uri)
      |> assign(:pipeline_executions_param, params["pipeline_executions"])
      |> assign(:sort_field, sort_field)
      |> assign(:sort_direction, sort_direction)
      |> assign(:filters_collapsed, filters_collapsed)
      |> assign(:view_mode, view_mode)
      |> assign_list_params(params)
      |> maybe_assign_from_param(
        :group_by_keys,
        params["pipelines_group_by"],
        &parse_comma_list/1,
        init_flag: :group_by_keys_initialized
      )
      |> maybe_assign_from_param(
        :labels_expanded,
        params["pipelines_expanded"],
        &parse_comma_set/1
      )
      |> maybe_assign_from_param(
        :expanded_ids,
        params["pipelines_row_expanded"],
        &parse_comma_set/1
      )
      |> upgrade_expanded_ids()

    socket = track_shown_list(socket, params)

    # Tab navigation: "pipelines" (default) | "executions" | "stores"
    new_tab = parse_pipelines_tab(params["pipelines_tab"])
    tab_changed = new_tab != socket.assigns.active_tab

    socket =
      socket
      |> assign(:active_tab, new_tab)
      |> assign(:exec_filters, exec_filters_from_params(params))
      |> assign(:exec_time_range, DatetimeHelpers.parse_time_range(params["time_range"], 60))
      |> then(fn socket ->
        %{exec_time_range: range, timezone: tz} = socket.assigns
        assign(socket, :exec_time_anchor, Periods.parse_anchor(range, params["time_at"], tz))
      end)
      |> assign(:exec_date_from, params["pipelines_date_from"] || "")
      |> assign(:exec_date_to, params["pipelines_date_to"] || "")
      |> assign(:exec_expanded_rows, params["pipelines_exec_expanded"] || "")
      |> assign(:exec_page, parse_page(params["pipelines_exec_page"]))

    # Changes that waited while the Executions tab was shown (spec 061).
    if tab_changed and new_tab == "pipelines" and ListChanges.pending?(socket),
      do: send(self(), :apply_list_changes)

    socket =
      if tab_changed do
        sync_pipeline_execution_streams(socket, new_tab)
      else
        socket
      end

    # Shared `paused_at` URL param (same key the monitor uses) is the source of
    # truth for the Executions tab pause state and its frozen query window.
    socket = sync_executions_pause(socket, FrozenWindow.parse(params))

    # A review asked for by address (the flow's Tests mode links here):
    # opened once the page is connected, once per address.
    socket = maybe_open_url_review(socket, params)

    socket =
      socket
      |> apply_route(socket.assigns.live_action, params)
      |> reveal_step_param(params, url)
      |> then(&ModalEditorNav.release_session(&1, shown_editor_id(&1.assigns)))

    {:noreply, socket}
  end

  # `?step=<step id>` on the editor (a link the assistant writes, spec 058
  # R2; the step's stored id, a node key works too within one load): the
  # editor brings that step into view for this user once, and the param
  # leaves the URL (`replace`, every other param kept) so a reload does
  # not jump again. The request carries a unique ref because the patch
  # runs `handle_params` again before the editor renders: the assign has
  # to survive that pass, and the editor acts on each ref once. A
  # disconnected render leaves the URL alone (a patch there would turn
  # into a redirect); the connected mount handles the param.
  defp reveal_step_param(
         %{redirected: nil, assigns: %{live_action: :edit, show_editor: true}} = socket,
         %{"step" => step},
         url
       ) do
    if connected?(socket) do
      socket =
        if is_binary(step) and Regex.match?(~r/\A[\w:.\-]{1,80}\z/, step) do
          assign(socket, :editor_reveal_step, {step, System.unique_integer([:positive])})
        else
          Logger.warning(
            "PipelinesLive ignored step=#{inspect(step)} on pipeline " <>
              "#{inspect(socket.assigns.selected_pipeline.id)}: not a step id"
          )

          socket
        end

      push_patch(socket, to: url_without_query_param(url, "step"), replace: true)
    else
      socket
    end
  end

  defp reveal_step_param(socket, _params, _url), do: socket

  defp url_without_query_param(url, key) do
    %URI{path: path, query: query} = URI.parse(url)
    rest = query |> to_string() |> URI.decode_query() |> Map.delete(key)

    if rest == %{}, do: path, else: path <> "?" <> URI.encode_query(rest)
  end

  # Apply a `paused_at` URL-param change: update StreamBuffer delivery and inform
  # the Executions tab component. On the very first handle_params the component
  # is not rendered yet — it initializes from the `initial_paused` prop instead
  # (hence the `previous != nil` guard).
  defp sync_executions_pause(socket, new_paused_at) do
    previous_paused = socket.assigns[:executions_paused]
    previous_anchor = socket.assigns[:executions_paused_at]
    new_paused = FrozenWindow.paused?(new_paused_at)

    if previous_paused == new_paused and previous_anchor == new_paused_at do
      socket
    else
      if connected?(socket) and socket.assigns.tenant_id do
        AlterneraProxy.StreamBuffer.update_pause_state(
          self(),
          pipeline_executions_stream(socket.assigns.tenant_id),
          new_paused
        )
      end

      if previous_paused != nil and socket.assigns.active_tab == "executions" do
        send_update(ExecutionsTab,
          id: "pipeline-executions-tab",
          set_paused: new_paused,
          paused_at: new_paused_at
        )
      end

      socket
      |> assign(:executions_paused, new_paused)
      |> assign(:executions_paused_at, new_paused_at)
    end
  end

  @impl true
  def terminate(_reason, socket) do
    if connected?(socket) do
      AlterneraProxy.StreamBuffer.unsubscribe(self())
    end

    :ok
  end

  # The pipelines list's panel filters, label filters and page live in the URL, so
  # a reload, a shared link or the editor's return path keeps them. They are
  # read on every pass and fall back to the defaults when absent: every event
  # that changes them patches the URL and lets this reload the list, which is
  # also what `apply_action(:index)` does. The `pipelines_list_` prefix keeps them
  # apart from the Executions tab's `pipelines_*` filters on the same page.
  @list_filter_params %{
    "name" => "pipelines_list_name",
    "pattern" => "pipelines_list_pattern",
    "enabled" => "pipelines_list_enabled",
    "pivot" => "pipelines_list_pivot"
  }
  @list_labels_param "pipelines_list_labels"
  @list_page_param "pipelines_list_page"

  defp default_list_filters do
    %{"enabled" => "all", "pivot" => "all", "name" => "", "pattern" => ""}
  end

  # The "not on this page" chip (spec 061) is about the list as it was shown:
  # a new page, sort, filter, grouping or view starts it afresh. Judged by
  # the URL's list params, not the assigns: the loader clamps a page past the
  # end, and the clamped page would then differ from the URL's on every
  # later patch, even one that only expands a row.
  defp track_shown_list(socket, params) do
    shown =
      params
      |> Map.take(
        ["sort_by", "sort_dir", "pipelines_view", "pipelines_group_by"] ++
          [@list_labels_param, @list_page_param | Map.values(@list_filter_params)]
      )
      |> Map.put(:tenant_id, socket.assigns[:tenant_id])

    socket =
      if socket.assigns[:list_params_shown] in [nil, shown],
        do: socket,
        else: ListChanges.reset_off_page(socket)

    assign(socket, :list_params_shown, shown)
  end

  defp assign_list_params(socket, params) do
    filters =
      Map.new(default_list_filters(), fn {key, default} ->
        {key, Map.get(params, Map.fetch!(@list_filter_params, key)) || default}
      end)

    socket
    |> assign(:filters, filters)
    |> assign(:active_filter_count, count_active_filters(filters))
    |> assign(:label_filters, decode_label_filters(params[@list_labels_param]))
    |> assign(:current_page, parse_page(params[@list_page_param]))
  end

  # Only non-default values are written, so a default list has a bare URL.
  defp list_filter_changes(filters) do
    Map.new(@list_filter_params, fn {key, param} ->
      value = filters[key]
      {param, if(value in [nil, "", "all"], do: nil, else: value)}
    end)
  end

  defp parse_page(value) when is_binary(value) do
    case Integer.parse(value) do
      {page, ""} when page > 1 -> page
      _ -> 1
    end
  end

  defp parse_page(_value), do: 1

  # Label keys and values are free text, so the map travels as one query
  # string inside `pipelines_list_labels` rather than as nested params, which
  # `build_pipelines_uri/1` and every other URL builder on this page drop.
  defp encode_label_filters(label_filters) when map_size(label_filters) == 0, do: nil
  defp encode_label_filters(label_filters), do: URI.encode_query(label_filters)

  # `URI.decode_query/1` is lenient and never raises, so a hand-edited value
  # becomes a label filter that matches nothing, shown as a chip that can be
  # removed like any other.
  defp decode_label_filters(encoded) when is_binary(encoded) and encoded != "" do
    URI.decode_query(encoded)
  end

  defp decode_label_filters(_encoded), do: %{}

  # Merges `changes` into the current query string (nil or "" drops a param)
  # and patches to it; `handle_params` reads the list state back and reloads.
  defp patch_list_params(socket, changes) do
    params =
      Enum.reduce(changes, current_query_params(socket), fn {key, value}, acc ->
        put_or_remove(acc, key, value)
      end)

    push_patch(socket, to: pipelines_path_with_params(params), replace: true)
  end

  defp current_query_params(socket) do
    case URI.parse(socket.assigns[:current_uri] || "/pipelines") do
      %URI{query: nil} -> %{}
      %URI{query: query} -> URI.decode_query(query)
    end
  end

  # Initial Executions-tab filters from URL params ("pipelines_" prefix, matching
  # the params the ExecutionsTab component emits via url_params_changed)
  defp exec_filters_from_params(params) do
    %{
      "pipeline_name" => Map.get(params, "pipelines_pipeline_name", ""),
      "host" => Map.get(params, "pipelines_host", ""),
      "exchange_id" => Map.get(params, "pipelines_exchange_id", ""),
      "status" => Map.get(params, "pipelines_status", "all"),
      "path" => Map.get(params, "pipelines_path", "")
    }
  end

  defp pipeline_executions_stream(tenant_id) do
    StreamTypes.pipeline_executions(StreamTypes.normalize_tenant_id(tenant_id))
  end

  # Only consume the pipeline_executions stream while the Executions tab is visible
  defp release_control?(tenant_id),
    do: AlterneraProxy.SettingsCache.get_setting(tenant_id, :release_control, false) == true

  # Whether what is saved is more than everyone gets.
  defp not_released?(%{revision: same, released_revision: same}), do: false
  defp not_released?(_pipeline), do: true

  defp parse_pipelines_tab(tab) when tab in ["executions", "stores", "releases"], do: tab
  defp parse_pipelines_tab(_tab), do: "pipelines"

  # The default tab leaves the param out of the URL.
  defp tab_param("pipelines"), do: nil
  defp tab_param(tab), do: tab

  defp sync_pipeline_execution_streams(socket, tab) do
    if connected?(socket) and socket.assigns.tenant_id do
      streams =
        if tab == "executions",
          do: [pipeline_executions_stream(socket.assigns.tenant_id)],
          else: []

      AlterneraProxy.StreamBuffer.update_active_streams(self(), streams)
    end

    socket
  end

  # Sentinel used in `?pipelines_group_by=` to mean "user explicitly chose no grouping".
  # Distinguishes from the param being absent (→ default grouping applies).
  @no_group_sentinel "none"

  defp parse_comma_list(nil), do: []
  defp parse_comma_list(""), do: []
  defp parse_comma_list(@no_group_sentinel), do: []
  defp parse_comma_list(str), do: String.split(str, ",", trim: true)

  defp parse_comma_set(nil), do: MapSet.new()
  defp parse_comma_set(""), do: MapSet.new()
  defp parse_comma_set(str), do: str |> String.split(",", trim: true) |> MapSet.new()

  defp maybe_assign_from_param(socket, key, raw, parser, opts \\ [])

  defp maybe_assign_from_param(socket, _key, nil, _parser, _opts), do: socket

  defp maybe_assign_from_param(socket, key, raw, parser, opts) when is_binary(raw) do
    socket = assign(socket, key, parser.(raw))

    case Keyword.get(opts, :init_flag) do
      nil -> socket
      flag -> assign(socket, flag, true)
    end
  end

  # With the Workbench on, the editor is a Workbench tab and the page shows
  # its list: `/pipelines/:id/edit` opens `pipeline:<id>` (with the preview's
  # exchange, choice and a step to bring into view, `PipelineEditorItem.edit_key/2`)
  # and `/pipelines/new` a new pipeline's tab, seeded as the route says.
  # Without the right to create, `/pipelines/new` is refused as before.
  defp apply_route(socket, action, params) when action in [:edit, :new] do
    cond do
      not Workbench.enabled?() ->
        apply_action(socket, action, params)

      action == :edit ->
        open_in_workbench(socket, PipelineEditorItem.edit_key(params["id"], params))

      socket.assigns.pipeline_write_access == :granted ->
        open_in_workbench(socket, PipelineEditorItem.new_key(params))

      true ->
        apply_action(socket, :new, params)
    end
  end

  defp apply_route(socket, action, params), do: apply_action(socket, action, params)

  # The tab opens in the Workbench (which reads the pipeline and refuses
  # what it may not open) and the page behind is its list. The URL goes to
  # the list, with the list's own parameters, once this handle_params is
  # done (`:workbench_show_list`); the patch replaces the editor's URL, so
  # Back does not open the editor again. The static render only draws the
  # list; the connected mount opens the tab.
  defp open_in_workbench(socket, key) do
    socket = apply_action(socket, :index, %{})

    if connected?(socket) do
      send(self(), :workbench_show_list)
      Workbench.open_or_queue(socket, key)
    else
      socket
    end
  end

  # A patch to the editor already open on this pipeline (the preview
  # selector writes `preview=`) keeps the pipeline it holds: reading it again
  # would hand the editor a new struct and reset its unsaved edits.
  defp apply_action(
         %{assigns: %{show_editor: true, selected_pipeline: %{id: id}}} = socket,
         :edit,
         %{"id" => id} = params
       ) do
    socket
    |> assign(:editor_preview, editor_preview_param(params))
    |> assign(:editor_opened_exchange, editor_exchange_param(params))
    |> assign(:return_to, Map.get(params, "return_to"))
  end

  defp apply_action(socket, :edit, %{"id" => id} = params) do
    pipeline = Pipeline.get_pipeline!(id, actor: socket.assigns.current_user)

    socket
    |> assign(:editor_preview, editor_preview_param(params))
    |> assign(:editor_opened_exchange, editor_exchange_param(params))
    |> assign(:editor_reveal_step, nil)
    |> assign(
      :page_title,
      if(socket.assigns.can_write_pipelines, do: "Edit Pipeline", else: "View Pipeline")
    )
    |> assign(:selected_pipeline, pipeline)
    |> reset_editor_state()
    |> assign(:show_editor, true)
    |> assign(:return_to, Map.get(params, "return_to"))
  rescue
    Ash.Error.Query.NotFound ->
      socket
      |> put_flash(:error, "Pipeline not found")
      |> push_navigate(to: ~p"/pipelines")

    error ->
      Logger.error("Failed to load pipeline #{id} for editing: #{inspect(error)}")

      socket
      |> put_flash(:error, "Could not load that pipeline")
      |> push_navigate(to: ~p"/pipelines")
  end

  # A member who may not write pipelines has nothing to do on the New Pipeline form;
  # the list is where they can read. The access is the one computed at mount
  # or on the tenant change `handle_params` just applied.
  defp apply_action(%{assigns: %{pipeline_write_access: access}} = socket, :new, _params)
       when access != :granted do
    %{current_user: user, tenant_id: tenant_id} = socket.assigns
    PipelineWriteAccess.log_refusal("PipelinesLive /pipelines/new", user, tenant_id, access)

    socket
    |> put_flash(:error, PipelineWriteAccess.refusal_message(access, "create pipelines"))
    |> push_navigate(to: ~p"/pipelines")
  end

  defp apply_action(socket, :new, params) do
    {socket, pipeline} = new_pipeline_for(socket, params)

    socket
    |> assign(:editor_preview, nil)
    |> assign(:editor_opened_exchange, nil)
    |> assign(:editor_reveal_step, nil)
    |> assign(:page_title, "New Pipeline")
    |> assign(:selected_pipeline, pipeline)
    |> reset_editor_state()
    |> assign(:show_editor, true)
    |> assign(:return_to, new_return_to(params))
  end

  defp apply_action(socket, :index, _params) do
    # A row or tree toggle patches the URL to mirror the expansion; the list
    # it would reload (count, page, enabled count, one read per expanded row,
    # and in the labels view every pipeline of the tenant twice) is the one
    # already on screen, so that one pass skips the load. The flag is consumed
    # here so the next patch, from a filter, a page or a sort, loads again.
    skip_reload? = socket.assigns.skip_list_reload

    socket
    |> assign(:skip_list_reload, false)
    |> assign(:page_title, "Pipelines")
    |> assign(:selected_pipeline, nil)
    |> assign(:show_editor, false)
    |> assign(:editor_opened_exchange, nil)
    |> assign(:editor_reveal_step, nil)
    |> put_editor_host(%{
      socket.assigns.editor_host
      | dirty: false,
        new_draft: nil,
        close_warning: false
    })
    |> assign(:return_to, nil)
    |> then(fn s ->
      # The Executions and Stores tabs own their own data - skip reloading the
      # (hidden) pipelines view; switching back re-enters here with
      # active_tab == "pipelines"
      cond do
        s.assigns.active_tab != "pipelines" or skip_reload? -> s
        s.assigns.list_loading -> start_initial_load(s)
        true -> maybe_load_view(s)
      end
    end)
  end

  # LiveView renders a page twice, for the HTML and again on the socket, and
  # the two share nothing. The list is read once: the dead render shows the
  # loading state, and the connected mount sends itself `:initial_list_load`
  # so its first reply goes out without waiting for the queries.
  defp start_initial_load(socket) do
    if connected?(socket), do: send(self(), :initial_list_load)
    socket
  end

  # A blank pipeline, or one seeded from a recorded exchange when the monitor
  # or Search sent the operator here through "Create Pipeline"
  # (`PipelineEditorHost.new_pipeline/3`). Nothing is created until the
  # operator saves. A seed that cannot be built is said in a flash, and the
  # form opens blank.
  defp new_pipeline_for(socket, params) do
    %{current_user: user, tenant_id: tenant_id} = socket.assigns

    case PipelineEditorHost.new_pipeline(params, user, tenant_id, &log_editor/2) do
      {pipeline, nil} -> {socket, pipeline}
      {pipeline, message} -> {put_flash(socket, :error, message), pipeline}
    end
  end

  # What the host logs for this page, from this module (its log level).
  defp log_editor(level, message), do: Logger.log(level, "[PipelinesLive] " <> message)

  # Another editor than the one shown (a patch from one pipeline's editor
  # to another's, or to a new one): what the page knew of the last one's
  # draft is not this one's. The editor sends its own state once it joins.
  defp reset_editor_state(socket) do
    host = socket.assigns.editor_host

    put_editor_host(socket, %{
      host
      | watching: false,
        dirty: false,
        close_warning: false,
        new_draft: nil
    })
  end

  # What the page knows of the editor shown, and the new pipeline's draft
  # from it for the assistant's page context.
  defp put_editor_host(socket, host) do
    socket
    |> assign(:editor_host, host)
    |> assign(:editor_new_draft, host.new_draft)
  end

  # The editor component shown now (its live component id), nil when none.
  defp shown_editor_id(%{show_editor: true, selected_pipeline: %{id: id}}), do: id || :new
  defp shown_editor_id(_assigns), do: nil

  defp new_return_to(%{"return_to" => return_to}) when is_binary(return_to) and return_to != "",
    do: return_to

  defp new_return_to(_params), do: nil

  @palette_events ~w[show_compile_modal clear_filters]

  @impl true
  def handle_event("delete", %{"id" => id}, socket) do
    with_pipeline_write(socket, "delete", "delete pipelines", fn ->
      delete_pipeline(socket, id)
    end)
  end

  @impl true
  def handle_event("toggle_enabled", %{"pipeline_id" => id}, socket) do
    with_pipeline_write(socket, "toggle_enabled", "enable or disable pipelines", fn ->
      toggle_pipeline_enabled(socket, id)
    end)
  end

  # A new sort sends the table back to page 1, so the page goes too. The
  # default order (priority ascending) is left out of the URL.
  def handle_event("sort", %{"field" => field, "direction" => direction}, socket) do
    {field, direction} =
      case {parse_sort_field(field), parse_sort_direction(direction)} do
        {:priority, :asc} -> {nil, nil}
        _ -> {field, direction}
      end

    changes = %{"sort_by" => field, "sort_dir" => direction, @list_page_param => nil}
    {:noreply, patch_list_params(socket, changes)}
  end

  @impl true
  # The send icon: its popover reads on the click (`ReplayPicker`), again
  # for each open. The role is read again too.
  def handle_event("replay_picker_open", %{"id" => id}, socket) when is_binary(id) do
    %{current_user: user, tenant_id: tenant_id} = socket.assigns

    with :granted <- test_write(socket, "replay_picker_open", "replay a request"),
         {:ok, picker} <- ReplayPicker.read(id, user, tenant_id) do
      {:noreply, assign(socket, :replay_picker, picker)}
    else
      {:refused, reason} ->
        Logger.warning("PipelinesLive: Send a request refused: #{reason}")
        {:noreply, notify_error(socket, "That pipeline offers no request to send.")}
    end
  end

  def handle_event("replay_picker_close", _params, socket),
    do: {:noreply, assign(socket, :replay_picker, nil)}

  # A pick: the id came from the browser, so it must be one the popover holds.
  def handle_event("replay_picker_pick", %{"exchange" => id}, socket) do
    picker = socket.assigns.replay_picker

    if picker && ReplayPicker.offered?(picker, id) do
      case test_write(socket, "replay_picker_pick", "replay a request") do
        :granted ->
          source = ReplayPicker.source(picker, id)
          {:noreply, socket |> assign(:replay_picker, nil) |> open_replay(picker, source)}

        {:refused, message} ->
          {:noreply, notify_error(socket, message)}
      end
    else
      Logger.warning("PipelinesLive: ignored the pick of exchange #{inspect(id)} for a replay")
      {:noreply, socket}
    end
  end

  # New request in the popover: the pipeline was read when it opened.
  def handle_event("replay_picker_new", _params, socket) do
    case {socket.assigns.replay_picker,
          test_write(socket, "replay_picker_new", "replay a request")} do
      {nil, _access} ->
        Logger.warning("PipelinesLive: ignored New request with no popover open")
        {:noreply, socket}

      {picker, :granted} ->
        source = %{request: picker.request}
        {:noreply, socket |> assign(:replay_picker, nil) |> open_replay(picker, source)}

      {_picker, {:refused, message}} ->
        {:noreply, notify_error(socket, message)}
    end
  end

  def handle_event("test_pipeline", %{"id" => id}, socket) do
    pipeline = Pipeline.get_pipeline!(id, actor: socket.assigns.current_user)

    socket =
      socket
      |> assign(:selected_pipeline, pipeline)
      |> assign(:show_test, true)

    {:noreply, socket}
  rescue
    Ash.Error.Query.NotFound ->
      socket = notify_error(socket, "Pipeline not found")
      {:noreply, socket}

    error ->
      Logger.error("Failed to test pipeline #{id}: #{inspect(error)}")
      socket = notify_error(socket, "Could not test the pipeline")
      {:noreply, socket}
  end

  # Drops a pipeline's unsaved edits (the list's draft badge).
  def handle_event("discard_draft", %{"id" => id}, socket) do
    if socket.assigns.can_write_pipelines do
      key = Sessions.key(socket.assigns.tenant_id, :pipeline, id)

      case Sessions.discard(key, socket.assigns.current_user) do
        :ok ->
          {:noreply, socket |> notify_success("Draft discarded") |> load_pipelines()}

        {:error, error} ->
          Logger.error("Failed to discard the draft of pipeline #{id}: #{inspect(error)}")
          {:noreply, notify_error(socket, "The draft could not be discarded")}
      end
    else
      Logger.warning("Discarding a draft refused: the user may not write pipelines")
      {:noreply, notify_error(socket, "You don't have permission to discard drafts")}
    end
  end

  # Close, the modal's ✕, Escape and the backdrop. A draft with unsaved
  # changes is not closed at once: the action row says so in the page and
  # offers Keep editing, Close and keep the draft, and Save and close (an
  # in-page question: a browser that suppresses dialogs answers
  # `window.confirm` with false at once). A member who may not write, or
  # one who watches, has nothing of theirs to lose and closes at once.
  def handle_event("close_editor", _params, socket) do
    %{editor_host: host, can_write_pipelines: can_write?} = socket.assigns

    case PipelineEditorHost.request_close(host, can_write?) do
      {:ask, host} -> {:noreply, put_editor_host(socket, host)}
      :close -> {:noreply, close_editor(socket)}
    end
  end

  def handle_event("close_editor_stay", _params, socket),
    do: {:noreply, put_editor_host(socket, PipelineEditorHost.stay(socket.assigns.editor_host))}

  # The draft stays in the session (and on the list's badge).
  def handle_event("close_editor_keep", _params, socket), do: {:noreply, close_editor(socket)}

  @impl true
  def handle_event("close_test", _params, socket) do
    socket =
      socket
      |> assign(:show_test, false)
      |> assign(:selected_pipeline, nil)

    {:noreply, socket}
  end

  @impl true
  def handle_event("reorder", %{"from" => from, "to" => to}, socket) do
    with_pipeline_write(socket, "reorder", "reorder pipelines", fn ->
      reorder_pipelines_event(socket, from, to)
    end)
  end

  def handle_event("show_compile_modal", _params, socket) do
    %{current_user: current_user, tenant_id: tenant_id} = socket.assigns

    if has_compile_permission?(current_user, tenant_id) do
      {:noreply, assign(socket, :show_compile_modal, true)}
    else
      log_compile_refusal("show_compile_modal", current_user, tenant_id)

      {:noreply,
       notify_error(socket, compile_refusal_message(current_user, tenant_id, "compile pipelines"))}
    end
  end

  def handle_event("close_compile_modal", _params, socket) do
    {:noreply, assign(socket, :show_compile_modal, false)}
  end

  def handle_event("toggle_compile_option", %{"option" => option}, socket) do
    options = socket.assigns.compile_options
    key = String.to_existing_atom(option)
    updated_options = Map.put(options, key, !Map.get(options, key))
    {:noreply, assign(socket, :compile_options, updated_options)}
  end

  def handle_event("update_version_name", %{"value" => name}, socket) do
    # phx-keyup sends %{"key" => ..., "value" => ...}
    options = socket.assigns.compile_options
    updated_options = Map.put(options, :version_name, name)
    {:noreply, assign(socket, :compile_options, updated_options)}
  end

  # Filter event handlers
  def handle_event("search", _params, socket) do
    Logger.info("[Pipelines] Performing search with filters: #{inspect(socket.assigns.filters)}")

    socket =
      socket
      |> assign(:current_page, 1)
      |> maybe_load_view()

    {:noreply, socket}
  end

  # A filter change sends the list back to page 1, so the page goes too.
  def handle_event("update_filters", %{"filters" => filters}, socket) do
    Logger.info("[Pipelines] Updating filters: #{inspect(filters)}")

    changes = filters |> list_filter_changes() |> Map.put(@list_page_param, nil)
    {:noreply, patch_list_params(socket, changes)}
  end

  # Clears the panel's four fields. Label filters have their own "Clear all".
  def handle_event("clear_filters", _params, socket) do
    changes =
      default_list_filters() |> list_filter_changes() |> Map.put(@list_page_param, nil)

    {:noreply, patch_list_params(socket, changes)}
  end

  # Reads the list again where it stands: page, sort and filters stay. The
  # read happens in `:refresh_list`, so this reply puts the spinner on screen
  # before the queries run.
  def handle_event("refresh_list", _params, socket) do
    send(self(), :refresh_list)
    {:noreply, assign(socket, :list_refreshing, true)}
  end

  def handle_event("toggle_filters", _params, socket) do
    new_collapsed = !socket.assigns.filters_collapsed

    # Build URL with new collapsed state
    current_uri = socket.assigns.current_uri
    base_path = "/pipelines"

    # Parse existing query params
    query_params =
      case URI.parse(current_uri) do
        %URI{query: nil} -> %{}
        %URI{query: query} -> URI.decode_query(query)
      end

    # Update or remove the collapsed param
    query_params =
      if new_collapsed do
        Map.put(query_params, "pipelines_filters_collapsed", "true")
      else
        Map.delete(query_params, "pipelines_filters_collapsed")
      end

    new_uri =
      if map_size(query_params) > 0 do
        base_path <> "?" <> URI.encode_query(query_params)
      else
        base_path
      end

    {:noreply, push_patch(socket, to: new_uri, replace: true)}
  end

  # Tree view / labels event handlers
  def handle_event("switch_view", %{"mode" => mode}, socket) do
    view_mode = if mode == "labels", do: :labels, else: :table

    socket =
      socket
      |> assign(:view_mode, view_mode)
      |> maybe_load_view()

    {:noreply, push_view_state_to_url(socket)}
  end

  def handle_event("add_group_key", %{"key" => key}, socket) do
    group_by_keys = socket.assigns.group_by_keys

    socket =
      if key in group_by_keys do
        socket
      else
        socket
        |> assign(:group_by_keys, group_by_keys ++ [key])
        |> assign(:group_by_keys_initialized, true)
        |> build_labels_tree()
      end

    {:noreply, push_view_state_to_url(socket)}
  end

  def handle_event("remove_group_key", %{"key" => key}, socket) do
    group_by_keys = List.delete(socket.assigns.group_by_keys, key)

    socket =
      socket
      |> assign(:group_by_keys, group_by_keys)
      |> assign(:group_by_keys_initialized, true)
      |> build_labels_tree()

    {:noreply, push_view_state_to_url(socket)}
  end

  def handle_event("reorder_group_keys", %{"from" => from, "to" => to}, socket) do
    keys = socket.assigns.group_by_keys
    from_idx = if is_integer(from), do: from, else: String.to_integer(from)
    to_idx = if is_integer(to), do: to, else: String.to_integer(to)
    item = Enum.at(keys, from_idx)
    keys = List.delete_at(keys, from_idx)
    keys = List.insert_at(keys, to_idx, item)

    socket =
      socket
      |> assign(:group_by_keys, keys)
      |> assign(:group_by_keys_initialized, true)
      |> build_labels_tree()

    {:noreply, push_view_state_to_url(socket)}
  end

  def handle_event("add_group_key_select", %{"key" => ""}, socket) do
    {:noreply, socket}
  end

  def handle_event("add_group_key_select", %{"key" => key}, socket) do
    if key in socket.assigns.group_by_keys do
      {:noreply, socket}
    else
      socket =
        socket
        |> assign(:group_by_keys, socket.assigns.group_by_keys ++ [key])
        |> assign(:group_by_keys_initialized, true)
        |> build_labels_tree()

      {:noreply, push_view_state_to_url(socket)}
    end
  end

  # Alt/Option-click: acts on everything BELOW the clicked node. See
  # `TestsListTab` for the full reasoning — collapsing tidies the branch in
  # place (the node itself stays open), and the direction is decided by the
  # descendants rather than by the node, so the gesture stays a true toggle.
  def handle_event("toggle_labels_node", %{"path" => path, "recursive" => "1"} = params, socket) do
    case recursive_toggle(socket, path) do
      :unchanged -> handle_event("toggle_labels_node", Map.delete(params, "recursive"), socket)
      socket -> {:noreply, socket}
    end
  end

  def handle_event("toggle_tree_expand", %{"path" => path, "recursive" => "1"} = params, socket) do
    case recursive_toggle(socket, path) do
      :unchanged -> handle_event("toggle_tree_expand", Map.delete(params, "recursive"), socket)
      socket -> {:noreply, socket}
    end
  end

  # Toolbar button — the keyboard-reachable way to clear the tree, and the only
  # thing that drops `pipelines_expanded` from the URL in one step.
  def handle_event("collapse_all_labels_nodes", _params, socket) do
    socket = assign(socket, :labels_expanded, MapSet.new())
    {:noreply, push_view_state_to_url(socket)}
  end

  def handle_event("toggle_labels_node", %{"path" => path}, socket) do
    labels_expanded = socket.assigns.labels_expanded

    labels_expanded =
      if MapSet.member?(labels_expanded, path) do
        MapSet.delete(labels_expanded, path)
      else
        MapSet.union(labels_expanded, MapSet.new([path | missing_chain_paths(socket, path)]))
      end

    socket = assign(socket, :labels_expanded, labels_expanded)
    {:noreply, push_view_state_to_url(socket)}
  end

  # Table view: server-side row expansion (alternera_expandable_table)
  def handle_event("toggle_expand", %{"id" => id}, socket) do
    expanded = socket.assigns.expanded_ids

    expanded =
      if MapSet.member?(expanded, id) do
        MapSet.delete(expanded, id)
      else
        MapSet.put(expanded, id)
      end

    socket = assign(socket, :expanded_ids, expanded)

    # Stream rows don't re-render when assigns change, so re-insert the row on
    # BOTH expand and collapse — otherwise the expanded panel never shows/hides
    # (same reason TestsListTab uses force_restream_test).
    socket =
      case fetch_pipeline_for_row(id, socket.assigns.tenant_id, socket.assigns.current_user) do
        {:ok, pipeline} ->
          socket
          |> refresh_body_steps(pipeline)
          |> stream_insert(:pipelines, pipeline)

        {:error, error} ->
          Logger.error(
            "[PipelinesLive] Failed to reload pipeline #{id} for row expansion: #{inspect(error)}"
          )

          notify_error(socket, "Failed to load pipeline details")
      end

    # Mirror the expansion in the URL so it survives modals, navigation, reloads
    {:noreply, push_view_state_to_url(socket)}
  end

  # Tree view: expand/collapse an individual pipeline row (shares labels_expanded
  # with group paths — pipeline paths like "0.r1" are distinct strings)
  def handle_event("toggle_tree_expand", %{"path" => path}, socket) do
    labels_expanded = socket.assigns.labels_expanded

    labels_expanded =
      if MapSet.member?(labels_expanded, path) do
        MapSet.delete(labels_expanded, path)
      else
        MapSet.put(labels_expanded, path)
      end

    socket = assign(socket, :labels_expanded, labels_expanded)
    {:noreply, push_view_state_to_url(socket)}
  end

  # Swallows clicks on the tree-row action cluster so they don't bubble into
  # the row's toggle_tree_expand (LiveView dispatches only the closest phx-click)
  def handle_event("noop", _params, socket), do: {:noreply, socket}

  # Live list (spec 061): the pointer left a change dot (the hook removed it).
  def handle_event("list_change_seen", %{"id" => id}, socket),
    do: {:noreply, ListChanges.seen(socket, id)}

  def handle_event("dismiss_off_page_changes", _params, socket),
    do: {:noreply, ListChanges.reset_off_page(socket)}

  def handle_event("node_enable_pipelines", %{"path" => path}, socket) do
    start_node_bulk_update(socket, path, :enable)
  end

  def handle_event("node_disable_pipelines", %{"path" => path}, socket) do
    start_node_bulk_update(socket, path, :disable)
  end

  def handle_event("node_delete_pipelines", %{"path" => path}, socket) do
    start_node_bulk_update(socket, path, :delete)
  end

  # Stored pipeline test runs (spec 067 FR-033, FR-038). Anyone who may
  # open the editor may run them: a run stores its results and changes
  # nothing else.
  def handle_event("run_all_pipeline_tests", _params, socket),
    do: {:noreply, start_pipeline_tests(socket, "all", :all, "all pipelines")}

  def handle_event("node_run_pipeline_tests", %{"path" => path}, socket) do
    case TestStatus.node_pairs(socket.assigns.labels_tree, path) do
      nil ->
        Logger.warning("[PipelinesLive] node_run_pipeline_tests: no tree group at #{path}")
        {:noreply, notify_error(socket, "That group is no longer in the tree")}

      pairs ->
        scope = {:labels, Enum.sort(socket.assigns.label_filters) ++ pairs}
        what = pairs_label(pairs)
        {:noreply, start_pipeline_tests(socket, path, scope, what)}
    end
  end

  # The failure review of pipeline tests (spec 067 S5, FR-035): every
  # pipeline's, a tree node's (the page's label filters and the node's
  # pairs, as its Run tests takes them) or, from the editor's Tests panel,
  # one pipeline's. `TestReview` reads the queue and checks the role again.
  def handle_event("review_pipeline_test_failures", _params, socket),
    do: {:noreply, open_test_review(socket, :all, "review_pipeline_test_failures")}

  def handle_event("node_review_test_failures", %{"path" => path}, socket) do
    case TestStatus.node_pairs(socket.assigns.labels_tree, path) do
      nil ->
        Logger.warning("[PipelinesLive] node_review_test_failures: no tree group at #{path}")
        {:noreply, notify_error(socket, "That group is no longer in the tree")}

      pairs ->
        scope = {:labels, Enum.sort(socket.assigns.label_filters) ++ pairs}
        {:noreply, open_test_review(socket, scope, "node_review_test_failures")}
    end
  end

  # The update review of pipeline tests (spec 067 S7, FR-045): the pending
  # staleness updates on the stubs of every pipeline's tests, a tree
  # node's or, from the editor's Tests panel, one pipeline's.
  def handle_event("review_pipeline_test_updates", _params, socket),
    do: {:noreply, open_test_review(socket, :all, "review_pipeline_test_updates", :updates)}

  def handle_event("node_review_test_updates", %{"path" => path}, socket) do
    case TestStatus.node_pairs(socket.assigns.labels_tree, path) do
      nil ->
        Logger.warning("[PipelinesLive] node_review_test_updates: no tree group at #{path}")
        {:noreply, notify_error(socket, "That group is no longer in the tree")}

      pairs ->
        scope = {:labels, Enum.sort(socket.assigns.label_filters) ++ pairs}
        {:noreply, open_test_review(socket, scope, "node_review_test_updates", :updates)}
    end
  end

  # A tree node's test schedule (spec 067 S8, FR-034): set, edited or
  # removed in a modal by whoever may write tests. The node is kept by its
  # pairs, not its path: a path is the group's position in the tree, which
  # a reload can give to another group.
  def handle_event("node_schedule_open", %{"path" => path}, socket) do
    with :granted <- test_write(socket, "node_schedule_open"),
         pairs when is_list(pairs) <- TestStatus.node_pairs(socket.assigns.labels_tree, path) do
      schedule = socket.assigns.node_schedules[TestSchedule.labels_key(pairs)]

      {:noreply,
       socket
       |> assign(:schedule_node, %{pairs: pairs, label: pairs_label(pairs)})
       |> assign(:schedule_node_form, TestSchedule.new_form(schedule))}
    else
      {:refused, message} ->
        {:noreply, notify_error(socket, message)}

      nil ->
        Logger.warning("[PipelinesLive] node_schedule_open: no tree group at #{path}")
        {:noreply, notify_error(socket, "That group is no longer in the tree")}
    end
  end

  def handle_event("node_schedule_change", %{"schedule" => params}, socket) do
    if socket.assigns.schedule_node do
      {:noreply, assign(socket, :schedule_node_form, TestSchedule.validate(params))}
    else
      {:noreply, socket}
    end
  end

  def handle_event("node_schedule_toggle", _params, socket) do
    case socket.assigns.schedule_node_form do
      nil -> {:noreply, socket}
      form -> {:noreply, assign(socket, :schedule_node_form, TestSchedule.toggle_enabled(form))}
    end
  end

  def handle_event("node_schedule_close", _params, socket),
    do: {:noreply, assign(socket, schedule_node: nil, schedule_node_form: nil)}

  def handle_event("node_schedule_save", %{"schedule" => params}, socket) do
    %{current_user: user, tenant_id: tenant_id} = socket.assigns

    with :granted <- test_write(socket, "node_schedule_save"),
         %{pairs: pairs, label: label} <- socket.assigns.schedule_node do
      existing = socket.assigns.node_schedules[TestSchedule.labels_key(pairs)]

      case TestSchedule.save(existing, {:labels, pairs}, params, user, tenant_id) do
        {:ok, _schedule} ->
          {:noreply,
           socket
           |> assign(schedule_node: nil, schedule_node_form: nil)
           |> load_node_schedules()
           |> notify_success("Saved the test schedule of #{label}")}

        {:error, form} ->
          # Logged by `TestSchedule.save/5`.
          {:noreply, assign(socket, :schedule_node_form, form)}
      end
    else
      {:refused, message} ->
        {:noreply, notify_error(socket, message)}

      nil ->
        Logger.warning("[PipelinesLive] node_schedule_save without an open node")
        {:noreply, socket}
    end
  end

  def handle_event("node_schedule_remove", _params, socket) do
    %{current_user: user, tenant_id: tenant_id} = socket.assigns

    with :granted <- test_write(socket, "node_schedule_remove"),
         %{pairs: pairs, label: label} <- socket.assigns.schedule_node,
         %{} = schedule <- socket.assigns.node_schedules[TestSchedule.labels_key(pairs)] do
      case TestSchedule.remove(schedule, user, tenant_id) do
        :ok ->
          {:noreply,
           socket
           |> assign(schedule_node: nil, schedule_node_form: nil)
           |> load_node_schedules()
           |> notify_success("Removed the test schedule of #{label}")}

        {:error, error} ->
          # Logged by `TestSchedule.remove/3`.
          {:noreply,
           notify_error(socket, "The schedule could not be removed: #{format_ash_error(error)}")}
      end
    else
      {:refused, message} ->
        {:noreply, notify_error(socket, message)}

      nil ->
        Logger.warning("[PipelinesLive] node_schedule_remove: no schedule on the open node")
        {:noreply, notify_error(socket, "That schedule is no longer there")}
    end
  end

  # The value travels as `label`, not `value`: on a phx-click LiveView sends
  # the clicked button's own (empty) value under that key, which replaced the
  # label's value and filtered on "key=".
  def handle_event("filter_by_label", %{"key" => key, "label" => value}, socket) do
    {:noreply, patch_label_filters(socket, Map.put(socket.assigns.label_filters, key, value))}
  end

  def handle_event("remove_label_filter", %{"key" => key}, socket) do
    {:noreply, patch_label_filters(socket, Map.delete(socket.assigns.label_filters, key))}
  end

  def handle_event("clear_label_filters", _, socket) do
    {:noreply, patch_label_filters(socket, %{})}
  end

  # Pagination event handlers
  def handle_event("next_page", _params, socket) do
    new_page = min(socket.assigns.current_page + 1, socket.assigns.total_pages)
    {:noreply, patch_page(socket, new_page)}
  end

  def handle_event("prev_page", _params, socket) do
    new_page = max(socket.assigns.current_page - 1, 1)
    {:noreply, patch_page(socket, new_page)}
  end

  def handle_event("goto_page", %{"page" => page_str}, socket) do
    case Integer.parse(page_str) do
      {page, _} ->
        new_page = page |> max(1) |> min(socket.assigns.total_pages)
        {:noreply, patch_page(socket, new_page)}

      :error ->
        Logger.warning("[PipelinesLive] Ignoring goto_page with page #{inspect(page_str)}")
        {:noreply, socket}
    end
  end

  def handle_event("compile_pipelines", _params, socket) do
    tenant_id = socket.assigns.tenant_id
    current_user = socket.assigns.current_user
    options = socket.assigns.compile_options

    # Compiling needs the tenant-admin role AND the compiled_pipelines licence.
    if has_compile_permission?(current_user, tenant_id) do
      socket =
        socket
        |> assign(:compiling, true)
        |> assign(:show_compile_modal, false)

      # Schedule periodic status check while compiling
      if connected?(socket) do
        Process.send_after(self(), :check_compilation_progress, 1000)
      end

      # Start compilation with options and track the task
      task =
        Task.async(fn ->
          # Pass the options to the compilation supervisor
          # IMPORTANT: load_after_compile is set to false to prevent automatic activation
          result =
            CompilationSupervisor.compile_tenant(tenant_id,
              load_after_compile: false,
              compiler_options: options
            )

          # Store the recording preferences (this would be saved to user/tenant settings)
          if options.debug_mode do
            require Logger
            Logger.info("Compiling pipelines with debug mode enabled for tenant #{tenant_id}")
            Logger.info("Options: #{inspect(options)}")
          end

          result
        end)

      # Store the task reference so we can handle its completion
      # Button shows progress indicator, no notification needed
      socket = assign(socket, :compilation_task, task)
      {:noreply, socket}
    else
      log_compile_refusal("compile_pipelines", current_user, tenant_id)

      {:noreply,
       notify_error(socket, compile_refusal_message(current_user, tenant_id, "compile pipelines"))}
    end
  end

  def handle_event("download_source", %{"version" => version_str}, socket) do
    tenant_id = socket.assigns.tenant_id
    current_user = socket.assigns.current_user

    if has_compile_permission?(current_user, tenant_id) do
      version = String.to_integer(version_str)

      # Get the source code from storage
      case Storage.get_module(tenant_id, version) do
        {:ok, module_data} when not is_nil(module_data.source_code) ->
          # Create filename with tenant and version info
          clean_tenant_id = String.slice(tenant_id, 0..7)
          filename = "pipelines_#{clean_tenant_id}_v#{version}.ex"

          # Send the source code as a download (encode in base64)
          socket =
            socket
            |> push_event("download", %{
              filename: filename,
              content: Base.encode64(module_data.source_code),
              content_type: "text/x-elixir"
            })
            |> put_flash(:info, "Downloading source for version #{version}")

          {:noreply, socket}

        {:ok, _} ->
          socket = put_flash(socket, :error, "Source code not available for version #{version}")
          {:noreply, socket}

        {:error, reason} ->
          Logger.error(
            "Failed to retrieve source for version #{version} of tenant #{tenant_id}: #{inspect(reason)}"
          )

          socket = put_flash(socket, :error, "Failed to retrieve source for version #{version}")
          {:noreply, socket}
      end
    else
      log_compile_refusal("download_source", current_user, tenant_id)

      socket =
        put_flash(
          socket,
          :error,
          compile_refusal_message(current_user, tenant_id, "download source code")
        )

      {:noreply, socket}
    end
  end

  def handle_event("select_version", %{"version" => version_str}, socket) do
    # Just update UI state - doesn't activate the version
    selected_version =
      case version_str do
        "" -> nil
        nil -> nil
        v when is_binary(v) and v != "" -> String.to_integer(v)
      end

    {:noreply, assign_selected_version(socket, selected_version)}
  end

  def handle_event("delete_version", %{"version" => version_str}, socket) do
    tenant_id = socket.assigns.tenant_id
    current_user = socket.assigns.current_user

    cond do
      not compile_role?(current_user, tenant_id) ->
        Logger.warning(
          "delete_version refused for tenant #{tenant_id}: user is not a tenant admin"
        )

        {:noreply, put_flash(socket, :error, "You don't have permission to delete versions")}

      not compiled_pipelines_licensed?() ->
        Logger.warning(
          "delete_version refused for tenant #{tenant_id}: compiled pipelines are not " <>
            "covered by the current licence"
        )

        {:noreply, put_flash(socket, :error, @unlicensed_activation_message)}

      true ->
        delete_version(socket, tenant_id, String.to_integer(version_str))
    end
  end

  def handle_event("set_active_version", params, socket) do
    require Logger
    tenant_id = socket.assigns.tenant_id
    current_user = socket.assigns.current_user

    version = params["version"]
    Logger.info("set_active_version event received with params: #{inspect(params)}")

    Logger.info(
      "Version extracted: #{inspect(version)}, is_binary: #{is_binary(version)}, byte_size: #{if is_binary(version), do: byte_size(version), else: "N/A"}"
    )

    active_version = parse_version_param(version)
    Logger.info("Parsed active_version: #{inspect(active_version)}")

    # Mirrors the MCP tool: the role is always required, the licence only for
    # a non-nil version. Reverting to interpreted mode (nil) is the free-tier
    # default and must stay open after the compiled_pipelines licence lapses.
    cond do
      not compile_role?(current_user, tenant_id) ->
        Logger.warning(
          "set_active_version refused for tenant #{tenant_id}: user is not a tenant admin"
        )

        {:noreply,
         put_flash(socket, :error, "You don't have permission to change the active version")}

      not is_nil(active_version) and not compiled_pipelines_licensed?() ->
        Logger.warning(
          "set_active_version refused for tenant #{tenant_id}: activating version " <>
            "#{active_version} is not covered by the current licence"
        )

        {:noreply,
         socket
         |> put_flash(:error, @unlicensed_activation_message)
         |> load_compilation_status()}

      true ->
        {:noreply, do_set_active_version(socket, tenant_id, active_version)}
    end
  end

  def handle_event("run_gc", _params, socket) do
    :erlang.garbage_collect(self())
    {:noreply, assign(socket, :memory_usage, format_memory(get_memory()))}
  end

  def handle_event("select_pipelines_tab", %{"tab" => tab}, socket) do
    current_uri = socket.assigns[:current_uri] || "/pipelines"

    existing_params =
      case URI.parse(current_uri) do
        %URI{query: nil} -> %{}
        %URI{query: q} -> URI.decode_query(q)
      end

    updated_params =
      put_or_remove(existing_params, "pipelines_tab", tab_param(parse_pipelines_tab(tab)))

    {:noreply, push_patch(socket, to: pipelines_path_with_params(updated_params))}
  end

  # Row expand/collapse pushed by the RowExpander hook (Executions tab table)
  def handle_event("client_expanded_row", %{"id" => row_id}, socket) do
    if socket.assigns.active_tab == "executions" do
      send_update(ExecutionsTab, id: "pipeline-executions-tab", expand_row: row_id)
    end

    {:noreply, socket}
  end

  def handle_event("client_collapsed_row", %{"id" => row_id}, socket) do
    if socket.assigns.active_tab == "executions" do
      send_update(ExecutionsTab, id: "pipeline-executions-tab", collapse_row: row_id)
    end

    {:noreply, socket}
  end

  defp delete_pipeline(socket, id) do
    # Need to pass actor for authorization
    actor = socket.assigns.current_user

    try do
      # Get the pipeline - this will raise if not found
      pipeline = Pipeline.get_pipeline!(id, actor: actor)

      # Delete the pipeline
      case Pipeline.delete_pipeline(pipeline, actor: actor, context: change_origin()) do
        :ok ->
          # Clear the cache for this tenant
          Pipelines.clear_cache(socket.assigns.tenant_id)

          socket =
            socket
            |> notify_success("Pipeline deleted successfully")
            |> maybe_load_view()
            |> mark_pipelines_changed()

          {:noreply, socket}

        {:error, error} ->
          Logger.error("Failed to delete pipeline #{id}: #{inspect(error)}")
          socket = notify_error(socket, "Failed to delete the pipeline")
          {:noreply, socket}
      end
    rescue
      Ash.Error.Query.NotFound ->
        socket = notify_error(socket, "Pipeline not found")
        {:noreply, socket}

      error ->
        Logger.error("Failed to delete pipeline #{id}: #{inspect(error)}")
        socket = notify_error(socket, "Failed to delete the pipeline")
        {:noreply, socket}
    end
  end

  defp toggle_pipeline_enabled(socket, id) do
    actor = socket.assigns.current_user

    # Direct database update using Ash API
    try do
      # Get a fresh copy from the database - don't use cached state
      fresh_pipeline = Pipeline.get_pipeline!(id, actor: actor)

      # Toggle based on the fresh database state
      new_enabled = !fresh_pipeline.enabled

      result =
        fresh_pipeline
        |> Ash.Changeset.for_update(
          :update,
          %{enabled: new_enabled},
          actor: actor,
          context: change_origin()
        )
        |> Ash.update()

      case result do
        {:ok, updated_pipeline} ->
          # Cache clearing happens automatically via ClearCacheAfterChange module
          enabled_count = fetch_enabled_count(socket.assigns.tenant_id, actor)

          socket =
            if socket.assigns.view_mode == :labels do
              socket
              |> assign(:enabled_pipelines_count, enabled_count)
              |> mark_pipelines_changed()
              |> maybe_load_view()
            else
              socket
              |> refresh_body_steps(updated_pipeline)
              |> stream_insert(:pipelines, updated_pipeline)
              |> assign(:enabled_pipelines_count, enabled_count)
              |> mark_pipelines_changed()
            end

          {:noreply, socket}

        {:error, error} ->
          Logger.error("Failed to update pipeline: #{inspect(error)}")
          socket = notify_error(socket, "Failed to update the pipeline")
          {:noreply, socket}
      end
    rescue
      Ash.Error.Query.NotFound ->
        Logger.error("Pipeline not found with ID: #{id}")
        socket = notify_error(socket, "Pipeline not found")
        {:noreply, socket}

      e ->
        Logger.error("Exception in toggle_enabled: #{inspect(e)}")
        socket = notify_error(socket, "An error occurred while toggling the pipeline")
        {:noreply, socket}
    end
  end

  defp reorder_pipelines_event(socket, from, to) do
    pipelines = socket.assigns.pipelines
    actor = socket.assigns.current_user

    # Reorder pipelines and update priorities
    reordered = reorder_pipelines(pipelines, from, to)

    # Update priorities in database. The origin is this page, not the Task.
    origin = change_origin()

    Task.async(fn ->
      Enum.with_index(reordered, fn pipeline, index ->
        Pipeline.update_pipeline(pipeline, %{priority: (index + 1) * 10},
          actor: actor,
          context: origin
        )
      end)
    end)

    socket =
      socket
      |> assign(:pipelines, reordered)
      |> put_flash(:info, "Pipeline order updated")

    {:noreply, socket}
  end

  defp parse_version_param(""), do: nil
  defp parse_version_param(nil), do: nil
  defp parse_version_param(v) when is_binary(v) and v != "", do: String.to_integer(v)
  defp parse_version_param(v) when is_integer(v), do: v

  defp do_set_active_version(socket, tenant_id, active_version) do
    require Logger
    current_user = socket.assigns.current_user

    # CompilationStatus uses attribute-strategy multitenancy: without tenant:
    # the read raises and the version is silently never activated.
    case CompilationStatus.get_compilation_status_by_tenant(tenant_id,
           actor: current_user,
           tenant: tenant_id
         ) do
      {:ok, [status]} ->
        Logger.info(
          "Current status before update: active_version=#{inspect(status.active_version)}"
        )

        update_active_version(socket, tenant_id, status, active_version, current_user)

      error ->
        Logger.error("No compilation status found: #{inspect(error)}")
        put_flash(socket, :error, "No compilation status found")
    end
  end

  defp update_active_version(socket, tenant_id, status, active_version, current_user) do
    require Logger

    case CompilationStatus.update_compilation_status(status, %{active_version: active_version},
           actor: current_user
         ) do
      {:ok, updated_status} ->
        Logger.info("Successfully updated to: #{inspect(updated_status.active_version)}")
        maybe_load_compiled_module(tenant_id, active_version)
        message = build_version_update_message(active_version)
        socket |> put_flash(:info, message) |> load_compilation_status()

      {:error, error} ->
        Logger.error("Failed to update active version: #{inspect(error)}")
        put_flash(socket, :error, "Failed to update active version")
    end
  end

  defp maybe_load_compiled_module(_tenant_id, nil), do: :ok

  defp maybe_load_compiled_module(tenant_id, active_version) do
    require Logger

    case Runtime.load_module(tenant_id, active_version) do
      :ok ->
        Logger.info("Successfully loaded compiled module for version #{active_version}")

      {:error, reason} ->
        Logger.warning("Failed to load compiled module: #{inspect(reason)}")
    end
  end

  defp build_version_update_message(nil), do: "Active version updated to None (Interpreted)"
  defp build_version_update_message(version), do: "Active version updated to Version #{version}"

  @impl true
  # The first list (start_initial_load/1). A load that ran in between, or a
  # tab that is not the pipelines list, answered it already.
  def handle_info({ReplayModal, :closed, _id}, socket),
    do: {:noreply, assign(socket, :replay, nil)}

  def handle_info({ReplayModal, :show_run, _id, run}, socket),
    do: {:noreply, show_replay_run(socket, run)}

  def handle_info(:initial_list_load, socket) do
    if socket.assigns.list_loading and socket.assigns.active_tab in [nil, "pipelines"],
      do: {:noreply, maybe_load_view(socket)},
      else: {:noreply, socket}
  end

  # The Refresh button's read. A tab switch can get in ahead of it; the other
  # tabs do not show the list, and showing it again reads it anyway.
  def handle_info(:refresh_list, socket) do
    socket =
      if socket.assigns.active_tab in [nil, "pipelines"],
        do: maybe_load_view(socket),
        else: socket

    {:noreply, assign(socket, :list_refreshing, false)}
  end

  def handle_info(:check_compilation_progress, socket) do
    # Only check if we're still compiling
    if socket.assigns[:compiling] do
      prev_status = socket.assigns[:compilation_status]
      socket = load_compilation_status(socket)
      new_status = socket.assigns[:compilation_status]

      # Check if compilation just completed
      socket =
        if prev_status != new_status && new_status == "compiled" do
          socket
          |> push_event("notification", %{
            type: "success",
            message:
              "✅ Pipelines compiled successfully! Version #{socket.assigns.active_version} is now ready to be used."
          })
        else
          socket
        end

      # Schedule another check if still compiling
      if socket.assigns.compiling do
        Process.send_after(self(), :check_compilation_progress, 1000)
      end

      {:noreply, socket}
    else
      {:noreply, socket}
    end
  end

  @impl true
  def handle_info({ref, result}, %{assigns: %{pipeline_test_tasks: tasks}} = socket)
      when is_reference(ref) and is_map_key(tasks, ref) do
    Process.demonitor(ref, [:flush])
    {:noreply, finish_pipeline_tests(socket, ref, result)}
  end

  def handle_info({ref, result}, socket) when is_reference(ref) do
    # Check if this is our compilation task
    if socket.assigns[:compilation_task] && socket.assigns.compilation_task.ref == ref do
      # Clean up the task
      Process.demonitor(ref, [:flush])

      socket =
        socket
        |> assign(:compilation_task, nil)
        |> assign(:compiling, false)

      # Handle the compilation result
      case result do
        :ok ->
          # Success - just refresh status, button progress already indicates completion
          socket =
            socket
            |> load_compilation_status()
            |> maybe_load_view()

          {:noreply, socket}

        {:error, reason} ->
          error_message =
            case reason do
              :already_compiling -> "Compilation already in progress"
              _ -> "Compilation failed: #{inspect(reason)}"
            end

          Logger.error(error_message)
          {:noreply, notify_error(socket, error_message)}
      end
    else
      # Not our task, ignore
      {:noreply, socket}
    end
  end

  @impl true
  def handle_info(
        {:DOWN, ref, :process, _pid, reason},
        %{assigns: %{pipeline_test_tasks: tasks}} = socket
      )
      when is_map_key(tasks, ref) do
    {:noreply, finish_pipeline_tests(socket, ref, {:crashed, reason})}
  end

  def handle_info({:DOWN, ref, :process, _pid, _reason}, socket) do
    # Handle task crash
    if socket.assigns[:compilation_task] && socket.assigns.compilation_task.ref == ref do
      Logger.error("Compilation process crashed")

      socket =
        socket
        |> assign(:compilation_task, nil)
        |> assign(:compiling, false)
        |> notify_error("Compilation process crashed")

      {:noreply, socket}
    else
      {:noreply, socket}
    end
  end

  @impl true
  def handle_info({:compilation_completed, payload}, socket) do
    # Handle the compilation completed broadcast
    socket =
      case payload.status do
        :success ->
          socket
          |> assign(:compiling, false)
          # Reload status and versions
          |> load_compilation_status()
          # Reload pipelines to update hash
          |> maybe_load_view()
          |> push_event("notification", %{
            type: "success",
            message:
              "✅ Pipelines compiled successfully! Version #{payload.version} is now ready to be used."
          })

        :failed ->
          socket
          |> assign(:compiling, false)
          |> load_compilation_status()
          |> push_event("notification", %{
            type: "error",
            message: "Compilation failed: #{inspect(payload.error)}"
          })
      end

    {:noreply, socket}
  end

  # Memory monitoring - don't reschedule if tab is hidden (allows hibernation)
  @impl true
  def handle_info(:update_memory, socket) do
    unless socket.assigns.tab_hidden do
      Process.send_after(self(), :update_memory, @memory_check_interval)
    end

    {:noreply, assign(socket, :memory_usage, format_memory(get_memory()))}
  end

  # Node-level bulk enable/disable/delete finished. Replicates the single-pipeline
  # handlers' post-change bookkeeping ONCE: cache clear (delete), enabled count +
  # pipelines_changed_since_compilation refresh, full view reload, one summary flash.
  def handle_info(
        {:pipelines_node_bulk_complete, path, action, %{total: total, errors: errors}},
        socket
      ) do
    socket =
      assign(
        socket,
        :node_bulk_running,
        MapSet.delete(socket.assigns.node_bulk_running, node_bulk_key(path, action))
      )

    # Single-pipeline delete clears the cache explicitly (ClearCacheAfterChange also
    # ran per record, but mirror the handler); update path relies on the change hook.
    if action == :delete do
      Pipelines.clear_cache(socket.assigns.tenant_id)
    end

    # maybe_load_view refreshes enabled_pipelines_count; the pipelines did change,
    # deletions included, which updated_at could never show.
    socket =
      socket
      |> maybe_load_view()
      |> mark_pipelines_changed()

    socket =
      if errors > 0 do
        verb =
          case action do
            :enable -> "enable"
            :disable -> "disable"
            :delete -> "delete"
          end

        notify_error(socket, "#{errors} of #{total} pipelines failed to #{verb}")
      else
        past =
          case action do
            :enable -> "Enabled"
            :disable -> "Disabled"
            :delete -> "Deleted"
          end

        notify_success(socket, "#{past} #{total} pipelines")
      end

    {:noreply, socket}
  end

  # The editor's Tests panel asks for the review of its pipeline's failures.
  def handle_info({:pipeline_test_review, scope}, socket),
    do: {:noreply, open_test_review(socket, scope, "pipeline_test_review")}

  # ... and for the review of its tests' staleness updates (spec 067 S7).
  # Back to the flow the review was opened from, which reads the tests again.
  def handle_info(
        {:pipeline_test_review_closed},
        %{assigns: %{review_return: {"flow", id, tab}}} = socket
      ) do
    # Configuration is the flow without a `pipeline_tab`.
    query = if tab in ["tests", "executions", "history"], do: "?pipeline_tab=#{tab}", else: ""
    {:noreply, push_navigate(socket, to: "/pipelines/#{id}/flow#{query}")}
  end

  def handle_info(
        {:pipeline_test_review_closed},
        %{assigns: %{review_return: {"workbench", id, _tab}}} = socket
      ),
      do: {:noreply, Workbench.open_or_queue(socket, "pipeline-flow:#{id}")}

  def handle_info({:pipeline_test_review_closed}, socket), do: {:noreply, socket}

  def handle_info({:pipeline_test_review_updates, scope}, socket),
    do: {:noreply, open_test_review(socket, scope, "pipeline_test_review_updates", :updates)}

  # A staleness check of a pipeline test finished, here or anywhere else
  # (`TestStalenessChecker.check_pipeline_test/2`), or the update review
  # settled an update: the Update badges read their counts again.
  def handle_info({:pipeline_test_staleness_complete, _test_id, _result}, socket),
    do: {:noreply, updates_changed(socket)}

  def handle_info({:pipeline_test_updates_changed}, socket),
    do: {:noreply, updates_changed(socket)}

  # The pipeline test review's shared session (`Review.Session`, joined
  # with this process) and verdicts (`"tenant:<id>:tests"`, followed while
  # the review is open), for `TestReview`.
  def handle_info({:review, tenant_id, message}, socket) when is_binary(tenant_id) do
    TestReview.review_message(message)
    {:noreply, socket}
  end

  def handle_info({:review_decided, event}, socket) do
    TestReview.review_decided(event)
    {:noreply, socket}
  end

  # A stored pipeline test run finished, started here or anywhere else
  # (`PipelineTests.run_scope/3`): the badges read the latest results again.
  def handle_info({:pipeline_test_run, _run_id, _counts}, socket),
    do: {:noreply, refresh_test_status(socket)}

  # Batched pipeline executions from StreamBuffer - forward to the Executions tab
  def handle_info({:stream_batch, stream_type, batch}, socket) do
    if StreamTypes.extract_base_type(stream_type) == :pipeline_executions and
         socket.assigns.active_tab == "executions" do
      send_update(ExecutionsTab, id: "pipeline-executions-tab", execution_batch: batch)
    end

    {:noreply, socket}
  end

  # URL sync from the Executions tab component (filters, time range, expanded
  # rows). The component republishes its expanded rows after every load, so
  # patch only when a param actually changed - otherwise identical patches
  # would spam the browser.
  def handle_info({:pipeline_executions_tab, {:url_params_changed, params}}, socket) do
    current_uri = socket.assigns[:current_uri] || "/pipelines"

    existing_params =
      case URI.parse(current_uri) do
        %URI{query: nil} -> %{}
        %URI{query: q} -> URI.decode_query(q)
      end

    updated_params =
      Enum.reduce(params, existing_params, fn {key, value}, acc ->
        put_or_remove(acc, key, value)
      end)

    if updated_params == existing_params do
      {:noreply, socket}
    else
      {:noreply,
       push_patch(socket, to: pipelines_path_with_params(updated_params), replace: true)}
    end
  end

  # Pause/resume from the Executions tab - sync the shared `paused` URL param;
  # handle_params then applies the StreamBuffer pause state.
  def handle_info({:pipeline_executions_pause_changed, paused}, socket) do
    current_uri = socket.assigns[:current_uri] || "/pipelines"

    existing_params =
      case URI.parse(current_uri) do
        %URI{query: nil} -> %{}
        %URI{query: q} -> URI.decode_query(q)
      end

    updated_params =
      FrozenWindow.put_param(existing_params, if(paused, do: FrozenWindow.anchor_now()))

    {:noreply, push_patch(socket, to: pipelines_path_with_params(updated_params), replace: true)}
  end

  # A pipeline written anywhere — another tab, MCP, the JSON:API, an import — after
  # the commit. The topic is the tenant's own; the id is still compared, since a
  # tenant switch unsubscribes the old topic and a message sent before that can
  # already be in the mailbox.
  #
  # Besides the "Pipelines changed" badge, the list follows the write (spec 061,
  # `ListChanges`): events are gathered for a moment, then the page reloads once
  # and marks what someone else changed.
  def handle_info({event, tenant_id, _id_or_ids, _meta} = message, socket)
      when event in [:pipeline_changed, :pipelines_deleted] do
    if tenant_id == socket.assigns[:tenant_id] do
      {:noreply, socket |> mark_pipelines_changed() |> ListChanges.enqueue(message)}
    else
      {:noreply, socket}
    end
  end

  # The list is not drawn on the Executions or Stores tab: the batch waits,
  # and handle_params applies it when the Pipelines tab is shown again.
  def handle_info(:apply_list_changes, %{assigns: %{active_tab: tab}} = socket)
      when tab in ["executions", "stores", "releases"],
      do: {:noreply, ListChanges.defer(socket)}

  def handle_info(:apply_list_changes, socket) do
    {:noreply,
     ListChanges.reload_and_apply(socket,
       noun: "pipeline",
       reload: &maybe_load_view/1,
       visible_ids: &on_page_pipeline_ids/1,
       tree: &shown_tree/1
     )}
  end

  def handle_info(:prune_list_changes, socket),
    do: {:noreply, ListChanges.handle_prune(socket, DateTime.utc_now())}

  # The Pipeline Executions modal's URL parameter (spec 066,
  # `ViewerModalParam`): the modal opens here from the URL only (a reload,
  # the modal stack, the editor's Close coming back to it), so a refused
  # value or a close takes the parameter out, replacing the entry, and every
  # other parameter stays. The patch changes nothing the list is read from,
  # so that pass does not read it again.
  def handle_info({:viewer_modal, "pipeline_executions" = param, outcome}, socket) do
    params = ViewerModalParam.next_params(current_query_params(socket), param, outcome)

    {:noreply,
     socket
     |> assign(:skip_list_reload, true)
     |> push_patch(
       to: pipelines_path_with_params(params),
       replace: ViewerModalParam.replace?(outcome)
     )}
  end

  # An editor route opened its tab in the Workbench (`open_in_workbench/2`):
  # the URL becomes the list's, with the list's own parameters.
  def handle_info(:workbench_show_list, socket) do
    params = Map.drop(current_query_params(socket), ["from_exchange", "return_to"])

    {:noreply,
     socket
     |> assign(:skip_list_reload, true)
     |> push_patch(to: pipelines_path_with_params(params), replace: true)}
  end

  # The editor's messages (and its editing session's, and its version
  # history's): `PipelineEditorHost.message/2` says what each asks of the
  # page. Anything else is unexpected, logged to help diagnose wake-up
  # issues.
  # A release moves the list's Not released pills.
  def handle_info({:pipelines_released, tenant_id}, socket) do
    socket = assign(socket, :release_control, release_control?(tenant_id))

    if socket.assigns.active_tab == "pipelines",
      do: {:noreply, maybe_load_view(socket)},
      else: {:noreply, socket}
  end

  def handle_info(message, socket) do
    case PipelineEditorHost.message(message, socket.assigns.editor_host) do
      :unhandled ->
        Logger.error(
          "[PipelinesLive] Received unexpected message: #{inspect(message, limit: 200)}"
        )

        {:noreply, socket}

      {effect, host} ->
        {:noreply, socket |> put_editor_host(host) |> editor_effect(effect)}
    end
  end

  # One of `PipelineEditorHost`'s effects, as the page does it.
  defp editor_effect(socket, :none), do: socket

  # The editing session the shown editor joined, left when the page moves
  # on to another editor or to the list (`ModalEditorNav`).
  defp editor_effect(socket, {:session, editor_id, pid, client_id}),
    do:
      ModalEditorNav.track_session(
        socket,
        editor_id,
        pid,
        client_id,
        shown_editor_id(socket.assigns)
      )

  # The editing session sends to this process; the open editor is the one
  # it is about.
  defp editor_effect(socket, {:forward, _key, message}) do
    if socket.assigns.show_editor and socket.assigns.selected_pipeline do
      send_update(AlterneraProxyWeb.PipelinesLive.Editor,
        id: socket.assigns.selected_pipeline.id || :new,
        editing_message: message
      )
    end

    socket
  end

  # A save that keeps the editor open: the page holds the stored pipeline
  # the editor now holds, so the editor keeps its state.
  defp editor_effect(socket, {:kept_open, pipeline}) do
    socket
    |> notify_success(PipelineEditorHost.saved_message(:updated))
    |> assign(:selected_pipeline, pipeline)
    |> maybe_load_view()
    |> mark_pipelines_changed()
  end

  # A new pipeline saved without closing: the editor opens again on the
  # stored pipeline, at its edit route, with the same way back. The page
  # holds the save's warnings, so the editor that opens there shows them.
  defp editor_effect(socket, {:created_open, pipeline}) do
    query = if return_to = socket.assigns[:return_to], do: %{return_to: return_to}, else: %{}

    socket
    |> notify_success(PipelineEditorHost.saved_message(:created))
    |> maybe_load_view()
    |> mark_pipelines_changed()
    |> push_patch(to: ~p"/pipelines/#{pipeline.id}/edit?#{query}")
  end

  # Saved and closed: the save's warnings, if any, go in one warning
  # notification beside the success one, the editor being gone.
  defp editor_effect(socket, {:saved, action, warnings}) do
    return_path = get_return_path(socket)

    socket =
      socket
      |> notify_success(PipelineEditorHost.saved_message(action))
      |> then(fn socket ->
        case PipelineEditorHost.save_warnings_notice(warnings) do
          nil -> socket
          notice -> notify_warning(socket, notice)
        end
      end)

    socket
    |> assign(:show_editor, false)
    |> assign(:selected_pipeline, nil)
    |> maybe_load_view()
    |> mark_pipelines_changed()
    |> ModalEditorNav.push_return(return_path)
  end

  # The open editor discarded its draft and closes.
  defp editor_effect(socket, {:discarded, message}) do
    socket
    |> notify_success(message)
    |> assign(:show_editor, false)
    |> assign(:selected_pipeline, nil)
    |> ModalEditorNav.push_return(get_return_path(socket))
  end

  defp editor_effect(socket, {:notify, :error, message}), do: notify_error(socket, message)

  # The editor's preview selector: the choice goes into the URL, so a reload
  # keeps it; `handle_params` hands it back to the editor. The exchange the
  # editor was opened from (`exchange=`) is not in `current_uri` (it belongs
  # to the open editor), so it is put back, or a reload would lose it.
  defp editor_effect(socket, {:preview, choice}) do
    case socket.assigns do
      %{live_action: :edit, selected_pipeline: %{id: id}} when is_binary(id) ->
        path =
          socket.assigns.current_uri
          |> editor_path("/pipelines/#{id}/edit")
          |> maybe_put_query_param("exchange", socket.assigns.editor_opened_exchange)
          |> put_query_param("preview", choice)

        push_patch(socket, to: path, replace: true)

      _ ->
        Logger.warning("PipelinesLive ignored a preview choice: no saved pipeline is open")
        socket
    end
  end

  defp editor_effect(socket, {:version_restored, true}),
    do: put_flash(socket, :info, "Version restored successfully")

  defp editor_effect(socket, {:version_restored, false}),
    do: put_flash(socket, :error, "Failed to restore version")

  # The version history panel refused a restore (logged there): the editor
  # was opened read-only. The message follows why it is read-only.
  defp editor_effect(socket, :version_restore_refused) do
    message =
      PipelineEditorHost.version_restore_refused_message(socket.assigns.pipeline_write_access)

    notify_error(socket, message)
  end

  defp maybe_load_view(socket) do
    socket = assign(socket, :list_loading, false)

    case socket.assigns[:view_mode] do
      :labels ->
        socket
        |> load_drafts()
        |> load_available_label_keys()
        |> maybe_set_default_group_keys()
        |> load_labels_view_pipelines()
        |> then(&load_body_steps(&1, &1.assigns.labels_view_pipelines))
        |> then(&load_test_status(&1, &1.assigns.labels_view_pipelines))
        |> load_node_schedules()
        |> build_labels_tree()

      _ ->
        load_pipelines(socket)
    end
  end

  # Synthetic label keys auto-derived from pipeline attributes so the tree view is
  # immediately useful even when no explicit labels have been added. A `host`
  # label wins over the host pattern: a private pipeline's pattern is `*`, and
  # the label is how it sorts under the host it serves.
  @synthetic_label_keys ["host", "name"]

  defp load_available_label_keys(socket) do
    tenant_id = socket.assigns.tenant_id
    current_user = socket.assigns.current_user

    if is_nil(tenant_id) do
      assign(socket, :available_label_keys, [])
    else
      try do
        pipelines =
          Pipeline
          |> Ash.Query.filter(tenant_id == ^tenant_id)
          |> Ash.Query.select([:labels, :host_pattern, :name])
          |> Ash.read!(actor: current_user)

        explicit_keys =
          pipelines
          |> Enum.flat_map(fn pipeline -> Map.keys(pipeline.labels || %{}) end)
          |> Enum.uniq()

        synthetic_keys =
          @synthetic_label_keys
          |> Enum.filter(fn key ->
            Enum.any?(pipelines, fn pipeline -> effective_has_key?(pipeline, key) end)
          end)

        label_keys =
          (synthetic_keys ++ Enum.reject(explicit_keys, &(&1 in @synthetic_label_keys)))
          |> Enum.uniq()

        assign(socket, :available_label_keys, label_keys)
      rescue
        e ->
          Logger.error("[PipelinesLive] Failed to load label keys: #{inspect(e)}")
          assign(socket, :available_label_keys, [])
      end
    end
  end

  defp effective_has_key?(pipeline, "host"), do: effective_label_value(pipeline, "host") != nil

  defp effective_has_key?(pipeline, "name"),
    do: is_binary(pipeline.name) and pipeline.name != ""

  defp effective_has_key?(pipeline, key),
    do: Map.has_key?(pipeline.labels || %{}, key)

  defp effective_label_value(pipeline, "host") do
    Enum.find([(pipeline.labels || %{})["host"], pipeline.host_pattern], &(&1 not in [nil, ""]))
  end

  defp effective_label_value(pipeline, "name"), do: pipeline.name
  defp effective_label_value(pipeline, key), do: (pipeline.labels || %{})[key]

  defp maybe_set_default_group_keys(socket) do
    cond do
      socket.assigns.group_by_keys_initialized ->
        socket

      socket.assigns.available_label_keys == [] ->
        socket

      true ->
        available = socket.assigns.available_label_keys

        # The tenant's Tree views default, keeping only keys some pipeline
        # carries; without one, host (or the first key).
        default_keys =
          case Enum.filter(tenant_default_organize_by(socket), &(&1 in available)) do
            [] -> if "host" in available, do: ["host"], else: [hd(available)]
            keys -> Enum.uniq(keys)
          end

        socket
        |> assign(:group_by_keys, default_keys)
        |> assign(:group_by_keys_initialized, true)
    end
  end

  # Read from the tenant the page shows (loaded at mount, or on a per-tab
  # tenant switch), so a settings change applies on the next visit; the
  # settings cache covers a page whose tenant struct is not that one.
  defp tenant_default_organize_by(%{assigns: %{tenant_id: tenant_id} = assigns}) do
    case assigns[:current_tenant] do
      %{id: ^tenant_id, default_pipeline_organize_by: keys} -> keys || []
      _ -> Settings.get_default_pipeline_organize_by(tenant_id)
    end
  end

  defp load_labels_view_pipelines(socket) do
    tenant_id = socket.assigns.tenant_id
    current_user = socket.assigns.current_user
    filters = socket.assigns.filters
    label_filters = socket.assigns.label_filters
    sort_field = socket.assigns.sort_field
    sort_direction = socket.assigns.sort_direction

    if is_nil(tenant_id) do
      assign(socket, :labels_view_pipelines, [])
    else
      query =
        Pipeline
        |> Ash.Query.filter(tenant_id == ^tenant_id)
        |> apply_query_filters(filters)
        |> maybe_filter_by_labels(label_filters)
        |> Ash.Query.sort([{sort_field, sort_direction}])
        |> Ash.Query.select(@pipeline_list_fields)

      pipelines =
        case Ash.read(query, actor: current_user) do
          {:ok, results} ->
            results

          {:error, error} ->
            Logger.error(
              "[PipelinesLive] Failed to load pipelines for labels view: #{inspect(error)}"
            )

            []
        end

      enabled_count = fetch_enabled_count(tenant_id, current_user)

      socket
      |> assign(:labels_view_pipelines, pipelines)
      |> assign(:total_count, length(pipelines))
      |> assign(:displayed_count, length(pipelines))
      |> assign(:enabled_pipelines_count, enabled_count)
    end
  end

  defp maybe_filter_by_labels(query, filters) when map_size(filters) == 0, do: query

  defp maybe_filter_by_labels(query, label_filters) do
    Enum.reduce(label_filters, query, fn {key, value}, q ->
      case key do
        "host" ->
          Ash.Query.filter(
            q,
            fragment("COALESCE(NULLIF(?->>'host', ''), ?) = ?", labels, host_pattern, ^value)
          )

        "name" ->
          Ash.Query.filter(q, name == ^value)

        _ ->
          Ash.Query.filter(q, fragment("?->>? = ?", labels, ^key, ^value))
      end
    end)
  end

  defp build_labels_tree(socket) do
    pipelines = socket.assigns[:labels_view_pipelines] || []
    group_by_keys = socket.assigns.group_by_keys

    tree =
      if group_by_keys == [] do
        pipelines
        |> Enum.with_index()
        |> Enum.map(fn {pipeline, idx} -> {:pipeline, pipeline, "r#{idx}"} end)
      else
        build_tree_level(pipelines, group_by_keys, [])
      end

    assign(socket, :labels_tree, tree)
  end

  defp build_tree_level(pipelines, [], path) do
    pipelines
    |> Enum.with_index()
    |> Enum.map(fn {pipeline, idx} ->
      node_path = path ++ ["r#{idx}"]
      {:pipeline, pipeline, Enum.join(node_path, ".")}
    end)
  end

  defp build_tree_level(pipelines, [key | remaining_keys], path) do
    {with_key, without_key} =
      Enum.split_with(pipelines, fn pipeline -> effective_has_key?(pipeline, key) end)

    grouped =
      with_key
      |> Enum.group_by(fn pipeline -> effective_label_value(pipeline, key) end)
      |> Enum.sort_by(fn {value, _pipelines} -> value end)
      |> Enum.with_index()
      |> Enum.map(fn {{value, group_pipelines}, idx} ->
        node_path = path ++ [to_string(idx)]
        path_string = Enum.join(node_path, ".")
        children = build_tree_level(group_pipelines, remaining_keys, node_path)

        {:group,
         %{
           key: key,
           value: value,
           path: path_string,
           count: length(group_pipelines),
           children: children
         }}
      end)

    if without_key != [] do
      node_path = path ++ [to_string(length(grouped))]
      path_string = Enum.join(node_path, ".")
      children = build_tree_level(without_key, remaining_keys, node_path)

      no_label =
        {:group,
         %{
           key: key,
           value: "(no #{key})",
           missing?: true,
           path: path_string,
           count: length(without_key),
           children: children
         }}

      grouped ++ [no_label]
    else
      grouped
    end
  end

  defp push_view_state_to_url(socket) do
    current_uri = socket.assigns[:current_uri] || "/pipelines"

    existing_params =
      case URI.parse(current_uri) do
        %URI{query: nil} -> %{}
        %URI{query: q} -> URI.decode_query(q)
      end

    updated_params =
      existing_params
      |> put_or_remove("pipelines_view", view_mode_to_param(socket.assigns.view_mode))
      |> put_group_by_keys(socket.assigns)
      |> put_or_remove(
        "pipelines_expanded",
        socket.assigns.labels_expanded |> Enum.sort() |> Enum.join(",")
      )
      |> put_or_remove(
        "pipelines_row_expanded",
        ExpansionIds.to_param(socket.assigns.expanded_ids)
      )

    url =
      if map_size(updated_params) == 0 do
        "/pipelines"
      else
        "/pipelines?" <> URI.encode_query(updated_params)
      end

    # Every caller already holds the data this URL describes: a toggle has
    # re-inserted its row, a group-key change has rebuilt the tree and
    # `switch_view` has loaded the view. The `handle_params/3` pass this
    # patch triggers only reads the expansion state back (see
    # `apply_action/3`).
    socket
    |> assign(:skip_list_reload, true)
    |> push_patch(to: url, replace: true)
  end

  # A label filter narrows the list from the top, so the page goes too.
  defp patch_label_filters(socket, label_filters) do
    patch_list_params(socket, %{
      @list_labels_param => encode_label_filters(label_filters),
      @list_page_param => nil
    })
  end

  defp patch_page(socket, page) do
    patch_list_params(socket, %{@list_page_param => if(page > 1, do: to_string(page))})
  end

  defp view_mode_to_param(:table), do: "table"
  defp view_mode_to_param(_), do: nil

  defp put_or_remove(params, key, nil), do: Map.delete(params, key)
  defp put_or_remove(params, key, ""), do: Map.delete(params, key)
  defp put_or_remove(params, key, value), do: Map.put(params, key, value)

  defp pipelines_path_with_params(params) when map_size(params) == 0, do: "/pipelines"
  defp pipelines_path_with_params(params), do: "/pipelines?" <> URI.encode_query(params)

  # Persist `pipelines_group_by` in the URL using a `none` sentinel when the user has
  # explicitly chosen no grouping, so the choice survives URL round-trips
  # (bare nav link → default re-applied) without needing client-side storage.
  defp put_group_by_keys(params, assigns) do
    cond do
      not assigns.group_by_keys_initialized ->
        Map.delete(params, "pipelines_group_by")

      assigns.group_by_keys == [] ->
        Map.put(params, "pipelines_group_by", @no_group_sentinel)

      true ->
        Map.put(params, "pipelines_group_by", Enum.join(assigns.group_by_keys, ","))
    end
  end

  # Labels tree view component
  # -- Node-level bulk actions (tree view) --

  # `:unchanged` sends the caller back to the node's plain click — see
  # `TestsListTab` for the case that needs it (a closed leaf row with no open
  # siblings, where the recursive pipeline has nothing to do).
  defp recursive_toggle(socket, path) do
    case recursive_scope(socket.assigns.labels_tree || [], path) do
      :none ->
        :unchanged

      {scope, children} ->
        expanded = socket.assigns.labels_expanded

        if TreePaths.any_descendant?(expanded, scope) do
          apply_expanded(socket, TreePaths.collapse_children(expanded, scope))
        else
          case MapSet.union(expanded, MapSet.new([scope | child_group_paths(children)])) do
            ^expanded -> :unchanged
            next -> apply_expanded(socket, next)
          end
        end
    end
  end

  # Opening a group also opens the "(no …)" levels under it and, at the end
  # of such a chain, the one pipeline there (see `TreePaths.missing_chain/1`).
  # A pipeline row opens by its path joining the same set.
  defp missing_chain_paths(socket, path) do
    case TreePaths.find_group(socket.assigns.labels_tree || [], path) do
      nil ->
        []

      group ->
        case TreePaths.missing_chain(group) do
          {paths, {:pipeline, _pipeline, leaf_path}} -> paths ++ [leaf_path]
          {paths, _} -> paths
        end
    end
  end

  defp apply_expanded(socket, expanded) do
    socket
    |> assign(:labels_expanded, expanded)
    |> push_view_state_to_url()
  end

  # A group acts on its own subtree; a leaf acts on its parent's, so clicking
  # one of the rows you want closed closes it and its siblings.
  defp recursive_scope(tree, path) do
    case subtree_children(tree, path) do
      nil ->
        case TreePaths.parent(path) do
          nil -> :none
          parent -> {parent, subtree_children(tree, parent) || []}
        end

      children ->
        {path, children}
    end
  end

  # The child node list of the group at `path`, or nil when the path names a
  # leaf or no longer exists.
  defp subtree_children(nodes, path) do
    Enum.find_value(nodes, fn
      {:group, group} ->
        cond do
          group.path == path -> group.children
          TreePaths.subtree?(path, group.path) -> subtree_children(group.children, path)
          true -> nil
        end

      _ ->
        nil
    end)
  end

  # ONE level: the node's direct child groups, not its whole subtree. Expanding
  # a deep branch in a single click opens more than anyone asked for and the
  # amount varies per branch, so the gesture stops being predictable — you
  # cannot tell why it opened three levels here and one there. Collapse still
  # takes everything below, because "shut this up" has no such ambiguity.
  defp child_group_paths(children) do
    Enum.flat_map(children, fn
      {:group, group} -> [group.path]
      _ -> []
    end)
  end

  # Collects the pipeline structs under the group node identified by target_path.
  # Paths are positional dot-joined strings, so this snapshots at click time.
  defp collect_subtree_pipelines(nodes, target_path) do
    Enum.flat_map(nodes, fn
      {:group, group} ->
        cond do
          group.path == target_path ->
            collect_all_pipelines(group.children)

          String.starts_with?(target_path, group.path <> ".") ->
            collect_subtree_pipelines(group.children, target_path)

          true ->
            []
        end

      {:pipeline, _pipeline, _path} ->
        []
    end)
  end

  defp collect_all_pipelines(nodes) do
    Enum.flat_map(nodes, fn
      {:group, group} -> collect_all_pipelines(group.children)
      {:pipeline, pipeline, _path} -> [pipeline]
    end)
  end

  defp start_node_bulk_update(socket, path, action) when action in [:enable, :disable, :delete] do
    permission =
      case action do
        :enable -> "enable pipelines"
        :disable -> "disable pipelines"
        :delete -> "delete pipelines"
      end

    with_pipeline_write(socket, "node_#{action}_pipelines", permission, fn ->
      do_start_node_bulk_update(socket, path, action)
    end)
  end

  defp do_start_node_bulk_update(socket, path, action) do
    if node_busy?(socket.assigns.node_bulk_running, path) do
      {:noreply, socket}
    else
      pipelines = collect_subtree_pipelines(socket.assigns.labels_tree, path)

      cond do
        pipelines == [] ->
          {:noreply, notify_info(socket, "No pipelines in this group")}

        action == :enable and Enum.all?(pipelines, & &1.enabled) ->
          {:noreply, notify_info(socket, "All pipelines already enabled")}

        action == :disable and not Enum.any?(pipelines, & &1.enabled) ->
          {:noreply, notify_info(socket, "All pipelines already disabled")}

        true ->
          opts = %{
            tenant_id: socket.assigns.tenant_id,
            current_user: socket.assigns.current_user,
            liveview_pid: self()
          }

          Task.start(fn -> run_node_bulk_action(pipelines, path, action, opts) end)

          socket =
            assign(
              socket,
              :node_bulk_running,
              MapSet.put(socket.assigns.node_bulk_running, node_bulk_key(path, action))
            )

          {:noreply, socket}
      end
    end
  end

  # Runs inside a Task: performs the bulk action and reports completion back
  # to the LiveView so it can clear its busy state.
  defp run_node_bulk_action(pipelines, path, action, opts) do
    total = length(pipelines)

    {done_total, error_count} =
      try do
        result =
          case action do
            :delete ->
              Ash.bulk_destroy(pipelines, :destroy, %{},
                actor: opts.current_user,
                tenant: opts.tenant_id,
                context: %{change_origin: opts.liveview_pid},
                strategy: :stream,
                return_errors?: true
              )

            _ ->
              Ash.bulk_update(pipelines, :update, %{enabled: action == :enable},
                actor: opts.current_user,
                tenant: opts.tenant_id,
                context: %{change_origin: opts.liveview_pid},
                strategy: :stream,
                return_records?: false,
                return_errors?: true
              )
          end

        error_count = result.error_count

        if error_count > 0 do
          Logger.error(
            "[PipelinesLive] Node bulk #{action} failed for #{error_count} of #{total} pipelines (path=#{path}): #{inspect(Enum.take(result.errors || [], 3))}"
          )
        end

        {total, error_count}
      rescue
        e ->
          Logger.error(
            "[PipelinesLive] Node bulk #{action} crashed (path=#{path}): #{Exception.message(e)}"
          )

          {total, total}
      end

    send(
      opts.liveview_pid,
      {:pipelines_node_bulk_complete, path, action, %{total: done_total, errors: error_count}}
    )
  end

  attr :nodes, :list, required: true
  attr :expanded, :any, required: true
  attr :node_bulk_running, :any, default: MapSet.new()
  attr :ctx, :map, default: %{can_write?: false}

  attr :change_marks, :map,
    default: %{},
    doc: "the live list's marks (spec 061), handed to each leaf as its own state"

  attr :test_status, :map,
    default: %{},
    doc: "each pipeline's stored test status (`TestStatus.load/3`), by id"

  attr :tests_running, :any,
    default: MapSet.new(),
    doc: "the tree paths whose tests run now"

  attr :schedules, :map,
    default: %{},
    doc: "the tenant's node test schedules by their labels (`TestSchedule.by_labels/2`)"

  attr :replay_picker, :map,
    default: nil,
    doc: "the send icon's popover open (`ReplayPicker.t()`), handed to its leaf as its state"

  # The marks go into each leaf's state, not into `ctx`: every renderer reads
  # the context, so a mark there would re-send the whole tree; a leaf's state
  # changes only for the leaf it marks.
  def labels_tree_nodes(assigns) do
    assigns =
      assign(assigns,
        schedule_paths: TestSchedule.by_path(assigns.nodes, assigns.schedules)
      )

    ~H"""
    <.alternera_expandable_tree
      entries={
        AlterneraExpandableTree.entries(
          @nodes,
          @expanded,
          @node_bulk_running,
          fn group ->
            %{
              tests_failing: TestStatus.failing_under(group.children, @test_status),
              tests_updates: TestStatus.updates_under(group.children, @test_status),
              tests_running?: MapSet.member?(@tests_running, group.path),
              schedule: @schedule_paths[group.path]
            }
          end,
          fn item, _expanded? ->
            %{
              change_mark: @change_marks[to_string(item.id)],
              tests: @test_status[to_string(item.id)],
              replay_picker:
                if(@replay_picker && @replay_picker.pipeline.id == to_string(item.id),
                  do: @replay_picker
                )
            }
          end
        )
      }
      renderer={__MODULE__}
      ctx={@ctx}
      id_prefix="pipelines-tree"
    />
    """
  end

  defp all_enabled?(node), do: node.enabled_count == node.total_count and node.total_count > 0

  @doc false
  def tree_node_actions(assigns) do
    ~H"""
    <.group_action_button
      :if={@ctx.can_write?}
      event="node_enable_pipelines"
      path={@node.group.path}
      icon="hero-play-circle"
      running={"enable" in @node.running}
      disabled={@node.busy? or all_enabled?(@node)}
      dimmed={@node.busy? or all_enabled?(@node)}
      aria_label={"Enable all pipelines in group #{@node.group.key}: #{@node.group.value}"}
      title={
        if all_enabled?(@node),
          do: "All pipelines already enabled",
          else: "Enable all pipelines in this group"
      }
      class="text-green-600 hover:text-green-800 dark:text-green-400 dark:hover:text-green-300"
    />
    <.group_action_button
      :if={@ctx.can_write?}
      event="node_disable_pipelines"
      path={@node.group.path}
      icon="hero-pause-circle"
      running={"disable" in @node.running}
      disabled={@node.busy? or @node.enabled_count == 0}
      dimmed={@node.busy? or @node.enabled_count == 0}
      aria_label={"Disable all pipelines in group #{@node.group.key}: #{@node.group.value}"}
      title={
        if @node.enabled_count == 0,
          do: "All pipelines already disabled",
          else: "Disable all pipelines in this group"
      }
      class="text-yellow-600 hover:text-yellow-800 dark:text-yellow-400 dark:hover:text-yellow-300"
    />
    <.group_action_button
      :if={@ctx.can_write?}
      event="node_delete_pipelines"
      path={@node.group.path}
      icon="hero-trash"
      running={"delete" in @node.running}
      disabled={@node.busy?}
      dimmed={@node.busy?}
      data-confirm={"Delete all #{@node.group.count} pipelines under #{@node.group.key}: #{@node.group.value}? This cannot be undone."}
      aria_label={"Delete all pipelines in group #{@node.group.key}: #{@node.group.value}"}
      title="Delete all pipelines in this group"
      class="text-red-600 hover:text-red-900 dark:text-red-400 dark:hover:text-red-300"
    />
    <%!-- Not gated on the write role: whoever may open the editor may run
         the tests, which stores results and changes nothing else. --%>
    <.group_action_button
      event="node_run_pipeline_tests"
      path={@node.group.path}
      icon="hero-check-badge"
      running={@node.tests_running?}
      disabled={@node.tests_running?}
      dimmed={@node.tests_running?}
      id={"pipelines-tree-node-run-tests-#{@node.group.path}"}
      aria_label={"Run the tests of the pipelines in group #{@node.group.key}: #{@node.group.value}"}
      title="Run tests: the tests of the pipelines in this group, stored"
      class="text-sky-600 hover:text-sky-800 dark:text-sky-400 dark:hover:text-sky-300"
    />
    <.group_action_button
      :if={@ctx[:can_write_tests?]}
      event="node_schedule_open"
      path={@node.group.path}
      icon="hero-clock"
      running={false}
      disabled={false}
      dimmed={false}
      id={"pipelines-tree-node-schedule-#{@node.group.path}"}
      aria_label={"Schedule the tests of the pipelines in group #{@node.group.key}: #{@node.group.value}"}
      title="Schedule tests…"
      class="text-sky-600 hover:text-sky-800 dark:text-sky-400 dark:hover:text-sky-300"
    />
    <.group_action_button
      :if={@ctx[:can_write_tests?] and @node.tests_failing > 0}
      event="node_review_test_failures"
      path={@node.group.path}
      icon="hero-clipboard-document-check"
      running={false}
      disabled={false}
      dimmed={false}
      id={"pipelines-tree-node-review-#{@node.group.path}"}
      aria_label={"Review the failing tests of the pipelines in group #{@node.group.key}: #{@node.group.value}"}
      title="Review failures"
      class="text-orange-600 hover:text-orange-800 dark:text-orange-400 dark:hover:text-orange-300"
    />
    <.group_action_button
      :if={@ctx[:can_write_tests?] and @node.tests_updates > 0}
      event="node_review_test_updates"
      path={@node.group.path}
      icon="hero-arrow-path-rounded-square"
      running={false}
      disabled={false}
      dimmed={false}
      id={"pipelines-tree-node-review-updates-#{@node.group.path}"}
      aria_label={"Review the updates to the saved answers of the tests in group #{@node.group.key}: #{@node.group.value}"}
      title="Review updates"
      class="text-amber-600 hover:text-amber-800 dark:text-amber-400 dark:hover:text-amber-300"
    />
    """
  end

  @doc false
  def tree_node_badges(assigns) do
    ~H"""
    <TestStatus.node_badge
      path={@node.group.path}
      failing={@node.tests_failing}
      updates={@node.tests_updates}
      running={@node.tests_running?}
    />
    <span
      :if={@node[:schedule]}
      id={"pipelines-tree-node-scheduled-#{@node.group.path}"}
      data-cron={@node.schedule.cron}
      data-enabled={to_string(@node.schedule.enabled)}
      title={
        if @node.schedule.enabled,
          do: "Tests scheduled: #{@node.schedule.cron} (UTC)",
          else: "Tests scheduled, paused: #{@node.schedule.cron} (UTC)"
      }
      class={[
        "inline-flex items-center",
        if(@node.schedule.enabled,
          do: "text-sky-600 dark:text-sky-400",
          else: "text-gray-400 dark:text-gray-500"
        )
      ]}
    >
      <.icon name="hero-clock" class="w-4 h-4" />
      <span class="sr-only">
        {if @node.schedule.enabled, do: "Tests scheduled", else: "Tests scheduled, paused"}: {@node.schedule.cron}
      </span>
    </span>
    """
  end

  @doc false
  def tree_leaf(assigns) do
    ~H"""
    <.tree_leaf_row
      path={@path}
      depth={@depth}
      expanded={@expanded?}
      item_id={@item.id}
      name={@item.name}
      expand_label={@item.name}
      aria_label={"Pipeline: #{@item.name}"}
      enabled={@item.enabled}
      description={@item.description}
      change_mark={@state[:change_mark]}
    >
      <:tag>
        <span class="alternera-pill alternera-pill-gray flex-shrink-0 px-1.5 text-[10px] font-semibold">
          P{@item.priority}
        </span>
      </:tag>
      <:badges>
        <TestStatus.pipeline_status id={"pipeline-tree-tests-#{@item.id}"} status={@state[:tests]} />
        <span
          :if={draft = @ctx[:drafts][to_string(@item.id)]}
          id={"pipeline-tree-draft-#{@item.id}"}
          title={draft_title(draft)}
          class="alternera-pill alternera-pill-amber flex-shrink-0 px-1.5 text-[10px]"
        >
          Draft
        </span>
        <span
          :if={effect = @ctx[:body_steps][to_string(@item.id)]}
          id={"pipeline-tree-body-steps-#{@item.id}"}
          data-body-steps={effect}
          title={body_steps_title(effect)}
          class={[
            "flex-shrink-0 inline-flex items-center px-1.5 py-0.5 text-[10px] font-medium rounded",
            body_steps_class(effect)
          ]}
        >
          {body_steps_label(effect)}
        </span>
        <%!-- Asks in place, client-side (not data-confirm, which a
             browser that suppresses dialogs cancels at once). --%>
        <button
          :if={@ctx.can_write? and @ctx[:drafts][to_string(@item.id)]}
          type="button"
          id={"pipeline-tree-discard-draft-#{@item.id}"}
          phx-click={
            JS.hide()
            |> JS.show(
              to: "#pipeline-tree-discard-draft-#{@item.id}-ask",
              display: "inline-flex"
            )
          }
          class="flex-shrink-0 text-[10px] text-gray-500 hover:text-red-600 dark:text-gray-400 dark:hover:text-red-400 underline"
        >
          Discard
        </button>
        <span
          :if={@ctx.can_write? and @ctx[:drafts][to_string(@item.id)]}
          id={"pipeline-tree-discard-draft-#{@item.id}-ask"}
          class="hidden flex-shrink-0 items-center gap-1 text-[10px] text-gray-700 dark:text-gray-300"
        >
          Discard?
          <button
            type="button"
            id={"pipeline-tree-discard-draft-#{@item.id}-confirm"}
            phx-click="discard_draft"
            phx-value-id={@item.id}
            class="font-medium text-red-600 hover:text-red-700 dark:text-red-400 dark:hover:text-red-300 underline"
          >
            Yes
          </button>
          ·
          <button
            type="button"
            id={"pipeline-tree-discard-draft-#{@item.id}-cancel"}
            phx-click={
              JS.hide(to: "#pipeline-tree-discard-draft-#{@item.id}-ask")
              |> JS.show(to: "#pipeline-tree-discard-draft-#{@item.id}", display: "inline")
            }
            class="text-gray-500 hover:text-gray-800 dark:text-gray-400 dark:hover:text-gray-100 underline"
          >
            No
          </button>
        </span>
        <span
          :if={Private.private?(@item)}
          id={"pipeline-tree-private-#{@item.id}"}
          class="flex-shrink-0 alternera-pill alternera-pill-purple"
          title="Matches no request: runs only when another pipeline calls it"
        >
          private
        </span>
        <span
          :if={access_restricted?(@item)}
          id={"pipeline-tree-access-#{@item.id}"}
          class="flex-shrink-0 alternera-pill alternera-pill-indigo"
          title={access_title(@item)}
        >
          access
        </span>
        <code
          :if={@item.host_pattern}
          class="hidden sm:inline text-xs bg-gray-100 dark:bg-gray-700 px-1.5 py-0.5 rounded truncate"
        >
          {@item.host_pattern}
        </code>
        <span
          :if={Flow.pivot_kind(Map.get(@item, :implementation)) == :continue}
          class="alternera-pill alternera-pill-blue flex-shrink-0 px-1.5 text-[10px]"
          title="Its Implementation continues to the next pipeline"
        >
          <.icon name="hero-arrow-right" class="w-2.5 h-2.5 mr-0.5" />Continue
        </span>
      </:badges>
      <:actions>
        <button
          :if={@ctx.can_write?}
          id={"pipeline-tree-toggle-#{@item.id}"}
          phx-click="toggle_enabled"
          phx-value-pipeline_id={@item.id}
          aria-label={
            if @item.enabled,
              do: "Disable pipeline: #{@item.name}",
              else: "Enable pipeline: #{@item.name}"
          }
          class={[
            "inline-flex items-center cursor-pointer",
            @item.enabled &&
              "text-yellow-600 hover:text-yellow-800 dark:text-yellow-400 dark:hover:text-yellow-300",
            !@item.enabled &&
              "text-green-600 hover:text-green-800 dark:text-green-400 dark:hover:text-green-300"
          ]}
          title={if @item.enabled, do: "Disable", else: "Enable"}
        >
          <.icon
            name={if @item.enabled, do: "hero-pause-circle", else: "hero-play-circle"}
            class="h-4 w-4"
          />
        </button>
        <%!-- What can be sent, read on the click (`ReplayPicker`). --%>
        <span
          :if={@ctx[:can_write_tests?] and not Private.private?(@item)}
          class="relative inline-flex"
        >
          <button
            id={"pipeline-tree-replay-#{@item.id}"}
            type="button"
            phx-click="replay_picker_open"
            phx-value-id={@item.id}
            class="alternera-icon-btn text-indigo-600 hover:text-indigo-900 dark:text-indigo-400 dark:hover:text-indigo-300 hover:bg-indigo-50 dark:hover:bg-indigo-900/20"
            title="Send a request"
            aria-label={"Send a request: #{@item.name}"}
          >
            <.icon name="hero-paper-airplane" class="h-4 w-4" />
          </button>
          <ReplayPicker.popover
            :if={@state[:replay_picker]}
            picker={@state[:replay_picker]}
            current_user={@ctx.current_user}
          />
        </span>
        <button
          phx-click="test_pipeline"
          phx-value-id={@item.id}
          class="alternera-icon-btn text-indigo-600 hover:text-indigo-900 dark:text-indigo-400 dark:hover:text-indigo-300 hover:bg-indigo-50 dark:hover:bg-indigo-900/20"
          title="Match tester"
          aria-label={"Match tester: #{@item.name}"}
        >
          <.icon name="hero-beaker" class="h-4 w-4" />
        </button>
        <%!-- The pipeline: its flow, in edit mode for a member who may edit
             it; with the Workbench on, a tab there instead
             (`Workbench.PipelineFlowItem`). --%>
        <.link
          id={"pipeline-tree-pipeline-#{@item.id}"}
          navigate={FlowComponents.flow_path(@item.id, nil, edit: @ctx.can_write?)}
          data-workbench-open={FlowComponents.workbench_key(@item.id, nil, edit: @ctx.can_write?)}
          class="alternera-icon-btn text-indigo-600 hover:text-indigo-900 dark:text-indigo-400 dark:hover:text-indigo-300 hover:bg-indigo-50 dark:hover:bg-indigo-900/20"
          title={if @ctx.can_write?, do: "Edit pipeline", else: "Pipeline"}
          aria-label={"#{if @ctx.can_write?, do: "Edit pipeline", else: "Pipeline"}: #{@item.name}"}
        >
          <.icon
            name={if @ctx.can_write?, do: "hero-pencil", else: "hero-rectangle-group"}
            class="h-4 w-4"
          />
        </.link>
        <button
          :if={@ctx.can_write?}
          id={"pipeline-tree-delete-#{@item.id}"}
          phx-click="delete"
          phx-value-id={@item.id}
          data-confirm="Are you sure you want to delete this pipeline?"
          class="text-red-600 hover:text-red-900 dark:text-red-400 dark:hover:text-red-300"
          aria-label={"Delete pipeline: #{@item.name}"}
        >
          <.icon name="hero-trash" class="h-4 w-4" />
        </button>
      </:actions>
      <.pipeline_details
        pipeline={@item}
        tenant_id={@ctx.tenant_id}
        current_user={@ctx.current_user}
      />
    </.tree_leaf_row>
    """
  end

  # Shared expanded-details panel used by BOTH the table :expanded slot and the
  # tree expanded pipeline row. Read-only summary; no Recent Executions. The
  # source-exchange and last-match links (`ActivityLinks`) are read by the
  # component itself when the panel renders, so only for an expanded row.
  attr :pipeline, :any, required: true
  attr :tenant_id, :string, required: true
  attr :current_user, :any, required: true

  defp pipeline_details(assigns) do
    ~H"""
    <div class="space-y-4">
      <.details_field
        label="ID"
        value={@pipeline.id}
        id={"copy-pipeline-id-#{@pipeline.id}"}
        copy
        monospace
      />

      <.details_field
        :if={@pipeline.description && @pipeline.description != ""}
        label="Description"
        value={@pipeline.description}
      />

      <div>
        <span class="text-sm font-medium text-gray-700 dark:text-gray-300">Settings:</span>
        <div class="mt-1 text-sm text-gray-600 dark:text-gray-300">
          Priority {@pipeline.priority} · {pivot_label(Map.get(@pipeline, :implementation))} · {if @pipeline.enabled,
            do: "Enabled",
            else: "Disabled"}
        </div>
      </div>

      <.live_component
        module={AlterneraProxyWeb.PipelinesLive.ActivityLinks}
        id={"pipeline-details-activity-#{@pipeline.id}"}
        id_prefix="pipeline-details-activity"
        pipeline_id={@pipeline.id}
        source_exchange_id={Map.get(@pipeline, :source_exchange_id)}
        copy_at={Map.get(@pipeline, :linked_exchange_snapshot_at)}
        tenant_id={@tenant_id}
        current_user={@current_user}
      />

      <.label_filter_chips labels={@pipeline.labels} />

      <.pipeline_detail_box label="Match Conditions" lines={condition_lines(@pipeline)} />
      <%!-- The pipeline, where it is edited: a Workbench tab with the
           Workbench on (`Workbench.PipelineFlowItem`), the flow page without. --%>
      <div>
        <.link
          id={"pipeline-details-flow-#{@pipeline.id}"}
          navigate={~p"/pipelines/#{@pipeline.id}/flow"}
          data-workbench-open={"pipeline-flow:#{@pipeline.id}"}
          data-no-expand
          class="alternera-btn alternera-btn-secondary alternera-btn-xs"
        >
          <.icon name="hero-rectangle-group" class="w-3.5 h-3.5 mr-1" /> View pipeline
        </.link>
      </div>
      <p
        :if={section_nodes(@pipeline) == []}
        class="text-sm text-gray-600 dark:text-gray-300"
      >
        No steps.
      </p>
      <.pipeline_detail_box
        :for={{node, path, side} <- section_nodes(@pipeline)}
        id={"pipeline-#{@pipeline.id}-step-#{dom_path(path)}"}
        label={"#{side_title(side)} · #{node_label(node)}#{if Step.enabled?(node), do: "", else: " (disabled)"}"}
        description={Step.description(node)}
        lines={node_lines(node, side)}
        muted={not Step.enabled?(node)}
      />

      <div class="text-xs text-gray-600 dark:text-gray-300">
        Created {format_pipeline_datetime(@pipeline.inserted_at)} · Updated {format_pipeline_datetime(
          @pipeline.updated_at
        )}
      </div>
    </div>
    """
  end

  # Bordered key/value box in the style of the Tests details "Match Conditions"
  # panel, but taking an ORDERED list of {label, text} lines (maps can't
  # guarantee the "Host first" ordering).
  attr :id, :string, default: nil
  attr :label, :string, required: true
  attr :description, :string, default: nil, doc: "a muted line under the label"
  attr :lines, :list, required: true
  attr :muted, :boolean, default: false, doc: "greyed out: a disabled step"

  defp pipeline_detail_box(assigns) do
    ~H"""
    <div :if={@lines != []} id={@id} data-disabled={@muted && "true"} class={@muted && "opacity-60"}>
      <span class="text-sm font-medium text-gray-700 dark:text-gray-300">{@label}:</span>
      <p
        :if={@description}
        id={@id && "#{@id}-description"}
        class="text-xs text-gray-500 dark:text-gray-400 whitespace-pre-line break-words"
      >
        {@description}
      </p>
      <div class="mt-1 bg-white dark:bg-gray-800 border border-gray-200 dark:border-gray-700 rounded p-3 overflow-y-auto max-h-48">
        <dl class="text-xs space-y-1">
          <div :for={{key, value} <- @lines} class="flex items-start gap-2">
            <dt class="font-medium text-gray-700 dark:text-gray-300 mr-2 whitespace-nowrap">
              {key}:
            </dt>
            <dd class="break-all flex-1 text-gray-600 dark:text-gray-300" title={value}>
              {truncate_display(value)}
            </dd>
          </div>
        </dl>
      </div>
    </div>
    """
  end

  defp truncate_display(value) when is_binary(value) do
    if String.length(value) > 120, do: String.slice(value, 0, 120) <> "…", else: value
  end

  defp truncate_display(value), do: truncate_display(to_string(value))

  # Values whose associated name looks credential-like are never shown in full.
  @sensitive_name_pattern ~r/auth|token|secret|passw|api[-_]?key|cookie/i

  defp mask_sensitive(name, value) do
    if is_binary(name) and Regex.match?(@sensitive_name_pattern, name) do
      "•••"
    else
      value
    end
  end

  # -- Condition rendering --

  # First line is always the host pattern; then one readable line per condition.
  defp condition_lines(pipeline) do
    # conditions is {:array, :map} on the resource
    conditions =
      case pipeline.conditions do
        conditions when is_list(conditions) ->
          Enum.map(conditions, &format_condition_line/1)

        _ ->
          []
      end

    [{"Host", pipeline.host_pattern || "*"} | conditions]
  end

  defp format_condition_line(condition) do
    {label, text} = format_condition(condition)

    if is_map(condition) and condition["negate"] in [true, "true"] do
      {label, "NOT #{text}"}
    else
      {label, text}
    end
  end

  defp format_condition(%{"type" => "path"} = c),
    do: {"Path", "#{c["operator"] || "matches"} #{c["pattern"] || c["value"]}"}

  defp format_condition(%{"type" => "method"} = c), do: {"Method", to_string(c["value"])}
  defp format_condition(%{"type" => "protocol"} = c), do: {"Protocol", to_string(c["value"])}
  defp format_condition(%{"type" => "scheme"} = c), do: {"Scheme", to_string(c["value"])}

  defp format_condition(%{"type" => "headers", "operator" => "contains_key"} = c),
    do: {"Header", "exists #{c["value"]}"}

  defp format_condition(%{"type" => type, "operator" => "exists"} = c)
       when type in ["headers", "header"],
       do: {"Header", "exists #{c["pattern"] || c["name"] || c["field"]}"}

  defp format_condition(%{"type" => "headers"} = c) do
    name = c["name"] || c["field"] || c["pattern"]
    {"Header", "#{name} = #{mask_sensitive(name, to_string(c["value"]))}"}
  end

  defp format_condition(%{"type" => "header"} = c) do
    name = c["field"] || c["name"]
    {"Header", "#{name} #{c["operator"] || "="} #{mask_sensitive(name, to_string(c["value"]))}"}
  end

  defp format_condition(%{"type" => "header_exists"} = c), do: {"Header", "exists #{c["value"]}"}

  defp format_condition(%{"type" => "header_equals"} = c),
    do: {"Header", "#{c["name"]} = #{mask_sensitive(c["name"], to_string(c["value"]))}"}

  defp format_condition(%{"type" => "query", "operator" => "exists"} = c),
    do: {"Query", "exists #{c["pattern"] || c["name"]}"}

  defp format_condition(%{"type" => type} = c) when type in ["query", "query_param"] do
    name = c["name"] || c["field"] || c["pattern"]
    {"Query", "#{name} #{c["operator"] || "="} #{mask_sensitive(name, to_string(c["value"]))}"}
  end

  defp format_condition(%{"type" => "query_param_exists"} = c),
    do: {"Query", "exists #{c["value"]}"}

  defp format_condition(%{"type" => "port"} = c),
    do: {"Port", "#{c["operator"] || "="} #{c["value"]}"}

  defp format_condition(%{"type" => "client_ip"} = c),
    do: {"Client IP", "#{c["operator"] || "matches"} #{c["pattern"] || c["value"]}"}

  # The detail panel renders from the pipeline alone, so it names the user by id;
  # the editor shows the display name.
  defp format_condition(%{"type" => "proxy_user"} = c),
    do: {"Proxy User", "= #{c["value"]}"}

  defp format_condition(%{"type" => "host"} = c),
    do: {"Host", "#{c["operator"] || "matches"} #{c["pattern"] || c["value"]}"}

  defp format_condition(%{"type" => "user_agent"} = c),
    do: {"User Agent", "#{c["operator"] || "matches"} #{c["pattern"] || c["value"]}"}

  defp format_condition(%{"type" => "content_type"} = c),
    do: {"Content Type", "#{c["operator"] || "="} #{c["value"]}"}

  defp format_condition(%{"type" => "request_size"} = c),
    do: {"Request Size", "#{c["operator"] || "="} #{c["value"]}"}

  defp format_condition(%{"type" => "request_body"} = c),
    do: {"Body", "#{c["operator"] || "contains"} #{c["value"]}"}

  defp format_condition(%{"type" => "request_body_json"} = c),
    do: {"Body JSON", body_location_text(c["json_path"], c["expected_value"])}

  defp format_condition(%{"type" => "request_body_xml"} = c),
    do: {"Body XML", body_location_text(c["xpath"], c["expected_value"])}

  defp format_condition(%{"type" => type} = c) when is_binary(type),
    do: {humanize_type(type), compact_map(c)}

  defp format_condition(other), do: {"Condition", compact_map(other)}

  # A JSON or XML body condition without an expected value checks that the
  # location exists (`ConditionEvaluator`).
  defp body_location_text(location, expected) when expected in [nil, ""],
    do: "exists #{location}"

  defp body_location_text(location, expected), do: "#{location} = #{expected}"

  # -- Step rendering --

  defp step_plugin_id(step) when is_map(step), do: step["plugin"] || step[:plugin]
  defp step_plugin_id(_step), do: nil

  defp step_settings(step) when is_map(step), do: step["settings"] || step[:settings] || %{}
  defp step_settings(_step), do: %{}

  defp step_plugin_name(step) do
    case PluginRegistry.fetch(step_plugin_id(step)) do
      {:ok, plugin} -> plugin.__plugin__().name
      :error -> to_string(step_plugin_id(step) || "Unknown")
    end
  end

  # "rewrite-1 · Rewrite" (step id, plugin name); the plugin's name alone
  # for a step stored before steps had ids.
  defp step_label(step) do
    case Step.id(step) do
      nil -> step_plugin_name(step)
      step_id -> "#{step_id} · #{step_plugin_name(step)}"
    end
  end

  # The detail lines of one step. A Rewrite step lists its rewrites and a
  # Transform step its body actions, under its direction; a Configuration
  # step its overrides; a Map step its fields after its one-line
  # description; any other plugin its one-line description. A gated
  # step without its licence says so.
  defp step_lines(step) do
    settings = step_settings(step)

    case PluginRegistry.fetch(step_plugin_id(step)) do
      {:ok, Plugins.Rewrite} ->
        rewrite_lines(settings)

      {:ok, Plugins.Transform} ->
        transform_lines(settings)

      {:ok, Plugins.Configuration = plugin} ->
        configuration_lines(settings) ++ licence_lines(plugin)

      {:ok, Plugins.Map = plugin} ->
        map_lines(settings) ++ licence_lines(plugin)

      {:ok, plugin} ->
        [{"Settings", plugin.describe(settings)}] ++ licence_lines(plugin)

      :error ->
        [{"Plugin", "#{inspect(step_plugin_id(step))} is not installed; the step is not applied"}]
    end
  end

  defp rewrite_lines(settings) do
    case side_lines(direction_label(settings), settings["rewrites"]) do
      [] -> [{"Rewrites", "none"}]
      lines -> lines
    end
  end

  # A Transform step's actions are body actions without a `type`.
  defp transform_lines(settings) do
    actions =
      case settings["actions"] do
        list when is_list(list) -> Enum.map(list, &body_action_entry/1)
        _ -> []
      end

    case side_lines(direction_label(settings), actions) do
      [] -> [{"Actions", "none"}]
      lines -> lines
    end
  end

  # A Map step: its one-line description, then one line per field under its
  # direction (`company_code ← CompanyCode`, `source = "erp"`). A value is
  # masked when its `to` names a credential, as a json_set value is.
  defp map_lines(settings) do
    side = direction_label(settings)

    fields =
      case settings["fields"] do
        list when is_list(list) -> Enum.map(list, &map_field_line(side, &1))
        _ -> []
      end

    [{"Map", Plugins.Map.describe(settings)} | fields]
  end

  defp map_field_line(side, %{} = field) do
    to = to_string(field["to"] || "")

    text =
      case {field["from"], field["value"]} do
        {from, _value} when from not in [nil, ""] ->
          default =
            if field["default"] in [nil, ""],
              do: "",
              else: " (default #{literal_text(field["default"])})"

          "#{to} ← #{literal_text(from)}#{default}"

        {_from, value} ->
          "#{to} = #{mask_sensitive(last_field_segment(to), literal_text(value))}"
      end

    {"#{side} field", text}
  end

  defp map_field_line(side, other), do: {"#{side} field", compact_map(other)}

  # A setting is JSON text; one stored through the API as JSON itself is
  # shown encoded.
  defp literal_text(nil), do: ""
  defp literal_text(text) when is_binary(text), do: text

  defp literal_text(value) do
    case Jason.encode(value) do
      {:ok, json} ->
        json

      {:error, reason} ->
        Logger.warning("Map step setting #{inspect(value)} is not JSON: #{inspect(reason)}")
        inspect(value)
    end
  end

  defp configuration_lines(settings) do
    {overrides, invalid} = Overrides.parse(settings)

    lines =
      Enum.flat_map(Overrides.keys(), fn key ->
        case Map.fetch(overrides, String.to_existing_atom(key)) do
          {:ok, value} -> [{Phoenix.Naming.humanize(key), configuration_value(value)}]
          :error -> []
        end
      end) ++
        Enum.map(invalid, fn invalid ->
          {invalid |> elem(0) |> to_string(),
           "#{Overrides.describe_invalid(invalid)} (unreadable, ignored)"}
        end)

    if lines == [], do: [{"Overrides", "none"}], else: lines
  end

  # A redaction list reads as its entries.
  defp configuration_value(values) when is_list(values), do: Enum.join(values, ", ")
  defp configuration_value(value), do: to_string(value)

  defp direction_label(%{"direction" => "response"}), do: "Response"
  defp direction_label(_settings), do: "Request"

  defp body_action_entry(%{} = action), do: Map.put(action, "type", "body")
  defp body_action_entry(other), do: other

  defp side_lines(side, list) do
    list
    |> transformation_lines()
    |> Enum.map(fn {label, text} -> {"#{side} #{label}", text} end)
  end

  defp licence_lines(plugin) do
    if PluginRegistry.licensed?(plugin),
      do: [],
      else: [{"Licence", "not included; the step is not applied"}]
  end

  # -- Transformation rendering --

  # request/response_transformations are {:array, :map} on the resource
  defp transformation_lines(config) when is_list(config) do
    Enum.flat_map(config, &format_transformation/1)
  end

  defp transformation_lines(_), do: []

  defp format_transformation(%{"type" => "protocol"} = t),
    do: [{"Protocol", "→ #{t["target_protocol"] || t["value"]}"}]

  defp format_transformation(%{"type" => "rewrite_host"} = t),
    do: [{"Rewrite host", to_string(t["target_host"] || t["value"] || "")}]

  defp format_transformation(%{"type" => type} = t) when type in ["url", "rewrite_url"],
    do: [{"Rewrite URL", to_string(t["target_url"] || t["value"] || "")}]

  defp format_transformation(%{"type" => "rewrite"} = t),
    do: [{"Rewrite path", to_string(t["new_path"] || t["value"] || "")}]

  defp format_transformation(%{"type" => "headers"} = t), do: kv_group_lines(t, "header")
  defp format_transformation(%{"type" => "query"} = t), do: kv_group_lines(t, "query param")

  defp format_transformation(%{"type" => "header"} = t),
    do: [named_action_line("Header", t["field"] || t["name"], t)]

  defp format_transformation(%{"type" => "query_param"} = t),
    do: [named_action_line("Query param", t["field"] || t["name"], t)]

  defp format_transformation(%{"type" => "path"} = t), do: [action_value_line("Path", t)]
  defp format_transformation(%{"type" => "host"} = t), do: [action_value_line("Host", t)]
  defp format_transformation(%{"type" => "scheme"} = t), do: [action_value_line("Scheme", t)]
  defp format_transformation(%{"type" => "port"} = t), do: [action_value_line("Port", t)]
  defp format_transformation(%{"type" => "method"} = t), do: [action_value_line("Method", t)]

  defp format_transformation(%{"type" => "body"} = t), do: [{"Body", body_transformation_text(t)}]

  defp format_transformation(%{"type" => type} = t) when is_binary(type),
    do: [{humanize_type(type), compact_map(t)}]

  defp format_transformation(other), do: [{"Transformation", compact_map(other)}]

  # One line per body transformation (`Plugins.Transform.Body`): the
  # action, then what it reads. A json_set value is shown as stored (JSON
  # text), masked when the field names a credential.
  defp body_transformation_text(%{"action" => "regex_replace"} = t),
    do: "regex_replace /#{t["pattern"]}/ → #{t["replacement"]}"

  defp body_transformation_text(%{"action" => "json_set"} = t),
    do:
      "json_set #{t["field"]} = #{mask_sensitive(last_field_segment(t["field"]), to_string(t["value"] || ""))}"

  defp body_transformation_text(%{"action" => "json_remove"} = t),
    do: "json_remove #{t["field"]}"

  defp body_transformation_text(%{"action" => "json_rename"} = t),
    do: "json_rename #{t["field"]} → #{t["to"]}"

  defp body_transformation_text(%{"action" => "json_merge"} = t),
    do: "json_merge #{t["value"]}"

  defp body_transformation_text(t),
    do: "#{t["action"] || "replace"} #{inspect(to_string(t["value"] || ""))}"

  defp last_field_segment(field) when is_binary(field),
    do: field |> String.split(".") |> List.last()

  defp last_field_segment(_field), do: nil

  # Editor-shaped headers/query transformations: %{"add" => %{}, "modify" => %{}, "remove" => []}
  defp kv_group_lines(t, noun) do
    adds =
      for {key, value} <- sorted_map_entries(t["add"]) do
        {"Add #{noun}", "#{key} = #{mask_sensitive(key, to_string(value))}"}
      end

    mods =
      for {key, value} <- sorted_map_entries(t["modify"]) do
        {"Set #{noun}", "#{key} = #{mask_sensitive(key, to_string(value))}"}
      end

    removes =
      for key <- List.wrap(if(is_list(t["remove"]), do: t["remove"], else: [])) do
        {"Remove #{noun}", to_string(key)}
      end

    adds ++ mods ++ removes
  end

  defp sorted_map_entries(map) when is_map(map) and not is_struct(map),
    do: Enum.sort_by(map, fn {key, _} -> to_string(key) end)

  defp sorted_map_entries(_), do: []

  # Transformer-shaped single header/query_param transformation with field+action
  defp named_action_line(label, name, t) do
    case t["action"] do
      "remove" ->
        {label, "remove #{name}"}

      "regex_replace" ->
        {label, "#{name}: replace ~r/#{t["pattern"]}/ with #{t["replacement"]}"}

      action ->
        {label,
         "#{action || "set"} #{name} = #{mask_sensitive(name, to_string(t["value"] || ""))}"}
    end
  end

  defp action_value_line(label, t) do
    case t["action"] do
      "regex_replace" ->
        {label, "replace ~r/#{t["pattern"]}/ with #{t["replacement"]}"}

      action ->
        {label, "#{action || "replace"} #{to_string(t["value"] || "")}"}
    end
  end

  # Unknown types: compact key/value listing of the map, skipping "type",
  # masking credential-like keys.
  defp compact_map(map) when is_map(map) and not is_struct(map) do
    map
    |> Map.drop(["type"])
    |> Enum.reject(fn {_key, value} -> value in [nil, "", %{}, []] end)
    |> Enum.sort_by(fn {key, _} -> to_string(key) end)
    |> Enum.map_join(", ", fn {key, value} ->
      "#{key}: #{compact_value(to_string(key), value)}"
    end)
  end

  defp compact_map(other), do: inspect(other, limit: 5, printable_limit: 80)

  defp compact_value(key, value) when is_binary(value), do: mask_sensitive(key, value)

  defp compact_value(key, value),
    do: mask_sensitive(key, inspect(value, limit: 5, printable_limit: 80))

  defp humanize_type(type) do
    type
    |> String.replace("_", " ")
    |> String.capitalize()
  end

  # Index has no timezone assign (unlike Tests), so timestamps render in UTC
  # with an explicit suffix.
  defp format_pipeline_datetime(%DateTime{} = datetime),
    do: Calendar.strftime(datetime, "%Y-%m-%d %H:%M:%S UTC")

  defp format_pipeline_datetime(_), do: "-"

  defp load_pipelines(socket) do
    tenant_id = socket.assigns.tenant_id

    if tenant_id do
      load_pipelines_for_tenant(socket, tenant_id)
    else
      assign_empty_pipelines(socket)
    end
  end

  defp load_pipelines_for_tenant(socket, tenant_id) do
    %{
      filters: filters,
      label_filters: label_filters,
      per_page: per_page,
      sort_field: sort_field,
      sort_direction: sort_direction,
      current_user: current_user
    } = socket.assigns

    base_query = Ash.Query.filter(Pipeline, tenant_id == ^tenant_id)

    filtered_query =
      base_query
      |> apply_query_filters(filters)
      |> maybe_filter_by_labels(label_filters)

    total_count = fetch_count(filtered_query, current_user)
    total_pages = if total_count > 0, do: ceil(total_count / per_page), else: 1

    # The page comes from the URL, so it may point past the end after pipelines
    # were deleted or a link was shared; show the last page rather than none.
    page = socket.assigns.current_page |> max(1) |> min(total_pages)
    offset = (page - 1) * per_page

    paginated_pipelines =
      fetch_paginated_pipelines(
        filtered_query,
        sort_field,
        sort_direction,
        offset,
        per_page,
        current_user
      )

    enabled_count = fetch_enabled_count(tenant_id, current_user)

    socket = prune_expanded_ids(socket, paginated_pipelines)

    socket
    # Before the stream: its rows read the badges when they render.
    |> load_drafts()
    |> load_body_steps(paginated_pipelines)
    |> load_test_status(paginated_pipelines)
    |> stream(:pipelines, expand_rows_for_stream(socket, paginated_pipelines), reset: true)
    |> assign(:page_pipeline_ids, MapSet.new(paginated_pipelines, &to_string(&1.id)))
    |> assign(:current_page, page)
    |> assign(:total_count, total_count)
    |> assign(:displayed_count, length(paginated_pipelines))
    |> assign(:total_pages, total_pages)
    |> assign(:enabled_pipelines_count, enabled_count)
  end

  # Table-row expansion is kept to rows on the current page, so the URL mirrors
  # what is on screen instead of accumulating ids from earlier pages.
  defp prune_expanded_ids(socket, pipelines) do
    live_ids = MapSet.new(pipelines, &to_string(&1.id))

    socket
    |> assign(:expanded_ids, ExpansionIds.resolve(socket.assigns.expanded_ids, live_ids))
    |> assign(:page_row_ids, live_ids)
  end

  # Keeps the "assigns hold full ids" invariant true between passes.
  #
  # `handle_params` re-reads `pipelines_row_expanded` whenever the param is present,
  # but only the :index action on the pipelines tab reloads pipelines — and the reload is
  # what resolves short ids back to full ones. Every route the UI itself patches
  # to either reloads (:index) or drops the query string entirely (the Edit link
  # is `~p"/pipelines/#{pipeline}/edit"`, so `maybe_assign_from_param` leaves
  # `:expanded_ids` alone), so no screen today renders from a short id. This
  # guard is here so that stays true if a param-preserving patch is ever added:
  # it costs one pass over the loaded page and removes the trap.
  defp upgrade_expanded_ids(socket) do
    page_ids = socket.assigns[:page_row_ids] || MapSet.new()

    assign(socket, :expanded_ids, ExpansionIds.upgrade(socket.assigns.expanded_ids, page_ids))
  end

  # Swaps fully loaded pipelines in for expanded rows BEFORE the stream reset. A
  # stream_insert after a reset appends, which would move every expanded row to
  # the bottom of the page.
  defp expand_rows_for_stream(socket, pipelines) do
    expanded = socket.assigns.expanded_ids

    if MapSet.size(expanded) == 0 do
      pipelines
    else
      tenant_id = socket.assigns.tenant_id
      current_user = socket.assigns.current_user

      Enum.map(pipelines, fn pipeline ->
        if MapSet.member?(expanded, to_string(pipeline.id)) do
          case fetch_pipeline_for_row(pipeline.id, tenant_id, current_user) do
            {:ok, loaded} ->
              loaded

            {:error, error} ->
              Logger.warning(
                "[PipelinesLive] Failed to load expanded pipeline #{pipeline.id}: #{inspect(error)}"
              )

              pipeline
          end
        else
          pipeline
        end
      end)
    end
  end

  defp assign_empty_pipelines(socket) do
    socket
    |> stream(:pipelines, [], reset: true)
    |> assign(:page_pipeline_ids, MapSet.new())
    |> assign(:expanded_ids, MapSet.new())
    |> assign(:total_count, 0)
    |> assign(:displayed_count, 0)
    |> assign(:total_pages, 1)
    |> assign(:enabled_pipelines_count, 0)
    |> assign(:pipelines_changed_since_compilation, false)
  end

  defp fetch_count(query, current_user) do
    case Ash.count(query, actor: current_user) do
      {:ok, count} ->
        count

      {:error, error} ->
        Logger.error("[PipelinesLive] Failed to count pipelines: #{inspect(error)}")
        0
    end
  end

  defp fetch_paginated_pipelines(
         query,
         sort_field,
         sort_direction,
         offset,
         per_page,
         current_user
       ) do
    # Only select fields needed for the list view to reduce memory usage
    # Full pipeline data (conditions, steps) is loaded on-demand for editor
    paginated_query =
      query
      |> Ash.Query.sort([{sort_field, sort_direction}])
      |> Ash.Query.offset(offset)
      |> Ash.Query.limit(per_page)
      |> Ash.Query.select(@pipeline_list_fields)

    case Ash.read(paginated_query, actor: current_user) do
      {:ok, pipelines} ->
        pipelines

      {:error, error} ->
        Logger.error("Failed to load pipelines: #{inspect(error)}")
        []
    end
  end

  # Re-fetches a single pipeline with the list-row field set, scoped to the current
  # tenant, for re-streaming its table row after an expand/collapse toggle.
  defp fetch_pipeline_for_row(id, tenant_id, current_user) do
    query =
      Pipeline
      |> Ash.Query.filter(id == ^id and tenant_id == ^tenant_id)
      |> Ash.Query.select(@pipeline_list_fields)

    case Ash.read_one(query, actor: current_user) do
      {:ok, %Pipeline{} = pipeline} -> {:ok, pipeline}
      {:ok, nil} -> {:error, :not_found}
      {:error, error} -> {:error, error}
    end
  end

  defp fetch_enabled_count(tenant_id, current_user) do
    query = Ash.Query.filter(Pipeline, tenant_id == ^tenant_id and enabled == true)

    case Ash.count(query, actor: current_user) do
      {:ok, count} -> count
      _ -> 0
    end
  end

  # "Pipelines changed" means the version SERVING traffic is stale. With a version
  # active that is the time its module was stored; `compiled_at` on the
  # status is the latest compile of any version, so compiling v5 while v4
  # stays active must not clear the badge. Without an active version the
  # tenant is interpreted and serves every pipeline as it is saved, so there is
  # nothing to be stale and no reference; comparing with the latest compile
  # raised a warning that recompiling could not clear.
  defp pipelines_changed_since_compilation?(socket) do
    tenant_id = socket.assigns.tenant_id
    current_user = socket.assigns.current_user

    case pipelines_changed_reference(socket) do
      nil -> false
      reference -> any_pipelines_changed_since?(tenant_id, reference, current_user)
    end
  end

  defp pipelines_changed_reference(socket) do
    status = socket.assigns[:compilation_status]
    active_version = socket.assigns[:active_version]

    case {status, active_version} do
      {%{}, version} when is_integer(version) ->
        case Storage.version_compiled_at(socket.assigns.tenant_id, version) do
          {:ok, stored_at} ->
            stored_at

          # Storage logs a failed read; without the version's own time the
          # latest compile is the nearest reference there is.
          {:error, _reason} ->
            status.compiled_at
        end

      _no_active_version ->
        nil
    end
  end

  defp any_pipelines_changed_since?(tenant_id, compiled_at, current_user) do
    # Check if any pipeline was updated after the last compilation via database query
    # This is much more efficient than loading all pipelines into memory
    query =
      Pipeline
      |> Ash.Query.filter(tenant_id == ^tenant_id and updated_at > ^compiled_at)
      |> Ash.Query.limit(1)

    case Ash.read(query, actor: current_user) do
      {:ok, []} -> false
      {:ok, _} -> true
      _ -> false
    end
  end

  # Build Ash query filters from filter params
  defp apply_query_filters(query, filters) do
    query
    |> maybe_filter_by_name(filters["name"])
    |> maybe_filter_by_pattern(filters["pattern"])
    |> maybe_filter_by_enabled(filters["enabled"])
    |> maybe_filter_by_pivot(filters["pivot"])
  end

  defp maybe_filter_by_name(query, nil), do: query
  defp maybe_filter_by_name(query, ""), do: query

  defp maybe_filter_by_name(query, name) do
    search_term = "%#{name}%"
    Ash.Query.filter(query, ilike(name, ^search_term) or ilike(description, ^search_term))
  end

  defp maybe_filter_by_pattern(query, nil), do: query
  defp maybe_filter_by_pattern(query, ""), do: query

  defp maybe_filter_by_pattern(query, pattern) do
    search_term = "%#{pattern}%"
    Ash.Query.filter(query, ilike(host_pattern, ^search_term))
  end

  defp maybe_filter_by_enabled(query, "all"), do: query
  defp maybe_filter_by_enabled(query, nil), do: query

  defp maybe_filter_by_enabled(query, "enabled") do
    Ash.Query.filter(query, enabled == true)
  end

  defp maybe_filter_by_enabled(query, "disabled") do
    Ash.Query.filter(query, enabled == false)
  end

  # The pivot is a step of Implementation, the only step of a try there,
  # of a cache there (the response cache, enabled or not) or of a cache
  # that is a try's only step (`Pipelines.Flow`). `implementation` is a
  # plain jsonb column but an `{:array, :map}` attribute, which Ash would
  # cast to jsonb[]: `type(implementation, :map)` reads it as the one
  # jsonb value it is. `!exists(@.enabled ? (@ == false))`, not
  # `@.enabled != false`: a comparison with a missing key is unknown,
  # which drops the step.
  @enabled "!exists(@.enabled ? (@ == false))"
  @pivot_step "steps[*] ? (@.plugin == $kind && #{@enabled})"
  @pivot_paths [
    "$[*] ? (@.plugin == $kind && #{@enabled})",
    "$[*] ? (@.type == \"try\" && #{@enabled}).#{@pivot_step}",
    "$[*] ? (@.type == \"cache\").#{@pivot_step}",
    "$[*] ? (@.type == \"try\" && #{@enabled}).steps[*] ? (@.type == \"cache\").#{@pivot_step}"
  ]

  defp maybe_filter_by_pivot(query, kind) when kind in ["continue", "upstream"] do
    vars = Jason.encode!(%{kind: kind})

    Ash.Query.filter(
      query,
      fragment(
        "EXISTS (SELECT 1 FROM unnest((?)::text[]) AS p(path) WHERE jsonb_path_exists(?, p.path::jsonpath, (?::text)::jsonb))",
        ^@pivot_paths,
        type(implementation, :map),
        ^vars
      )
    )
  end

  defp maybe_filter_by_pivot(query, "none") do
    query
    |> maybe_exclude_pivot("continue")
    |> maybe_exclude_pivot("upstream")
  end

  defp maybe_filter_by_pivot(query, _all), do: query

  defp maybe_exclude_pivot(query, kind) do
    vars = Jason.encode!(%{kind: kind})

    Ash.Query.filter(
      query,
      not fragment(
        "EXISTS (SELECT 1 FROM unnest((?)::text[]) AS p(path) WHERE jsonb_path_exists(?, p.path::jsonpath, (?::text)::jsonb))",
        ^@pivot_paths,
        type(implementation, :map),
        ^vars
      )
    )
  end

  # How the list names an Implementation's pivot.
  defp pivot_label(implementation) do
    case Flow.pivot_kind(implementation) do
      :continue -> "Continue"
      :upstream -> "Upstream"
      nil -> "Own steps"
    end
  end

  # Handle tenant change from URL parameter (per-tab tenant support)
  defp maybe_handle_tenant_change(socket, params) do
    new_tenant_id = Map.get(params, "tenant_id")
    current_tenant_id = socket.assigns[:tenant_id]

    cond do
      is_nil(new_tenant_id) or new_tenant_id == "" ->
        socket

      new_tenant_id == current_tenant_id ->
        socket

      true ->
        user = socket.assigns.current_user

        case AlterneraProxyWeb.LiveUserAuth.resolve_tenant_from_params(params, user) do
          {:ok, tenant} ->
            Logger.info(
              "[PipelinesLive] Switching tenant from #{current_tenant_id} to #{tenant.id}"
            )

            # Unsubscribe from old tenant and subscribe to new one. A page that
            # mounted without a tenant has nothing to leave but must still
            # join, or it would never hear the new tenant's pipeline writes.
            if connected?(socket) do
              if current_tenant_id do
                Phoenix.PubSub.unsubscribe(
                  AlterneraProxy.PubSub,
                  "pipelines:#{current_tenant_id}"
                )
              end

              Phoenix.PubSub.subscribe(AlterneraProxy.PubSub, "pipelines:#{tenant.id}")

              if current_tenant_id do
                Phoenix.PubSub.unsubscribe(
                  AlterneraProxy.PubSub,
                  "pipeline_tests:#{current_tenant_id}"
                )
              end

              Phoenix.PubSub.subscribe(AlterneraProxy.PubSub, "pipeline_tests:#{tenant.id}")
            end

            socket
            |> assign(:tenant_id, tenant.id)
            |> assign(:release_control, release_control?(tenant.id))
            |> assign(:current_tenant, tenant)
            |> assign(
              :current_user,
              %{user | current_tenant: tenant, current_tenant_id: tenant.id}
            )
            |> ListChanges.reset()
            |> assign_pipeline_write_access()
            |> stream(:pipelines, [], reset: true)
            |> maybe_load_view()
            |> load_compilation_status()

          {:error, _reason} ->
            socket
        end
    end
  end

  defp get_tenant_id(session, current_user) do
    # Try to get tenant_id from various sources
    cond do
      # First check if user has a current_tenant_id
      current_user && current_user.current_tenant_id ->
        current_user.current_tenant_id

      # Check session for tenant_id
      session["tenant_id"] ->
        session["tenant_id"]

      # Check session for current_tenant_id
      session["current_tenant_id"] ->
        session["current_tenant_id"]

      # No tenant found
      true ->
        nil
    end
  end

  defp reorder_pipelines(pipelines, from_index, to_index) do
    from_index = String.to_integer(from_index)
    to_index = String.to_integer(to_index)

    {moved_pipeline, remaining} = List.pop_at(pipelines, from_index)
    List.insert_at(remaining, to_index, moved_pipeline)
  end

  # The "Pipelines changed" badge has two inputs, and each has one place that
  # updates it. A compile, activate or version delete moves the reference, so a
  # status reload re-derives the flag from the database. A pipeline write moves the
  # other side, and it does not need the database to know the answer: a write
  # that just committed is newer than any compile that exists. The view loaders
  # used to re-derive it too, which cost two queries on every filter, sort and
  # page change for an answer none of them could change — and could never see a
  # deletion, which leaves no updated_at behind. Only a tenant with a version
  # active can be stale; an interpreted one serves the write it just made.
  defp mark_pipelines_changed(socket) do
    assign(
      socket,
      :pipelines_changed_since_compilation,
      is_integer(socket.assigns[:active_version])
    )
  end

  # The "Pipelines changed" reference follows the active version, so every
  # status reload (compile, activate, delete) re-derives the flag.
  defp load_compilation_status(socket) do
    socket = do_load_compilation_status(socket)

    assign(
      socket,
      :pipelines_changed_since_compilation,
      pipelines_changed_since_compilation?(socket)
    )
  end

  defp do_load_compilation_status(socket) do
    tenant_id = socket.assigns.tenant_id
    current_user = socket.assigns.current_user

    # Re-read with every status load (mount and after each compile, activate
    # or delete) so the bar follows a licence that lapses while the page is
    # open. The handlers never trust this assign; they ask Licensing again.
    socket = assign(socket, :compiled_pipelines_licensed, compiled_pipelines_licensed?())

    # CompilationStatus uses attribute-strategy multitenancy: without tenant:
    # the read raises and every compiled version disappears from the UI.
    case CompilationStatus.get_compilation_status_by_tenant(tenant_id,
           actor: current_user,
           tenant: tenant_id
         ) do
      {:ok, [status | _]} ->
        # Found a compilation status record
        socket
        |> assign(:compilation_status, status)
        |> assign(
          :available_versions,
          CompiledVersions.recent(
            status.available_versions,
            status.active_version,
            CompiledVersions.limit(tenant_id)
          )
        )
        |> assign(:version_names, load_version_names(tenant_id))
        |> assign(:active_version, status.active_version)
        |> assign_selected_version(status.active_version)

      {:ok, []} ->
        # No compilation status yet
        socket
        |> assign(:compilation_status, nil)
        |> assign(:available_versions, [])
        |> assign(:version_names, %{})
        |> assign(:active_version, nil)
        |> assign_selected_version(nil)

      error ->
        # A read failure is NOT "no versions": log it instead of silently
        # rendering an empty dropdown that looks like a lost compile.
        Logger.error(
          "Failed to load pipeline compilation status for tenant #{tenant_id}: #{inspect(error)}"
        )

        socket
        |> assign(:compilation_status, nil)
        |> assign(:available_versions, [])
        |> assign(:version_names, %{})
        |> assign(:active_version, nil)
        |> assign_selected_version(nil)
    end
  end

  # The badges next to the version selector show the selected version's
  # compiler options (Metrics, Exchanges, Debug), so the options are read
  # once here, when the selection changes, rather than on every render of
  # the status bar. Nothing is read for "None (Use Interpreted)".
  defp assign_selected_version(socket, version) do
    options =
      if is_nil(version),
        do: %{},
        else: load_version_compiler_options(socket.assigns.tenant_id, version)

    socket
    |> assign(:selected_version, version)
    |> assign(:selected_version_options, options)
  end

  defp load_version_compiler_options(tenant_id, version) do
    case Storage.version_compiler_options(tenant_id, version) do
      {:ok, options} ->
        options

      {:error, _error} ->
        # A failed read is logged by Storage; `:not_found` is a version deleted
        # from another session. Either way the badges render as unset options.
        %{}
    end
  end

  # One query for every option's label. Resolving names inside the render
  # loop instead meant a full compiled-module row — BEAM bytecode included —
  # per option, on every re-render of the status bar.
  defp load_version_names(tenant_id) do
    case Storage.list_version_names(tenant_id) do
      {:ok, names} ->
        names

      {:error, _error} ->
        # Already logged by Storage. Unnamed options still render.
        %{}
    end
  end

  # Role AND licence: what compiling, activating a compiled version and
  # downloading its source need.
  defp has_compile_permission?(user, tenant_id) do
    compiled_pipelines_licensed?() and compile_role?(user, tenant_id)
  end

  # Role only (super admin or tenant admin). Enough for the writes that move
  # back towards the free tier: switching to interpreted mode and deleting
  # stored versions. The super admin is the licensed one: without the
  # super_admin_bypass gate the flag is an ordinary account's
  # (Policies.SuperAdminCheck), held to its membership like any other.
  # The same role a pipeline write needs. A membership that could not be read
  # answers false here (logged by TenantRole): these call sites hide or refuse.
  defp compile_role?(user, tenant_id) do
    PipelineWriteAccess.granted?(PipelineWriteAccess.check(user, tenant_id))
  end

  # The draft badge's title: who left the unsaved changes, and who is in
  # the editor now.
  defp draft_title(draft) do
    by = "Unsaved changes by #{draft.last_editor || "someone"}"

    case Map.get(draft, :editing, []) do
      [] -> by
      names -> by <> "; " <> Enum.join(names, ", ") <> " editing"
    end
  end

  # Closing the editor, by any of its ways out: back to the list it opened
  # over.
  defp close_editor(socket) do
    socket
    |> put_editor_host(PipelineEditorHost.new_state())
    |> assign(:show_editor, false)
    |> assign(:selected_pipeline, nil)
    |> ModalEditorNav.push_return(get_return_path(socket))
  end

  # The live list (spec 061, `ListChanges`). What the page shows: the table's
  # page, or every pipeline in the tree.
  defp on_page_pipeline_ids(socket) do
    case socket.assigns.view_mode do
      :labels -> MapSet.new(socket.assigns.labels_view_pipelines, &to_string(&1.id))
      _ -> socket.assigns.page_pipeline_ids
    end
  end

  # The labels tree, for the pulse of a collapsed group; nil in the table.
  defp shown_tree(%{assigns: %{view_mode: :labels, labels_tree: tree}}), do: tree
  defp shown_tree(_socket), do: nil

  # What a write from this page puts in its changeset context, so the page does
  # not mark its own change as someone else's (`Changes.Meta`).
  defp change_origin, do: %{change_origin: self()}

  defp failing_tests(statuses) do
    statuses |> Map.values() |> Enum.map(&TestStatus.failing/1) |> Enum.sum()
  end

  # Stored pipeline tests (spec 067 FR-033). The table's rows read
  # `@pipeline_test_status`; the tree's leaves get their own entry as their
  # state, and its nodes their failure count (`labels_tree_nodes/1`).
  defp load_test_status(socket, pipelines) do
    %{tenant_id: tenant_id, current_user: user} = socket.assigns

    assign(socket,
      pipeline_test_status: TestStatus.load(pipelines, tenant_id, user),
      pipeline_tests_with_updates: TestStatus.tenant_updates(tenant_id, user)
    )
  end

  # The pending staleness updates changed (spec 067 S7): the page's badges
  # and, when the editor is open, its Tests panel's.
  defp updates_changed(socket) do
    if socket.assigns.show_editor and socket.assigns.selected_pipeline do
      send_update(AlterneraProxyWeb.PipelinesLive.Editor,
        id: socket.assigns.selected_pipeline.id || :new,
        tests_updates_changed: true
      )
    end

    refresh_test_status(socket)
  end

  # A run finished: the tree's status is read again in place; the table's
  # rows are a stream, so its page is read again.
  defp refresh_test_status(%{assigns: %{view_mode: :labels}} = socket),
    do: load_test_status(socket, socket.assigns.labels_view_pipelines)

  defp refresh_test_status(socket), do: load_pipelines(socket)

  # Runs off the LiveView process, under the task supervisor and unlinked,
  # so neither a long run nor a crash reaches the page. `key` is what shows
  # it running: "all", or the tree group's path.
  defp start_pipeline_tests(socket, key, scope, what) do
    %{tenant_id: tenant_id, current_user: user} = socket.assigns

    cond do
      is_nil(tenant_id) ->
        Logger.warning("[PipelinesLive] Pipeline tests not run: no tenant")
        notify_error(socket, "Select a tenant first")

      MapSet.member?(socket.assigns.pipeline_tests_running, key) ->
        notify_info(socket, "These tests are already running")

      true ->
        task =
          Task.Supervisor.async_nolink(AlterneraProxy.TaskSupervisor, fn ->
            PipelineTests.run_scope(scope, tenant_id, trigger: :manual, actor: user)
          end)

        socket
        |> update(:pipeline_tests_running, &MapSet.put(&1, key))
        |> update(:pipeline_test_tasks, &Map.put(&1, task.ref, {key, what}))
    end
  end

  defp pairs_label(pairs),
    do: Enum.map_join(pairs, " › ", fn {key, value} -> "#{key}: #{value || "none"}" end)

  # The tenant's tree-node test schedules, by their labels.
  defp load_node_schedules(socket) do
    %{tenant_id: tenant_id, current_user: user} = socket.assigns
    assign(socket, :node_schedules, TestSchedule.by_labels(tenant_id, user))
  end

  defp maybe_open_url_review(
         socket,
         %{"test_review" => mode, "test_review_pipeline" => id} = params
       )
       when mode in ["failures", "updates"] and is_binary(id) do
    key = {mode, id}

    cond do
      not connected?(socket) or socket.assigns[:url_review_opened] == key ->
        socket

      match?({:ok, _uuid}, Ecto.UUID.cast(id)) ->
        mode = if mode == "updates", do: :updates, else: :failures

        socket
        |> assign(:url_review_opened, key)
        |> assign(:review_return, {params["test_review_from"], id, params["test_review_tab"]})
        |> open_test_review(url_review_scope(id, params), "url_test_review", mode)

      true ->
        Logger.warning(
          "[PipelinesLive] ignored a review for #{inspect(params["test_review_pipeline"])}"
        )

        socket
    end
  end

  defp maybe_open_url_review(socket, _params), do: socket

  # Tests the flow saw fail in a run nothing stored, beside the stored failures.
  defp url_review_scope(id, %{"test_review_tests" => tests}) when is_binary(tests) do
    {:tests, id,
     tests |> String.split(",", trim: true) |> Enum.filter(&match?({:ok, _}, Ecto.UUID.cast(&1)))}
  end

  defp url_review_scope(id, _params), do: {:pipeline, id}

  defp open_test_review(socket, scope, event, mode \\ :failures) do
    action = if mode == :updates, do: "review test updates", else: "review test failures"

    case test_write(socket, event, action) do
      :granted ->
        if mode == :updates, do: TestReview.open_updates(scope), else: TestReview.open(scope)
        socket

      {:refused, message} ->
        notify_error(socket, message)
    end
  end

  defp open_replay(socket, picker, source) do
    %{tenant_id: tenant_id, pipeline_drafts: drafts} = socket.assigns

    ask =
      Map.merge(source, %{
        pipeline: picker.pipeline,
        draft?: Map.has_key?(drafts, picker.pipeline.id)
      })

    ReplayHost.ask(socket, "pipelines-replay-modal", ask, tenant_id)
  end

  # The dialog's Show on the flow: the flow's Executions on the exchange, a
  # tab with the Workbench on, as the row's Pipeline link.
  defp show_replay_run(socket, %{pipeline_id: pipeline_id, exchange_id: exchange_id}) do
    if Workbench.enabled?() do
      key = FlowComponents.workbench_key(pipeline_id, exchange_id, tab: :executions)
      Workbench.open_or_queue(socket, key)
    else
      push_navigate(socket,
        to: FlowComponents.flow_path(pipeline_id, exchange_id, tab: :executions)
      )
    end
  end

  # The test-writing role, read again for every event (as
  # `with_pipeline_write/4` does for pipelines).
  defp test_write(socket, event, action \\ "change test schedules") do
    %{current_user: user, tenant_id: tenant_id} = socket.assigns

    case TestWriteAccess.check(user, tenant_id) do
      :granted ->
        :granted

      access ->
        TestWriteAccess.log_refusal("PipelinesLive #{event}", user, tenant_id, access)
        {:refused, TestWriteAccess.refusal_message(access, action)}
    end
  end

  defp finish_pipeline_tests(socket, ref, result) do
    {{key, what}, tasks} = Map.pop(socket.assigns.pipeline_test_tasks, ref)

    socket =
      socket
      |> assign(:pipeline_test_tasks, tasks)
      |> update(:pipeline_tests_running, &MapSet.delete(&1, key))

    case result do
      {:ok, _run, []} ->
        notify_info(socket, "No enabled tests in #{what}")

      {:ok, _run, results} ->
        notify_success(socket, "Ran the tests of #{what}: #{TestStatus.summary(results)}")

      {:error, error} ->
        # Logged by `run_scope/3` too, with the step that failed.
        Logger.error("[PipelinesLive] The tests of #{what} could not run: #{inspect(error)}")
        notify_error(socket, "The tests of #{what} could not be run or stored")

      {:crashed, reason} ->
        Logger.error("[PipelinesLive] The test run of #{what} crashed: #{inspect(reason)}")
        notify_error(socket, "The tests of #{what} could not run")
    end
  end

  # The pipelines with unsaved edits (feature 055): the table's rows read
  # `@pipeline_drafts`, the tree's leaves the same map in their context.
  defp load_drafts(socket) do
    drafts =
      case socket.assigns[:tenant_id] do
        nil -> %{}
        tenant_id -> Sessions.drafts(tenant_id, :pipeline)
      end

    socket
    |> assign(:pipeline_drafts, drafts)
    |> update(:pipelines_tree_ctx, &Map.put(&1 || %{}, :drafts, drafts))
  end

  # The pipelines on the page whose body steps the tenant's body
  # transformations being off fails or skips (`BodySteps.affected/2`):
  # empty while the setting is on. The table's rows read
  # `@pipeline_body_steps`, the tree's leaves the same map in their context.
  defp load_body_steps(socket, pipelines) do
    affected = BodySteps.affected(socket.assigns[:tenant_id], pipelines)

    socket
    |> assign(:pipeline_body_steps, affected)
    |> update(:pipelines_tree_ctx, &Map.put(&1 || %{}, :body_steps, affected))
  end

  # One row re-inserted into the stream: its badge follows the row as it
  # is now.
  defp refresh_body_steps(socket, pipeline) do
    id = to_string(pipeline.id)

    effect =
      if Settings.body_transformations_enabled?(socket.assigns[:tenant_id]),
        do: nil,
        else: BodySteps.effect(socket.assigns[:tenant_id], pipeline)

    affected =
      case effect do
        nil -> Map.delete(socket.assigns[:pipeline_body_steps] || %{}, id)
        effect -> Map.put(socket.assigns[:pipeline_body_steps] || %{}, id, effect)
      end

    socket
    |> assign(:pipeline_body_steps, affected)
    |> update(:pipelines_tree_ctx, &Map.put(&1 || %{}, :body_steps, affected))
  end

  # The badge of a pipeline `BodySteps.affected/2` marks, in the table's
  # stream row and the tree's leaf alike.
  defp body_steps_label(:refuse), do: "Body steps fail"
  defp body_steps_label(:bypass), do: "Body steps skipped"

  defp body_steps_title(:refuse),
    do:
      "Body transformations are off for this tenant: this pipeline's body steps fail with body_unavailable (Over the limit: Refuse)"

  defp body_steps_title(:bypass),
    do:
      "Body transformations are off for this tenant: this pipeline's body steps are skipped and the body goes on unchanged (Over the limit: Bypass)"

  defp body_steps_class(:refuse),
    do: "alternera-pill-amber"

  defp body_steps_class(:bypass),
    do: "alternera-pill-gray"

  # Computed at mount and on a tenant change, never per render. `:unknown`
  # (the membership read failed) renders read-only like `:denied`; the two
  # differ only in what a refused event tells the user. The tree context is
  # kept as one assign so the tree's renderer components get the same map on
  # every render and nothing is re-sent. Only the mount passes `memberships`
  # (its `:mount_memberships`); a tenant change reads again.
  defp assign_pipeline_write_access(socket, memberships \\ nil) do
    access =
      PipelineWriteAccess.check(
        socket.assigns[:current_user],
        socket.assigns[:tenant_id],
        memberships
      )

    can_write? = PipelineWriteAccess.granted?(access)

    socket
    |> assign(:pipeline_write_access, access)
    |> assign(:can_write_pipelines, can_write?)
    # A row's Save as recipe: a recipe is written by the role that writes a
    # pipeline (`Pipelines.Recipe`'s policies), on the tenant page's
    # Assistant tab, which exists while the assistant is licensed.
    |> assign(:can_save_recipes, can_write? and Availability.licensed?())
    |> assign(:pipelines_tree_ctx, %{
      can_write?: can_write?,
      can_write_tests?:
        TestWriteAccess.granted?(
          TestWriteAccess.check(
            socket.assigns[:current_user],
            socket.assigns[:tenant_id],
            memberships
          )
        ),
      tenant_id: socket.assigns[:tenant_id],
      current_user: socket.assigns[:current_user],
      drafts: socket.assigns[:pipeline_drafts] || %{},
      body_steps: socket.assigns[:pipeline_body_steps] || %{}
    })
  end

  # Every pipeline-writing event goes through here. The role is read again rather
  # than taken from the assigns: hiding a control stops nobody from pushing
  # its event, and a role can change while the page is open.
  defp with_pipeline_write(socket, event, action, fun) do
    %{current_user: user, tenant_id: tenant_id} = socket.assigns

    case PipelineWriteAccess.check(user, tenant_id) do
      :granted ->
        fun.()

      access ->
        PipelineWriteAccess.log_refusal("PipelinesLive #{event}", user, tenant_id, access)
        {:noreply, notify_error(socket, PipelineWriteAccess.refusal_message(access, action))}
    end
  end

  defp compiled_pipelines_licensed?,
    do: AlterneraProxy.Licensing.feature_enabled?(:compiled_pipelines)

  defp delete_version(socket, tenant_id, version) do
    # If we're deleting the active version, switch to interpreted mode first
    if socket.assigns.active_version == version do
      Storage.set_active_version(tenant_id, nil)
    end

    case Storage.delete_version(tenant_id, version) do
      :ok ->
        # Reload compilation status to refresh available versions
        # Also reset selected_version if we deleted the selected one
        socket =
          socket
          |> load_compilation_status()
          |> put_flash(:info, "Version #{version} deleted successfully")

        {:noreply, socket}

      {:error, reason} ->
        Logger.error("Failed to delete version #{version}: #{inspect(reason)}")
        {:noreply, put_flash(socket, :error, "Failed to delete version #{version}")}
    end
  end

  # The bar stays visible without the licence only while a version is active.
  # There is no data-plane licence check, so an active version keeps serving
  # after a lapse and the tenant must still be able to switch back to
  # interpreted mode. Versions that are merely stored are left alone.
  defp show_compilation_bar?(can_write_pipelines, licensed, active_version) do
    can_write_pipelines and (licensed or not is_nil(active_version))
  end

  defp log_compile_refusal(event, user, tenant_id) do
    reason =
      if compile_role?(user, tenant_id),
        do: "compiled pipelines are not covered by the current licence",
        else: "user is not a tenant admin"

    Logger.warning("#{event} refused for tenant #{tenant_id}: #{reason}")
  end

  defp compile_refusal_message(user, tenant_id, action) do
    if compile_role?(user, tenant_id),
      do: "Compiled pipelines are not covered by the current licence",
      else: "You don't have permission to #{action}"
  end

  defp format_datetime(datetime) do
    Calendar.strftime(datetime, "%Y-%m-%d %H:%M:%S")
  end

  # Allowed sort fields for pipelines
  @sort_fields ~w(priority name host_pattern enabled inserted_at)a

  defp parse_sort_field(nil), do: :priority
  defp parse_sort_field(""), do: :priority

  defp parse_sort_field(field) when is_binary(field) do
    field_atom = String.to_existing_atom(field)

    if field_atom in @sort_fields do
      field_atom
    else
      :priority
    end
  rescue
    ArgumentError -> :priority
  end

  defp parse_sort_direction(nil), do: :asc
  defp parse_sort_direction("asc"), do: :asc
  defp parse_sort_direction("desc"), do: :desc
  defp parse_sort_direction(_), do: :asc

  # Function Components - template extracted to index.html.heex

  attr :tenant_id, :string, required: true
  attr :current_user, :map, required: true
  attr :compiling, :boolean, required: true
  attr :enabled_pipelines_count, :integer, required: true
  attr :selected_version, :integer, default: nil

  attr :selected_version_options, :map,
    default: %{},
    doc: "the selected version's compiler options, read with the selection"

  attr :active_version, :integer, default: nil
  attr :available_versions, :list, default: []
  attr :version_names, :map, default: %{}
  attr :compilation_status, :map, default: nil
  attr :pipelines_changed, :boolean, default: false

  attr :licensed, :boolean,
    default: true,
    doc: """
    false renders the lapsed mode: no Compile, Source or Delete button, and
    only None (Use Interpreted) can be applied.
    """

  def compilation_status_bar(assigns) do
    ~H"""
    <div
      id="compilation-status-bar"
      data-palette-section="Actions"
      data-licensed={to_string(@licensed)}
      class="alternera-card mb-4"
    >
      <div class="p-4">
        <p
          :if={!@licensed}
          id="compiled-pipelines-lapsed-notice"
          class="mb-3 text-sm text-amber-800 dark:text-amber-200"
        >
          <.icon name="hero-exclamation-triangle" class="h-4 w-4 mr-1 inline" />
          Licensing no longer covers compiled pipelines. Version {@active_version} keeps serving until you switch to None (Use Interpreted).
        </p>
        <div class="flex flex-wrap items-center gap-3">
          <button
            :if={@licensed}
            id="compile-pipelines-button"
            phx-click="show_compile_modal"
            disabled={@compiling || @enabled_pipelines_count == 0}
            class={[
              "inline-flex items-center px-4 py-2 text-sm font-medium rounded-md shadow-sm",
              if(@compiling || @enabled_pipelines_count == 0,
                do: "bg-gray-300 text-gray-500 cursor-not-allowed",
                else: "bg-green-700 text-white hover:bg-green-800"
              )
            ]}
          >
            <%= if @compiling do %>
              <svg
                class="animate-spin -ml-1 mr-2 h-4 w-4 text-white"
                xmlns="http://www.w3.org/2000/svg"
                fill="none"
                viewBox="0 0 24 24"
              >
                <circle
                  class="opacity-25"
                  cx="12"
                  cy="12"
                  r="10"
                  stroke="currentColor"
                  stroke-width="4"
                />
                <path
                  class="opacity-75"
                  fill="currentColor"
                  d="M4 12a8 8 0 018-8V0C5.373 0 0 5.373 0 12h4zm2 5.291A7.962 7.962 0 014 12H0c0 3.042 1.135 5.824 3 7.938l3-2.647z"
                />
              </svg>
              Compiling...
            <% else %>
              <.icon name="hero-cpu-chip" class="h-4 w-4 mr-2" /> Compile Pipelines
            <% end %>
          </button>

          <form phx-change="select_version" id="version-selector-form" class="flex items-center gap-2">
            <select
              name="version"
              id="version-select"
              aria-label="Select compiled version"
              disabled={@compiling}
              class="alternera-input block w-48 text-sm"
            >
              <option value="" selected={@selected_version == nil}>None (Use Interpreted)</option>
              <%= for version <- @available_versions do %>
                <% version_name = Map.get(@version_names, version) %>
                <option value={to_string(version)} selected={@selected_version == version}>
                  Version {version}{if version_name, do: " - #{version_name}"}{if @active_version ==
                                                                                    version,
                                                                                  do: " ✓"}
                </option>
              <% end %>
            </select>
            <%!-- Without the licence only None can be applied. --%>
            <%= if @selected_version != @active_version and (@licensed or is_nil(@selected_version)) do %>
              <button
                type="button"
                id="activate-version-button"
                phx-click="set_active_version"
                phx-value-version={if @selected_version, do: to_string(@selected_version), else: ""}
                class="inline-flex items-center px-3 py-2 border border-green-300 dark:border-green-600 text-sm leading-4 font-medium rounded-md text-green-700 dark:text-green-300 bg-white dark:bg-gray-700 hover:bg-green-50 dark:hover:bg-green-900/20 focus:outline-none focus:ring-2 focus:ring-offset-2 focus:ring-green-500"
                title={
                  if @selected_version,
                    do: "Activate Version #{@selected_version}",
                    else: "Switch to Interpreted Mode"
                }
              >
                <.icon name="hero-check" class="h-4 w-4 mr-1" /> Activate
              </button>
            <% end %>
            <%= if @licensed && @selected_version do %>
              <button
                type="button"
                id="delete-version-button"
                phx-click="delete_version"
                phx-value-version={@selected_version}
                data-confirm={"Are you sure you want to delete Version #{@selected_version}? This cannot be undone."}
                class="alternera-btn alternera-btn-danger-outline px-2"
                title={"Delete Version #{@selected_version}"}
              >
                <.icon name="hero-trash" class="h-4 w-4" />
              </button>
            <% end %>
          </form>

          <%= if @licensed && @selected_version do %>
            <button
              id="download-source-button"
              phx-click="download_source"
              phx-value-version={@selected_version}
              class="alternera-btn alternera-btn-secondary"
              title={"Download source code for Version #{@selected_version}"}
            >
              <.icon name="hero-arrow-down-tray" class="h-4 w-4" />
              <span class="ml-1">Source</span>
            </button>
          <% end %>

          <.version_status_badges
            compiling={@compiling}
            selected_version={@selected_version}
            selected_version_options={@selected_version_options}
            active_version={@active_version}
            compilation_status={@compilation_status}
            pipelines_changed={@pipelines_changed}
          />

          <%= if @compilation_status && @compilation_status.compiled_at do %>
            <div class="text-xs text-gray-500 dark:text-gray-300 whitespace-nowrap">
              Last compiled: {format_datetime(@compilation_status.compiled_at)}
            </div>
          <% end %>
        </div>
      </div>
    </div>
    """
  end

  attr :compiling, :boolean, required: true
  attr :selected_version, :integer, default: nil

  attr :selected_version_options, :map,
    default: %{},
    doc: """
    the selected version's compiler options, read by `assign_selected_version/2`
    when the selection changes rather than here on every render
    """

  attr :active_version, :integer, default: nil
  attr :compilation_status, :map, default: nil
  attr :pipelines_changed, :boolean, default: false

  def version_status_badges(assigns) do
    ~H"""
    <div class="flex flex-wrap items-center gap-2">
      <%= cond do %>
        <% @compiling -> %>
          <span class="alternera-pill alternera-pill-round alternera-pill-yellow">
            <svg class="animate-pulse -ml-0.5 mr-1 h-2 w-2" fill="currentColor" viewBox="0 0 8 8">
              <circle cx="4" cy="4" r="3" />
            </svg>
            Compiling
          </span>
        <% @selected_version -> %>
          <% selected_options = @selected_version_options %>
          <% record_execution =
            Map.get(selected_options, :record_execution) ||
              Map.get(selected_options, "record_execution", false) %>
          <% record_exchanges =
            Map.get(selected_options, :record_exchanges) ||
              Map.get(selected_options, "record_exchanges", false) %>
          <% debug_mode =
            Map.get(selected_options, :debug_mode) || Map.get(selected_options, "debug_mode", false) %>
          <%= if @selected_version == @active_version do %>
            <span
              class="alternera-pill alternera-pill-round alternera-pill-green"
              title="This version is currently active"
            >
              <.icon name="hero-check-circle" class="h-3 w-3 mr-1" /> Active
            </span>
          <% end %>
          <%= if record_execution do %>
            <span
              class="alternera-pill alternera-pill-round alternera-pill-blue"
              title="Recording pipeline execution metrics"
            >
              <.icon name="hero-chart-bar" class="h-3 w-3 mr-1" /> Metrics
            </span>
          <% end %>
          <%= if record_exchanges do %>
            <span
              class="alternera-pill alternera-pill-round alternera-pill-purple"
              title="Recording HTTP exchanges"
            >
              <.icon name="hero-arrows-right-left" class="h-3 w-3 mr-1" /> Recording
            </span>
          <% end %>
          <%= if debug_mode do %>
            <span
              class="alternera-pill alternera-pill-round alternera-pill-yellow"
              title="Debug mode enabled"
            >
              <.icon name="hero-bug-ant" class="h-3 w-3 mr-1" /> Debug
            </span>
          <% end %>
          <%= if !record_execution && !record_exchanges do %>
            <span
              class="alternera-pill alternera-pill-round alternera-pill-gray"
              title="No recording enabled"
            >
              <.icon name="hero-x-circle" class="h-3 w-3 mr-1" /> No Recording
            </span>
          <% end %>
        <% true -> %>
      <% end %>
      <%!-- The two warnings are independent of which version is selected:
            the picker opens on the active version, which is exactly when a
            stale or failed compile matters. --%>
      <%= if !@compiling && @compilation_status && @compilation_status.status == "failed" do %>
        <span
          class="alternera-pill alternera-pill-round alternera-pill-red"
          title={@compilation_status.error_message}
        >
          <svg class="-ml-0.5 mr-1 h-2 w-2" fill="currentColor" viewBox="0 0 8 8">
            <circle cx="4" cy="4" r="3" />
          </svg>
          Last compile failed
        </span>
      <% end %>
      <%= if !@compiling && @pipelines_changed do %>
        <span
          class="alternera-pill alternera-pill-round alternera-pill-orange"
          title={"A pipeline was saved after Version #{@active_version} was compiled"}
        >
          <.icon name="hero-exclamation-circle" class="h-3 w-3 mr-1" /> Pipelines changed
        </span>
      <% end %>
      <%!-- The active version was compiled under other matching semantics:
            the evaluator refuses it and runs interpreted until a recompile. --%>
      <%= if !@compiling && @compilation_status &&
               NeedsRecompile.needs_recompile?(
                 @compilation_status.active_version,
                 @compilation_status.semantics_version
               ) do %>
        <span
          id="pipelines-recompile-needed"
          class="alternera-pill alternera-pill-round alternera-pill-orange"
          title={
            "Compiled under matching semantics v#{@compilation_status.semantics_version || "?"}; " <>
              "the proxy now runs v#{Matching.semantics_version()}. Interpreted until recompiled."
          }
        >
          <.icon name="hero-arrow-path" class="h-3 w-3 mr-1" /> Recompile needed
        </span>
      <% end %>
    </div>
    """
  end

  def compilation_progress(assigns) do
    ~H"""
    <div
      class="bg-white dark:bg-gray-900/60 border border-gray-200 dark:border-gray-700 border-l-4 border-l-blue-500 rounded-lg shadow mb-4 compilation-status"
      data-compilation-status="compiling"
    >
      <div class="p-4">
        <div class="flex items-center">
          <div class="flex-shrink-0">
            <svg
              class="animate-spin h-5 w-5 text-blue-600 dark:text-blue-400"
              xmlns="http://www.w3.org/2000/svg"
              fill="none"
              viewBox="0 0 24 24"
            >
              <circle
                class="opacity-25"
                cx="12"
                cy="12"
                r="10"
                stroke="currentColor"
                stroke-width="4"
              />
              <path
                class="opacity-75"
                fill="currentColor"
                d="M4 12a8 8 0 018-8V0C5.373 0 0 5.373 0 12h4zm2 5.291A7.962 7.962 0 014 12H0c0 3.042 1.135 5.824 3 7.938l3-2.647z"
              />
            </svg>
          </div>
          <div class="ml-3">
            <h3 class="text-sm font-medium text-blue-700 dark:text-blue-400">
              Compilation in progress...
            </h3>
            <div class="mt-2 text-sm text-gray-700 dark:text-gray-300">
              <p>Compiling pipelines for optimal performance</p>
            </div>
          </div>
        </div>
        <div class="mt-4">
          <div class="bg-blue-200 dark:bg-blue-700 rounded-full h-2 overflow-hidden progress-bar">
            <div
              class="bg-blue-600 dark:bg-blue-400 h-2 rounded-full animate-pulse"
              style="width: 100%"
            />
          </div>
        </div>
      </div>
    </div>
    """
  end

  # A pipeline's steps by step id and plugin name, in order, each with its
  # plugin's one-line description (`describe/1`) and the step's own
  # description as the title. Rendered in stream rows,
  # so it carries no icon. A disabled step is grey and says so, whatever its
  # plugin; a gated step whose plugin is not licensed, or a step whose
  # plugin is not installed, says it is not applied.
  attr :pipeline, :map, required: true

  def pipeline_steps_badges(assigns) do
    steps =
      Enum.map(all_steps(assigns.pipeline), fn step ->
        settings = step_settings(step)

        case {Step.enabled?(step), PluginRegistry.fetch(step_plugin_id(step))} do
          {false, plugin} ->
            %{
              name: step_label(step),
              title:
                case plugin do
                  {:ok, plugin} -> plugin.describe(settings)
                  :error -> "Plugin not installed"
                end,
              description: Step.description(step),
              active?: false,
              note: "disabled"
            }

          {true, {:ok, plugin}} ->
            licensed? = PluginRegistry.licensed?(plugin)

            %{
              name: step_label(step),
              title: plugin.describe(settings),
              description: Step.description(step),
              active?: licensed?,
              note: if(licensed?, do: nil, else: "not licensed")
            }

          {true, :error} ->
            %{
              name: step_label(step),
              title: "Plugin not installed",
              description: Step.description(step),
              active?: false,
              note: "not installed"
            }
        end
      end)

    assigns = assign(assigns, :steps, steps)

    ~H"""
    <div :if={@steps != []} class="flex flex-wrap gap-1 mt-2" data-pipeline-steps>
      <.alternera_badge
        :for={step <- @steps}
        variant="small"
        color={if step.active?, do: "blue", else: "gray"}
        title={badge_title(step)}
      >
        {step.name}{if step.note, do: " (#{step.note})"}
      </.alternera_badge>
    </div>
    """
  end

  # Every plugin step of the pipeline's sections and On error, depth first,
  # each with its side (`with_side/2`).
  defp all_steps(pipeline) do
    pipeline
    |> Flow.flatten_sided()
    |> Enum.filter(fn {node, _path, _side} ->
      AlterneraProxy.Pipelines.Node.type(node) == :step
    end)
    |> Enum.map(fn {step, _path, side} -> with_side(step, side) end)
  end

  # A directional plugin's step (Rewrite, Transform, Map, Script) with its
  # side in `settings.direction`, as its plugin describes it: the side is
  # the step's phase, so the stored settings carry none.
  defp with_side(step, side) when is_map(step) do
    direction = Flow.direction(side)

    directional? =
      case PluginRegistry.fetch(step_plugin_id(step)) do
        {:ok, plugin} -> Map.get(plugin.__plugin__(), :directional, false) == true
        :error -> false
      end

    if direction && directional? do
      Map.put(step, "settings", Map.put_new(step_settings(step), "direction", direction))
    else
      step
    end
  end

  defp with_side(step, _side), do: step

  # Every node of the sections and On error with its path and side, depth first.
  defp section_nodes(pipeline), do: Flow.flatten_sided(pipeline)

  defp dom_path(path), do: String.replace(path, ~r/[^a-z0-9_-]+/i, "-")

  defp side_title(:request), do: "Before"
  defp side_title(:pivot), do: "Implementation"
  defp side_title(:implementation), do: "Implementation"
  defp side_title(:response), do: "After"
  defp side_title(:on_error), do: "On error"

  defp node_label(node) do
    case AlterneraProxy.Pipelines.Node.type(node) do
      :step -> step_label(node)
      :choice -> "#{AlterneraProxy.Pipelines.Node.id(node)}: choice"
      :try -> "#{AlterneraProxy.Pipelines.Node.id(node)}: try"
      :cache -> "#{AlterneraProxy.Pipelines.Node.id(node)}: cache"
      :throttle -> "#{AlterneraProxy.Pipelines.Node.id(node)}: throttle"
      :circuit_breaker -> "#{AlterneraProxy.Pipelines.Node.id(node)}: circuit breaker"
    end
  end

  # A node's detail lines, `{label, text}`: a step's (with its section's
  # side) and its error policy and timeout; a choice's branches; a try's
  # catches; a cache's key, TTL and store; a throttle's or breaker's
  # settings in a line.
  defp node_lines(node, side) do
    case AlterneraProxy.Pipelines.Node.type(node) do
      :step ->
        step_lines(with_side(node, side)) ++ policy_lines(node)

      :choice ->
        branches = Map.get(node, "branches") || []

        [
          {"Branches",
           "#{length(branches)}#{if Map.get(node, "otherwise"), do: ", then Otherwise", else: ""}"}
        ]

      :try ->
        catch_lines(node)

      :cache ->
        cache_lines(node)

      guard when guard in [:throttle, :circuit_breaker] ->
        guard_lines(guard, node)
    end
  end

  defp catch_lines(node) do
    node
    |> Map.get("catches")
    |> List.wrap()
    |> Enum.with_index(1)
    |> Enum.map(fn {handler, index} ->
      errors =
        case Map.get(handler, "errors") do
          [_ | _] = errors -> Enum.join(errors, ", ")
          _ -> "any error"
        end

      {"Catch #{index}", "#{errors} → #{Map.get(handler, "then", "continue")}"}
    end)
  end

  defp guard_lines(guard, node) do
    case GuardText.summary(guard, node) do
      nil -> []
      summary -> [{"Settings", summary}]
    end
  end

  # A cache's settings, each at its default when not set.
  defp cache_lines(node) do
    [
      {"Key", Map.get(node, "key") || "#{CacheKey.default()} (default)"},
      {"TTL", cache_ttl(Map.get(node, "ttl"))},
      {"Store", Map.get(node, "store") || "its own entries"}
    ]
  end

  defp cache_ttl(nil), do: "the store's default"
  defp cache_ttl(0), do: "never expires"
  defp cache_ttl(seconds), do: "#{seconds} s"

  defp policy_lines(step) do
    [
      if(Step.policy(step) == "continue", do: {"On failure", "Go on"}),
      if(is_integer(Map.get(step, "timeout_ms")), do: {"Timeout", "#{step["timeout_ms"]} ms"})
    ]
    |> Enum.reject(&is_nil/1)
  end

  # A badge's title: what the step does, why it is not applied, then the
  # step's description on a line of its own.
  defp badge_title(step) do
    title = if step.note, do: "#{step.title} (#{step.note}, not applied)", else: step.title
    if step.description, do: "#{title}\n#{step.description}", else: title
  end

  attr :node, :map, default: nil, doc: "the tree node whose schedule is open: its pairs and label"
  attr :form, :any, default: nil
  attr :schedule, :any, default: nil, doc: "the node's schedule, nil before one is set"
  attr :timezone, :string, default: "UTC"

  # A tree node's test schedule (spec 067 S8): what it runs, its form, and
  # the licensing note while `scheduled_pipeline_tests` is off.
  def node_schedule_modal(assigns) do
    ~H"""
    <.alternera_modal
      id="node-schedule-modal"
      show={@node != nil}
      title="Schedule tests"
      on_cancel="node_schedule_close"
      size="md"
    >
      <:body>
        <div :if={@node} class="space-y-3">
          <p class="text-sm text-gray-700 dark:text-gray-300">
            Runs the tests of every pipeline in
            <strong id="node-schedule-label">{@node.label}</strong>
            on the saved pipelines and stores the results, as <strong>Run tests</strong>
            does. The page's label filters are not part of it.
          </p>
          <TestSchedule.summary
            :if={@schedule}
            id="node-schedule-summary"
            schedule={@schedule}
            timezone={@timezone}
          />
          <TestSchedule.schedule_form
            id="node-schedule-form"
            form={@form}
            on_change="node_schedule_change"
            on_submit="node_schedule_save"
            on_toggle="node_schedule_toggle"
            on_cancel="node_schedule_close"
          />
          <button
            :if={@schedule}
            type="button"
            id="node-schedule-remove"
            phx-click="node_schedule_remove"
            data-confirm={"Remove the test schedule of #{@node.label}?"}
            class="alternera-btn alternera-btn-danger-outline alternera-btn-xs"
          >
            Remove schedule
          </button>
          <TestSchedule.licence_note :if={!TestSchedule.licensed?()} id="node-schedule-licence" />
        </div>
      </:body>
    </.alternera_modal>
    """
  end

  attr :show_compile_modal, :boolean, required: true
  attr :compile_options, :map, required: true

  def compile_options_modal(assigns) do
    ~H"""
    <.alternera_modal
      id="compile-options-modal"
      show={@show_compile_modal}
      title="Compilation Options"
      on_cancel="close_compile_modal"
      size="md"
    >
      <:body>
        <div class="space-y-4">
          <div>
            <label
              for="version-name"
              class="block text-sm font-medium text-gray-700 dark:text-gray-300"
            >
              Version Name
              <span class="text-gray-500 dark:text-gray-400 font-normal">(optional)</span>
            </label>
            <input
              type="text"
              id="version-name"
              name="version_name"
              value={@compile_options.version_name}
              phx-keyup="update_version_name"
              phx-debounce="200"
              placeholder="e.g., Production v1, Testing headers..."
              class="alternera-input mt-1 block w-full sm:text-sm"
            />
            <p class="mt-1 text-xs text-gray-500 dark:text-gray-300">
              Give this version a descriptive name to identify it later
            </p>
          </div>
          <div class="flex items-start">
            <div class="flex items-center h-5">
              <input
                id="record-execution"
                type="checkbox"
                checked={@compile_options.record_execution}
                phx-click="toggle_compile_option"
                phx-value-option="record_execution"
                class="alternera-check"
              />
            </div>
            <div class="ml-3 text-sm">
              <label for="record-execution" class="font-medium text-gray-700 dark:text-gray-300">
                Record pipeline executions
              </label>
              <p class="text-gray-500 dark:text-gray-300">
                Save detailed pipeline execution records to the database for performance analysis
              </p>
            </div>
          </div>
          <div class="flex items-start">
            <div class="flex items-center h-5">
              <input
                id="record-exchanges"
                type="checkbox"
                checked={@compile_options.record_exchanges}
                phx-click="toggle_compile_option"
                phx-value-option="record_exchanges"
                class="alternera-check"
              />
            </div>
            <div class="ml-3 text-sm">
              <label for="record-exchanges" class="font-medium text-gray-700 dark:text-gray-300">
                Record HTTP exchanges
              </label>
              <p class="text-gray-500 dark:text-gray-300">
                Store all HTTP requests and responses in the database (will impact performance with high traffic)
              </p>
            </div>
          </div>
          <div class="flex items-start">
            <div class="flex items-center h-5">
              <input
                id="debug-mode"
                type="checkbox"
                checked={@compile_options.debug_mode}
                phx-click="toggle_compile_option"
                phx-value-option="debug_mode"
                class="alternera-check"
              />
            </div>
            <div class="ml-3 text-sm">
              <label for="debug-mode" class="font-medium text-gray-700 dark:text-gray-300">
                Enable debug mode
              </label>
              <p class="text-gray-500 dark:text-gray-300">
                Generate detailed compilation logs for troubleshooting pipeline issues
              </p>
            </div>
          </div>
        </div>
      </:body>
      <:actions>
        <button
          type="button"
          phx-click="close_compile_modal"
          class="alternera-btn alternera-btn-secondary"
        >
          Cancel
        </button>
        <button
          type="button"
          phx-click="compile_pipelines"
          class="alternera-btn alternera-btn-primary"
        >
          Compile Pipelines
        </button>
      </:actions>
    </.alternera_modal>
    """
  end

  # The editor's preview selector (`preview=opened|source|last`): anything
  # else is ignored, and the editor falls back to its default.
  defp editor_preview_param(%{"preview" => choice})
       when choice in ["opened", "source", "last"],
       do: choice

  defp editor_preview_param(_params), do: nil

  # The exchange an Edit Pipeline link was clicked from (`exchange=<id>`,
  # `PipelineExecutionComponents.pipeline_edit_path/4`). Only a UUID gets
  # through; the editor checks it is readable in the tab's tenant.
  defp editor_exchange_param(%{"exchange" => raw}) when is_binary(raw) and raw != "" do
    case Ecto.UUID.cast(String.trim(raw)) do
      {:ok, exchange_id} ->
        exchange_id

      :error ->
        Logger.warning("PipelinesLive ignored exchange=#{inspect(raw)}: not an exchange id")
        nil
    end
  end

  defp editor_exchange_param(_params), do: nil

  # Build current URI to preserve query params from other pages
  defp build_pipelines_uri(params) do
    # Filter out params that are used for routing (like "id" for edit action)
    # and keep other params like filters from other pages; `preview`, `step`
    # and `exchange` belong to the open editor, not to the list the editor
    # returns to.
    # Note: Exclude lists and maps as URI.encode_query doesn't support them
    query_params =
      params
      |> Map.drop(["id", "preview", "step", "exchange"])
      |> Enum.filter(fn
        {_key, value} when is_map(value) -> false
        {_key, list} when is_list(list) -> false
        {_key, ""} -> false
        {_key, nil} -> false
        {_key, _value} -> true
      end)
      |> Enum.into(%{})

    if map_size(query_params) > 0 do
      "/pipelines?" <> URI.encode_query(query_params)
    else
      "/pipelines"
    end
  end

  # The editor opens as a `patch` on this same LiveView, so its URL has to carry
  # the current query string. `handle_params` re-reads the view mode, sort,
  # collapsed-filters flag and active tab from params on EVERY pass and falls
  # back to defaults when they are missing, so a bare `/pipelines/:id/edit`
  # resets all of them behind the modal — and rebuilds `current_uri` (the target
  # `close_editor` returns to) as an unfiltered, default-view list.
  # `pipeline_executions` stays behind: the Executions modal and the editor
  # are never open together.
  defp editor_path(current_uri, path) do
    case String.split(to_string(current_uri), "?", parts: 2) do
      [_path, query] when query != "" -> path <> query_without_executions(query)
      _ -> path
    end
  end

  defp query_without_executions(query) do
    if String.contains?(query, "pipeline_executions=") do
      case query |> URI.decode_query() |> Map.delete("pipeline_executions") do
        params when map_size(params) == 0 -> ""
        params -> "?" <> URI.encode_query(params)
      end
    else
      "?" <> query
    end
  end

  defp maybe_put_query_param(path, _key, nil), do: path
  defp maybe_put_query_param(path, key, value), do: put_query_param(path, key, value)

  defp put_query_param(path, key, value) do
    case String.split(path, "?", parts: 2) do
      [base, query] ->
        base <> "?" <> URI.encode_query(Map.put(URI.decode_query(query), key, value))

      [base] ->
        base <> "?" <> URI.encode_query(%{key => value})
    end
  end

  # The editor's place in the browser tab's modal stack (`alternera_modal`
  # `stack_key`): one entry per pipeline; a new one, not saved yet, is the
  # one new pipeline of the tab.
  defp editor_stack_key(%{id: id}) when is_binary(id), do: "pipeline:" <> id
  defp editor_stack_key(_new), do: "pipeline:new"

  # Get the return path from socket assigns, defaulting to current_uri so
  # view-state query params (e.g. pipelines_group_by=) survive editor close.
  defp get_return_path(socket) do
    case Map.get(socket.assigns, :return_to) do
      nil -> Map.get(socket.assigns, :current_uri) || ~p"/pipelines"
      return_to when is_binary(return_to) -> return_to
      _ -> Map.get(socket.assigns, :current_uri) || ~p"/pipelines"
    end
  end

  defp count_active_filters(filters) do
    Enum.count(filters, fn {key, value} ->
      key not in ["row_limit"] and
        value not in [nil, "", "all", []]
    end)
  end

  # The pipeline's access block (`Pipelines.Access`), for the row's pill.
  defp access_restricted?(pipeline), do: AlterneraProxy.Pipelines.Access.restricted?(pipeline)

  defp access_title(pipeline) do
    groups = Map.get(pipeline, :access_groups) || []
    users = length(Map.get(pipeline, :access_proxy_users) || [])
    scopes = Map.get(pipeline, :access_scopes) || []

    parts =
      [
        groups != [] && "groups #{Enum.join(groups, ", ")}",
        users > 0 && "#{users} proxy #{if users == 1, do: "user", else: "users"}"
      ]
      |> Enum.filter(& &1)

    case {parts, scopes} do
      {parts, []} ->
        "Runs only for callers signed in as: #{Enum.join(parts, "; ")}"

      {[], scopes} ->
        "Runs only for signed-in callers carrying the scopes #{Enum.join(scopes, " ")}"

      {parts, scopes} ->
        "Runs only for callers signed in as: #{Enum.join(parts, "; ")}; " <>
          "carrying the scopes #{Enum.join(scopes, " ")}"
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
