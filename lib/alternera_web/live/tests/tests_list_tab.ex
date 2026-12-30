defmodule AlterneraWeb.Tests.TestsListTab do
  @moduledoc """
  LiveComponent for managing tests (mocks, spies, probes).
  Extracted from TestsLive for tab-based architecture.
  """

  use AlterneraWeb, :live_component

  import AlterneraWeb.Components.DiffComponents, only: [colorized_diff: 1]
  require Logger
  require Ash.Query
  import AlterneraWeb.NotificationHelpers
  alias Alternera.Accounts.Tenant
  alias Alternera.Editing.Sessions
  alias Alternera.Editing.SessionWatch
  alias Alternera.Proxy.TrafficQuery
  alias Alternera.Review.Session, as: ReviewSession
  alias Alternera.Review.Sessions, as: ReviewSessions
  alias Alternera.Testing.AssertionHelpers
  alias Alternera.Testing.ProbeExecutor
  alias Alternera.Testing.Review
  alias Alternera.Testing.Review.Assertions, as: ReviewAssertions
  alias Alternera.Testing.Scenario
  alias Alternera.Testing.Test
  alias Alternera.Testing.TestActivity
  alias Alternera.Testing.TestDisplayMasking
  alias Alternera.Testing.TestExecution
  alias Alternera.Testing.TestMatcher
  alias Alternera.Testing.TestsRuntime
  alias Alternera.Testing.TestsStorage
  alias Alternera.Workers.TestStalenessChecker
  alias AlterneraWeb.Components.AlterneraExpandableTree
  alias AlterneraWeb.Components.TestExecutionComponents
  alias AlterneraWeb.Components.TestExecutionDetails
  alias AlterneraWeb.{JsonFormatter, XmlFormatter}
  alias AlterneraWeb.ListChanges
  alias AlterneraWeb.Live.Shared.ExpansionIds
  alias AlterneraWeb.Live.Shared.TestExecutionView
  alias AlterneraWeb.Live.Shared.TreePaths
  alias AlterneraWeb.Live.Shared.ViewerModalParam
  alias AlterneraWeb.PipelinesLive.EditingPresence
  alias AlterneraWeb.ProxyMonitor.Shared.FormatHelpers
  alias AlterneraWeb.Tests.BodyPathSuggestions
  alias AlterneraWeb.Tests.CompilePanel
  alias AlterneraWeb.TestWriteAccess
  alias AlterneraWeb.Workbench

  import AlterneraWeb.Components.AlterneraExpandableTree
  import AlterneraWeb.Components.ListChangeChip, only: [list_change_chip: 1]
  import AlterneraWeb.Components.EnabledSwitch, only: [switch_button: 1]

  import AlterneraWeb.Components.ListView,
    only: [
      view_toggle: 1,
      label_filter_chips: 1,
      active_label_filters: 1,
      tree_leaf_row: 1,
      group_menu_item: 1,
      group_enable_items: 1,
      group_enabled_switch: 1
    ]

  import AlterneraWeb.Components.ListToolbar

  import AlterneraWeb.AlterneraEmptyState, only: [alternera_empty_state: 1]
  import Alternera.Plugin.Editor.SuggestInput, only: [suggest_input: 1]

  import AlterneraWeb.Components.DetailPanel,
    only: [detail_actions: 1, hourly_bars: 1, stat_tile: 1]

  @page_size 20

  # An expanded test's panel: its newest executions, and how often its day's
  # counts are read again while executions arrive.
  @recent_executions 5
  @activity_refresh_ms 15_000

  # Recorded on a candidate that was resolved purely by ignore rules — nothing
  # was written to the mock, so it is dismissed rather than applied, and this
  # distinguishes it from a user rejecting the update outright.
  @ignored_by_rules_reason "Covered by ignore rules"

  # URL param carrying the expanded TEST rows, so row expansion survives modals,
  # navigation away and back, and reloads. Handled by TestsLive's
  # `{:row_expansion_changed, key, set}` clause. Distinct from `tests_expanded`,
  # which carries the tree/label expansion.
  @row_expanded_param "tests_row_expanded"

  @impl true
  def mount(socket) do
    {:ok,
     socket
     # The execution modal's URL parameter, `execution_id` (spec 066).
     |> ViewerModalParam.init()
     |> assign(:initialized, false)
     # The first list has not been read yet (start_initial_load/1).
     |> assign(:list_loading, false)
     |> assign(:can_create_test, false)
     |> assign(:total_count, 0)
     |> assign(:displayed_count, 0)
     |> assign(:page_test_ids, MapSet.new())
     |> assign(:filters, %{"enabled" => "all", "priority" => "all", "name" => ""})
     |> assign(:active_filter_count, 0)
     |> assign(:compile, nil)
     |> assign(:expanded_rows, MapSet.new())
     |> assign(:test_executions, %{})
     # Opened "Dismissed changes" sections, by test id: `{:ok, candidates}`
     # or `:error`. Loaded on open, dropped on close and on row collapse.
     |> assign(:dismissed_changes, %{})
     |> assign(:current_page, 1)
     |> assign(:per_page, @page_size)
     |> assign(:total_pages, 0)
     |> assign(:show_diff_modal, false)
     |> assign(:diff_candidate, nil)
     |> assign(:diff_test, nil)
     |> assign(:diff_tenant, nil)
     |> assign(:diff_view, nil)
     |> assign(:drift_sample, nil)
     |> assign(:diff_accepted?, false)
     |> assign(:review_queue, [])
     |> assign(:review_index, 0)
     |> assign(:review_started_count, 0)
     # Queue entries (candidate ids) settled since the review began, and who
     # settled them as the decisions arrived: a settled item keeps its slot.
     |> assign(:review_settled, MapSet.new())
     |> assign(:review_decisions, %{})
     |> assign(:review_opened_settled?, false)
     # The review item TestsLive was last told about (the assistant's page
     # context): see `tell_assistant_review_item/1`.
     |> assign(:assistant_review_item, nil)
     |> assign(:review_complete, false)
     # The tenant's shared review (`Review.Session`), joined while a review
     # modal is open: see `sync_review_session/1`.
     |> assign(:review_session, nil)
     |> assign(:review_participant_id, nil)
     |> assign(:review_join_tried?, false)
     |> assign(:review_participants, [])
     |> assign(:review_proposals, %{})
     |> assign(:review_taken, MapSet.new())
     |> assign(:review_focus, nil)
     |> assign(:review_solo_with, nil)
     |> assign(:review_outside_decision, nil)
     |> assign(:updates_available_count, 0)
     |> assign(:updates_test_ids, [])
     |> assign(:update_counts, %{})
     |> assign(:failing_count, 0)
     |> assign(:failing_test_ids, [])
     |> assign(:failure_queue, [])
     |> assign(:failure_index, 0)
     |> assign(:failure_review_complete, false)
     |> assign(:failure_resolved_by_test, %{})
     |> assign(:failure_review_changed?, false)
     |> assign(:skipped_headers, MapSet.new())
     |> assign(:session_tenant_body_rules, MapSet.new())
     |> assign(:ignored_header_names, [])
     |> assign(:sort_field, :priority)
     |> assign(:sort_direction, :asc)
     |> assign(:label_filters, %{})
     |> assign(:view_mode, :labels)
     |> assign(:group_by_keys, [])
     |> assign(:group_by_keys_initialized, false)
     |> assign(:available_label_keys, [])
     |> assign(:labels_tree, [])
     # The quick filter in use (a key of `@views`; nil: every test), what was
     # open in the tree before it was picked, the tests of each filter
     # (`assign_views/2`; nil until read) and what the page was last told.
     |> assign(:show_only, nil)
     |> assign(:expanded_before_only, nil)
     |> assign(:test_views, nil)
     |> assign(:views_published, nil)
     |> assign(:leaves_shown, %{})
     |> assign(:labels_view_tests, [])
     |> assign(:labels_expanded, MapSet.new())
     |> assign(:selected_execution, nil)
     # Masked until the tab knows its viewer (`assign_masking_scope/3`).
     |> assign(:masking_scope, nil)
     |> assign(:assertion_ignore_globals, [])
     |> assign(:resolved_assertions, MapSet.new())
     |> assign(:assertion_states, %{})
     |> assign(:running_probes, MapSet.new())
     |> assign(:staleness_checking, MapSet.new())
     |> assign(:node_bulk_running, MapSet.new())
     |> assign(:show_add_to_scenario_modal, false)
     |> assign(:add_to_scenario_test, nil)
     |> assign(:available_scenarios, [])
     |> assign(:scenario_search, "")
     |> assign(:test_drafts, %{})
     |> assign(:list_changes_shown, nil)
     |> ListChanges.init()
     |> stream(:tests, [], reset: true)}
  end

  @impl true
  # The review session's own messages and other people's verdicts,
  # forwarded by TestsLive (`{:review, _, _}`, `{:review_decided, _}`).
  def update(%{review_message: message}, socket),
    do: {:ok, socket |> handle_review_message(message) |> sync_review_session()}

  def update(%{review_decided: event}, socket),
    do: {:ok, socket |> handle_review_decided(event) |> sync_review_session()}

  # Other people's writes (spec 061, `ListChanges`), forwarded by TestsLive: an
  # event joins the pending batch; the gathering timer reloads and applies it;
  # the prune timer ages the marks out.
  def update(%{list_change: message}, socket),
    do: {:ok, ListChanges.enqueue(socket, message)}

  def update(%{list_changes: :apply_list_changes}, socket),
    do: {:ok, apply_list_changes(socket)}

  def update(%{list_changes: :prune_list_changes}, socket),
    do: {:ok, ListChanges.handle_prune(socket, DateTime.utc_now())}

  # The first list, read after the connected mount's first render
  # (start_initial_load/1). A load that ran in between answered it already.
  def update(%{initial_load: true}, socket) do
    if socket.assigns.list_loading,
      do: {:ok, load_tests(socket)},
      else: {:ok, socket}
  end

  # A quick filter picked in the sidebar, forwarded by TestsLive.
  def update(%{show_only: kind}, socket) do
    {:noreply, socket} = do_handle_event("show_only", %{"kind" => kind}, socket)
    {:ok, socket}
  end

  def update(assigns, socket) do
    # Handle row expand/collapse forwarded from parent LiveView
    cond do
      Map.has_key?(assigns, :expanded_row_id) && assigns[:action] == :expand ->
        {:ok, handle_row_expand(socket, assigns.expanded_row_id)}

      Map.has_key?(assigns, :collapsed_row_id) && assigns[:action] == :collapse ->
        {:ok, handle_row_collapse(socket, assigns.collapsed_row_id)}

      assigns[:action] == :refresh ->
        {:ok, maybe_load_labels_view(socket)}

      Map.has_key?(assigns, :reorder_group_keys) ->
        %{"from" => from, "to" => to} = assigns.reorder_group_keys
        keys = socket.assigns.group_by_keys
        from_idx = if is_integer(from), do: from, else: String.to_integer(from)
        to_idx = if is_integer(to), do: to, else: String.to_integer(to)
        item = Enum.at(keys, from_idx)
        keys = List.delete_at(keys, from_idx)
        keys = List.insert_at(keys, to_idx, item)

        socket =
          socket
          |> assign(:group_by_keys, keys)
          |> build_labels_tree()

        notify_group_by_changed(socket)
        {:ok, socket}

      true ->
        # Continue with normal update processing
        do_update(assigns, socket)
    end
  end

  defp do_update(assigns, socket) do
    socket
    |> maybe_handle_staleness_check(assigns)
    |> maybe_handle_candidates_swept(assigns)
    |> maybe_handle_node_staleness_complete(assigns)
    |> maybe_handle_node_bulk_complete(assigns)
    |> maybe_handle_probe_complete(assigns)
    |> maybe_handle_probe_error(assigns)
    |> maybe_handle_test_execution(assigns)
    |> maybe_update_core_assigns(assigns)
    |> maybe_initialize_or_refresh(assigns)
    |> sync_viewer_params(assigns)
    |> then(&{:ok, &1})
  end

  defp maybe_handle_staleness_check(socket, %{staleness_check_complete: data}),
    do: handle_staleness_check_complete(socket, data)

  defp maybe_handle_staleness_check(socket, _), do: socket

  # Candidates the ignore rules already cover were retired in the background.
  # Restreaming the row re-derives `update_available` and the review scopes, so
  # a test with nothing left to decide simply stops advertising an update.
  defp maybe_handle_candidates_swept(socket, %{candidates_swept: %{test_id: test_id}}),
    do: force_restream_test(socket, test_id)

  defp maybe_handle_candidates_swept(socket, _), do: socket

  defp maybe_handle_node_staleness_complete(socket, %{node_staleness_complete: %{path: path}}) do
    assign(
      socket,
      :node_bulk_running,
      MapSet.delete(socket.assigns.node_bulk_running, node_bulk_key(path, :staleness))
    )
  end

  defp maybe_handle_node_staleness_complete(socket, _), do: socket

  defp maybe_handle_node_bulk_complete(socket, %{
         node_bulk_complete: %{path: path, action: action}
       }) do
    socket
    |> assign(
      :node_bulk_running,
      MapSet.delete(socket.assigns.node_bulk_running, node_bulk_key(path, action))
    )
    |> load_tests()
  end

  defp maybe_handle_node_bulk_complete(socket, _), do: socket

  defp maybe_handle_probe_complete(socket, %{probe_complete: data}),
    do: handle_probe_complete(socket, data)

  defp maybe_handle_probe_complete(socket, _), do: socket

  defp maybe_handle_probe_error(socket, %{probe_error: data}),
    do: handle_probe_error(socket, data)

  defp maybe_handle_probe_error(socket, _), do: socket

  defp maybe_handle_test_execution(socket, %{test_execution: data}),
    do: handle_test_execution(socket, data)

  # Coalesced hits from the parent: one refresh per test, however many times it
  # was served in the window.
  defp maybe_handle_test_execution(socket, %{test_execution_batch: %{test_ids: test_ids}}),
    do: Enum.reduce(test_ids, socket, &refresh_executed_test(&2, to_string(&1)))

  defp maybe_handle_test_execution(socket, _), do: socket

  defp maybe_update_core_assigns(socket, %{tenant_id: tenant_id} = assigns) do
    current_user = assigns.current_user

    url_params = assigns[:url_params] || %{}

    # Another tenant's marks, chip and pending batch mean nothing here.
    socket =
      if Map.has_key?(socket.assigns, :tenant_id) and socket.assigns.tenant_id != tenant_id,
        do: ListChanges.reset(socket),
        else: socket

    socket
    |> assign(:id, assigns[:id])
    |> assign(:tenant_id, tenant_id)
    |> assign(:current_user, current_user)
    |> assign(:timezone, assigns[:timezone] || "UTC")
    |> assign(:test_type, assigns[:test_type] || :mock)
    |> assign(:url_params, url_params)
    |> assign(:scenarios_enabled, assigns[:scenarios_enabled] || false)
    |> assign(:mock_staleness, mock_staleness?(tenant_id))
    # Read by the page at mount and on a tenant change (TestWriteAccess). It
    # gates the create controls and the row menu's Run Probe: both need the
    # same role.
    |> assign(:can_create_test, assigns[:can_create_test] == true)
    |> assign(:compile, assigns[:compile] || nil)
    |> assign_is_tenant_admin(assigns[:tenant_admin], current_user, tenant_id)
    |> assign_masking_scope(current_user, tenant_id, assigns[:masking_permitted])
  end

  defp maybe_update_core_assigns(socket, _), do: socket

  # The scope the viewer is shown a test's stored values under
  # (`TestDisplayMasking`): what the tab holds are the records, and what it
  # renders of them passes this scope first. Read when the tab gets its
  # viewer and again when the viewer or the tenant changes, not on every
  # update of the tab.
  #
  # The page passes `masking_permitted`, which it reads at mount and on a
  # tenant change, so the scope is that answer rather than a read of its own.
  defp assign_masking_scope(socket, current_user, tenant_id, masking_permitted) do
    viewer = {current_user && Map.get(current_user, :id), tenant_id}

    cond do
      socket.assigns[:masking_viewer] == viewer ->
        socket

      is_boolean(masking_permitted) ->
        socket
        |> assign(:masking_viewer, viewer)
        |> assign(:masking_scope, if(masking_permitted, do: :unmasked, else: tenant_id))

      true ->
        socket
        |> assign(:masking_viewer, viewer)
        |> assign(:masking_scope, TestDisplayMasking.scope(current_user, tenant_id))
    end
  end

  # The page's answer when it passes one (TestsLive's `:tenant_admin`, kept
  # current across tenant changes); otherwise read once per tab.
  defp assign_is_tenant_admin(socket, tenant_admin, _current_user, _tenant_id)
       when is_boolean(tenant_admin),
       do: assign(socket, :is_tenant_admin, tenant_admin)

  defp assign_is_tenant_admin(socket, _tenant_admin, current_user, tenant_id),
    do: assign_new(socket, :is_tenant_admin, fn -> tenant_admin?(current_user, tenant_id) end)

  defp reload_candidates_for_expanded_rows(socket) do
    expanded = socket.assigns.labels_expanded

    if MapSet.size(expanded) > 0 do
      Enum.reduce(expanded, socket, fn path, acc ->
        case find_test_id_for_path(acc.assigns[:labels_tree] || [], path) do
          nil -> acc
          test_id -> load_tree_test_with_candidates(acc, test_id)
        end
      end)
    else
      socket
    end
  end

  # `execution_id` in the URL (spec 066, `ViewerModalParam`), the name a link
  # from an exchange's details has long used: the execution opens as a
  # Workbench tab, which reads it as the user in the page's tenant and logs
  # one that does not open, and the parameter leaves the URL.
  defp sync_viewer_params(%{assigns: %{initialized: true}} = socket, %{url_params: params}),
    do: ViewerModalParam.sync(socket, "execution_id", params["execution_id"], &open_execution/2)

  defp sync_viewer_params(socket, _assigns), do: socket

  defp open_execution(socket, nil), do: socket

  defp open_execution(socket, execution_id) do
    socket
    |> Workbench.open_or_queue("test-execution:" <> execution_id)
    |> ViewerModalParam.dismissed("execution_id")
  end

  defp find_test_id_for_path(tree, target_path) do
    Enum.find_value(tree, fn
      {:test, test, path} ->
        if path == target_path, do: to_string(test.id)

      {:group, group} ->
        find_test_id_for_path(group.children, target_path)

      _ ->
        nil
    end)
  end

  defp maybe_initialize_or_refresh(socket, assigns) do
    cond do
      not socket.assigns.initialized and Map.has_key?(assigns, :tenant_id) ->
        socket
        |> assign(:initialized, true)
        |> load_filters_from_url(assigns[:url_params] || %{})
        |> start_initial_load()

      Map.has_key?(assigns, :test_type) and socket.assigns[:test_type] != assigns[:test_type] ->
        socket
        |> assign(:test_type, assigns[:test_type])
        |> assign(:current_page, 1)
        |> assign(:label_filters, %{})
        |> load_tests()

      true ->
        socket
    end
  end

  defp handle_staleness_check_complete(socket, %{test_id: test_id, result: result}) do
    candidates_created = Map.get(result, :candidates_created, 0)

    socket =
      assign(
        socket,
        :staleness_checking,
        MapSet.delete(socket.assigns.staleness_checking, test_id)
      )

    socket = force_restream_test(socket, test_id)

    if candidates_created > 0 do
      # In tree view: expand the test node and load update_candidates for display
      socket =
        if socket.assigns.view_mode == :labels do
          # Find and expand the test's tree path
          path = find_test_tree_path(socket.assigns[:labels_tree] || [], test_id)

          labels_expanded =
            if path do
              MapSet.put(socket.assigns.labels_expanded, path)
            else
              socket.assigns.labels_expanded
            end

          socket
          |> assign(:labels_expanded, labels_expanded)
          |> load_tree_test_with_candidates(test_id)
        else
          # In table view: expand the test row
          expanded_rows = MapSet.put(socket.assigns.expanded_rows, test_id)
          notify_row_expansion(expanded_rows)
          assign(socket, :expanded_rows, expanded_rows)
        end

      socket
    else
      socket
    end
  end

  defp find_test_tree_path(tree, test_id) do
    Enum.find_value(tree, fn
      {:test, test, path} ->
        if to_string(test.id) == to_string(test_id), do: path, else: nil

      {:group, group} ->
        find_test_tree_path(group.children, test_id)

      _ ->
        nil
    end)
  end

  # `:unchanged` means the recursive rule had nothing to do here, and the caller
  # falls back to the node's plain click. The case that matters: a CLOSED leaf
  # row with no open siblings. Its scope is the parent, the parent is already
  # open, and one level down from the parent is leaf rows — which a recursive
  # expand deliberately does not open. Without the fallback, Option-clicking a
  # closed row does nothing at all and the gesture looks broken.
  defp recursive_toggle(socket, path) do
    case recursive_scope(socket.assigns[:labels_tree] || [], path) do
      :none ->
        :unchanged

      {scope, children} ->
        expanded = socket.assigns.labels_expanded

        # The collapse branch runs only when something below IS open, so it
        # always changes the set; only the expand branch can come out empty.
        if TreePaths.any_descendant?(expanded, scope) do
          socket
          |> drop_test_execution_cache(collect_subtree_test_ids(children))
          |> apply_expanded(TreePaths.collapse_children(expanded, scope))
        else
          case MapSet.union(expanded, MapSet.new([scope | child_group_paths(children)])) do
            ^expanded -> :unchanged
            next -> apply_expanded(socket, next)
          end
        end
    end
  end

  # Opening a group also opens the "(no …)" levels under it and, at the end
  # of such a chain, the one test there (see `TreePaths.missing_chain/1`):
  # `{paths, test | nil}`, the test still to be loaded like a clicked row.
  defp missing_chain(socket, path) do
    case TreePaths.find_group(socket.assigns[:labels_tree] || [], path) do
      nil ->
        {[], nil}

      group ->
        case TreePaths.missing_chain(group) do
          {paths, {:test, test, leaf_path}} -> {paths ++ [leaf_path], test}
          {paths, _} -> {paths, nil}
        end
    end
  end

  # What an opened test row shows: its executions and, for the diffs, the
  # test reloaded with its update candidates.
  defp load_expanded_test(socket, test_id) do
    socket =
      if Map.has_key?(socket.assigns.test_executions, test_id),
        do: socket,
        else: load_test_executions(socket, test_id)

    load_tree_test_with_candidates(socket, test_id)
  end

  defp apply_expanded(socket, expanded) do
    %{leaves_shown: shown, labels_tree: tree, labels_expanded: before} = socket.assigns
    send(self(), {:tests_list_tab_expanded_changed, expanded})

    assign(socket,
      labels_expanded: expanded,
      leaves_shown: AlterneraExpandableTree.keep_shown(shown, tree, before, expanded)
    )
  end

  # A group acts on its own subtree. A LEAF has nothing below it, so it acts on
  # its parent's — Option-clicking one of the rows you want closed closes it and
  # its siblings, without scrolling back up to the group header. Same set of
  # rows either way; the leaf is just the closer target.
  #
  # `:none` is an ungrouped row (no parent to act on): with no grouping there
  # are no levels, and the Collapse all button covers clearing the view.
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
  # leaf or no longer exists (the tree is rebuilt on every regroup, so a path
  # held in the expansion set can outlive the node it named).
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

  defp collect_subtree_test_ids(nodes) do
    Enum.flat_map(nodes, fn
      {:group, group} -> collect_subtree_test_ids(group.children)
      {:test, test, _path} -> [to_string(test.id)]
      _ -> []
    end)
  end

  # Frees the executions cached for rows a collapse just hid, matching what the
  # single-row collapse paths do. `test_executions` is shared with the TABLE
  # view's row expansion, so anything still expanded there keeps its entry —
  # otherwise collapsing the tree would blank rows in the other view mode.
  defp drop_test_execution_cache(socket, test_ids) do
    droppable = Enum.reject(test_ids, &MapSet.member?(socket.assigns.expanded_rows, &1))
    assign(socket, :test_executions, Map.drop(socket.assigns.test_executions, droppable))
  end

  defp handle_probe_complete(socket, %{test_id: test_id, execution: _execution}) do
    # Parent LiveView handles the notification
    running_probes = MapSet.delete(socket.assigns.running_probes, test_id)

    socket
    |> assign(:running_probes, running_probes)
    |> load_test_executions(test_id)
    |> force_restream_test(test_id)
  end

  defp handle_probe_error(socket, %{test_id: test_id, error: _error}) do
    # Parent LiveView handles the notification
    running_probes = MapSet.delete(socket.assigns.running_probes, test_id)
    assign(socket, :running_probes, running_probes)
  end

  defp handle_test_execution(socket, %{test_id: test_id, execution_result: _execution_result}),
    do: refresh_executed_test(socket, to_string(test_id))

  # Pulls the row's fresh match count and last result, plus the recent
  # executions behind it when that row is expanded.
  defp refresh_executed_test(socket, test_id_string) do
    # Reload executions if the test's executions are currently loaded (visible in any view mode)
    socket =
      if Map.has_key?(socket.assigns.test_executions, test_id_string) do
        load_test_executions(socket, test_id_string)
      else
        socket
      end

    # In labels/tree mode the table stream isn't visible, but the tree row still
    # renders the counts, so `force_restream_test` refreshes it there too.
    force_restream_test(socket, test_id_string)
  end

  # Handle row expand forwarded from parent LiveView via send_update
  defp handle_row_expand(socket, test_id) do
    Logger.debug("[TestsListTab] handle_row_expand for test_id=#{test_id}")

    expanded_rows = MapSet.put(socket.assigns.expanded_rows, test_id)
    test_executions = socket.assigns.test_executions

    notify_row_expansion(expanded_rows)
    socket = assign(socket, :expanded_rows, expanded_rows)

    # Load executions if not already loaded
    if Map.has_key?(test_executions, test_id) do
      socket
    else
      socket
      |> load_test_executions(test_id)
      |> force_restream_test(test_id)
    end
  end

  # Handle row collapse forwarded from parent LiveView via send_update
  defp handle_row_collapse(socket, test_id) do
    Logger.debug("[TestsListTab] handle_row_collapse for test_id=#{test_id}")

    expanded_rows = MapSet.delete(socket.assigns.expanded_rows, test_id)
    # Clean up test_executions to free memory when row is collapsed
    test_executions = Map.delete(socket.assigns.test_executions, test_id)
    notify_row_expansion(expanded_rows)

    socket
    |> assign(:expanded_rows, expanded_rows)
    |> assign(:test_executions, test_executions)
    |> force_restream_test(test_id)
  end

  defp load_filters_from_url(socket, params) do
    filters = %{
      "name" => params["tests_name"] || "",
      "enabled" => params["tests_enabled"] || "all",
      "priority" => params["tests_priority"] || "all",
      "type" => params["tests_type"] || "all"
    }

    # If the URL explicitly sets tests_group_by (including the "none" sentinel),
    # mark as initialized so maybe_set_default_group_keys won't overwrite the choice.
    group_by_initialized? = is_binary(params["tests_group_by"])

    socket
    |> assign(:filters, filters)
    |> assign(:active_filter_count, count_active_filters(filters))
    |> assign(:view_mode, if(params["tests_view"] == "table", do: :table, else: :labels))
    |> assign(:show_only, parse_view(params["tests_show"]))
    |> assign(:group_by_keys, parse_comma_list(params["tests_group_by"]))
    |> assign(:group_by_keys_initialized, group_by_initialized?)
    |> assign(:labels_expanded, parse_comma_set(params["tests_expanded"]))
    # Read once at init, so the short ids the URL carries are still short here;
    # sync_expanded_rows resolves them against the first page it loads.
    |> assign(:expanded_rows, ExpansionIds.parse(params[@row_expanded_param]))
    |> assign(:sort_field, parse_sort_field(params["tests_sort"]))
    |> assign(:sort_direction, parse_sort_direction(params["tests_sort_dir"]))
    |> assign(:label_filters, decode_label_filters(params["tests_labels"]))
    |> assign(:current_page, parse_page(params["tests_page"]))
  end

  # Sort, label filters and page live in the URL like the panel's filters, so
  # a reload, a shared link or any later patch keeps them. They go through
  # their own message because `{:tests_list_tab_filters_changed, _}` carries
  # the panel's form and nothing else. Defaults are left out, and a change
  # that sends the table back to page 1 drops the page with it.
  defp notify_sort_changed(socket) do
    {field, direction} =
      case {socket.assigns.sort_field, socket.assigns.sort_direction} do
        {:priority, :asc} -> {nil, nil}
        {field, direction} -> {Atom.to_string(field), Atom.to_string(direction)}
      end

    notify_params_changed(socket, %{
      "tests_sort" => field,
      "tests_sort_dir" => direction,
      "tests_page" => nil
    })
  end

  defp notify_label_filters_changed(socket) do
    notify_params_changed(socket, %{
      "tests_labels" => encode_label_filters(socket.assigns.label_filters),
      "tests_page" => nil
    })
  end

  # Reads the page back from the assigns, after `load_tests/1` has clamped it.
  defp notify_page_changed(socket) do
    page = if socket.assigns.current_page > 1, do: to_string(socket.assigns.current_page)
    notify_params_changed(socket, %{"tests_page" => page})
  end

  defp notify_params_changed(socket, params) do
    send(self(), {:tests_list_tab_params_changed, params})
    socket
  end

  defp parse_page(value) when is_binary(value) do
    case Integer.parse(value) do
      {page, ""} when page > 1 -> page
      _ -> 1
    end
  end

  defp parse_page(_value), do: 1

  # Label keys and values are free text, so the map travels as one query
  # string inside the `tests_labels` param rather than as nested params, which
  # every URL builder on this page drops.
  defp encode_label_filters(label_filters) when map_size(label_filters) == 0, do: nil
  defp encode_label_filters(label_filters), do: URI.encode_query(label_filters)

  # `URI.decode_query/1` is lenient and never raises, so a hand-edited value
  # becomes a label filter that matches nothing, shown as a chip that can be
  # removed like any other.
  defp decode_label_filters(encoded) when is_binary(encoded) and encoded != "" do
    URI.decode_query(encoded)
  end

  defp decode_label_filters(_encoded), do: %{}

  # Sentinel used in `?tests_group_by=none` to mean "user explicitly chose no grouping".
  # Distinguishes from the param being absent (→ default grouping applies).
  @no_group_sentinel "none"

  defp parse_comma_list(nil), do: []
  defp parse_comma_list(""), do: []
  defp parse_comma_list(@no_group_sentinel), do: []
  defp parse_comma_list(str), do: String.split(str, ",", trim: true)

  defp parse_comma_set(nil), do: MapSet.new()
  defp parse_comma_set(""), do: MapSet.new()
  defp parse_comma_set(str), do: str |> String.split(",", trim: true) |> MapSet.new()

  # Tenant scope writes the SAME rule shape to the tenant's
  # `ignored_diff_patterns`, exactly as the headers section's
  # "Ignore for all tests" does — the diff engine reads both.
  defp add_body_ignore_rule("tenant", socket, test_id, path) do
    alias Alternera.Testing.IgnoreRuleMatcher

    current_user = socket.assigns.current_user
    tenant_id = socket.assigns.tenant_id

    if tenant_admin?(current_user, tenant_id) do
      # Route to the right bucket based on the test's response content type so
      # the same input box can be used for JSON paths, XML element paths,
      # `line:N`, or text regex patterns.
      test = Ash.get!(Test, test_id, actor: current_user, tenant: tenant_id)
      rule = Review.build_body_rule(test.response_content_type, path)

      case Review.validate_body_rule(rule) do
        :ok -> add_tenant_body_ignore_rule(socket, rule, path)
        {:error, message} -> body_rule_invalid(socket, message)
      end
    else
      send(
        self(),
        {:tests_list_tab_notify, :error, "Only tenant admins can add tenant-level ignore rules"}
      )

      {:noreply, socket}
    end
  end

  defp add_body_ignore_rule(_scope, socket, test_id, path) do
    case Review.ignore_body_path(test_id, path, rule_review_opts(socket, test_id)) do
      {:ok, updated_test} ->
        socket = after_rule_change(socket, updated_test)

        send(
          self(),
          {:tests_list_tab_notify, :success,
           "Path '#{path}' will be ignored in future diff checks"}
        )

        {:noreply, socket}

      {:error, {:invalid_rule, message}} ->
        body_rule_invalid(socket, message)

      {:error, error} ->
        Logger.error("Failed to add body ignore path: #{inspect(error)}")
        send(self(), {:tests_list_tab_notify, :error, "Failed to add ignore path"})
        {:noreply, socket}
    end
  end

  defp body_rule_invalid(socket, message) do
    send(self(), {:tests_list_tab_notify, :error, message})
    {:noreply, socket}
  end

  defp add_tenant_body_ignore_rule(socket, rule, path) do
    alias Alternera.Testing.IgnoreRuleMatcher

    current_user = socket.assigns.current_user
    tenant_id = socket.assigns.tenant_id

    if tenant_admin?(current_user, tenant_id) do
      tenant = Ash.get!(Tenant, tenant_id, actor: current_user)
      updated_rules = IgnoreRuleMatcher.add_ignore_rule(tenant, "body", rule)

      case Tenant.update(tenant, %{ignored_diff_patterns: updated_rules}, actor: current_user) do
        {:ok, updated_tenant} ->
          send(
            self(),
            {:tests_list_tab_notify, :success,
             "Path '#{path}' will be ignored for all tests in this tenant"}
          )

          # Remembered for the rest of this review window so a tenant-wide
          # path added by mistake can be taken back here; older ones stay
          # read-only (they are the tenant settings' to change).
          session_rules =
            MapSet.put(socket.assigns.session_tenant_body_rules, body_rule_identifier(rule))

          {:noreply,
           socket
           |> assign(:session_tenant_body_rules, session_rules)
           |> after_tenant_rule_change(updated_tenant)}

        {:error, error} ->
          Logger.error("Failed to add tenant-level body ignore path: #{inspect(error)}")

          send(
            self(),
            {:tests_list_tab_notify, :error, "Failed to add tenant-level ignore rule"}
          )

          {:noreply, socket}
      end
    else
      send(
        self(),
        {:tests_list_tab_notify, :error, "Only tenant admins can add tenant-level ignore rules"}
      )

      {:noreply, socket}
    end
  end

  # Event handlers

  # Every event runs through here so the shared review (spec 060) follows
  # whatever the event did to the modals in one place: joining the tenant's
  # review session when a review opened, telling it which item is on screen,
  # leaving it once both reviews are closed (`sync_review_session/1`).
  @impl true
  def handle_event(event, params, socket) do
    {:noreply, socket} = do_handle_event(event, params, socket)
    {:noreply, sync_review_session(socket)}
  end

  # Live list (spec 061): the pointer left a change dot (the hook removed it).
  defp do_handle_event("list_change_seen", %{"id" => id}, socket),
    do: {:noreply, ListChanges.seen(socket, id)}

  defp do_handle_event("dismiss_off_page_changes", _params, socket),
    do: {:noreply, ListChanges.reset_off_page(socket)}

  defp do_handle_event("update_filters", %{"filters" => filters}, socket) do
    active_filter_count = count_active_filters(filters)

    socket =
      socket
      |> assign(:filters, filters)
      |> assign(:active_filter_count, active_filter_count)
      |> assign(:current_page, 1)
      |> load_tests()

    # Notify parent to update URL
    send(self(), {:tests_list_tab_filters_changed, filters})

    {:noreply, socket}
  end

  defp do_handle_event("refresh_list", _params, socket) do
    {:noreply, maybe_load_labels_view(socket)}
  end

  defp do_handle_event("clear_filters", _params, socket) do
    initial_filters = %{
      "name" => "",
      "enabled" => "all",
      "priority" => "all",
      "type" => "all"
    }

    socket =
      socket
      |> assign(:filters, initial_filters)
      |> assign(:active_filter_count, 0)
      |> assign(:current_page, 1)
      |> load_tests()

    send(self(), {:tests_list_tab_filters_changed, initial_filters})

    {:noreply, socket}
  end

  # The next leaves of a long level (`AlterneraExpandableTree.entries/6`).
  defp do_handle_event("show_more_leaves", %{"path" => path}, socket),
    do: {:noreply, show_more_leaves(socket, path)}

  # The list narrowed to one kind of test (`assign_views/2`), from the
  # sidebar's quick filters, the strip over the list or a group's count. The
  # table's page is read again; the tree is narrowed as it stands, with every
  # group on the way to what is left open: all of them, or those under `path`
  # from a group's count. Back to all, the groups are as they were.
  defp do_handle_event(
         "show_only",
         %{"kind" => kind},
         %{assigns: %{view_mode: :table}} = socket
       ) do
    {:noreply,
     socket
     |> assign(show_only: parse_view(kind), expanded_before_only: nil, current_page: 1)
     |> ListChanges.reset_off_page()
     |> load_tests()
     |> notify_page_changed()}
  end

  defp do_handle_event("show_only", %{"kind" => kind} = params, socket) do
    socket = socket |> assign(:show_only, parse_view(kind)) |> build_labels_tree()

    if socket.assigns.show_only,
      do: {:noreply, open_narrowed(socket, params["path"])},
      else: {:noreply, widened(socket)}
  end

  defp do_handle_event("sort", %{"field" => field, "direction" => direction}, socket) do
    sort_field = parse_sort_field(field)
    sort_direction = parse_sort_direction(direction)

    socket =
      socket
      |> assign(:sort_field, sort_field)
      |> assign(:sort_direction, sort_direction)
      |> assign(:current_page, 1)
      |> load_tests()
      |> notify_sort_changed()

    {:noreply, socket}
  end

  defp do_handle_event("prev_page", _, socket) do
    page = max(1, socket.assigns.current_page - 1)

    socket =
      socket
      |> assign(:current_page, page)
      |> load_tests()
      |> notify_page_changed()

    {:noreply, socket}
  end

  defp do_handle_event("next_page", _, socket) do
    page = min(socket.assigns.total_pages, socket.assigns.current_page + 1)

    socket =
      socket
      |> assign(:current_page, page)
      |> load_tests()
      |> notify_page_changed()

    {:noreply, socket}
  end

  defp do_handle_event("goto_page", %{"page" => page_str}, socket) do
    page =
      case Integer.parse(page_str) do
        {num, ""} -> num
        _ -> socket.assigns.current_page
      end

    page = max(1, min(socket.assigns.total_pages, page))

    socket =
      socket
      |> assign(:current_page, page)
      |> load_tests()
      |> notify_page_changed()

    {:noreply, socket}
  end

  # The value travels as `label`, not `value`: on a phx-click LiveView sends
  # the clicked button's own (empty) value under that key, which replaced the
  # label's value and filtered on "key=".
  defp do_handle_event("filter_by_label", %{"key" => key, "label" => value}, socket) do
    label_filters = Map.put(socket.assigns.label_filters, key, value)

    socket =
      socket
      |> assign(:label_filters, label_filters)
      |> assign(:current_page, 1)
      |> load_tests()
      |> notify_label_filters_changed()

    {:noreply, socket}
  end

  defp do_handle_event("remove_label_filter", %{"key" => key}, socket) do
    label_filters = Map.delete(socket.assigns.label_filters, key)

    socket =
      socket
      |> assign(:label_filters, label_filters)
      |> assign(:current_page, 1)
      |> load_tests()
      |> notify_label_filters_changed()

    {:noreply, socket}
  end

  defp do_handle_event("clear_label_filters", _, socket) do
    socket =
      socket
      |> assign(:label_filters, %{})
      |> assign(:current_page, 1)
      |> load_tests()
      |> notify_label_filters_changed()

    {:noreply, socket}
  end

  defp do_handle_event("switch_view", %{"mode" => mode}, socket) do
    view_mode = if mode == "labels", do: :labels, else: :table

    socket =
      socket
      |> assign(:view_mode, view_mode)
      |> maybe_load_labels_view()
      |> open_picked_in_table()

    send(self(), {:tests_list_tab_view_mode_changed, view_mode})
    notify_group_by_changed(socket)

    {:noreply, socket}
  end

  defp do_handle_event("add_group_key", %{"key" => key}, socket) do
    group_by_keys = socket.assigns.group_by_keys

    socket =
      if key in group_by_keys do
        socket
      else
        regroup(socket, group_by_keys ++ [key])
      end

    notify_group_by_changed(socket)
    {:noreply, socket}
  end

  defp do_handle_event("remove_group_key", %{"key" => key}, socket) do
    group_by_keys = List.delete(socket.assigns.group_by_keys, key)

    socket =
      regroup(socket, group_by_keys)

    notify_group_by_changed(socket)
    {:noreply, socket}
  end

  defp do_handle_event("reorder_group_keys", %{"from" => from, "to" => to}, socket) do
    keys = socket.assigns.group_by_keys
    from_idx = if is_integer(from), do: from, else: String.to_integer(from)
    to_idx = if is_integer(to), do: to, else: String.to_integer(to)
    item = Enum.at(keys, from_idx)
    keys = List.delete_at(keys, from_idx)
    keys = List.insert_at(keys, to_idx, item)

    socket =
      regroup(socket, keys)

    notify_group_by_changed(socket)
    {:noreply, socket}
  end

  defp do_handle_event("add_group_key_select", %{"key" => ""}, socket) do
    {:noreply, socket}
  end

  defp do_handle_event("add_group_key_select", %{"key" => key}, socket) do
    if key in socket.assigns.group_by_keys do
      {:noreply, socket}
    else
      socket =
        regroup(socket, socket.assigns.group_by_keys ++ [key])

      notify_group_by_changed(socket)
      {:noreply, socket}
    end
  end

  # Alt/Option-click: acts on everything BELOW the clicked node.
  #
  # Collapsing leaves the node itself open — the branch is tidied in place
  # rather than folded away, so you keep looking at the level you were working
  # on with the rows under it closed.
  #
  # Which direction it goes is decided by the DESCENDANTS, not by the node: a
  # children-only collapse leaves the node expanded, so "am I open?" would
  # answer yes forever and the gesture would only ever collapse.
  #
  # Expanding opens the groups below the node but leaves the test rows
  # themselves closed — each expanded row loads its executions and update
  # candidates, so a recursive expand that included leaves would fire one query
  # per test in the subtree.
  defp do_handle_event(
         "toggle_labels_node",
         %{"path" => path, "recursive" => "1"} = params,
         socket
       ) do
    case recursive_toggle(socket, path) do
      :unchanged -> do_handle_event("toggle_labels_node", Map.delete(params, "recursive"), socket)
      socket -> {:noreply, socket}
    end
  end

  defp do_handle_event(
         "toggle_tree_expand",
         %{"path" => path, "recursive" => "1"} = params,
         socket
       ) do
    case recursive_toggle(socket, path) do
      :unchanged -> do_handle_event("toggle_tree_expand", Map.delete(params, "recursive"), socket)
      socket -> {:noreply, socket}
    end
  end

  # Toolbar button. The keyboard-reachable counterpart to Alt-click, and the
  # only way to clear the whole tree at once — which also drops `tests_expanded`
  # from the URL entirely, since TestsLive deletes the key on an empty set.
  defp do_handle_event("collapse_all_labels_nodes", _params, socket) do
    tree = socket.assigns[:labels_tree] || []

    {:noreply,
     socket
     |> drop_test_execution_cache(collect_subtree_test_ids(tree))
     |> apply_expanded(MapSet.new())}
  end

  defp do_handle_event("toggle_labels_node", %{"path" => path}, socket) do
    labels_expanded = socket.assigns.labels_expanded

    {labels_expanded, leaf_test} =
      if MapSet.member?(labels_expanded, path) do
        {MapSet.delete(labels_expanded, path), nil}
      else
        {paths, leaf_test} = missing_chain(socket, path)
        {MapSet.union(labels_expanded, MapSet.new([path | paths])), leaf_test}
      end

    socket = apply_expanded(socket, labels_expanded)

    socket =
      case leaf_test do
        nil -> socket
        test -> load_expanded_test(socket, to_string(test.id))
      end

    {:noreply, socket}
  end

  defp do_handle_event("noop", _, socket), do: {:noreply, socket}

  defp do_handle_event("toggle_tree_expand", %{"path" => path, "test-id" => test_id}, socket) do
    labels_expanded = socket.assigns.labels_expanded
    is_expanding = not MapSet.member?(labels_expanded, path)

    labels_expanded =
      if is_expanding,
        do: MapSet.put(labels_expanded, path),
        else: MapSet.delete(labels_expanded, path)

    socket = apply_expanded(socket, labels_expanded)

    socket =
      if is_expanding do
        load_expanded_test(socket, test_id)
      else
        assign(socket, :test_executions, Map.delete(socket.assigns.test_executions, test_id))
      end

    {:noreply, socket}
  end

  # A manual run sends the saved request with the bearer token of a matching
  # auth profile, so it needs the role that creates tests. The role is read
  # again here rather than taken from `@can_create_test`: it can change while
  # the page is open, and the menu leaving Run Probe out for everyone else
  # stops nobody from pushing the event.
  defp do_handle_event("run_probe", %{"test-id" => test_id}, socket) do
    running_tests = socket.assigns.running_probes
    current_user = socket.assigns.current_user
    tenant_id = socket.assigns.tenant_id
    access = TestWriteAccess.check(current_user, tenant_id)

    cond do
      # The Run button is hidden with probes off; refuse a crafted event too.
      not Alternera.Features.probes_enabled?() ->
        Logger.warning("[TestsListTab] Refused run_probe #{test_id}: probes feature is disabled")
        send(self(), {:tests_list_tab_notify, :error, "Probes are not enabled"})
        {:noreply, socket}

      not TestWriteAccess.granted?(access) ->
        TestWriteAccess.log_refusal("TestsListTab run_probe", current_user, tenant_id, access)
        message = TestWriteAccess.refusal_message(access, "run probes")
        send(self(), {:tests_list_tab_notify, :error, message})
        {:noreply, socket}

      MapSet.member?(running_tests, test_id) ->
        send(self(), {:tests_list_tab_notify, :warning, "Test is already running..."})
        {:noreply, socket}

      true ->
        liveview_pid = self()
        component_id = socket.assigns.id

        socket =
          socket
          |> assign(:running_probes, MapSet.put(running_tests, test_id))

        send(self(), {:tests_list_tab_notify, :info, "Running probe..."})

        Task.start(fn ->
          run_probe_task(test_id, tenant_id, current_user, liveview_pid, component_id)
        end)

        {:noreply, socket}
    end
  end

  defp do_handle_event("toggle_enabled", %{"test-id" => test_id}, socket) do
    current_user = socket.assigns.current_user
    tenant_id = socket.assigns.tenant_id

    try do
      fresh_test = Ash.get!(Test, test_id, actor: current_user, tenant: tenant_id)
      new_enabled = !fresh_test.enabled

      result =
        fresh_test
        |> Ash.Changeset.for_update(:update, %{enabled: new_enabled},
          actor: current_user,
          context: change_origin()
        )
        |> Ash.update(tenant: tenant_id)

      case result do
        {:ok, updated_test} ->
          # Compiled modules read the enabled state from ETS, not the DB —
          # without this the toggle only affects interpreted matching.
          TestsRuntime.set_test_enabled(tenant_id, test_id, updated_test.enabled)

          socket =
            socket
            |> force_restream_test(test_id)

          send(
            self(),
            {:tests_list_tab_notify, :success,
             "Test #{if(updated_test.enabled, do: "enabled", else: "disabled")}"}
          )

          # A static compiled version ignores runtime toggles entirely.
          case TestsStorage.active_version_static(tenant_id, updated_test.type) do
            {:static, version} ->
              send(
                self(),
                {:tests_list_tab_notify, :warning,
                 AlterneraWeb.TestsLive.static_version_toggle_warning(
                   updated_test.type,
                   version
                 )}
              )

            :runtime_toggled ->
              :ok
          end

          {:noreply, socket}

        {:error, changeset} ->
          Logger.error("Failed to toggle test: #{inspect(changeset)}")
          send(self(), {:tests_list_tab_notify, :error, "Failed to toggle test"})
          {:noreply, socket}
      end
    rescue
      Ash.Error.Query.NotFound ->
        Logger.error("Test not found with ID: #{test_id}")
        send(self(), {:tests_list_tab_notify, :error, "Test not found"})
        {:noreply, socket}

      e ->
        Logger.error("Exception in toggle_enabled: #{inspect(e)}")

        send(
          self(),
          {:tests_list_tab_notify, :error, "An error occurred while toggling the test"}
        )

        {:noreply, socket}
    end
  end

  defp do_handle_event("delete_test", %{"test-id" => test_id}, socket) do
    current_user = socket.assigns.current_user
    tenant_id = socket.assigns.tenant_id

    try do
      test = Ash.get!(Test, test_id, actor: current_user, tenant: tenant_id)

      case Ash.destroy(test, actor: current_user, tenant: tenant_id, context: change_origin()) do
        :ok ->
          socket = load_tests(socket)
          send(self(), {:tests_list_tab_notify, :success, "Test deleted"})
          {:noreply, socket}

        {:error, error} ->
          Logger.error("Failed to delete test: #{inspect(error)}")
          send(self(), {:tests_list_tab_notify, :error, "Failed to delete test"})
          {:noreply, socket}
      end
    rescue
      Ash.Error.Query.NotFound ->
        Logger.error("Test not found with ID: #{test_id}")
        send(self(), {:tests_list_tab_notify, :error, "Test not found"})
        {:noreply, socket}

      e ->
        Logger.error("Exception in delete_test: #{inspect(e)}")

        send(
          self(),
          {:tests_list_tab_notify, :error, "An error occurred while deleting the test"}
        )

        {:noreply, socket}
    end
  end

  # Drops a test's unsaved edits (the list's Draft badge), for everyone in
  # its draft. The role that may create tests may discard them.
  defp do_handle_event("discard_draft", %{"id" => id}, socket) do
    if socket.assigns.can_create_test do
      key = Sessions.key(socket.assigns.tenant_id, :test, id)

      case Sessions.discard(key, socket.assigns.current_user) do
        :ok ->
          send(self(), {:tests_list_tab_notify, :success, "Draft discarded"})
          {:noreply, load_tests(socket)}

        {:error, error} ->
          Logger.error("Failed to discard the draft of test #{id}: #{inspect(error)}")
          send(self(), {:tests_list_tab_notify, :error, "The draft could not be discarded"})
          {:noreply, socket}
      end
    else
      Logger.warning(
        "TestsListTab: discard_draft of test #{id} refused, the role may not write tests"
      )

      {:noreply, socket}
    end
  end

  defp do_handle_event("toggle_expand", %{"id" => test_id}, socket) do
    expanded_rows = socket.assigns.expanded_rows
    test_executions = socket.assigns.test_executions

    is_expanding = not MapSet.member?(expanded_rows, test_id)

    updated_expanded =
      if is_expanding do
        MapSet.put(expanded_rows, test_id)
      else
        MapSet.delete(expanded_rows, test_id)
      end

    notify_row_expansion(updated_expanded)
    socket = assign(socket, :expanded_rows, updated_expanded)

    socket =
      if is_expanding do
        # Load executions and update_candidates when expanding
        socket =
          if Map.has_key?(test_executions, test_id) do
            socket
          else
            load_test_executions(socket, test_id)
          end

        # Force restream to load update_candidates for the pending updates section
        force_restream_test(socket, test_id)
      else
        # Clean up test_executions to free memory when collapsing
        socket
        |> assign(:test_executions, Map.delete(test_executions, test_id))
        |> assign(:dismissed_changes, Map.delete(socket.assigns.dismissed_changes, test_id))
        |> force_restream_test(test_id)
      end

    {:noreply, socket}
  end

  defp do_handle_event("client_expanded_row", %{"id" => test_id}, socket) do
    expanded_rows = MapSet.put(socket.assigns.expanded_rows, test_id)
    test_executions = socket.assigns.test_executions

    notify_row_expansion(expanded_rows)
    socket = assign(socket, :expanded_rows, expanded_rows)

    socket =
      if Map.has_key?(test_executions, test_id) do
        socket
      else
        socket = load_test_executions(socket, test_id)
        force_restream_test(socket, test_id)
      end

    {:noreply, socket}
  end

  defp do_handle_event("client_collapsed_row", %{"id" => test_id}, socket) do
    expanded_rows = MapSet.delete(socket.assigns.expanded_rows, test_id)
    # Clean up test_executions to free memory when row is collapsed
    test_executions = Map.delete(socket.assigns.test_executions, test_id)
    notify_row_expansion(expanded_rows)

    socket =
      socket
      |> assign(:expanded_rows, expanded_rows)
      |> assign(:test_executions, test_executions)
      |> assign(:dismissed_changes, Map.delete(socket.assigns.dismissed_changes, test_id))
      |> force_restream_test(test_id)

    {:noreply, socket}
  end

  defp do_handle_event("client_collapsed_rule", %{"id" => test_id}, socket) do
    expanded_rows = MapSet.delete(socket.assigns.expanded_rows, test_id)
    # Clean up test_executions to free memory when row is collapsed
    test_executions = Map.delete(socket.assigns.test_executions, test_id)
    notify_row_expansion(expanded_rows)

    socket =
      socket
      |> assign(:expanded_rows, expanded_rows)
      |> assign(:test_executions, test_executions)
      |> assign(:dismissed_changes, Map.delete(socket.assigns.dismissed_changes, test_id))
      |> force_restream_test(test_id)

    {:noreply, socket}
  end

  defp do_handle_event("toggle_dismissed_changes", %{"test-id" => test_id}, socket) do
    socket =
      if Map.has_key?(socket.assigns.dismissed_changes, test_id) do
        assign(socket, :dismissed_changes, Map.delete(socket.assigns.dismissed_changes, test_id))
      else
        load_dismissed_changes(socket, test_id)
      end

    {:noreply, force_restream_test(socket, test_id)}
  end

  # Takes a dismissal back (`Review.restore_candidate/2`): the candidate is
  # pending again, so the row is restreamed to show it among the updates and
  # the opened list is re-read without it. The decision is broadcast too and
  # arrives through `handle_review_decided/2`.
  defp do_handle_event(
         "restore_dismissed",
         %{"candidate-id" => candidate_id, "test-id" => test_id},
         socket
       ) do
    if staleness_blocked?("restore_dismissed (candidate_id=#{candidate_id})") do
      send(self(), {:tests_list_tab_notify, :error, "Test staleness updates are not available"})
      {:noreply, socket}
    else
      case Review.restore_candidate(candidate_id, review_opts(socket)) do
        {:ok, _restored} ->
          send(self(), {:tests_list_tab_notify, :success, "Dismissed change restored"})
          {:noreply, refresh_after_restore(socket, test_id)}

        {:error, :not_dismissed} ->
          Logger.warning(
            "[TestsListTab] Restore of candidate #{candidate_id} refused: not dismissed"
          )

          send(self(), {:tests_list_tab_notify, :info, "That change was already restored"})
          {:noreply, refresh_after_restore(socket, test_id)}

        {:error, error} ->
          Logger.error(
            "[TestsListTab] Failed to restore dismissed candidate #{candidate_id}: " <>
              inspect(error)
          )

          send(self(), {:tests_list_tab_notify, :error, "Failed to restore the dismissed change"})
          {:noreply, socket}
      end
    end
  end

  defp do_handle_event("show_latest_execution", %{"test-id" => test_id}, socket) do
    tenant_id = socket.assigns.tenant_id
    current_user = socket.assigns.current_user

    case Alternera.Testing.TestExecution
         |> TrafficQuery.all_history("latest execution for one test, however old")
         |> Ash.Query.filter(test_id: test_id)
         |> Ash.Query.sort(inserted_at: :desc)
         |> Ash.Query.limit(1)
         |> Ash.Query.load([:test_name, :test_type, :test])
         |> Ash.read_one(actor: current_user, tenant: tenant_id) do
      {:ok, execution} when not is_nil(execution) ->
        {:noreply, show_execution(socket, AssertionHelpers.enrich_assertion_results(execution))}

      {:ok, nil} ->
        send(self(), {:tests_list_tab_notify, :error, "No executions found"})
        {:noreply, socket}

      {:error, error} ->
        Logger.error(
          "[TestsListTab] Failed to load latest execution for test #{test_id}: #{inspect(error)}"
        )

        send(self(), {:tests_list_tab_notify, :error, "No executions found"})
        {:noreply, socket}
    end
  end

  # The execution opens as a Workbench tab, which reads it and logs one that
  # does not open.
  defp do_handle_event("show_execution_details", %{"execution-id" => execution_id}, socket) do
    {:noreply, Workbench.open_or_queue(socket, "test-execution:" <> execution_id)}
  end

  # Body-display controls (Prettify / Raw / nested JSON) for the execution
  # details modal, targeted here by the shared `body_display` markup. Without
  # these clauses the buttons raise: the component always targets its caller.
  # The content is the execution's stored response snapshot, already in
  # assigns, so nothing is reloaded.
  defp do_handle_event(event, params, socket)
       when event in [
              "prettify_body",
              "show_raw_body",
              "expand_nested_json",
              "collapse_nested_json"
            ] do
    %{selected_execution: execution, tenant_id: tenant_id} = socket.assigns

    case TestExecutionView.body_event(event, params, execution, tenant_id, "TestsListTab") do
      {:ok, payload} -> {:noreply, push_event(socket, "update_body_display", payload)}
      :none -> {:noreply, socket}
      {:error, message} -> {:noreply, notify_error(socket, message)}
    end
  end

  defp do_handle_event("close_execution_details", _params, socket) do
    # Leaving a failure queue refreshes the list: tests edited from inside the
    # modal stop being failures the moment they are saved, and their badges
    # have to go with them.
    # Only a review that actually changed something needs the list rebuilt.
    # Closing the modal on the first failure without touching an assertion
    # leaves every badge exactly as it was.
    reviewed_failures? =
      socket.assigns.failure_review_changed? or socket.assigns.failure_review_complete

    socket =
      socket
      |> assign(:failure_queue, [])
      |> assign(:failure_index, 0)
      |> assign(:failure_review_complete, false)
      |> assign(:failure_resolved_by_test, %{})
      |> assign(:failure_review_changed?, false)
      |> then(fn s -> if reviewed_failures?, do: refresh_after_review(s), else: s end)

    {:noreply, assign(socket, :selected_execution, nil)}
  end

  # "Update assertion to match actual" (`TestExecutionView.accept_value/5`).
  # The modal carries the SAVED test forward: a second accept built from the
  # stale struct would write the old assertions back and silently undo the
  # first one.
  defp do_handle_event(
         "update_assertion",
         %{"assertion-id" => assertion_id, "actual" => actual},
         socket
       ) do
    socket.assigns.selected_execution
    |> TestExecutionView.accept_value(assertion_id, actual, review_opts(socket), "TestsListTab")
    |> assertion_accepted(socket, assertion_id)
  end

  defp do_handle_event("accept_all_assertions", _params, socket) do
    %{
      selected_execution: execution,
      resolved_assertions: resolved,
      assertion_states: states
    } = socket.assigns

    accept_assertion_set(socket, open_assertions(execution, resolved, states))
  end

  # An emptiness assertion has no value to copy: accepting it means asserting
  # what the request actually did.
  defp do_handle_event(
         "accept_assertion_operator",
         %{"assertion-id" => assertion_id, "operator" => operator},
         socket
       ) do
    socket.assigns.selected_execution
    |> TestExecutionView.accept_operator(
      assertion_id,
      operator,
      review_opts(socket),
      "TestsListTab"
    )
    |> assertion_accepted(socket, assertion_id)
  end

  defp do_handle_event("enable_normalize_json", %{"assertion-id" => assertion_id}, socket) do
    socket.assigns.selected_execution
    |> TestExecutionView.enable_normalize_json(assertion_id, review_opts(socket), "TestsListTab")
    |> assertion_accepted(socket, assertion_id)
  end

  # Stop comparing one or more JSON paths on a failing body assertion
  # (`TestExecutionView.ignore_fields/5`).
  #
  # Deliberately does NOT mark the assertion resolved the way accepting a value
  # does. Ignoring one path out of several changes what gets compared without
  # necessarily settling anything, and `resolved_assertions` suppresses the
  # "still fails" badge — so marking it here would leave a live failure looking
  # handled. `put_modal_test/2` re-runs the new config against the value that
  # was actually observed instead, and the badge reports that verdict:
  # "passes now" when the ignore genuinely fixed it, "still fails" when a real
  # difference is left.
  defp do_handle_event(
         "ignore_assertion_field",
         %{"assertion-id" => assertion_id, "path" => path},
         socket
       ) do
    case TestExecutionView.ignore_fields(
           socket.assigns.selected_execution,
           assertion_id,
           path,
           review_opts(socket),
           "TestsListTab"
         ) do
      {:ok, updated_test, message} ->
        send(self(), {:tests_list_tab_notify, :success, message})

        {:noreply,
         socket
         |> put_modal_test(updated_test)
         |> assign(:failure_review_changed?, true)
         |> maybe_complete_failure_review()}

      {:error, message} ->
        send(self(), {:tests_list_tab_notify, :error, message})
        {:noreply, socket}
    end
  end

  # The tenant-wide twin of "ignore_assertion_field"
  # (`TestExecutionView.ignore_globally/5`): the same paths, written to the
  # tenant so every test stops comparing them, rather than to this one
  # assertion. The button is hidden from non-admins, but that is only a
  # hint — the real gate is Tenant's `action_type(:update)` policy. A
  # tenant-level rule changes what the assertion compares without touching
  # the test, so the re-check runs against the test PLUS the new globals.
  defp do_handle_event("globally_ignore_assertion_field", %{"path" => path}, socket) do
    %{current_user: current_user, tenant_id: tenant_id, selected_execution: execution} =
      socket.assigns

    case TestExecutionView.ignore_globally(
           execution,
           path,
           current_user,
           tenant_id,
           "TestsListTab"
         ) do
      {:ok, %{globals: globals, test: test, message: message}} ->
        send(self(), {:tests_list_tab_notify, :success, message})

        socket = if test, do: put_modal_test(socket, test), else: socket

        {:noreply,
         socket
         |> assign(:assertion_ignore_globals, globals)
         |> assign(:failure_review_changed?, true)
         |> put_assertion_states()
         |> maybe_complete_failure_review()}

      {:error, message} ->
        send(self(), {:tests_list_tab_notify, :error, message})
        {:noreply, socket}
    end
  end

  defp do_handle_event("check_staleness", %{"test-id" => test_id}, socket) do
    if staleness_blocked?(socket, "check_staleness (test_id=#{test_id})") do
      send(self(), {:tests_list_tab_notify, :error, staleness_blocked_message(socket)})
      {:noreply, socket}
    else
      tenant_id = socket.assigns.tenant_id
      liveview_pid = self()
      component_id = socket.assigns.id

      # Start async staleness check
      Task.start(fn ->
        fake_job = %Oban.Job{
          args: %{"tenant_id" => tenant_id, "test_id" => test_id},
          worker: "Alternera.Workers.TestStalenessChecker"
        }

        case TestStalenessChecker.perform(fake_job) do
          {:ok, result} ->
            Logger.info("[TestsListTab] Staleness check completed: #{inspect(result)}")

            send(
              liveview_pid,
              {:tests_list_staleness_check_complete, component_id, test_id, result}
            )

          {:error, error} ->
            Logger.error("[TestsListTab] Staleness check failed: #{inspect(error)}")

            send(
              liveview_pid,
              {:tests_list_staleness_check_complete, component_id, test_id,
               %{error: true, message: inspect(error)}}
            )
        end
      end)

      # Send immediate feedback to user
      send(liveview_pid, {:tests_list_tab_notify, :info, "Checking for updates..."})

      socket =
        assign(
          socket,
          :staleness_checking,
          MapSet.put(socket.assigns.staleness_checking, test_id)
        )

      # The table's row is a stream entry: it shows the panel's Check
      # staleness disabled only once sent again. The tree's leaf reads the
      # set itself.
      socket =
        if socket.assigns.view_mode == :labels,
          do: socket,
          else: restream_test_into_list(socket, test_id)

      {:noreply, socket}
    end
  end

  defp do_handle_event("node_check_staleness", %{"path" => path}, socket) do
    cond do
      node_busy?(socket.assigns.node_bulk_running, path) ->
        {:noreply, socket}

      staleness_blocked?(socket, "node_check_staleness (path=#{path})") ->
        send(self(), {:tests_list_tab_notify, :error, staleness_blocked_message(socket)})
        {:noreply, socket}

      true ->
        mock_tests =
          socket.assigns.labels_tree
          |> collect_subtree_tests(path)
          |> Enum.filter(&(&1.type == :mock))

        if mock_tests == [] do
          send(self(), {:tests_list_tab_notify, :info, "No mock tests in this group"})
          {:noreply, socket}
        else
          tenant_id = socket.assigns.tenant_id
          liveview_pid = self()
          component_id = socket.assigns.id
          test_ids = Enum.map(mock_tests, & &1.id)

          Task.start(fn ->
            results =
              try do
                test_ids
                |> Task.async_stream(
                  fn test_id ->
                    result =
                      try do
                        fake_job = %Oban.Job{
                          args: %{"tenant_id" => tenant_id, "test_id" => test_id},
                          worker: "Alternera.Workers.TestStalenessChecker"
                        }

                        case TestStalenessChecker.perform(fake_job) do
                          {:ok, result} ->
                            result

                          {:error, error} ->
                            Logger.error(
                              "[TestsListTab] Node staleness check failed for test #{test_id}: #{inspect(error)}"
                            )

                            %{error: true, message: inspect(error)}
                        end
                      rescue
                        e ->
                          Logger.error(
                            "[TestsListTab] Node staleness check crashed for test #{test_id}: #{Exception.message(e)}"
                          )

                          %{error: true, message: Exception.message(e)}
                      end

                    send(
                      liveview_pid,
                      {:tests_list_node_staleness_progress, component_id, test_id, result}
                    )

                    result
                  end,
                  max_concurrency: 3,
                  timeout: :infinity,
                  ordered: false
                )
                |> Enum.map(fn {:ok, result} -> result end)
              rescue
                e ->
                  Logger.error(
                    "[TestsListTab] Node staleness batch crashed (path=#{path}): #{Exception.message(e)}"
                  )

                  Enum.map(test_ids, fn _ -> %{error: true, message: Exception.message(e)} end)
              end

            # A mock the tenant's switch kept out (`disabled`) was not checked.
            disabled = Enum.count(results, &Map.get(&1, :disabled, false))

            summary = %{
              checked: length(results) - disabled,
              disabled: disabled,
              updates_found:
                results |> Enum.map(&Map.get(&1, :candidates_created, 0)) |> Enum.sum(),
              errors: Enum.count(results, &Map.get(&1, :error, false))
            }

            send(
              liveview_pid,
              {:tests_list_node_staleness_complete, component_id, path, summary}
            )
          end)

          socket =
            socket
            |> assign(
              :node_bulk_running,
              MapSet.put(socket.assigns.node_bulk_running, node_bulk_key(path, :staleness))
            )
            |> assign(
              :staleness_checking,
              Enum.reduce(test_ids, socket.assigns.staleness_checking, &MapSet.put(&2, &1))
            )

          {:noreply, socket}
        end
    end
  end

  defp do_handle_event("node_enable_tests", %{"path" => path}, socket) do
    start_node_bulk_update(socket, path, :enable)
  end

  defp do_handle_event("node_disable_tests", %{"path" => path}, socket) do
    start_node_bulk_update(socket, path, :disable)
  end

  defp do_handle_event("node_delete_tests", %{"path" => path}, socket) do
    start_node_bulk_update(socket, path, :delete)
  end

  defp do_handle_event("node_review_updates", %{"path" => path}, socket) do
    test_ids =
      socket.assigns.labels_tree
      |> collect_subtree_tests(path)
      |> Enum.filter(& &1.update_available)
      |> Enum.map(&to_string(&1.id))

    {:noreply, start_review(socket, test_ids)}
  end

  defp do_handle_event("review_updates", _params, socket) do
    {:noreply, start_review(socket, socket.assigns.updates_test_ids)}
  end

  defp do_handle_event("review_failures", _params, socket) do
    {:noreply, start_failure_review(socket, socket.assigns.failing_test_ids)}
  end

  defp do_handle_event("node_review_failures", %{"path" => path}, socket) do
    test_ids =
      socket.assigns.labels_tree
      |> collect_subtree_tests(path)
      |> Enum.filter(&failing?/1)
      |> Enum.map(&to_string(&1.id))

    {:noreply, start_failure_review(socket, test_ids)}
  end

  defp do_handle_event("failure_next", _params, socket) do
    {:noreply, advance_failure_review(socket)}
  end

  defp do_handle_event("failure_previous", _params, socket) do
    {:noreply, rewind_failure_review(socket)}
  end

  # A click on someone's chip in the review heading: open the item they are
  # on, when it is in this view's queue.
  defp do_handle_event("review_jump", %{"item" => "candidate:" <> candidate_id}, socket) do
    case Enum.find_index(socket.assigns.review_queue, &(&1.candidate_id == candidate_id)) do
      nil ->
        {:noreply, socket}

      slot ->
        %{test_id: test_id} = Enum.at(socket.assigns.review_queue, slot)

        case open_diff(socket, test_id, candidate_id) do
          :gone ->
            send(self(), {:tests_list_tab_notify, :info, "That update is no longer there"})
            {:noreply, socket |> prune_from_queue(candidate_id) |> reshow_after_jump()}

          opened ->
            {:noreply, stop_at(opened, slot)}
        end
    end
  end

  defp do_handle_event("review_jump", %{"item" => "failure:" <> test_id}, socket) do
    case Enum.find_index(socket.assigns.failure_queue, &(&1 == test_id)) do
      nil -> {:noreply, socket}
      slot -> {:noreply, socket |> assign(:failure_index, slot) |> open_current_failure()}
    end
  end

  defp do_handle_event("review_jump", params, socket) do
    Logger.warning("[TestsListTab] review_jump with an unknown item: #{inspect(params)}")
    {:noreply, socket}
  end

  defp do_handle_event("review_next", _params, socket) do
    {:noreply, advance_review(socket)}
  end

  defp do_handle_event("review_previous", _params, socket) do
    {:noreply, rewind_review(socket)}
  end

  defp do_handle_event(
         "view_diff",
         %{"candidate-id" => candidate_id, "test-id" => test_id},
         socket
       ) do
    # A single review is a queue of one, so both paths share the same code.
    {:noreply, begin_review(socket, [%{test_id: test_id, candidate_id: candidate_id}])}
  rescue
    error ->
      Logger.error("Failed to load diff data: #{inspect(error)}")
      send(self(), {:tests_list_tab_notify, :error, "Failed to load diff data"})
      {:noreply, socket}
  end

  defp do_handle_event("close_diff_modal", _, socket) do
    # Refresh so changes made in the modal are visible. Closing part-way through
    # a queue (Close, Escape) after items were resolved — the queue
    # shrank — or after navigating means earlier rows may show stale badges, so
    # the whole list is reloaded rather than just the open row.
    socket =
      cond do
        socket.assigns.review_index > 0 or
          MapSet.size(socket.assigns.review_settled) > 0 or
            length(socket.assigns.review_queue) < socket.assigns.review_started_count ->
          refresh_after_review(socket)

        socket.assigns.diff_test && socket.assigns.view_mode == :labels ->
          load_tree_test_with_candidates(socket, to_string(socket.assigns.diff_test.id))

        socket.assigns.diff_test ->
          force_restream_test(socket, to_string(socket.assigns.diff_test.id))

        true ->
          socket
      end

    socket =
      socket
      |> assign(:review_queue, [])
      |> assign(:review_index, 0)
      |> assign(:review_started_count, 0)
      |> reset_review_settled()
      |> assign(:review_complete, false)
      |> close_diff_assigns()

    {:noreply, socket}
  end

  defp do_handle_event("skip_header", %{"header-name" => header_name}, socket) do
    skipped = MapSet.put(socket.assigns.skipped_headers, header_name)
    {:noreply, assign(socket, :skipped_headers, skipped)}
  end

  defp do_handle_event("unskip_header", %{"header-name" => header_name}, socket) do
    skipped = MapSet.delete(socket.assigns.skipped_headers, header_name)
    {:noreply, assign(socket, :skipped_headers, skipped)}
  end

  defp do_handle_event(
         "apply_update",
         %{"candidate-id" => candidate_id, "test-id" => test_id},
         socket
       ) do
    if staleness_blocked?("apply_update (candidate_id=#{candidate_id})") do
      send(self(), {:tests_list_tab_notify, :error, "Test staleness updates are not available"})
      {:noreply, socket}
    else
      current_user = socket.assigns.current_user
      tenant_id = socket.assigns.tenant_id

      try do
        alias Alternera.Testing.TestUpdateCandidate

        candidate =
          Ash.get!(TestUpdateCandidate, candidate_id, actor: current_user, tenant: tenant_id)

        exchange =
          Ash.get!(Alternera.Proxy.HttpExchange, candidate.exchange_id,
            actor: current_user,
            tenant: tenant_id
          )

        base = review_base_test(socket, test_id)

        case Review.write_test(
               base,
               Review.attrs_for(:all, exchange),
               update_review_opts(socket, candidate, :accepted_all)
             ) do
          {:ok, _updated_test} ->
            # The candidate is stamped by `refresh_diff_modal/2` once every
            # section has gone quiet, not here — accepting is per-section now.
            {:noreply, refresh_diff_modal(socket, true)}

          {:error, {:stale, fresh, by}} ->
            {:noreply, review_stale(socket, fresh, by)}

          {:error, error} ->
            Logger.error("Failed to apply update: #{inspect(error)}")
            send(self(), {:tests_list_tab_notify, :error, "Failed to apply update"})
            {:noreply, socket}
        end
      rescue
        e ->
          Logger.error("Exception in apply_update: #{inspect(e)}")

          send(
            self(),
            {:tests_list_tab_notify, :error, "An error occurred while applying the update"}
          )

          {:noreply, socket}
      end
    end
  end

  # Take the drift finding's representative response into the mock.
  #
  # Deliberately NOT `apply_update`: that is the Accept path for an
  # identity-matched candidate, and a drift sample is by construction a
  # request whose identity did not match (see `drift_sample_view/5`). This is
  # an explicit human override, so it is its own event, logs the reason it
  # overrode, and settles the finding itself — a drift finding has no
  # per-section state for `refresh_diff_modal/2` to go quiet on.
  defp do_handle_event(
         "apply_drift_sample",
         %{"candidate-id" => candidate_id, "test-id" => test_id},
         socket
       ) do
    if staleness_blocked?("apply_drift_sample (candidate_id=#{candidate_id})") do
      send(self(), {:tests_list_tab_notify, :error, "Test staleness updates are not available"})
      {:noreply, socket}
    else
      do_apply_drift_sample(socket, candidate_id, test_id)
    end
  end

  defp do_handle_event(
         "dismiss_update",
         %{"candidate-id" => candidate_id, "test-id" => test_id},
         socket
       ) do
    if staleness_blocked?("dismiss_update (candidate_id=#{candidate_id})") do
      send(self(), {:tests_list_tab_notify, :error, "Test staleness updates are not available"})
      {:noreply, socket}
    else
      current_user = socket.assigns.current_user
      tenant_id = socket.assigns.tenant_id

      try do
        alias Alternera.Testing.TestUpdateCandidate

        candidate =
          Ash.get!(TestUpdateCandidate, candidate_id, actor: current_user, tenant: tenant_id)

        case Review.settle_candidate(
               candidate,
               {:dismissed, "User dismissed"},
               review_opts(socket)
             ) do
          {:ok, dismissed_candidate} ->
            # Dismiss is a "not this one" verdict, so in a queued review it
            # moves straight on to the next item (and to the end panel when
            # every item is settled). Outside a queued review the modal stays
            # on the dismissed state, banner visible.
            socket =
              socket
              |> drop_from_updates_scope(test_id)
              |> settle_in_queue(candidate_id)
              |> assign(:diff_candidate, dismissed_candidate)

            if socket.assigns.review_started_count > 1 do
              {:noreply, advance_after_dismiss(socket)}
            else
              {:noreply, socket}
            end

          {:error, {:already_settled, settled}} ->
            {:noreply, candidate_already_settled(socket, settled, test_id)}

          {:error, error} ->
            Logger.error("Failed to dismiss update: #{inspect(error)}")
            send(self(), {:tests_list_tab_notify, :error, "Failed to dismiss update"})
            {:noreply, socket}
        end
      rescue
        e ->
          Logger.error("Exception in dismiss_update: #{inspect(e)}")

          send(
            self(),
            {:tests_list_tab_notify, :error, "An error occurred while dismissing the update"}
          )

          {:noreply, socket}
      end
    end
  end

  defp do_handle_event(
         "apply_body_only",
         %{"candidate-id" => candidate_id, "test-id" => test_id},
         socket
       ) do
    if staleness_blocked?("apply_body_only (candidate_id=#{candidate_id})") do
      send(self(), {:tests_list_tab_notify, :error, "Test staleness updates are not available"})
      {:noreply, socket}
    else
      current_user = socket.assigns.current_user
      tenant_id = socket.assigns.tenant_id

      try do
        alias Alternera.Testing.TestUpdateCandidate

        candidate =
          Ash.get!(TestUpdateCandidate, candidate_id, actor: current_user, tenant: tenant_id)

        exchange =
          Ash.get!(Alternera.Proxy.HttpExchange, candidate.exchange_id,
            actor: current_user,
            tenant: tenant_id
          )

        base = review_base_test(socket, test_id)

        case Review.write_test(
               base,
               Review.attrs_for(:body, exchange),
               update_review_opts(socket, candidate, :accepted_body)
             ) do
          {:ok, _updated_test} ->
            # Body only. The header and status changes stay on screen — this no
            # longer stamps the candidate or closes the modal.
            {:noreply, refresh_diff_modal(socket, true)}

          {:error, {:stale, fresh, by}} ->
            {:noreply, review_stale(socket, fresh, by)}

          {:error, error} ->
            Logger.error("Failed to apply body update: #{inspect(error)}")
            send(self(), {:tests_list_tab_notify, :error, "Failed to apply body update"})
            {:noreply, socket}
        end
      rescue
        e ->
          Logger.error("Exception in apply_body_only: #{inspect(e)}")

          send(
            self(),
            {:tests_list_tab_notify, :error, "An error occurred while applying body update"}
          )

          {:noreply, socket}
      end
    end
  end

  defp do_handle_event(
         "apply_headers_only",
         %{"candidate-id" => candidate_id, "test-id" => test_id},
         socket
       ) do
    if staleness_blocked?("apply_headers_only (candidate_id=#{candidate_id})") do
      send(self(), {:tests_list_tab_notify, :error, "Test staleness updates are not available"})
      {:noreply, socket}
    else
      current_user = socket.assigns.current_user
      tenant_id = socket.assigns.tenant_id
      skipped_headers = socket.assigns.skipped_headers

      try do
        do_apply_headers_only(
          socket,
          candidate_id,
          test_id,
          current_user,
          tenant_id,
          skipped_headers
        )
      rescue
        e ->
          Logger.error("Exception in apply_headers_only: #{inspect(e)}")

          send(
            self(),
            {:tests_list_tab_notify, :error, "An error occurred while applying headers update"}
          )

          {:noreply, socket}
      end
    end
  end

  defp do_handle_event("ignore_header_diff", %{"test-id" => test_id} = params, socket) do
    ignore_type = Map.get(params, "ignore-type", "all")

    try do
      case Review.ignore_header_diff(test_id, ignore_type, rule_review_opts(socket, test_id)) do
        {:ok, updated_test} ->
          socket = after_rule_change(socket, updated_test)
          {:noreply, socket}

        {:error, error} ->
          Logger.error("Failed to add header ignore rule: #{inspect(error)}")
          send(self(), {:tests_list_tab_notify, :error, "Failed to add ignore rule"})
          {:noreply, socket}
      end
    rescue
      e ->
        Logger.error("Exception in ignore_header_diff: #{inspect(e)}")

        send(
          self(),
          {:tests_list_tab_notify, :error, "An error occurred while adding ignore rule"}
        )

        {:noreply, socket}
    end
  end

  defp do_handle_event(
         "unignore_header_for_test",
         %{"test-id" => test_id, "header-name" => header_name},
         socket
       ) do
    case Review.remove_ignore_rule(
           test_id,
           "headers",
           header_name,
           rule_review_opts(socket, test_id)
         ) do
      {:ok, updated_test} ->
        socket =
          socket
          |> assign(:diff_test, updated_test)
          |> recompute_ignored_headers()

        {:noreply, socket}

      {:error, :not_found} ->
        send(self(), {:tests_list_tab_notify, :error, "Test not found"})
        {:noreply, socket}

      {:error, error} ->
        Logger.error("Failed to remove test header ignore rule: #{inspect(error)}")
        send(self(), {:tests_list_tab_notify, :error, "Failed to remove ignore rule"})
        {:noreply, socket}
    end
  end

  defp do_handle_event(
         "unignore_header_for_tenant",
         %{"test-id" => _test_id, "header-name" => header_name},
         socket
       ) do
    current_user = socket.assigns.current_user
    tenant_id = socket.assigns.tenant_id

    if tenant_admin?(current_user, tenant_id) do
      alias Alternera.Testing.IgnoreRuleMatcher

      case Ash.get(Tenant, tenant_id, actor: current_user) do
        {:ok, nil} ->
          Logger.error(
            "[TestsListTab] Tenant #{tenant_id} not found for unignore_header_for_tenant"
          )

          send(self(), {:tests_list_tab_notify, :error, "Tenant not found"})
          {:noreply, socket}

        {:ok, tenant} ->
          updated_rules = IgnoreRuleMatcher.remove_ignore_rule(tenant, "headers", header_name)

          case Tenant.update(
                 tenant,
                 %{ignored_diff_patterns: updated_rules},
                 actor: current_user
               ) do
            {:ok, updated_tenant} ->
              send(
                self(),
                {:tests_list_tab_notify, :success,
                 "Header '#{header_name}' is no longer ignored for all tests"}
              )

              {:noreply, after_tenant_rule_change(socket, updated_tenant)}

            {:error, error} ->
              Logger.error("Failed to remove tenant header ignore rule: #{inspect(error)}")
              send(self(), {:tests_list_tab_notify, :error, "Failed to remove ignore rule"})
              {:noreply, socket}
          end

        {:error, error} ->
          Logger.error(
            "[TestsListTab] Failed to load tenant #{tenant_id} for unignore_header_for_tenant: #{inspect(error)}"
          )

          send(self(), {:tests_list_tab_notify, :error, "Failed to load tenant settings"})
          {:noreply, socket}
      end
    else
      send(
        self(),
        {:tests_list_tab_notify, :error, "Only tenant admins can modify tenant-level rules"}
      )

      {:noreply, socket}
    end
  end

  defp do_handle_event(
         "ignore_single_header",
         %{"test-id" => test_id, "header-name" => header_name},
         socket
       ) do
    case Review.ignore_header(test_id, header_name, rule_review_opts(socket, test_id)) do
      {:ok, updated_test} ->
        socket = after_rule_change(socket, updated_test)

        {:noreply, socket}

      {:error, error} ->
        Logger.error("Failed to add header ignore rule: #{inspect(error)}")
        send(self(), {:tests_list_tab_notify, :error, "Failed to add ignore rule"})
        {:noreply, socket}
    end
  rescue
    e ->
      Logger.error("Exception in ignore_single_header: #{inspect(e)}")

      send(
        self(),
        {:tests_list_tab_notify, :error, "An error occurred while adding ignore rule"}
      )

      {:noreply, socket}
  end

  defp do_handle_event(
         "ignore_header_for_tenant",
         %{"header-name" => header_name},
         socket
       ) do
    current_user = socket.assigns.current_user
    tenant_id = socket.assigns.tenant_id

    try do
      # Check if user is tenant admin
      if tenant_admin?(current_user, tenant_id) do
        alias Alternera.Testing.IgnoreRuleMatcher

        tenant = Ash.get!(Tenant, tenant_id, actor: current_user)

        rule = %{"name" => header_name}
        updated_rules = IgnoreRuleMatcher.add_ignore_rule(tenant, "headers", rule)

        case Tenant.update(tenant, %{ignored_diff_patterns: updated_rules}, actor: current_user) do
          {:ok, updated_tenant} ->
            send(
              self(),
              {:tests_list_tab_notify, :success,
               "Header '#{header_name}' will be ignored for all tests in this tenant"}
            )

            {:noreply, after_tenant_rule_change(socket, updated_tenant)}

          {:error, error} ->
            Logger.error("Failed to add tenant-level header ignore rule: #{inspect(error)}")

            send(
              self(),
              {:tests_list_tab_notify, :error, "Failed to add tenant-level ignore rule"}
            )

            {:noreply, socket}
        end
      else
        send(
          self(),
          {:tests_list_tab_notify, :error, "Only tenant admins can add tenant-level ignore rules"}
        )

        {:noreply, socket}
      end
    rescue
      e ->
        Logger.error("Exception in ignore_header_for_tenant: #{inspect(e)}")

        send(
          self(),
          {:tests_list_tab_notify, :error,
           "An error occurred while adding tenant-level ignore rule"}
        )

        {:noreply, socket}
    end
  end

  defp do_handle_event(
         "apply_status_code",
         %{"test-id" => test_id, "status-code" => status_code_str},
         socket
       ) do
    if staleness_blocked?("apply_status_code (test_id=#{test_id})") do
      send(self(), {:tests_list_tab_notify, :error, "Test staleness updates are not available"})
      {:noreply, socket}
    else
      try do
        base = review_base_test(socket, test_id)
        status_code = String.to_integer(status_code_str)

        case Review.write_test(
               base,
               Review.status_attrs(status_code),
               update_review_opts(socket, socket.assigns[:diff_candidate], :accepted_status)
             ) do
          {:ok, _updated_test} ->
            {:noreply, refresh_diff_modal(socket, true)}

          {:error, {:stale, fresh, by}} ->
            {:noreply, review_stale(socket, fresh, by)}

          {:error, error} ->
            Logger.error("Failed to apply status code: #{inspect(error)}")
            send(self(), {:tests_list_tab_notify, :error, "Failed to apply status code"})
            {:noreply, socket}
        end
      rescue
        e ->
          Logger.error("Exception in apply_status_code: #{inspect(e)}")

          send(
            self(),
            {:tests_list_tab_notify, :error, "An error occurred while applying status code"}
          )

          {:noreply, socket}
      end
    end
  end

  # "Allow 200 and 201": the operator's answer that both outcomes are the same
  # thing for this mock. It writes the existing `allowed_status_codes` rule,
  # whose meaning is unchanged - what changes is that the differ now treats an
  # allowed pair as comparable, so those exchanges start contributing body and
  # header candidates again. The mock keeps serving the status it records.
  defp do_handle_event(
         "allow_status_codes",
         %{"test-id" => test_id, "status-codes" => codes_param},
         socket
       ) do
    case parse_status_codes(codes_param) do
      [] ->
        Logger.error("[TestsListTab] allow_status_codes got no usable codes: #{codes_param}")
        send(self(), {:tests_list_tab_notify, :error, "Failed to allow those status codes"})
        {:noreply, socket}

      codes ->
        allow_status_codes_for_test(socket, test_id, codes)
    end
  end

  defp do_handle_event("ignore_status_code_diff", %{"test-id" => test_id}, socket) do
    case Review.ignore_status_code_diff(test_id, rule_review_opts(socket, test_id)) do
      {:ok, updated_test} ->
        # The updated test was previously discarded, so the modal kept the
        # stale rules and the status section never showed as covered.
        {:noreply, after_rule_change(socket, updated_test)}

      {:error, error} ->
        Logger.error("Failed to add status code ignore rule: #{inspect(error)}")
        send(self(), {:tests_list_tab_notify, :error, "Failed to add ignore rule"})
        {:noreply, socket}
    end
  rescue
    e ->
      Logger.error("Exception in ignore_status_code_diff: #{inspect(e)}")

      send(
        self(),
        {:tests_list_tab_notify, :error, "An error occurred while adding ignore rule"}
      )

      {:noreply, socket}
  end

  defp do_handle_event("toggle_body_ignore", %{"test-id" => test_id} = params, socket) do
    ignore_type = Map.get(params, "ignore-type", "all")

    try do
      rule_key = body_ignore_rule_key(ignore_type)

      case Review.toggle_body_ignore(test_id, rule_key, rule_review_opts(socket, test_id)) do
        {:ok, updated_test} ->
          socket = after_rule_change(socket, updated_test)

          {:noreply, socket}

        {:error, error} ->
          Logger.error("Failed to toggle body ignore rule: #{inspect(error)}")
          send(self(), {:tests_list_tab_notify, :error, "Failed to update ignore rule"})
          {:noreply, socket}
      end
    rescue
      e ->
        Logger.error("Exception in toggle_body_ignore: #{inspect(e)}")

        send(
          self(),
          {:tests_list_tab_notify, :error, "An error occurred while updating ignore rule"}
        )

        {:noreply, socket}
    end
  end

  # One form, two submit buttons: the tenant-wide one carries `scope=tenant`
  # (the form submitter's name/value), so "Ignore Path" and "Ignore Path for
  # all tests" share the single input the operator typed the path into.
  defp do_handle_event(
         "add_body_ignore_path",
         %{"test-id" => test_id, "path" => path} = params,
         socket
       ) do
    path = String.trim(path)

    if path == "" do
      send(self(), {:tests_list_tab_notify, :error, "Path cannot be empty"})
      {:noreply, socket}
    else
      try do
        add_body_ignore_rule(params["scope"], socket, test_id, path)
      rescue
        e ->
          Logger.error("Exception in add_body_ignore_path: #{inspect(e)}")

          send(
            self(),
            {:tests_list_tab_notify, :error, "An error occurred while adding ignore path"}
          )

          {:noreply, socket}
      end
    end
  end

  defp do_handle_event(
         "remove_body_ignore_path",
         %{"test-id" => test_id, "path" => path} = params,
         socket
       ) do
    case Review.remove_body_ignore_path(
           test_id,
           path,
           params["kind"],
           rule_review_opts(socket, test_id)
         ) do
      {:ok, updated_test} ->
        socket = after_rule_change(socket, updated_test)

        {:noreply, socket}

      {:error, error} ->
        Logger.error("Failed to remove body ignore path: #{inspect(error)}")
        send(self(), {:tests_list_tab_notify, :error, "Failed to remove ignore path"})
        {:noreply, socket}
    end
  rescue
    e ->
      Logger.error("Exception in remove_body_ignore_path: #{inspect(e)}")

      send(
        self(),
        {:tests_list_tab_notify, :error, "An error occurred while removing ignore path"}
      )

      {:noreply, socket}
  end

  # Only a tenant-wide path added in this review window can be removed from
  # here; the identifier must be one this window recorded, so a crafted event
  # cannot strip older tenant rules.
  defp do_handle_event("remove_tenant_body_ignore_path", %{"identifier" => identifier}, socket) do
    current_user = socket.assigns.current_user
    tenant_id = socket.assigns.tenant_id
    session_rules = socket.assigns.session_tenant_body_rules

    cond do
      not MapSet.member?(session_rules, identifier) ->
        Logger.warning(
          "Refused to remove tenant body ignore rule #{inspect(identifier)}: not added in this review"
        )

        send(
          self(),
          {:tests_list_tab_notify, :error, "Only paths added in this review can be removed here"}
        )

        {:noreply, socket}

      not tenant_admin?(current_user, tenant_id) ->
        Logger.warning("Non-admin tried to remove tenant body ignore rule #{inspect(identifier)}")

        send(
          self(),
          {:tests_list_tab_notify, :error, "Only tenant admins can modify tenant-level rules"}
        )

        {:noreply, socket}

      true ->
        alias Alternera.Testing.IgnoreRuleMatcher

        tenant = Ash.get!(Tenant, tenant_id, actor: current_user)
        updated_rules = IgnoreRuleMatcher.remove_ignore_rule(tenant, "body", identifier)

        case Tenant.update(tenant, %{ignored_diff_patterns: updated_rules}, actor: current_user) do
          {:ok, updated_tenant} ->
            {:noreply,
             socket
             |> assign(:session_tenant_body_rules, MapSet.delete(session_rules, identifier))
             |> after_tenant_rule_change(updated_tenant)}

          {:error, error} ->
            Logger.error("Failed to remove tenant-level body ignore path: #{inspect(error)}")

            send(
              self(),
              {:tests_list_tab_notify, :error, "Failed to remove tenant-level ignore rule"}
            )

            {:noreply, socket}
        end
    end
  end

  # "Test Ignore Rules" is gone: coverage is now reported inline on each
  # section by `diff_section_states/3`, live as rules are toggled, and against
  # the tenant's rules too — the old dry run passed `nil` for the tenant and so
  # disagreed with the staleness checker.

  defp do_handle_event(
         "add_allowed_status_codes",
         %{"test-id" => test_id, "codes" => codes_json},
         socket
       ) do
    codes = Jason.decode!(codes_json)

    case Review.add_allowed_status_codes(test_id, codes, rule_review_opts(socket, test_id)) do
      {:ok, updated_test} ->
        socket = after_rule_change(socket, updated_test)

        {:noreply, socket}

      {:error, error} ->
        Logger.error("Failed to add allowed status codes: #{inspect(error)}")
        send(self(), {:tests_list_tab_notify, :error, "Failed to add allowed status codes"})
        {:noreply, socket}
    end
  rescue
    e ->
      Logger.error("Exception in add_allowed_status_codes: #{inspect(e)}")

      send(
        self(),
        {:tests_list_tab_notify, :error, "An error occurred while adding allowed status codes"}
      )

      {:noreply, socket}
  end

  # The page reads the role again before it opens the editor, and refuses
  # there (`TestsLive`, `{:tests_list_tab_navigate, :new, _}`).
  defp do_handle_event("new_test", %{"type" => type}, socket) when type in ["mock", "spy"] do
    test_type = String.to_existing_atom(type)
    send(self(), {:tests_list_tab_navigate, :new, test_type})
    {:noreply, socket}
  end

  defp do_handle_event("new_test", _params, socket) do
    # Fallback for single-type tabs (probes)
    test_type =
      case socket.assigns.test_type do
        types when is_list(types) -> hd(types)
        type -> type
      end

    send(self(), {:tests_list_tab_navigate, :new, test_type})
    {:noreply, socket}
  end

  defp do_handle_event("edit_test", %{"test-id" => test_id}, socket) do
    send(self(), {:tests_list_tab_navigate, {:edit, test_id}})
    {:noreply, socket}
  end

  defp do_handle_event("show_history", %{"test-id" => test_id}, socket) do
    send(self(), {:tests_list_tab_navigate, {:history, test_id}})
    {:noreply, socket}
  end

  # The "Add to Scenario" button is hidden with scenarios off; refuse the
  # events themselves so a crafted push cannot reach the scenario code.
  defp do_handle_event(event, params, socket)
       when event in ["show_add_to_scenario", "add_test_to_scenario"] do
    if Alternera.Features.scenarios_enabled?() do
      handle_scenario_event(event, params, socket)
    else
      Logger.warning("[TestsListTab] Refused #{event}: scenarios feature is disabled")
      send(self(), {:tests_list_tab_notify, :error, "Scenarios are not enabled"})
      {:noreply, socket}
    end
  end

  defp do_handle_event("close_add_to_scenario", _params, socket) do
    socket =
      socket
      |> assign(:show_add_to_scenario_modal, false)
      |> assign(:add_to_scenario_test, nil)
      |> assign(:available_scenarios, [])
      |> assign(:scenario_search, "")

    {:noreply, socket}
  end

  defp do_handle_event("search_scenarios", %{"scenario_search" => search}, socket) do
    {:noreply, assign(socket, :scenario_search, search)}
  end

  # An agent's proposed verdict on the shown item, taken by the person.
  defp do_handle_event("take_review_proposal", %{"item" => item}, socket) do
    proposal = shown_review_proposal(socket.assigns)
    blocked = proposal && review_take_blocked(socket.assigns, proposal)

    cond do
      is_nil(proposal) or proposal.item != item ->
        Logger.warning(
          "[TestsListTab] Take on #{inspect(item)}: no open proposal on the shown item"
        )

        send(self(), {:tests_list_tab_notify, :error, "That suggestion is no longer open"})
        {:noreply, socket}

      blocked ->
        Logger.warning(
          "[TestsListTab] Take of #{proposal.verdict} on #{item} refused: #{blocked}"
        )

        send(self(), {:tests_list_tab_notify, :error, blocked})
        {:noreply, socket}

      true ->
        socket =
          assign(
            socket,
            :review_taken,
            MapSet.put(socket.assigns.review_taken, proposal_key(proposal))
          )

        take_review_proposal(socket, proposal)
    end
  end

  defp do_handle_event("decline_review_proposal", %{"item" => item}, socket) do
    case review_call(socket, "drop_proposal", &ReviewSession.drop_proposal(&1, &2, item)) do
      {{:ok, :ok}, socket} ->
        {:noreply,
         assign(socket, :review_proposals, Map.delete(socket.assigns.review_proposals, item))}

      {{:ok, {:error, reason}}, socket} ->
        Logger.warning("[TestsListTab] Proposal on #{item} not declined: #{inspect(reason)}")
        send(self(), {:tests_list_tab_notify, :error, "The suggestion could not be declined"})
        {:noreply, socket}

      {_none_or_exit, socket} ->
        {:noreply,
         assign(socket, :review_proposals, Map.delete(socket.assigns.review_proposals, item))}
    end
  end

  defp do_handle_event("stop_propagation", _params, socket) do
    {:noreply, socket}
  end

  # Accepts `pairs` (`acceptable_assertions/1` entries) in one write: the
  # failure modal's "Accept all", and a taken agent proposal naming some of
  # them.
  defp accept_assertion_set(socket, pairs) do
    execution = socket.assigns.selected_execution
    test = execution && execution.test

    cond do
      is_nil(test) ->
        Logger.error("[TestsListTab] Cannot accept assertions: test not loaded")
        send(self(), {:tests_list_tab_notify, :error, "Could not load test"})
        {:noreply, socket}

      pairs == [] ->
        send(self(), {:tests_list_tab_notify, :info, "Nothing to accept"})
        {:noreply, socket}

      true ->
        # One write for the whole set, folded onto the fresh test — the
        # accepts cannot overwrite each other or another reviewer's edit.
        case Review.accept_assertion_pairs(test.id, pairs, review_opts(socket)) do
          {:ok, %{test: updated_test, accepted: accepted}} ->
            send(
              self(),
              {:tests_list_tab_notify, :success,
               "#{length(pairs)} assertion(s) updated to match actual values"}
            )

            {:noreply,
             socket
             |> put_modal_test(updated_test)
             |> mark_assertions_resolved(accepted)
             |> maybe_complete_failure_review()}

          {:error, error} ->
            {:noreply, assertion_edit_failed(socket, error, "Failed to update assertions")}
        end
    end
  end

  defp handle_scenario_event("show_add_to_scenario", %{"test-id" => test_id}, socket) do
    current_user = socket.assigns.current_user
    tenant_id = socket.assigns.tenant_id

    try do
      test = Ash.get!(Test, test_id, actor: current_user, tenant: tenant_id)
      scenarios = load_available_scenarios(socket)

      socket =
        socket
        |> assign(:show_add_to_scenario_modal, true)
        |> assign(:add_to_scenario_test, test)
        |> assign(:available_scenarios, scenarios)
        |> assign(:scenario_search, "")

      {:noreply, socket}
    rescue
      Ash.Error.Query.NotFound ->
        Logger.error("Test not found with ID: #{test_id}")
        send(self(), {:tests_list_tab_notify, :error, "Test not found"})
        {:noreply, socket}

      e ->
        Logger.error("Exception in show_add_to_scenario: #{inspect(e)}")
        send(self(), {:tests_list_tab_notify, :error, "Failed to load scenarios"})
        {:noreply, socket}
    end
  end

  defp handle_scenario_event(
         "add_test_to_scenario",
         %{"scenario-id" => scenario_id, "step-type" => step_type},
         socket
       ) do
    current_user = socket.assigns.current_user
    tenant_id = socket.assigns.tenant_id
    test = socket.assigns.add_to_scenario_test

    try do
      scenario = Ash.get!(Scenario, scenario_id, actor: current_user, tenant: tenant_id)

      # Get existing steps or empty list
      existing_steps = scenario.steps || []

      # Create new step at the end
      new_order = length(existing_steps) + 1

      new_step = %{
        "order" => new_order,
        "step_type" => step_type,
        "test_id" => test.id,
        "name" => test.name || "",
        "continue_on_failure" => false,
        "config" => %{}
      }

      updated_steps = existing_steps ++ [new_step]

      case Ash.update(scenario, %{steps: updated_steps},
             actor: current_user,
             tenant: tenant_id
           ) do
        {:ok, _updated_scenario} ->
          socket =
            socket
            |> assign(:show_add_to_scenario_modal, false)
            |> assign(:add_to_scenario_test, nil)
            |> assign(:available_scenarios, [])

          send(
            self(),
            {:tests_list_tab_notify, :success, "Test added to scenario \"#{scenario.name}\""}
          )

          {:noreply, socket}

        {:error, error} ->
          Logger.error("Failed to add test to scenario: #{inspect(error)}")
          send(self(), {:tests_list_tab_notify, :error, "Failed to add test to scenario"})
          {:noreply, socket}
      end
    rescue
      Ash.Error.Query.NotFound ->
        Logger.error("Scenario not found with ID: #{scenario_id}")
        send(self(), {:tests_list_tab_notify, :error, "Scenario not found"})
        {:noreply, socket}

      e ->
        Logger.error("Exception in add_test_to_scenario: #{inspect(e)}")
        send(self(), {:tests_list_tab_notify, :error, "Failed to add test to scenario"})
        {:noreply, socket}
    end
  end

  # Private functions

  # True (after logging) when the licensed :test_staleness feature is off.
  defp parse_status_codes(codes_param) do
    codes_param
    |> to_string()
    |> String.split(",", trim: true)
    |> Enum.flat_map(fn part ->
      case Integer.parse(String.trim(part)) do
        {code, ""} when code >= 100 and code < 600 -> [code]
        _ -> []
      end
    end)
    |> Enum.uniq()
  end

  defp allow_status_codes_for_test(socket, test_id, codes) do
    case Review.allow_status_codes(test_id, codes, rule_review_opts(socket, test_id)) do
      {:ok, updated_test} ->
        {:noreply, after_rule_change(socket, updated_test)}

      {:error, error} ->
        Logger.error("Failed to allow status codes #{inspect(codes)}: #{inspect(error)}")
        send(self(), {:tests_list_tab_notify, :error, "Failed to allow those status codes"})
        {:noreply, socket}
    end
  rescue
    e ->
      Logger.error("Exception in allow_status_codes: #{inspect(e)}")
      send(self(), {:tests_list_tab_notify, :error, "An error occurred while allowing statuses"})
      {:noreply, socket}
  end

  # Options every `Testing.Review` call takes.
  # `origin:` names this view in the verdict's broadcast, so the event can be
  # told from one the same person made in another tab (`by` is a name).
  defp review_opts(socket),
    do: [
      actor: socket.assigns.current_user,
      tenant: socket.assigns.tenant_id,
      context: change_origin(),
      origin: review_origin(socket)
    ]

  # The review session's participant id; a view reviewing alone (no session)
  # has none and is named by its LiveView process instead.
  defp review_origin(socket), do: socket.assigns.review_participant_id || self()

  # The same, naming the candidate a verdict is about (for the notification).
  defp update_review_opts(socket, candidate, verdict) do
    opts = Keyword.put(review_opts(socket), :verdict, verdict)

    case candidate do
      %{id: id} -> Keyword.put(opts, :candidate_id, id)
      _ -> opts
    end
  end

  # An ignore rule from the update review: it belongs to the candidate in the
  # modal when that is this test's.
  defp rule_review_opts(socket, test_id) do
    candidate = socket.assigns[:diff_candidate]

    if candidate && to_string(candidate.test_id) == to_string(test_id),
      do: update_review_opts(socket, candidate, :ignore_rule),
      else: review_opts(socket)
  end

  # The base of a verdict that copies values from an exchange: the test the
  # modal shows, so a change made after it opened is caught
  # (`Review.write_test/3`). Outside the modal (the in-row controls) there is
  # no such test and the base is a fresh read.
  defp review_base_test(socket, test_id) do
    shown = socket.assigns[:diff_test]

    if match?(%Test{}, shown) and to_string(shown.id) == to_string(test_id) do
      shown
    else
      Ash.get!(Test, test_id,
        actor: socket.assigns.current_user,
        tenant: socket.assigns.tenant_id
      )
    end
  end

  defp reread_test(test, current_user, tenant_id) do
    case Ash.get(Test, test.id, actor: current_user, tenant: tenant_id) do
      {:ok, %Test{} = fresh} ->
        fresh

      other ->
        Logger.warning("[TestsListTab] Could not re-read test #{test.id}: #{inspect(other)}")
        test
    end
  end

  defp ensure_pending(candidate) do
    if Review.pending?(candidate), do: :ok, else: {:error, {:already_settled, candidate}}
  end

  # The test moved after the modal opened: show what it is now, rebuild the diff
  # against it, and say who changed it.
  defp review_stale(socket, fresh, by) do
    Logger.warning(
      "[TestsListTab] Test #{fresh.id} was changed by #{by} after the modal opened, reloading"
    )

    send(
      self(),
      {:tests_list_tab_notify, :error,
       "#{by} changed this test after you opened it - the diff is reloaded; " <>
         "check it and try again"}
    )

    case socket.assigns[:diff_test] do
      %Test{id: id} when id == fresh.id -> after_rule_change(socket, fresh)
      _ -> socket
    end
  end

  # Somebody settled the candidate before this verdict: show it as settled.
  defp candidate_already_settled(socket, settled, test_id) do
    Logger.info("[TestsListTab] Candidate #{settled.id} was already settled")

    send(
      self(),
      {:tests_list_tab_notify, :error, "This update was already handled by someone else"}
    )

    socket
    |> drop_from_updates_scope(to_string(test_id))
    |> settle_in_queue(settled.id)
    |> assign(:diff_candidate, settled)
  end

  # Reads the mock's dismissals that still hide a change into the opened
  # section. A failed read shows as such in the section (and is logged by
  # `Review.dismissed_candidates/2`).
  defp load_dismissed_changes(socket, test_id) do
    entry =
      case Review.dismissed_candidates(test_id, review_opts(socket)) do
        {:ok, candidates} ->
          {:ok, candidates}

        {:error, error} ->
          Logger.error(
            "[TestsListTab] Failed to load dismissed changes of test #{test_id}: " <>
              inspect(error)
          )

          :error
      end

    assign(socket, :dismissed_changes, Map.put(socket.assigns.dismissed_changes, test_id, entry))
  end

  # Re-reads an opened dismissed list (after a restore, or a decision on the
  # test made anywhere); a closed one stays closed and unread.
  defp refresh_dismissed_changes(socket, test_id) do
    if Map.has_key?(socket.assigns.dismissed_changes, test_id),
      do: load_dismissed_changes(socket, test_id),
      else: socket
  end

  defp refresh_after_restore(socket, test_id) do
    socket
    |> refresh_dismissed_changes(test_id)
    |> force_restream_test(test_id)
  end

  # Predicate form so the staleness handlers keep their deny branch first
  # without a negated if-else condition.
  # Whether this tenant's mocks may be checked for staleness: licensed, and
  # not switched off in its settings (`mock_staleness_enabled`). Hides the
  # Check staleness buttons and refuses their events.
  defp mock_staleness?(tenant_id) do
    Alternera.Licensing.feature_enabled?(:test_staleness) and
      Alternera.Settings.staleness_enabled?(tenant_id, :mocks)
  end

  # Reviewing and applying updates already found needs only the licence; a
  # new check needs the tenant's mock checks on too (`/2`).
  defp staleness_blocked?(context) do
    if Alternera.Licensing.feature_enabled?(:test_staleness) do
      false
    else
      Logger.warning("[TestsListTab] #{context} blocked: :test_staleness feature not licensed")
      true
    end
  end

  defp staleness_blocked?(socket, context) do
    cond do
      not Alternera.Licensing.feature_enabled?(:test_staleness) ->
        Logger.warning("[TestsListTab] #{context} blocked: :test_staleness feature not licensed")
        true

      not Alternera.Settings.staleness_enabled?(socket.assigns.tenant_id, :mocks) ->
        Logger.warning("[TestsListTab] #{context} blocked: mock staleness checks are off")
        true

      true ->
        false
    end
  end

  defp staleness_blocked_message(socket) do
    if Alternera.Settings.staleness_enabled?(socket.assigns.tenant_id, :mocks),
      do: "Test staleness checks are not available",
      else: "Staleness checks for mocks are off in this tenant's settings"
  end

  defp do_apply_headers_only(
         socket,
         candidate_id,
         test_id,
         current_user,
         tenant_id,
         skipped_headers
       ) do
    alias Alternera.Testing.TestUpdateCandidate

    candidate =
      Ash.get!(TestUpdateCandidate, candidate_id, actor: current_user, tenant: tenant_id)

    exchange =
      Ash.get!(Alternera.Proxy.HttpExchange, candidate.exchange_id,
        actor: current_user,
        tenant: tenant_id
      )

    base = review_base_test(socket, test_id)

    case Review.write_test(
           base,
           Review.attrs_for(:headers, exchange, base, candidate, skipped_headers),
           update_review_opts(socket, candidate, :accepted_headers)
         ) do
      {:ok, _updated_test} ->
        # Headers only. Body and status changes stay on screen — this no longer
        # stamps the candidate or closes the modal.

        {:noreply, refresh_diff_modal(socket, true)}

      {:error, {:stale, fresh, by}} ->
        {:noreply, review_stale(socket, fresh, by)}

      {:error, error} ->
        Logger.error("Failed to apply headers update: #{inspect(error)}")
        send(self(), {:tests_list_tab_notify, :error, "Failed to apply headers update"})
        {:noreply, socket}
    end
  end

  defp run_probe_task(test_id, tenant_id, current_user, liveview_pid, component_id) do
    case Ash.get(Test, test_id, actor: current_user, tenant: tenant_id) do
      {:ok, test} ->
        case ProbeExecutor.execute(test, tenant_id, triggered_by: :manual, actor: current_user) do
          {:ok, execution} ->
            send(liveview_pid, {:tests_list_probe_complete, component_id, test_id, execution})

          {:error, error} ->
            send(liveview_pid, {:tests_list_probe_error, component_id, test_id, error})
        end

      {:error, error} ->
        Logger.warning(
          "[TestsListTab] Failed to load test for probe #{test_id}: #{inspect(error)}"
        )

        send(liveview_pid, {:tests_list_probe_error, component_id, test_id, :not_found})
    end
  end

  defp body_ignore_rule_key("value_changes"), do: "ignore_value_changes"
  defp body_ignore_rule_key("structural_changes"), do: "ignore_structural_changes"
  defp body_ignore_rule_key("array_length_changes"), do: "ignore_array_length_changes"
  defp body_ignore_rule_key("whitespace"), do: "ignore_whitespace"
  defp body_ignore_rule_key(_), do: "ignore_all"

  defp force_restream_test(socket, test_id) do
    socket = maybe_update_labels_view(socket, test_id)

    if Map.has_key?(socket.assigns, :streams) do
      restream_test_into_list(socket, test_id)
    else
      socket
    end
  end

  defp maybe_update_labels_view(socket, test_id) do
    if socket.assigns.view_mode == :labels do
      tenant_id = socket.assigns.tenant_id
      current_user = socket.assigns.current_user

      # `:update_candidates` must be loaded here: this replaces the tree's test
      # struct wholesale, and the expanded row only renders "Updates Available"
      # when the relationship is loaded. Without it, any restream of an expanded
      # row (a second staleness check, a probe, an execution) silently hides
      # still-pending candidates while the Update badge stays lit. The table-view
      # path (`restream_test_into_list/2`) already loads them.
      case Ash.get(Test, test_id,
             actor: current_user,
             tenant: tenant_id,
             load: [:match_count, :last_execution_result, :update_candidates]
           ) do
        {:ok, updated_test} ->
          updated_tests =
            Enum.map(socket.assigns[:labels_view_tests] || [], fn t ->
              if t.id == test_id, do: updated_test, else: t
            end)

          socket
          |> assign(:labels_view_tests, updated_tests)
          |> sync_review_scopes(updated_test)
          |> put_tree_test(updated_test)

        _ ->
          socket |> load_labels_view_tests() |> build_labels_tree()
      end
    else
      socket
    end
  end

  # A narrowed tree is built again: the test may no longer be one it shows.
  defp put_tree_test(%{assigns: %{show_only: nil}} = socket, test) do
    update_fn = fn t -> if t.id == test.id, do: test, else: t end
    tree = update_tree_test(socket.assigns[:labels_tree] || [], update_fn)
    assign(socket, :labels_tree, tree)
  end

  defp put_tree_test(socket, _test), do: build_labels_tree(socket)

  defp restream_test_into_list(socket, test_id) do
    tenant_id = socket.assigns.tenant_id
    current_user = socket.assigns.current_user

    case Test
         |> Ash.Query.for_read(:read, %{}, tenant: tenant_id)
         |> Ash.Query.filter(id == ^test_id)
         |> Ash.Query.load([:match_count, :update_candidates, :last_execution_result])
         |> Ash.Query.select([
           :id,
           :name,
           :description,
           :type,
           :enabled,
           :priority,
           :update_available,
           :last_staleness_check_at,
           :inserted_at,
           :updated_at,
           :conditions,
           :assertions,
           :status_code,
           :response_content_type,
           :response_body_size,
           :response_delay_ms,
           :ignored_diff_patterns,
           :labels
         ])
         |> Ash.read_one(actor: current_user, tenant: tenant_id) do
      {:ok, test} when not is_nil(test) ->
        socket
        |> sync_review_scopes(test)
        |> stream_insert(:tests, test)

      _ ->
        socket
    end
  end

  # LiveView renders a page twice, for the HTML and again on the socket, and
  # the two share nothing. The list is read once: the dead render shows the
  # loading state, and the connected mount sends itself `initial_load` so its
  # first reply goes out without waiting for the queries.
  defp start_initial_load(socket) do
    if connected?(socket),
      do: send_update(self(), __MODULE__, id: socket.assigns.id, initial_load: true)

    assign(socket, :list_loading, true)
  end

  defp load_tests(socket) do
    socket =
      socket |> assign(:list_loading, false) |> load_drafts() |> track_shown_list()

    if socket.assigns.view_mode == :labels do
      maybe_load_labels_view(socket)
    else
      load_tests_table(socket)
    end
  end

  # ── the live list (spec 061, `ListChanges`) ──────────────────────────────

  # The gathering timer fired: reload what is shown, then mark, pulse, chip
  # and toast the batch.
  defp apply_list_changes(socket) do
    ListChanges.reload_and_apply(socket,
      noun: "test",
      reload: &load_tests/1,
      visible_ids: &on_page_test_ids/1,
      tree: &shown_tree/1
    )
  end

  # What the tab shows: the table's page, or every test in the tree, which
  # Show only may have narrowed.
  defp on_page_test_ids(%{assigns: assigns}) do
    case assigns do
      %{view_mode: :labels, show_only: nil} ->
        MapSet.new(assigns.labels_view_tests, &to_string(&1.id))

      %{view_mode: :labels} ->
        MapSet.new(AlterneraExpandableTree.leaf_ids(assigns.labels_tree))

      _ ->
        assigns.page_test_ids
    end
  end

  # The labels tree, for the pulse of a collapsed group; nil in the table.
  defp shown_tree(%{assigns: %{view_mode: :labels, labels_tree: tree}}), do: tree
  defp shown_tree(_socket), do: nil

  # The chip's link to a test: the editor on this page, with the list's own
  # params (view, filters, a per-tab tenant) kept, as the row menu's Edit does.
  defp edit_test_path(url_params, id),
    do: "/tests/#{id}/edit?" <> URI.encode_query(Map.delete(url_params || %{}, "id"))

  # The "not on this page" chip is about the list as it was shown: a load
  # for another page, sort, filter or view starts it afresh. The batch's own
  # reload shows the same list and keeps it.
  defp track_shown_list(socket) do
    shown =
      Map.take(socket.assigns, [
        :tenant_id,
        :test_type,
        :view_mode,
        :sort_field,
        :sort_direction,
        :filters,
        :label_filters,
        :current_page,
        :group_by_keys
      ])

    socket =
      if socket.assigns.list_changes_shown in [nil, shown],
        do: socket,
        else: ListChanges.reset_off_page(socket)

    assign(socket, :list_changes_shown, shown)
  end

  # What a write from this tab puts in its changeset context, so the tab does
  # not mark its own change as someone else's (`Changes.Meta`). A component
  # runs in its LiveView's process.
  defp change_origin, do: %{change_origin: self()}

  # The tests with unsaved changes in a shared draft (feature 055), by id:
  # the Draft badge and its Discard.
  defp load_drafts(socket) do
    drafts =
      case socket.assigns[:tenant_id] do
        nil -> %{}
        tenant_id -> Sessions.drafts(tenant_id, :test)
      end

    assign(socket, :test_drafts, drafts)
  end

  @doc false
  def draft_title(draft) do
    by = "Unsaved changes by #{draft.last_editor || "someone"}"

    case Map.get(draft, :editing, []) do
      [] -> by
      names -> by <> "; " <> Enum.join(names, ", ") <> " editing"
    end
  end

  defp load_tests_table(socket) do
    tenant_id = socket.assigns.tenant_id
    current_user = socket.assigns.current_user
    filters = socket.assigns.filters
    per_page = socket.assigns.per_page
    sort_field = socket.assigns.sort_field
    sort_direction = socket.assigns.sort_direction
    test_type = socket.assigns.test_type

    label_filters = socket.assigns.label_filters

    filtered_query =
      Test
      |> apply_query_filters(filters)
      |> filter_by_test_type(test_type)
      |> maybe_filter_by_labels(label_filters)

    socket =
      socket |> assign_views(read_view_rows(filtered_query, socket)) |> drop_empty_view()

    base_query = in_view(filtered_query, socket.assigns)
    total_count = view_size(socket.assigns)
    total_pages = if total_count > 0, do: ceil(total_count / per_page), else: 1

    # The page can come from the URL, so it may point past the end after tests
    # were deleted or a link was shared; show the last page rather than none.
    page = socket.assigns.current_page |> max(1) |> min(total_pages)
    offset = (page - 1) * per_page

    paginated_query =
      base_query
      |> Ash.Query.sort([{sort_field, sort_direction}])
      |> Ash.Query.offset(offset)
      |> Ash.Query.limit(per_page)
      # Note: Removed :update_candidates from load - it contains large response_diff data
      # The update_available flag is sufficient for the list view badge
      # update_candidates are loaded on-demand when row is expanded via force_restream_test
      |> Ash.Query.load([:match_count, :last_execution_result])
      |> Ash.Query.select([
        :id,
        :name,
        :description,
        :type,
        :enabled,
        :priority,
        :update_available,
        :last_staleness_check_at,
        :inserted_at,
        :updated_at,
        :conditions,
        :assertions,
        :status_code,
        :response_content_type,
        :response_body_size,
        :response_delay_ms,
        :ignored_diff_patterns,
        :query_params,
        :labels
      ])

    tests =
      case Ash.read(paginated_query, actor: current_user, tenant: tenant_id) do
        {:ok, results} ->
          results

        {:error, error} ->
          Logger.error("Failed to load tests: #{inspect(error)}")
          []
      end

    # Prune the expanded rows to this page and republish them to the URL, then
    # load the detail those rows render. Both must happen BEFORE the stream
    # reset below: a stream_insert after a reset appends, which would drop the
    # expanded rows to the bottom of the list.
    socket = sync_expanded_rows(socket, tests)
    tests = load_candidates_for_expanded(socket, tests)

    socket
    |> stream(:tests, tests, reset: true)
    |> assign(:current_page, page)
    |> assign(:total_count, total_count)
    |> assign(:displayed_count, length(tests))
    |> assign(:page_test_ids, MapSet.new(tests, &to_string(&1.id)))
    |> assign(:total_pages, total_pages)
    |> assign_updates_scope(tests)
    |> assign_failures_scope(tests)
  end

  # Keeps `expanded_rows` to the ids actually on the page and publishes the
  # pruned set, so the URL mirrors the visible table instead of accumulating ids
  # from earlier pages and filters. Also loads the executions the expanded panel
  # renders, which is what restores a row expanded from the URL.
  defp sync_expanded_rows(socket, tests) do
    loaded = MapSet.new(tests, &to_string(&1.id))
    expanded = ExpansionIds.resolve(socket.assigns.expanded_rows, loaded)

    notify_row_expansion(expanded)

    socket = assign(socket, :expanded_rows, expanded)

    Enum.reduce(expanded, socket, fn test_id, acc ->
      if Map.has_key?(acc.assigns.test_executions, test_id) do
        acc
      else
        load_test_executions(acc, test_id)
      end
    end)
  end

  # Loads `update_candidates` for the expanded rows (the paginated list query
  # deliberately skips them — they carry large diffs) and merges them into the
  # list before it is streamed.
  defp load_candidates_for_expanded(socket, tests) do
    expanded = socket.assigns.expanded_rows

    if MapSet.size(expanded) == 0 do
      tests
    else
      candidates_by_id = fetch_update_candidates(socket, MapSet.to_list(expanded))

      Enum.map(tests, fn test ->
        case Map.fetch(candidates_by_id, to_string(test.id)) do
          {:ok, candidates} -> %{test | update_candidates: candidates}
          :error -> test
        end
      end)
    end
  end

  defp fetch_update_candidates(socket, test_ids) do
    case Test
         |> Ash.Query.filter(id in ^test_ids)
         |> Ash.Query.load([:update_candidates])
         |> Ash.read(actor: socket.assigns.current_user, tenant: socket.assigns.tenant_id) do
      {:ok, loaded} ->
        Map.new(loaded, &{to_string(&1.id), &1.update_candidates})

      {:error, error} ->
        Logger.error(
          "[TestsListTab] Failed to load update candidates for expanded rows: #{inspect(error)}"
        )

        %{}
    end
  end

  defp apply_query_filters(query, filters) do
    query
    |> maybe_filter_by_name(filters["name"])
    |> maybe_filter_by_enabled(filters["enabled"])
    |> maybe_filter_by_priority(filters["priority"])
    |> maybe_filter_by_type(filters["type"])
  end

  defp maybe_filter_by_labels(query, filters) when map_size(filters) == 0, do: query

  defp maybe_filter_by_labels(query, label_filters) do
    Enum.reduce(label_filters, query, fn {key, value}, q ->
      Ash.Query.filter(q, fragment("?->? = ?", labels, ^key, ^value))
    end)
  end

  defp maybe_filter_by_name(query, nil), do: query
  defp maybe_filter_by_name(query, ""), do: query

  defp maybe_filter_by_name(query, name) do
    search_term = "%#{name}%"

    Ash.Query.filter(
      query,
      ilike(name, ^search_term) or ilike(description, ^search_term) or
        fragment(
          "EXISTS (SELECT 1 FROM jsonb_each_text(?) jt WHERE jt.key ILIKE ? OR jt.value ILIKE ?)",
          labels,
          ^search_term,
          ^search_term
        )
    )
  end

  defp filter_by_test_type(query, types) when is_list(types) do
    Ash.Query.filter(query, type in ^types)
  end

  defp filter_by_test_type(query, type) when is_atom(type) do
    Ash.Query.filter(query, type == ^type)
  end

  defp maybe_filter_by_enabled(query, "all"), do: query
  defp maybe_filter_by_enabled(query, nil), do: query
  defp maybe_filter_by_enabled(query, "enabled"), do: Ash.Query.filter(query, enabled == true)
  defp maybe_filter_by_enabled(query, "disabled"), do: Ash.Query.filter(query, enabled == false)
  defp maybe_filter_by_enabled(query, _), do: query

  defp maybe_filter_by_priority(query, "all"), do: query
  defp maybe_filter_by_priority(query, nil), do: query
  defp maybe_filter_by_priority(query, "high"), do: Ash.Query.filter(query, priority <= 50)

  defp maybe_filter_by_priority(query, "normal"),
    do: Ash.Query.filter(query, priority > 50 and priority <= 150)

  defp maybe_filter_by_priority(query, "low"), do: Ash.Query.filter(query, priority > 150)
  defp maybe_filter_by_priority(query, _), do: query

  defp maybe_filter_by_type(query, "all"), do: query
  defp maybe_filter_by_type(query, nil), do: query
  defp maybe_filter_by_type(query, "mock"), do: Ash.Query.filter(query, type == :mock)
  defp maybe_filter_by_type(query, "spy"), do: Ash.Query.filter(query, type == :spy)
  defp maybe_filter_by_type(query, _), do: query

  defp notify_group_by_changed(socket) do
    send(self(), {:tests_list_tab_group_by_changed, socket.assigns.group_by_keys})
  end

  # Publishes the expanded rows to the parent so they land in the URL.
  defp notify_row_expansion(expanded_rows) do
    send(self(), {:row_expansion_changed, @row_expanded_param, expanded_rows})
  end

  defp count_active_filters(filters) do
    Enum.count(filters, fn {key, value} ->
      key not in ["row_limit"] and value not in [nil, "", "all", []]
    end)
  end

  defp maybe_load_labels_view(socket) do
    case socket.assigns.view_mode do
      :labels ->
        socket
        |> track_shown_list()
        |> load_available_label_keys()
        |> maybe_set_default_group_keys()
        |> load_labels_view_tests()
        |> build_labels_tree()
        |> reload_candidates_for_expanded_rows()

      :table ->
        load_tests(socket)
    end
  end

  defp load_available_label_keys(socket) do
    tenant_id = socket.assigns.tenant_id
    current_user = socket.assigns.current_user

    # Query label keys across all test types so organize-by is consistent across tabs
    try do
      tests =
        Test
        |> Ash.Query.select([:labels])
        |> Ash.read!(actor: current_user, tenant: tenant_id)

      label_keys =
        tests
        |> Enum.flat_map(fn test -> Map.keys(test.labels || %{}) end)
        |> Enum.uniq()
        |> Enum.sort()

      assign(socket, :available_label_keys, label_keys)
    rescue
      e ->
        Logger.error("[TestsListTab] Failed to load label keys: #{inspect(e)}")
        assign(socket, :available_label_keys, [])
    end
  end

  defp maybe_set_default_group_keys(socket) do
    cond do
      Map.get(socket.assigns, :group_by_keys_initialized, false) ->
        socket

      socket.assigns.group_by_keys != [] ->
        socket

      socket.assigns.available_label_keys == [] ->
        socket

      true ->
        available = socket.assigns.available_label_keys

        # Use tenant default organize-by keys if configured, filtering to available keys
        tenant_defaults =
          Alternera.Settings.get_default_test_organize_by(socket.assigns.tenant_id)

        default_keys =
          tenant_defaults
          |> Enum.filter(&(&1 in available))

        default_keys =
          if default_keys == [] do
            # Fallback: group by "host" if available, otherwise first key
            if "host" in available, do: ["host"], else: [hd(available)]
          else
            default_keys
          end

        socket
        |> assign(:group_by_keys, default_keys)
        |> assign(:group_by_keys_initialized, true)
    end
  end

  defp load_labels_view_tests(socket) do
    tenant_id = socket.assigns.tenant_id
    current_user = socket.assigns.current_user
    filters = socket.assigns.filters
    sort_field = socket.assigns.sort_field
    sort_direction = socket.assigns.sort_direction
    test_type = socket.assigns.test_type
    label_filters = socket.assigns.label_filters

    query =
      Test
      |> apply_query_filters(filters)
      |> filter_by_test_type(test_type)
      |> maybe_filter_by_labels(label_filters)
      |> Ash.Query.sort([{sort_field, sort_direction}])
      |> Ash.Query.load([:match_count, :last_execution_result])
      |> Ash.Query.select([
        :id,
        :name,
        :description,
        :type,
        :enabled,
        :priority,
        :update_available,
        :labels,
        :status_code,
        :conditions,
        # What an expanded test's panel shows (`test_details/1`).
        :assertions,
        :response_content_type,
        :response_body_size,
        :response_delay_ms,
        :inserted_at,
        :updated_at,
        # These records feed the node bulk DELETE, whose destroy hook reclaims
        # a file-backed body only if the path was selected — otherwise it
        # silently leaks the file.
        :response_body_file_path
      ])

    tests =
      case Ash.read(query, actor: current_user, tenant: tenant_id) do
        {:ok, results} ->
          results

        {:error, error} ->
          Logger.error("[TestsListTab] Failed to load tests for labels view: #{inspect(error)}")
          []
      end

    socket
    |> assign(:labels_view_tests, tests)
    |> assign(:displayed_count, length(tests))
    |> assign(:total_count, length(tests))
    |> assign_updates_scope(tests)
    |> assign_failures_scope(tests)
    |> assign_views(tests)
  end

  defp load_tree_test_with_candidates(socket, test_id) do
    tenant_id = socket.assigns.tenant_id
    current_user = socket.assigns.current_user

    case Test
         |> Ash.Query.filter(id == ^test_id)
         |> Ash.Query.load([:update_candidates])
         |> Ash.read_one(actor: current_user, tenant: tenant_id) do
      {:ok, loaded_test} when not is_nil(loaded_test) ->
        # Update the test in both labels_view_tests and the tree structure
        update_fn = fn t ->
          if to_string(t.id) == to_string(test_id) do
            %{t | update_candidates: loaded_test.update_candidates}
          else
            t
          end
        end

        tests = Enum.map(socket.assigns[:labels_view_tests] || [], update_fn)
        tree = update_tree_test(socket.assigns[:labels_tree] || [], update_fn)

        socket
        |> assign(:labels_view_tests, tests)
        |> assign(:labels_tree, tree)

      _ ->
        socket
    end
  end

  defp update_tree_test(tree, update_fn) do
    Enum.map(tree, fn
      {:test, test, path} ->
        {:test, update_fn.(test), path}

      {:group, group} ->
        {:group, %{group | children: update_tree_test(group.children, update_fn)}}

      other ->
        other
    end)
  end

  defp build_labels_tree(socket) do
    tests = socket.assigns[:labels_view_tests] || []
    group_by_keys = socket.assigns.group_by_keys

    tree =
      if group_by_keys == [] do
        # No grouping - just show all tests flat with paths
        tests
        |> Enum.with_index()
        |> Enum.map(fn {test, idx} -> {:test, test, "t#{idx}"} end)
      else
        build_tree_level(tests, group_by_keys, [])
      end

    narrow_tree(socket, tree)
  end

  # The quick filters by their name in the address and in `show_only`.
  @views %{
    "failing" => :failing,
    "updates" => :updates,
    "drafts" => :drafts,
    "disabled" => :disabled
  }

  defp parse_view(kind), do: @views[kind]

  # The tests of each quick filter, by id, among all that match the other
  # filters: the latest run failed, an update waits, unsaved edits, switched
  # off.
  defp assign_views(socket, tests) do
    empty = Map.new([:all | Map.values(@views)], &{&1, MapSet.new()})
    drafts = socket.assigns.test_drafts

    views =
      Enum.reduce(tests, empty, fn test, views ->
        put_in_views(views, test, drafts)
      end)

    socket |> assign(:test_views, views) |> publish_views()
  end

  defp put_in_views(views, test, drafts) do
    id = to_string(test.id)

    Map.new(views, fn {view, ids} ->
      if view == :all or in_view?(view, test, drafts),
        do: {view, MapSet.put(ids, id)},
        else: {view, MapSet.delete(ids, id)}
    end)
  end

  defp in_view?(:failing, test, _drafts), do: failing?(test)
  defp in_view?(:updates, test, _drafts), do: test.update_available == true
  defp in_view?(:drafts, test, drafts), do: Map.has_key?(drafts, to_string(test.id))
  defp in_view?(:disabled, test, _drafts), do: test.enabled == false

  # A test read again on its own is counted where it now belongs, if it is
  # one the counts are about.
  defp sync_views(%{assigns: %{test_views: %{all: all} = views}} = socket, test) do
    if MapSet.member?(all, to_string(test.id)),
      do:
        socket
        |> assign(:test_views, put_in_views(views, test, socket.assigns.test_drafts))
        |> publish_views(),
      else: socket
  end

  defp sync_views(socket, _test), do: socket

  # The page draws the quick filters, so it is told their counts and which
  # one is in use, when either changed.
  defp publish_views(%{assigns: %{test_views: nil}} = socket), do: socket

  defp publish_views(%{assigns: %{test_views: views, show_only: only}} = socket) do
    published = {Map.new(views, fn {view, ids} -> {view, MapSet.size(ids)} end), only}

    if published != socket.assigns.views_published do
      {counts, only} = published
      send(self(), {:tests_list_tab_views_changed, socket.assigns.id, counts, only})
    end

    assign(socket, :views_published, published)
  end

  # What the table needs of every matching test, not just the page's, to
  # count the quick filters.
  defp read_view_rows(query, socket) do
    query
    |> Ash.Query.select([:id, :enabled, :update_available])
    |> Ash.Query.load(:last_execution_result)
    |> Ash.read(actor: socket.assigns.current_user, tenant: socket.assigns.tenant_id)
    |> case do
      {:ok, rows} ->
        rows

      {:error, error} ->
        Logger.error("[TestsListTab] Failed to count tests: #{inspect(error)}")
        []
    end
  end

  # A quick filter with no test left is taken off rather than show nothing.
  defp drop_empty_view(%{assigns: %{show_only: nil}} = socket), do: socket

  defp drop_empty_view(%{assigns: %{show_only: only, test_views: views}} = socket) do
    if MapSet.size(views[only]) == 0,
      do: socket |> assign(:show_only, nil) |> publish_views(),
      else: socket
  end

  defp in_view(query, %{show_only: nil}), do: query

  defp in_view(query, %{show_only: only, test_views: views}) do
    ids = MapSet.to_list(views[only])
    Ash.Query.filter(query, id in ^ids)
  end

  defp view_size(%{show_only: only, test_views: views}), do: MapSet.size(views[only || :all])

  # `show_only`: the tree keeps the tests of that quick filter. With none
  # left (the last one was fixed) it shows everything again rather than an
  # empty tree.
  defp narrow_tree(%{assigns: %{show_only: only, test_views: views}} = socket, tree)
       when is_nil(only) or is_nil(views),
       do: socket |> assign(:labels_tree, tree) |> publish_views()

  defp narrow_tree(%{assigns: %{show_only: only, test_views: views}} = socket, tree) do
    case AlterneraExpandableTree.prune(tree, &MapSet.member?(views[only], to_string(&1.id))) do
      [] ->
        socket
        |> assign(:show_only, nil)
        |> assign(:labels_tree, tree)
        |> publish_views()
        |> widened()

      narrowed ->
        socket |> assign(:labels_tree, narrowed) |> publish_views()
    end
  end

  # Opens the narrowed tree's groups, or those on `root`'s path, and keeps
  # what was open before the first pick for Show all.
  defp open_narrowed(socket, root) do
    %{labels_expanded: expanded, expanded_before_only: before} = socket.assigns

    opened =
      for path <- AlterneraExpandableTree.group_paths(socket.assigns.labels_tree),
          root == nil or TreePaths.overlap?(path, root),
          into: expanded,
          do: path

    socket |> assign(:expanded_before_only, before || expanded) |> apply_expanded(opened)
  end

  # A quick filter picked in the table opens the way to its tests when the
  # tree comes up.
  defp open_picked_in_table(
         %{assigns: %{view_mode: :labels, show_only: only, expanded_before_only: nil}} = socket
       )
       when only != nil,
       do: open_narrowed(socket, nil)

  defp open_picked_in_table(socket), do: socket

  # The whole tree again, after Show all or when nothing was left to narrow
  # to: what was open before is open, its test rows loaded where closing them
  # meanwhile dropped their executions, and the "not on this page" chip,
  # which was about the narrowed tree, starts afresh.
  defp widened(socket) do
    before = socket.assigns.expanded_before_only
    socket = socket |> assign(:expanded_before_only, nil) |> ListChanges.reset_off_page()

    if before,
      do: Enum.reduce(before, apply_expanded(socket, before), &load_restored_path/2),
      else: socket
  end

  defp load_restored_path(path, socket) do
    test_id = find_test_id_for_path(socket.assigns.labels_tree, path)

    if test_id && not Map.has_key?(socket.assigns.test_executions, test_id),
      do: load_expanded_test(socket, test_id),
      else: socket
  end

  # A path is a position, so another grouping gives it to another group. A
  # narrowed tree is opened anew down to what it shows, and Show all then
  # finds every group closed.
  defp regroup(socket, keys) do
    socket =
      socket
      |> assign(:group_by_keys, keys)
      |> assign(:group_by_keys_initialized, true)
      |> build_labels_tree()

    socket =
      if socket.assigns.show_only do
        opened = MapSet.new(AlterneraExpandableTree.group_paths(socket.assigns.labels_tree))
        socket |> assign(:expanded_before_only, MapSet.new()) |> apply_expanded(opened)
      else
        socket
      end

    assign(socket, :leaves_shown, %{})
  end

  defp show_more_leaves(socket, path) do
    %{leaves_shown: shown, labels_tree: tree, labels_expanded: expanded} = socket.assigns

    assign(
      socket,
      :leaves_shown,
      AlterneraExpandableTree.show_more(shown, tree, expanded, path)
    )
  end

  defp count_leaves(tree) do
    Enum.reduce(tree, 0, fn
      {:group, group}, count -> count + group.count
      _leaf, count -> count + 1
    end)
  end

  defp build_tree_level(tests, [], path) do
    tests
    |> Enum.with_index()
    |> Enum.map(fn {test, idx} ->
      node_path = path ++ ["t#{idx}"]
      {:test, test, Enum.join(node_path, ".")}
    end)
  end

  defp build_tree_level(tests, [key | remaining_keys], path) do
    # Group tests by the value of this label key
    {with_key, without_key} =
      Enum.split_with(tests, fn test ->
        labels = test.labels || %{}
        Map.has_key?(labels, key)
      end)

    grouped =
      with_key
      |> Enum.group_by(fn test -> (test.labels || %{})[key] end)
      |> Enum.sort_by(fn {value, _tests} -> value end)
      |> Enum.with_index()
      |> Enum.map(fn {{value, group_tests}, idx} ->
        node_path = path ++ [to_string(idx)]
        path_string = Enum.join(node_path, ".")
        children = build_tree_level(group_tests, remaining_keys, node_path)

        {:group,
         %{
           key: key,
           value: value,
           path: path_string,
           count: length(group_tests),
           children: children
         }}
      end)

    # Add ungrouped tests under "(no label)" if any exist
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

  # -- Node-level bulk actions (tree view) --

  # Collects the test structs under the group node identified by target_path.
  # Paths are positional dot-joined strings, so this snapshots at click time.
  defp collect_subtree_tests(nodes, target_path) do
    Enum.flat_map(nodes, fn
      {:group, group} ->
        cond do
          group.path == target_path ->
            collect_all_tests(group.children)

          String.starts_with?(target_path, group.path <> ".") ->
            collect_subtree_tests(group.children, target_path)

          true ->
            []
        end

      {:test, _test, _path} ->
        []
    end)
  end

  defp collect_all_tests(nodes) do
    Enum.flat_map(nodes, fn
      {:group, group} -> collect_all_tests(group.children)
      {:test, test, _path} -> [test]
    end)
  end

  defp start_node_bulk_update(socket, path, action) when action in [:enable, :disable, :delete] do
    if node_busy?(socket.assigns.node_bulk_running, path) do
      {:noreply, socket}
    else
      tests = collect_subtree_tests(socket.assigns.labels_tree, path)

      cond do
        tests == [] ->
          send(self(), {:tests_list_tab_notify, :info, "No tests in this group"})
          {:noreply, socket}

        action == :enable and Enum.all?(tests, & &1.enabled) ->
          send(self(), {:tests_list_tab_notify, :info, "All tests already enabled"})
          {:noreply, socket}

        action == :disable and not Enum.any?(tests, & &1.enabled) ->
          send(self(), {:tests_list_tab_notify, :info, "All tests already disabled"})
          {:noreply, socket}

        true ->
          opts = %{
            tenant_id: socket.assigns.tenant_id,
            current_user: socket.assigns.current_user,
            liveview_pid: self(),
            component_id: socket.assigns.id
          }

          Task.start(fn -> run_node_bulk_action(tests, path, action, opts) end)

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
  # to the LiveView so the component can clear its busy state.
  #
  # The completion message is sent from `after`, unconditionally: it is the
  # ONLY thing that clears the node's busy flag, so an exit or raise anywhere
  # in here used to leave the node's buttons disabled until remount.
  defp run_node_bulk_action(tests, path, action, opts) do
    total = length(tests)
    outcome = %{total: total, errors: total, warnings: []}

    outcome =
      try do
        result = run_node_bulk(tests, action, opts)
        error_count = result.error_count

        if error_count > 0 do
          Logger.error(
            "[TestsListTab] Node bulk #{action} failed for #{error_count} of #{total} tests (path=#{path}): #{inspect(Enum.take(result.errors || [], 3))}"
          )
        end

        warnings = refresh_matcher_after_bulk(tests, action, opts.tenant_id)
        %{total: total, errors: error_count, warnings: warnings}
      rescue
        e ->
          Logger.error(
            "[TestsListTab] Node bulk #{action} crashed (path=#{path}): #{Exception.message(e)}"
          )

          outcome
      catch
        :exit, reason ->
          Logger.error(
            "[TestsListTab] Node bulk #{action} exited (path=#{path}): #{inspect(reason)}"
          )

          outcome
      end

    send(
      opts.liveview_pid,
      {:tests_list_node_bulk_complete, opts.component_id, path, action, outcome}
    )
  end

  # `matcher_refresh: :deferred` tells each record's after_transaction hook
  # NOT to refresh the matcher — that would cost a full-tenant read (with
  # bodies) plus a tenant UPDATE per row. The hooks still push each record's
  # enabled state into the compiled runtime's overlay, and only for rows that
  # actually wrote: a failed row (policy, validation, stale record) runs no
  # hook, so the overlay cannot drift from the DB.
  defp run_node_bulk(tests, :delete, opts) do
    Ash.bulk_destroy(tests, :destroy, %{},
      actor: opts.current_user,
      tenant: opts.tenant_id,
      context: %{matcher_refresh: :deferred, change_origin: opts.liveview_pid},
      strategy: :stream,
      return_errors?: true
    )
  end

  defp run_node_bulk(tests, action, opts) do
    Ash.bulk_update(tests, :update, %{enabled: action == :enable},
      actor: opts.current_user,
      tenant: opts.tenant_id,
      context: %{matcher_refresh: :deferred, change_origin: opts.liveview_pid},
      strategy: :stream,
      return_records?: false,
      return_errors?: true
    )
  end

  # The single, fenced refresh the per-record hooks deferred to — from the
  # tenant id this LiveView KNOWS, never from a record's `tenant_id`, which the
  # tree view's select does not load. Returns the operator-facing warnings the
  # single-row toggle would have shown: a STATIC compiled version ignores
  # runtime toggles entirely, so "Disabled N tests" would otherwise be a green
  # toast over a module still serving all N.
  defp refresh_matcher_after_bulk(tests, action, tenant_id) do
    TestMatcher.invalidate_for_tenant(tenant_id)

    if action in [:enable, :disable] do
      tests
      |> Enum.map(& &1.type)
      |> Enum.uniq()
      |> Enum.flat_map(fn type ->
        case TestsStorage.active_version_static(tenant_id, type) do
          {:static, version} ->
            [AlterneraWeb.TestsLive.static_version_toggle_warning(type, version)]

          :runtime_toggled ->
            []
        end
      end)
    else
      []
    end
  end

  # What an expanded test's panel shows of its runs (`test_details/1`):
  # `recent`, its newest #{@recent_executions} executions however old as
  # display rows (masked here, so nothing unmasked is held), or `:error`;
  # and `activity`, the last day's counts per hour (`TestActivity.hourly/3`).
  # Reloaded on every new execution of the test; the day's counts at most
  # every #{@activity_refresh_ms} ms of them, as a busy mock sends many.
  defp load_test_executions(socket, test_id) do
    previous = Map.get(socket.assigns.test_executions, test_id)
    now = System.monotonic_time(:millisecond)

    {activity, counted_at} =
      case previous do
        %{activity: {:ok, _} = activity, counted_at: at} when now - at < @activity_refresh_ms ->
          {activity, at}

        _other ->
          {TestActivity.hourly(socket.assigns.tenant_id, test_id), now}
      end

    entry = %{
      recent: load_recent_executions(socket, test_id),
      activity: activity,
      counted_at: counted_at
    }

    assign(socket, :test_executions, Map.put(socket.assigns.test_executions, test_id, entry))
  end

  defp load_recent_executions(socket, test_id) do
    %{tenant_id: tenant_id, current_user: current_user, masking_scope: scope} = socket.assigns

    TestExecution
    |> TrafficQuery.all_history("newest executions of one test, however old")
    |> Ash.Query.for_read(:read, %{}, actor: current_user, tenant: tenant_id)
    |> Ash.Query.filter(test_id == ^test_id)
    |> Ash.Query.sort(id: :desc)
    |> Ash.Query.limit(@recent_executions)
    |> Ash.Query.select([
      :id,
      :execution_result,
      :triggered_by,
      :inserted_at,
      :failure_reason,
      :assertion_results,
      :request_snapshot,
      :matching_duration_us,
      :execution_duration_us
    ])
    |> Ash.read()
    |> case do
      {:ok, executions} ->
        Enum.map(executions, &execution_row(&1, scope))

      {:error, error} ->
        Logger.error(
          "[TestsListTab] Failed to load executions for test #{test_id}: #{inspect(error)}"
        )

        :error
    end
  end

  # One recent execution as the panel shows it, its request and failure
  # reason masked for the viewer as the Executions tab masks them.
  defp execution_row(execution, scope) do
    request = TestDisplayMasking.snapshot(execution.request_snapshot || %{}, scope)

    %{
      id: execution.id,
      inserted_at: execution.inserted_at,
      result: execution.execution_result,
      triggered_by: execution.triggered_by,
      request: request_line(request),
      reason: TestDisplayMasking.failure_reason(execution, scope),
      duration_us: TestExecutionComponents.total_duration_us(execution)
    }
  end

  # The method and path of a stored request snapshot; read back from the
  # database its keys are strings, built in memory atoms.
  defp request_line(snapshot) do
    [snapshot_field(snapshot, :method), snapshot_field(snapshot, :path)]
    |> Enum.reject(&(&1 in [nil, ""]))
    |> Enum.join(" ")
  end

  defp snapshot_field(snapshot, key),
    do: Map.get(snapshot, to_string(key), Map.get(snapshot, key))

  @sort_fields ~w(name priority type enabled match_count inserted_at)a

  defp parse_sort_field(nil), do: :priority
  defp parse_sort_field(""), do: :priority

  defp parse_sort_field(field) when is_binary(field) do
    field_atom = String.to_existing_atom(field)
    if field_atom in @sort_fields, do: field_atom, else: :priority
  rescue
    ArgumentError -> :priority
  end

  defp parse_sort_direction(nil), do: :asc
  defp parse_sort_direction("asc"), do: :asc
  defp parse_sort_direction("desc"), do: :desc
  defp parse_sort_direction(_), do: :asc

  defp load_available_scenarios(socket) do
    tenant_id = socket.assigns.tenant_id
    current_user = socket.assigns.current_user

    try do
      Scenario
      |> Ash.Query.sort(name: :asc)
      |> Ash.read!(actor: current_user, tenant: tenant_id)
      |> Enum.map(fn scenario ->
        %{
          id: scenario.id,
          name: scenario.name,
          enabled: scenario.enabled,
          step_count: length(scenario.steps || [])
        }
      end)
    rescue
      e ->
        Logger.error("Failed to load scenarios: #{inspect(e)}")
        []
    end
  end

  @doc """
  Transforms conditions map into a key-value format suitable for details_kv_list.
  Groups multiple conditions of the same type into lists.
  """
  def conditions_to_kv_list(nil), do: %{}
  def conditions_to_kv_list(%Ash.NotLoaded{}), do: %{}
  def conditions_to_kv_list(conditions) when map_size(conditions) == 0, do: %{}

  def conditions_to_kv_list(conditions) when is_map(conditions) do
    conditions
    |> Enum.map(fn {_key, condition} ->
      {condition_type_label(condition["type"]), format_condition_value(condition)}
    end)
    |> Enum.group_by(fn {type, _value} -> type end, fn {_type, value} -> value end)
    |> Enum.map(fn {type, values} ->
      case values do
        [single] -> {type, single}
        multiple -> {type, multiple}
      end
    end)
    |> Enum.into(%{})
  end

  defp condition_type_label("header"), do: "Header"
  defp condition_type_label("path"), do: "Path"
  defp condition_type_label("method"), do: "Method"
  defp condition_type_label("protocol"), do: "Protocol"
  defp condition_type_label("query"), do: "Query"
  defp condition_type_label("port"), do: "Port"
  defp condition_type_label(type), do: String.capitalize(type || "Unknown")

  defp format_condition_value(%{"type" => "header"} = c),
    do: "#{c["field"]} #{c["operator"]} #{c["value"]}"

  defp format_condition_value(%{"type" => "path"} = c),
    do: "#{c["operator"] || "matches"} #{c["pattern"]}"

  defp format_condition_value(%{"type" => "method"} = c), do: "= #{c["value"]}"
  defp format_condition_value(%{"type" => "protocol"} = c), do: "= #{c["value"]}"

  defp format_condition_value(%{"type" => "query"} = c),
    do: "#{c["field"]} #{c["operator"]} #{c["value"]}"

  defp format_condition_value(%{"type" => "port"} = c),
    do: "#{c["operator"] || "="} #{c["value"]}"

  defp format_condition_value(c), do: c["value"] || c["pattern"] || ""

  def prettify_body(content, headers \\ nil)
  def prettify_body(nil, _), do: nil
  def prettify_body("", _), do: ""

  def prettify_body(content, headers) when is_binary(content) do
    content_type = get_content_type(headers) || ""

    cond do
      JsonFormatter.json_content?(content_type, content) ->
        case JsonFormatter.prettify_json(content) do
          {:ok, prettified} -> prettified
          _ -> content
        end

      XmlFormatter.xml_content?(content_type, content) ->
        case XmlFormatter.prettify_xml(content) do
          {:ok, prettified} -> prettified
          _ -> content
        end

      true ->
        content
    end
  end

  def prettify_body(content, _), do: content

  def get_content_type(nil), do: nil

  def get_content_type(headers) when is_map(headers) do
    headers
    |> Enum.find(fn {k, _v} -> String.downcase(to_string(k)) == "content-type" end)
    |> case do
      {_, v} -> v
      nil -> nil
    end
  end

  def get_content_type(_), do: nil

  attr :nodes, :list, required: true
  attr :expanded, :any, required: true
  attr :myself, :any, required: true
  attr :scenarios_enabled, :boolean, default: false
  attr :mock_staleness, :boolean, default: false
  attr :can_create_test, :boolean, default: false
  attr :staleness_checking, :any, default: MapSet.new()
  attr :node_bulk_running, :any, default: MapSet.new()
  attr :test_executions, :map, default: %{}
  attr :dismissed_changes, :map, default: %{}
  attr :timezone, :string, default: "UTC"
  attr :masking_scope, :any, default: nil
  attr :test_drafts, :map, default: %{}
  attr :change_marks, :map, default: %{}
  attr :update_counts, :map, default: %{}, doc: "pending updates by test id"
  attr :leaves_shown, :map, default: %{}, doc: "`AlterneraExpandableTree.show_more/2`"

  def labels_tree_nodes(assigns) do
    ~H"""
    <.alternera_expandable_tree
      entries={
        tree_entries(
          @nodes,
          @expanded,
          @node_bulk_running,
          @staleness_checking,
          @test_executions,
          @dismissed_changes,
          @change_marks,
          @update_counts,
          @leaves_shown
        )
      }
      renderer={__MODULE__}
      ctx={
        %{
          myself: @myself,
          scenarios_enabled: @scenarios_enabled,
          mock_staleness: @mock_staleness,
          can_create_test: @can_create_test,
          timezone: @timezone,
          masking_scope: @masking_scope,
          drafts: @test_drafts
        }
      }
      target={@myself}
    />
    """
  end

  # A leaf carries only its own slice of the shared sets: a leaf that read
  # `@staleness_checking` or `@test_executions` whole was re-sent whenever
  # any other test's entry in them changed.
  defp tree_entries(
         nodes,
         expanded,
         node_bulk_running,
         staleness_checking,
         test_executions,
         dismissed_changes,
         change_marks,
         update_counts,
         leaves_shown
       ) do
    AlterneraExpandableTree.entries(
      nodes,
      expanded,
      node_bulk_running,
      fn group ->
        %{
          updates: updates_count(group.children, update_counts),
          failures: failures_count(group.children)
        }
      end,
      fn test, expanded? ->
        %{
          staleness_checking?: MapSet.member?(staleness_checking, test.id),
          test_executions: if(expanded?, do: Map.take(test_executions, [test.id]), else: %{}),
          dismissed: if(expanded?, do: Map.get(dismissed_changes, to_string(test.id))),
          # The live list's mark (spec 061): in the leaf's own state, not the
          # shared ctx, so a mark re-sends only its leaf.
          change_mark: change_marks[to_string(test.id)]
        }
      end,
      leaves_shown
    )
  end

  # What the name column holds: the levels, then the records.
  defp tree_title([], noun), do: noun
  defp tree_title(keys, _noun), do: Enum.join(keys, " › ")

  defp unused_group_keys(available_keys, group_by_keys),
    do: Enum.reject(available_keys, &(&1 in group_by_keys))

  @doc false
  def tree_node_badges(assigns), do: ~H""

  @doc false
  def tree_node_status(assigns) do
    ~H"""
    <.tree_cell>
      <.attention_count
        kind={:failing}
        count={@node.failures}
        path={@node.group.path}
        title={"#{@node.failures} mock(s) in this group are failing"}
        target={@ctx.myself}
      />
    </.tree_cell>
    <.tree_cell>
      <.attention_count
        kind={:updates}
        count={@node.updates}
        path={@node.group.path}
        title={"#{@node.updates} update(s) to review in this group"}
        target={@ctx.myself}
      />
    </.tree_cell>
    """
  end

  @doc false
  def tree_node_actions(assigns) do
    ~H"""
    <.tree_cell>
      <.group_enabled_switch
        id={"tests-tree-node-enabled-#{@node.group.path}"}
        node={@node}
        noun="tests"
        enable_event="node_enable_tests"
        disable_event="node_disable_tests"
        target={@ctx.myself}
      />
    </.tree_cell>
    <div class="flex items-center justify-end">
      <.actions_menu
        id={"tests-tree-node-menu-#{@node.group.path}"}
        palette_scope={"#{@node.group.key}: #{@node.group.value}"}
        trigger_class="alternera-icon-btn"
        width="w-64"
      >
        <:trigger>
          <.icon name="hero-ellipsis-vertical" class="h-4 w-4" />
          <span class="sr-only">Actions for group {@node.group.key}: {@node.group.value}</span>
        </:trigger>
        <:group>
          <.group_menu_item
            :if={@node.failures > 0}
            event="node_review_failures"
            target={@ctx.myself}
            path={@node.group.path}
            icon="hero-x-circle"
          >
            Review {@node.failures} failure{if @node.failures == 1, do: "", else: "s"}
          </.group_menu_item>
          <.group_menu_item
            :if={
              @node.updates > 0 and
                Alternera.Licensing.feature_enabled?(:test_staleness)
            }
            event="node_review_updates"
            target={@ctx.myself}
            path={@node.group.path}
            icon="hero-clipboard-document-check"
          >
            Review {@node.updates} update{if @node.updates == 1, do: "", else: "s"}
          </.group_menu_item>
          <.group_menu_item
            :if={@ctx.mock_staleness}
            event="node_check_staleness"
            target={@ctx.myself}
            path={@node.group.path}
            icon="hero-arrow-path-rounded-square"
            running={"staleness" in @node.running}
            disabled={@node.busy?}
          >
            Check staleness of all
          </.group_menu_item>
          <.group_enable_items
            node={@node}
            enable_event="node_enable_tests"
            disable_event="node_disable_tests"
            target={@ctx.myself}
          />
        </:group>
        <:group>
          <.group_menu_item
            event="node_delete_tests"
            target={@ctx.myself}
            path={@node.group.path}
            icon="hero-trash"
            running={"delete" in @node.running}
            disabled={@node.busy?}
            danger
            data-confirm={"Delete all #{@node.group.count} tests under #{@node.group.key}: #{@node.group.value}? This cannot be undone."}
          >
            Delete all {@node.group.count} tests
          </.group_menu_item>
        </:group>
      </.actions_menu>
    </div>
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
      name={@item.name || "Unnamed Test"}
      expand_label={@item.name}
      aria_label={"Test: #{@item.name || "Unnamed Test"}"}
      description={@item.description}
      muted={!@item.enabled}
      change_mark={@state[:change_mark]}
      target={@ctx.myself}
      phx-value-test-id={@item.id}
    >
      <:tag>
        <span class={[
          "flex-shrink-0 inline-flex items-center px-1.5 py-0.5 text-[10px] font-semibold rounded",
          @item.type == :mock &&
            "alternera-pill-purple",
          @item.type == :spy &&
            "alternera-pill-cyan",
          @item.type not in [:mock, :spy] &&
            "alternera-pill-gray"
        ]}>
          {case @item.type do
            :mock -> "Mock"
            :spy -> "Spy"
            _ -> "?"
          end}
        </span>
      </:tag>
      <:badges>
        <%!-- Unsaved edits in a shared draft (feature 055). --%>
        <span
          :if={draft = (@ctx[:drafts] || %{})[to_string(@item.id)]}
          id={"test-tree-draft-#{@item.id}"}
          title={draft_title(draft)}
          class="alternera-pill alternera-pill-round alternera-pill-amber flex-shrink-0"
        >
          Draft
        </span>
        <span
          :if={@item.match_count && @item.match_count > 0}
          class="alternera-tree-wide text-xs text-gray-600 dark:text-gray-300 tabular-nums flex-shrink-0"
        >
          {@item.match_count} executions
        </span>
      </:badges>
      <:status>
        <.tree_cell>
          <button
            :if={failing?(@item)}
            type="button"
            phx-click="show_latest_execution"
            phx-target={@ctx.myself}
            phx-value-test-id={@item.id}
            aria-label={"View latest execution: #{@item.name}"}
            class={[
              "alternera-pill cursor-pointer gap-1 px-1.5 hover:opacity-80",
              if(@item.last_execution_result == :error,
                do: "alternera-pill-fuchsia",
                else: "alternera-pill-orange"
              )
            ]}
            title="View latest execution details"
          >
            <.icon name="hero-x-circle" class="w-3 h-3" />
            {if @item.last_execution_result == :error, do: "Error", else: "Failed"}
          </button>
        </.tree_cell>
        <.tree_cell>
          <span
            :if={@item.update_available}
            class="alternera-pill alternera-pill-yellow gap-1 px-1.5"
            title="Update available - newer exchange found"
          >
            <.icon name="hero-exclamation-circle" class="w-3 h-3" />Update
          </span>
        </.tree_cell>
      </:status>
      <:switch>
        <.switch_button
          id={"test-tree-toggle-#{@item.id}"}
          checked={@item.enabled}
          phx-click="toggle_enabled"
          phx-target={@ctx.myself}
          phx-value-test-id={@item.id}
          aria-label={"Test on: #{@item.name || "Unnamed Test"}"}
          palette_label={"#{if @item.enabled, do: "Disable", else: "Enable"} test: #{@item.name || "Unnamed Test"}"}
          title={if @item.enabled, do: "On", else: "Off"}
        />
      </:switch>
      <:actions>
        <button
          type="button"
          phx-click="edit_test"
          phx-target={@ctx.myself}
          phx-value-test-id={@item.id}
          aria-label={"Edit test: #{@item.name}"}
          class="alternera-icon-btn"
          title="Edit"
        >
          <.icon name="hero-pencil" class="h-4 w-4" />
        </button>
        <.actions_menu
          id={"test-tree-menu-#{@item.id}"}
          palette_scope={@item.name || "Unnamed Test"}
          trigger_class="alternera-icon-btn"
        >
          <:trigger>
            <.icon name="hero-ellipsis-vertical" class="h-4 w-4" />
            <span class="sr-only">Actions: {@item.name || "Unnamed Test"}</span>
          </:trigger>
          <:group :if={
            Alternera.Licensing.feature_enabled?(:version_history) or
              (@item.type == :mock and @ctx.mock_staleness) or @ctx.scenarios_enabled
          }>
            <button
              :if={Alternera.Licensing.feature_enabled?(:version_history)}
              type="button"
              phx-click="show_history"
              phx-target={@ctx.myself}
              phx-value-test-id={@item.id}
              class="alternera-menu-item gap-2"
            >
              <.icon name="hero-clock" class="h-4 w-4" /> <span>Version history</span>
            </button>
            <button
              :if={@item.type == :mock and @ctx.mock_staleness}
              type="button"
              phx-click="check_staleness"
              phx-target={@ctx.myself}
              phx-value-test-id={@item.id}
              disabled={@state.staleness_checking?}
              class="alternera-menu-item gap-2 disabled:opacity-60"
            >
              <.icon
                name="hero-arrow-path-rounded-square"
                class={["h-4 w-4", @state.staleness_checking? && "animate-spin"]}
              />
              <span>Check staleness</span>
            </button>
            <button
              :if={@ctx.scenarios_enabled}
              type="button"
              phx-click="show_add_to_scenario"
              phx-target={@ctx.myself}
              phx-value-test-id={@item.id}
              class="alternera-menu-item gap-2"
            >
              <.icon name="hero-plus-circle" class="h-4 w-4" /> <span>Add to scenario</span>
            </button>
          </:group>
          <:group>
            <button
              type="button"
              phx-click="delete_test"
              phx-target={@ctx.myself}
              phx-value-test-id={@item.id}
              data-confirm="Are you sure you want to delete this test?"
              class="alternera-menu-item alternera-menu-item-danger gap-2"
            >
              <.icon name="hero-trash" class="h-4 w-4" /> <span>Delete</span>
            </button>
          </:group>
        </.actions_menu>
      </:actions>
      <.test_details
        test={@item}
        myself={@ctx.myself}
        executions={Map.get(@state.test_executions, to_string(@item.id))}
        dismissed={@state.dismissed}
        timezone={@ctx.timezone}
        scenarios_enabled={@ctx.scenarios_enabled}
        masking_scope={Map.get(@ctx, :masking_scope)}
        mock_staleness={@ctx.mock_staleness}
        staleness_checking={@state.staleness_checking?}
        can_create_test={Map.get(@ctx, :can_create_test, false)}
      />
    </.tree_leaf_row>
    """
  end

  # A test's expanded panel, the table's and the tree's: what it matches in
  # one line and its actions (buttons, or a menu where the panel is narrow),
  # what needs attention (pending
  # updates, a failing latest run), what it does, its labels, the last
  # day's runs per hour, its newest runs and its id. `executions` is the
  # entry `load_test_executions/2` keeps for the test, nil while unread.
  attr :test, :any, required: true
  attr :myself, :any, required: true
  attr :executions, :any, default: nil
  attr :timezone, :string, default: "UTC"
  attr :scenarios_enabled, :boolean, default: false
  attr :mock_staleness, :boolean, default: false
  attr :staleness_checking, :boolean, default: false, doc: "a staleness check of it is running"
  attr :can_create_test, :boolean, default: false
  attr :masking_scope, :any, default: nil
  attr :dismissed, :any, default: nil
  attr :buttons, :boolean, default: true

  def test_details(assigns) do
    test = assigns.test

    candidates =
      if test.update_available && Ash.Resource.loaded?(test, :update_candidates) &&
           is_list(test.update_candidates),
         do: test.update_candidates,
         else: []

    pending = dedup_pending_candidates(candidates)

    assigns =
      assigns
      |> assign(:actions, if(assigns.buttons, do: test_actions(assigns), else: []))
      |> assign(:matches, test_match_summary(test, assigns.masking_scope))
      |> assign(:pending, pending)
      |> assign(:alike, alike_counts(candidates))
      |> assign(
        :failing,
        test.enabled && Map.get(test, :last_execution_result) in [:error, :failure]
      )

    ~H"""
    <div id={"test-details-#{@test.id}"} class="@container space-y-4">
      <div class="flex flex-wrap items-start justify-between gap-3">
        <div
          id={"test-details-matches-#{@test.id}"}
          class="text-sm text-gray-700 dark:text-gray-300 min-w-0"
        >
          <span class="font-medium">Matches</span>
          <span class="font-mono text-xs">{@matches}</span>
          <span :if={not @test.enabled} class="text-gray-500 dark:text-gray-400">
            · disabled
          </span>
        </div>
        <.detail_actions
          id={"actions_dropdown_#{@test.id}"}
          prefix="test"
          item_id={@test.id}
          palette_scope={@test.name || "Unnamed Test"}
          actions={@actions}
        />
      </div>

      <.callout
        :if={@pending != [] or @failing}
        id={"test-attention-#{@test.id}"}
        kind={:warning}
        size={:sm}
      >
        <:title>Needs attention</:title>
        <div class="space-y-2">
          <div
            :if={@failing}
            id={"test-attention-failing-#{@test.id}"}
            class="flex items-center justify-between gap-3 text-sm"
          >
            <span class="text-gray-700 dark:text-gray-300">
              {if @test.last_execution_result == :error,
                do: "The latest run ended in an error.",
                else: "The latest run failed."}
            </span>
            <button
              type="button"
              data-no-expand
              phx-click="show_latest_execution"
              phx-target={@myself}
              phx-value-test-id={@test.id}
              class="alternera-btn alternera-btn-secondary alternera-btn-xs"
            >
              Open
            </button>
          </div>
          <div
            :for={candidate <- @pending}
            id={"test-attention-update-#{candidate.id}"}
            class="flex items-center justify-between gap-3 text-sm"
          >
            <span
              :if={drift_finding?(candidate)}
              id={"drift-finding-#{candidate.id}"}
              class="text-gray-700 dark:text-gray-300"
            >
              {drift_row_label(candidate.diff_summary)}
            </span>
            <span :if={!drift_finding?(candidate)} class="text-gray-700 dark:text-gray-300">
              Update available · {candidate_change_label(candidate)}
              <%!-- Folded entries: the review steps through each, and the
                   toolbar counts each. --%>
              <span
                :if={alike_count(@alike, candidate) > 1}
                id={"test-attention-alike-#{candidate.id}"}
                class="text-gray-500 dark:text-gray-400"
              >
                · {alike_count(@alike, candidate)} alike
              </span>
            </span>
            <button
              type="button"
              data-no-expand
              phx-click="view_diff"
              phx-target={@myself}
              phx-value-candidate-id={candidate.id}
              phx-value-test-id={@test.id}
              class="alternera-btn alternera-btn-primary alternera-btn-xs"
            >
              Review
            </button>
          </div>
        </div>
      </.callout>

      <div id={"test-details-does-#{@test.id}"} class="text-sm text-gray-700 dark:text-gray-300">
        <span class="font-medium">{if @test.type == :mock, do: "Answers", else: "Checks"}</span>
        <span class="font-mono text-xs">{test_does(@test)}</span>
      </div>

      <.label_filter_chips labels={@test.labels} target={@myself} />

      <.test_day id={"test-day-#{@test.id}"} executions={@executions} timezone={@timezone} />

      <.test_recent
        id={"test-recent-#{@test.id}"}
        test={@test}
        executions={@executions}
        myself={@myself}
        timezone={@timezone}
      />

      <.dismissed_changes_section
        test={@test}
        myself={@myself}
        dismissed={@dismissed}
        timezone={@timezone}
      />

      <div class="flex flex-wrap items-center gap-x-1 text-xs text-gray-600 dark:text-gray-300">
        <span>ID</span>
        <span class="font-mono">{@test.id}</span>
        <.copy_button id={"copy-test-id-#{@test.id}"} text={@test.id} size={:sm} />
        <span :if={created = loaded(@test, :inserted_at)}>
          · Created {FormatHelpers.format_timestamp(created, @timezone)}
        </span>
        <span :if={updated = loaded(@test, :updated_at)}>
          · Updated {FormatHelpers.format_timestamp(updated, @timezone)}
        </span>
      </div>
    </div>
    """
  end

  attr :id, :string, required: true
  attr :executions, :any, required: true
  attr :timezone, :string, required: true

  # The last day's runs: the counts in words, then one bar per hour.
  defp test_day(assigns) do
    ~H"""
    <section id={@id} aria-labelledby={"#{@id}-title"}>
      <h4 id={"#{@id}-title"} class="text-sm font-medium text-gray-700 dark:text-gray-300">
        Last 24 hours
      </h4>
      <%= case @executions do %>
        <% %{activity: {:ok, %{total: 0}}} -> %>
          <p id={"#{@id}-none"} class="mt-1 text-sm text-gray-600 dark:text-gray-300">
            No runs in the last 24 hours.
          </p>
        <% %{activity: {:ok, activity}} -> %>
          <%!-- Tiles beside the chart where the panel has room, above it
               where it has not. --%>
          <div class="mt-2 flex flex-col @3xl:flex-row @3xl:items-end gap-3">
            <div class="flex flex-wrap gap-2">
              <.stat_tile
                id={"#{@id}-total"}
                value={to_string(activity.total)}
                label={if activity.total == 1, do: "run", else: "runs"}
              />
              <.stat_tile
                id={"#{@id}-passed"}
                value={to_string(activity.passed)}
                label="passed"
                note={"#{pass_rate(activity)}%"}
                tone={if activity.passed > 0, do: :pass, else: :neutral}
              />
              <.stat_tile
                id={"#{@id}-failed"}
                value={to_string(activity.failed)}
                label="failed"
                tone={if activity.failed > 0, do: :fail, else: :neutral}
              />
            </div>
            <.hourly_bars
              id={"#{@id}-bars"}
              buckets={test_bar_buckets(activity.buckets, @timezone)}
              label="Runs per hour over the last 24 hours"
              total_word="passed"
              class="flex-1 min-w-0 max-w-xl"
            />
          </div>
        <% %{activity: :error} -> %>
          <p id={"#{@id}-error"} class="mt-1 text-sm text-gray-600 dark:text-gray-300">
            The runs could not be counted.
          </p>
        <% _loading -> %>
          <p class="mt-1 text-sm text-gray-500 dark:text-gray-400">Loading…</p>
      <% end %>
    </section>
    """
  end

  # Whole percent, never rounded up to 100 while anything failed.
  defp pass_rate(%{total: total, passed: passed}) do
    rate = passed * 100 / total
    if passed < total, do: min(floor(rate), 99), else: 100
  end

  defp test_bar_buckets(buckets, timezone) do
    for bucket <- buckets do
      %{
        total: bucket.total,
        failed: bucket.failed,
        title:
          "#{FormatHelpers.format_timestamp(bucket.at, timezone)}: " <>
            "#{bucket.total - bucket.failed} passed, #{bucket.failed} failed"
      }
    end
  end

  attr :id, :string, required: true
  attr :test, :any, required: true
  attr :executions, :any, required: true
  attr :myself, :any, required: true
  attr :timezone, :string, required: true

  # The newest runs, however old: when, the request, the outcome in words
  # (with the failure reason), the time it took, and Open for its details.
  defp test_recent(assigns) do
    ~H"""
    <section id={@id} aria-labelledby={"#{@id}-title"}>
      <div class="flex items-baseline justify-between gap-4">
        <h4 id={"#{@id}-title"} class="text-sm font-medium text-gray-700 dark:text-gray-300">
          Recent executions
        </h4>
        <.link
          id={"#{@id}-all"}
          navigate={all_executions_path(@test)}
          data-no-expand
          class="text-xs text-indigo-600 hover:text-indigo-800 dark:text-indigo-400 dark:hover:text-indigo-300"
        >
          All executions
        </.link>
      </div>
      <%= case @executions do %>
        <% %{recent: :error} -> %>
          <p id={"#{@id}-error"} class="mt-1 text-sm text-gray-600 dark:text-gray-300">
            The executions could not be read.
          </p>
        <% %{recent: []} -> %>
          <p id={"#{@id}-none"} class="mt-1 text-sm text-gray-600 dark:text-gray-300">
            No executions yet.
          </p>
        <% %{recent: recent} -> %>
          <table class="alternera-table alternera-table-compact text-xs mt-1">
            <thead>
              <tr>
                <th>When</th>
                <th>Request</th>
                <th>Outcome</th>
                <th class="text-right">Time</th>
                <th><span class="sr-only">Open</span></th>
              </tr>
            </thead>
            <tbody>
              <tr :for={execution <- recent} id={"#{@id}-execution-#{execution.id}"}>
                <td class="whitespace-nowrap">
                  {FormatHelpers.format_timestamp(execution.inserted_at, @timezone)}
                </td>
                <td class="font-mono max-w-md truncate" title={execution.request}>
                  {execution.request}
                </td>
                <td>
                  <span class="inline-flex items-center gap-2">
                    <.alternera_badge color={outcome_colour(execution.result)}>
                      {outcome_word(execution.result)}
                    </.alternera_badge>
                    <span
                      :if={execution.result != :success and is_binary(execution.reason)}
                      class="truncate max-w-xs text-gray-600 dark:text-gray-300"
                      title={execution.reason}
                    >
                      {execution.reason}
                    </span>
                  </span>
                </td>
                <td class="text-right font-mono whitespace-nowrap">
                  {format_us(execution.duration_us)}
                </td>
                <td class="text-right">
                  <button
                    type="button"
                    id={"#{@id}-open-#{execution.id}"}
                    data-no-expand
                    phx-click="show_execution_details"
                    phx-target={@myself}
                    phx-value-execution-id={execution.id}
                    class="text-indigo-600 hover:text-indigo-800 dark:text-indigo-400 dark:hover:text-indigo-300"
                  >
                    Open
                  </button>
                </td>
              </tr>
            </tbody>
          </table>
        <% _loading -> %>
          <p class="mt-1 text-sm text-gray-500 dark:text-gray-400">Loading…</p>
      <% end %>
    </section>
    """
  end

  # Pass and failure in colour-blind-safe sky and orange (with the word);
  # an error red and a timeout grey, as the list's badges show them.
  defp outcome_colour(:success), do: "sky"
  defp outcome_colour(:failure), do: "orange"
  defp outcome_colour(:error), do: "red"
  defp outcome_colour(_other), do: "gray"

  defp outcome_word(:success), do: "Passed"
  defp outcome_word(:failure), do: "Failed"
  defp outcome_word(:error), do: "Error"
  defp outcome_word(:timeout), do: "Timed out"
  defp outcome_word(_other), do: "Unknown"

  # The Executions tab filtered to the test by name, over the last week.
  defp all_executions_path(test) do
    params =
      [tests_tab: "executions", time_range: "week"] ++
        if(test.name, do: [tests_exec_name: test.name], else: [])

    ~p"/tests?#{params}"
  end

  # The panel's actions as `DetailPanel.detail_actions/1` takes them
  # (`test-details-<key>-<id>` as a button, `test-menu-<key>-<id>` in the
  # menu), each an event of this component. On/off is not among them: it is
  # the row's switch.
  defp test_actions(assigns) do
    %{test: test, myself: myself} = assigns
    on = fn event -> ["phx-click": event, "phx-target": myself, "phx-value-test-id": test.id] end

    [
      %{
        key: "edit",
        label: "Edit",
        icon: "hero-pencil",
        tone: :primary,
        navigate: nil,
        attrs: on.("edit_test")
      },
      Alternera.Licensing.feature_enabled?(:version_history) &&
        %{
          key: "history",
          label: "History",
          icon: "hero-clock",
          tone: :secondary,
          navigate: nil,
          attrs: on.("show_history")
        },
      # A manual run spends the credentials of a matching auth profile, so it
      # needs the role that creates tests.
      (test.type == :probe and assigns.can_create_test) &&
        %{
          key: "run-probe",
          label: "Run Probe",
          icon: "hero-play",
          tone: :secondary,
          navigate: nil,
          attrs: on.("run_probe")
        },
      # Disabled while a check of it runs, as the tree row's icon is: a
      # second click would start a second check.
      (test.type == :mock and assigns.mock_staleness) &&
        %{
          key: "staleness",
          label: if(assigns.staleness_checking, do: "Checking…", else: "Check staleness"),
          icon: "hero-arrow-path-rounded-square",
          tone: :secondary,
          navigate: nil,
          attrs:
            on.("check_staleness") ++
              if(assigns.staleness_checking, do: [disabled: true], else: [])
        },
      assigns.scenarios_enabled &&
        %{
          key: "add-to-scenario",
          label: "Add to scenario",
          icon: "hero-plus-circle",
          tone: :secondary,
          navigate: nil,
          attrs: on.("show_add_to_scenario")
        },
      %{
        key: "delete",
        label: "Delete",
        icon: "hero-trash",
        tone: :danger,
        navigate: nil,
        attrs:
          on.("delete_test") ++ ["data-confirm": "Are you sure you want to delete this test?"]
      }
    ]
    |> Enum.filter(& &1)
  end

  # What the test matches, in one line from its masked conditions: method
  # and path first, "any request" with none.
  defp test_match_summary(test, scope) do
    conditions = test.conditions

    if is_map(conditions) and not is_struct(conditions) and map_size(conditions) > 0 do
      conditions
      |> then(&TestDisplayMasking.typed(&1, scope))
      |> conditions_to_kv_list()
      |> Enum.sort_by(fn {type, _value} -> {condition_rank(type), type} end)
      |> Enum.map_join(" · ", fn {type, value} ->
        "#{type} #{value |> List.wrap() |> Enum.join(", ")}"
      end)
    else
      "any request"
    end
  end

  @condition_order ~w(Method Protocol Port Path Query Header)
  defp condition_rank(type),
    do: Enum.find_index(@condition_order, &(&1 == type)) || length(@condition_order)

  # What a mock answers (status, content type, body size, delay) or how
  # many assertions a spy or probe checks.
  # Every list read selects what this needs, but a field another read left
  # out (`%Ash.NotLoaded{}`) is skipped rather than shown.
  defp test_does(%{type: :mock} = test) do
    [
      loaded(test, :status_code),
      loaded(test, :response_content_type),
      case loaded(test, :response_body_size) do
        size when is_integer(size) and size > 0 -> FormatHelpers.format_bytes(size)
        0 -> "empty body"
        _unknown -> nil
      end,
      case loaded(test, :response_delay_ms) do
        delay when is_integer(delay) and delay > 0 -> "after #{delay} ms"
        _none -> nil
      end
    ]
    |> Enum.reject(&(&1 in [nil, ""]))
    |> Enum.join(" · ")
  end

  defp test_does(test) do
    case assertion_count(loaded(test, :assertions)) do
      0 -> "nothing: no assertions"
      1 -> "1 assertion"
      n -> "#{n} assertions"
    end
  end

  defp loaded(test, field) do
    case Map.get(test, field) do
      %Ash.NotLoaded{} -> nil
      value -> value
    end
  end

  # The assertions a test's `assertions` map holds, wherever they sit: a
  # spy's per side (`request`, `response`), a group tree's in each group.
  defp assertion_count(%{} = map) do
    Enum.reduce(map, 0, fn
      {key, list}, acc when key in ["assertions", :assertions] and is_list(list) ->
        acc + length(list)

      {_key, %{} = nested}, acc ->
        acc + assertion_count(nested)

      {_key, list}, acc when is_list(list) ->
        acc + (list |> Enum.map(&assertion_count/1) |> Enum.sum())

      _other, acc ->
        acc
    end)
  end

  defp assertion_count(_other), do: 0

  @doc false
  # What a candidate's row says changed: the drift label for a drift finding,
  # otherwise the parts of the response that differ. Shared by the pending
  # and the dismissed lists so both name a change the same way.
  def candidate_change_label(candidate) do
    if drift_finding?(candidate) do
      drift_row_label(candidate.diff_summary)
    else
      changes =
        [
          if(has_diff_changes?(candidate.response_diff), do: "Body"),
          if(candidate.headers_diff not in [nil, %{}], do: "Headers"),
          if(candidate.status_code_changed, do: "Status")
        ]
        |> Enum.reject(&is_nil/1)
        |> Enum.join(", ")

      "Changes: #{changes}"
    end
  end

  attr :test, :any, required: true
  attr :myself, :any, required: true
  # nil while closed; `{:ok, candidates}` or `:error` once opened.
  attr :dismissed, :any, default: nil
  attr :timezone, :string, default: "UTC"

  @doc false
  # A mock's dismissals that still hide a change (`Review.dismissed_candidates/2`),
  # each with a Restore. Read only when the person opens it: the rows render
  # inside the tests stream, and a query per row would run on every insert.
  # No icons here, so the stream carve-out for `<.icon>` does not come up.
  def dismissed_changes_section(assigns) do
    ~H"""
    <div :if={@test.type == :mock} id={"dismissed-changes-#{@test.id}"} class="text-xs">
      <button
        type="button"
        data-no-expand
        id={"dismissed-changes-toggle-#{@test.id}"}
        phx-click="toggle_dismissed_changes"
        phx-target={@myself}
        phx-value-test-id={@test.id}
        aria-expanded={to_string(@dismissed != nil)}
        class="text-gray-500 hover:text-gray-700 hover:underline dark:text-gray-400 dark:hover:text-gray-200"
      >
        {if(@dismissed, do: "Hide dismissed changes", else: "Dismissed changes")}<span
          :if={match?({:ok, _}, @dismissed)}
          id={"dismissed-changes-count-#{@test.id}"}
        > ({length(elem(@dismissed, 1))})</span>
      </button>
      <%= case @dismissed do %>
        <% nil -> %>
        <% :error -> %>
          <p
            id={"dismissed-changes-error-#{@test.id}"}
            class="mt-1 text-red-600 dark:text-red-400"
          >
            Could not load the dismissed changes.
          </p>
        <% {:ok, []} -> %>
          <p
            id={"dismissed-changes-empty-#{@test.id}"}
            class="mt-1 text-gray-500 dark:text-gray-400"
          >
            No dismissed changes hide anything for this mock.
          </p>
        <% {:ok, candidates} -> %>
          <ul
            id={"dismissed-changes-list-#{@test.id}"}
            class="mt-1 bg-white dark:bg-gray-800 border border-gray-200 dark:border-gray-700 rounded p-2 space-y-2"
          >
            <li
              :for={candidate <- candidates}
              id={"dismissed-change-#{candidate.id}"}
              class="flex items-center justify-between gap-2"
            >
              <div class="min-w-0">
                <div class="text-sm text-gray-600 dark:text-gray-300 truncate">
                  {candidate_change_label(candidate)}
                </div>
                <div class="text-gray-500 dark:text-gray-400">
                  Dismissed {if(candidate.dismissed_at,
                    do: FormatHelpers.format_timestamp(candidate.dismissed_at, @timezone),
                    else: "at an unknown time"
                  )}<span :if={candidate.dismissed_reason}> · {candidate.dismissed_reason}</span>
                </div>
              </div>
              <button
                type="button"
                data-no-expand
                id={"restore-dismissed-#{candidate.id}"}
                phx-click="restore_dismissed"
                phx-target={@myself}
                phx-value-candidate-id={candidate.id}
                phx-value-test-id={@test.id}
                class="alternera-btn alternera-btn-secondary alternera-btn-xs flex-shrink-0"
              >
                Restore
              </button>
            </li>
          </ul>
      <% end %>
    </div>
    """
  end

  # How many pending candidates share each diff_summary: the entries
  # `dedup_pending_candidates/1` folds into one, which the review and the
  # toolbar still count one by one.
  defp alike_counts(candidates) do
    candidates
    |> Enum.filter(fn c -> is_nil(c.applied_at) && is_nil(c.dismissed_at) end)
    |> Enum.frequencies_by(& &1.diff_summary)
  end

  defp alike_count(alike, candidate), do: Map.get(alike, candidate.diff_summary, 1)

  # Deduplicates pending update candidates by diff_summary, keeping the most recent one.
  # Multiple exchanges can produce identical diffs; users only need to see one entry per unique diff.
  def dedup_pending_candidates(candidates) do
    candidates
    |> Enum.filter(fn c -> is_nil(c.applied_at) && is_nil(c.dismissed_at) end)
    |> Enum.uniq_by(fn c -> c.diff_summary end)
  end

  def has_diff_changes?(nil), do: false
  def has_diff_changes?(""), do: false

  def has_diff_changes?(diff) when is_binary(diff) do
    diff
    |> String.split("\n")
    |> Enum.any?(fn line ->
      String.starts_with?(line, "+ ") or String.starts_with?(line, "- ")
    end)
  end

  @doc """
  The live diff behind the review modal: the test as it stands right now,
  compared against the exchange the candidate was detected from.

  Rebuilt after every accept, so a section whose value has been taken simply
  stops reporting changes. That keeps each section's state derived rather than
  tracked, and it also means a candidate detected before a differ change renders
  with today's diff instead of the one frozen on the record.

  Falls back to the stored diff when the exchange has aged out of retention.
  """
  def build_diff_view(candidate, test, actor, tenant_id, tenant \\ nil)

  def build_diff_view(%{diff_summary: %{"comparison" => "body_drift"}} = candidate, test, _, _, _) do
    # A drift finding is evidence over a window of samples, not a diff against
    # one exchange - re-diffing its representative exchange would invent a
    # single-exchange "update" the finding deliberately is not. Everything the
    # modal shows lives in diff_summary; the empty view below keeps the regular
    # sections silent.
    %{
      status_code_changed: false,
      status_code_old: test.status_code,
      status_code_new: nil,
      response_diff: nil,
      headers_diff: %{},
      diff_summary: candidate.diff_summary,
      skipped_comparison: nil,
      body_path_suggestions: []
    }
  end

  def build_diff_view(candidate, test, actor, tenant_id, tenant) do
    alias Alternera.Testing.{IgnoreRuleMatcher, ResponseDiffer}

    # The same merged rules the checker and the sweeper use, so all three agree
    # on what was compared - notably whether the statuses are close enough for
    # the body and headers to mean anything.
    rules = IgnoreRuleMatcher.merge_ignore_rules(test, tenant)

    case Ash.get(Alternera.Proxy.HttpExchange, candidate.exchange_id,
           actor: actor,
           tenant: tenant_id
         ) do
      {:ok, exchange} ->
        view = ResponseDiffer.generate_diff(test, exchange, rules)
        Map.put(view, :body_path_suggestions, body_path_suggestions(view, test, exchange, rules))

      {:error, reason} ->
        Logger.warning(
          "[TestsListTab] Exchange #{candidate.exchange_id} unavailable, " <>
            "falling back to the stored diff: #{inspect(reason)}"
        )

        view = %{
          status_code_changed: candidate.status_code_changed,
          status_code_old: test.status_code,
          status_code_new: nil,
          response_diff: candidate.response_diff,
          headers_diff: candidate.headers_diff || %{},
          diff_summary: candidate.diff_summary || %{},
          skipped_comparison: nil
        }

        Map.put(view, :body_path_suggestions, body_path_suggestions(view, test, nil, rules))
    end
  end

  # Completions for the Body Changed section's "Ignore Path" input, computed
  # here - once per (re)build, which every rule change triggers - so a path
  # just ignored drops out, and nothing is recomputed per render or keystroke.
  # Only when the body section is shown at all (a body was compared).
  defp body_path_suggestions(%{response_diff: diff}, test, exchange, rules)
       when is_binary(diff) and diff != "" do
    BodyPathSuggestions.suggest(test, exchange, rules)
  end

  defp body_path_suggestions(_view, _test, _exchange, _rules), do: []

  @doc """
  State of each reviewable section: `:none` (nothing differs), `:ignored`
  (differs, but the test's and tenant's rules cover it) or `:changed`.

  A candidate is resolved once no section is `:changed`.
  """
  def diff_section_states(diff_view, test, tenant) do
    alias Alternera.Testing.IgnoreRuleMatcher

    rules = IgnoreRuleMatcher.merge_ignore_rules(test, tenant)
    headers_diff = Map.get(diff_view, :headers_diff)

    %{
      status:
        section_state(
          diff_view.status_code_changed == true,
          IgnoreRuleMatcher.status_diff_ignored?(rules, diff_view)
        ),
      headers:
        section_state(
          headers_diff not in [nil, %{}],
          IgnoreRuleMatcher.headers_diff_ignored?(rules, diff_view)
        ),
      body:
        section_state(
          has_diff_changes?(Map.get(diff_view, :response_diff)),
          IgnoreRuleMatcher.body_diff_ignored?(rules, diff_view)
        )
    }
  end

  defp section_state(false, _ignored?), do: :none
  defp section_state(true, true), do: :ignored
  defp section_state(true, false), do: :changed

  # Re-reads the test, rebuilds the live diff and resolves the candidate if
  # nothing is left to review. Never closes the modal: accepting one section
  # leaves the others on screen to be dealt with.
  defp refresh_diff_modal(socket, accepted?) do
    current_user = socket.assigns.current_user
    tenant_id = socket.assigns.tenant_id
    candidate = socket.assigns.diff_candidate

    test = Ash.get!(Test, socket.assigns.diff_test.id, actor: current_user, tenant: tenant_id)

    socket
    |> assign(:diff_test, test)
    |> assign(
      :diff_view,
      build_diff_view(candidate, test, current_user, tenant_id, socket.assigns[:diff_tenant])
    )
    |> assign(:diff_accepted?, socket.assigns.diff_accepted? or accepted?)
    |> recompute_ignored_headers()
    |> maybe_resolve_candidate()
  end

  # A rule change can alter what was *compared*, not just what is covered:
  # allowing two status codes reopens the body and headers that were held back
  # while the statuses were an open question. So the diff is rebuilt rather
  # than merely re-rendered.
  defp after_rule_change(socket, updated_test) do
    socket
    |> assign(:diff_test, updated_test)
    |> rebuild_diff_view()
    |> recompute_ignored_headers()
    |> maybe_resolve_candidate()
  end

  # Same, for a rule saved on the tenant rather than the test — coverage is
  # evaluated against the merged set, so a tenant-level ignore can resolve the
  # last open section just as a test-level one can.
  defp after_tenant_rule_change(socket, updated_tenant) do
    socket
    |> assign(:diff_tenant, updated_tenant)
    |> rebuild_diff_view()
    |> recompute_ignored_headers()
    |> maybe_resolve_candidate()
  end

  # The in-row ignore controls share these handlers, so the modal assigns are
  # not always present.
  defp rebuild_diff_view(socket) do
    candidate = socket.assigns[:diff_candidate]
    test = socket.assigns[:diff_test]

    if candidate && test do
      assign(
        socket,
        :diff_view,
        build_diff_view(
          candidate,
          test,
          socket.assigns.current_user,
          socket.assigns.tenant_id,
          socket.assigns[:diff_tenant]
        )
      )
    else
      socket
    end
  end

  # -- Review queue --

  @doc false
  # Labels the list is organized by, in that exact order — the header then
  # reads like the tree branch the operator navigated to get here. Keys the
  # test does not carry are simply absent from the path.
  def review_label_path(test, group_by_keys) do
    labels = test.labels || %{}

    Enum.flat_map(group_by_keys || [], fn key ->
      case Map.fetch(labels, key) do
        {:ok, value} -> [{key, value}]
        :error -> []
      end
    end)
  end

  @doc false
  # Everything the path did not already show, capped so a heavily labelled
  # mock cannot push the diff off the screen.
  def review_other_labels(test, group_by_keys, limit \\ 6) do
    labels = test.labels || %{}
    in_path = MapSet.new(review_label_path(test, group_by_keys), fn {key, _} -> key end)

    others =
      labels
      |> Enum.reject(fn {key, _} -> MapSet.member?(in_path, key) end)
      |> Enum.sort()

    {Enum.take(others, limit), max(length(others) - limit, 0)}
  end

  @doc false
  # The header's position label. Only review sessions that STARTED with more
  # than one item get a header at all — and they keep it for the whole
  # session, even once the queue shrinks below two. A settled item keeps its
  # slot, so "N of M" stays put for everyone in the review; once something
  # is settled the label adds what is left: "3 of 8 · 5 left".
  def review_position(%{review_started_count: started} = assigns) when started > 1 do
    position = "#{assigns.review_index + 1} of #{length(assigns.review_queue)}"

    case review_left(assigns) do
      left when left == length(assigns.review_queue) -> position
      left -> "#{position} · #{left} left"
    end
  end

  def review_position(_assigns), do: nil

  @doc false
  # Whether Next has anywhere to go: another queued item ahead, or — once the
  # displayed candidate is resolved and nothing remains anywhere — the
  # "All updates handled" panel. A resolved candidate with pending items only
  # BEHIND it dead-ends Next (Previous is the way back); the panel must never
  # claim everything is handled while something is not. Client-side hint
  # only: `advance_review/1` carries the matching server-side guard.
  def review_next_enabled?(%{review_queue: queue, review_index: index} = assigns) do
    index < length(queue) - 1 or review_left(assigns) == 0
  end

  # The queue entries not settled yet.
  def review_left(%{review_queue: queue, review_settled: settled}),
    do: Enum.count(queue, &(not MapSet.member?(settled, &1.candidate_id)))

  # A settled candidate keeps its queue slot (`settle_in_queue/2`): Next and
  # Previous stop on it and show who settled it, so a position means the same
  # item to everyone in the review. `review_index` is the displayed
  # candidate's own slot. Entries leave the queue only when they are gone or
  # resolve the moment a walk opens them (rules covered them).

  # Opens the first entry at or after `slot`, settled or not, pruning entries
  # that cannot or need not be shown as it walks: ones removed, and ones the
  # rules already cover — those resolve as they open, so a rule added after
  # detection never costs a review step. Returns
  # {:none, socket} when nothing at or after `slot` opens; the prunes made
  # along the way survive either way.
  #
  # In a shared review (spec 060) each step asks the session which entry to
  # open (`claim_first/2`): the first one nobody else is on, claimed in the
  # same call, so two views opening the queue at once never land on the same
  # item. Entries another participant has open are passed over, neither opened
  # nor pruned, so they keep their slots. When only such entries are left
  # ahead the session hands back the nearest of them rather than dead-ending
  # — someone being on an item is a hint, not a lock.
  defp open_ahead(socket, slot) do
    entries = Enum.drop(socket.assigns.review_queue, max(slot, 0))
    items = Enum.map(entries, &candidate_item(&1.candidate_id))

    case claim_first(socket, items) do
      {nil, socket} ->
        {:none, socket}

      {item, socket} ->
        offset = Enum.find_index(items, &(&1 == item))
        %{test_id: test_id, candidate_id: candidate_id} = Enum.at(entries, offset)
        at = slot + offset

        case open_diff(socket, test_id, candidate_id) do
          # Queued ids are captured up front, so by the time we reach one it
          # may have been removed by cleanup. Prune it rather than letting
          # Ash.get! take the LiveView down mid-review. The entries between
          # `slot` and it are held by others and keep their slots, so the
          # walk asks again from `slot`.
          :gone ->
            open_ahead(prune_from_queue(socket, candidate_id), slot)

          opened ->
            if resolved_on_open?(opened) do
              # Pruning shifts the next entry down into this same slot.
              open_ahead(prune_from_queue(opened, candidate_id), slot)
            else
              {:ok, stop_at(opened, at)}
            end
        end
    end
  end

  # The backward twin of `open_ahead/2`: Previous lands on the nearest item,
  # settled or not. Pruning an entry BEHIND the current slot shifts
  # the slot itself down, hence the index adjustment; the entries between it
  # and `slot` shift down by one with it, so the walk asks again from
  # `slot - 1`.
  defp open_behind(socket, slot) when slot < 0, do: {:none, socket}

  defp open_behind(socket, slot) do
    slots = Range.new(slot, 0, -1)
    queue = socket.assigns.review_queue

    entries =
      slots |> Enum.map(&{&1, Enum.at(queue, &1)}) |> Enum.reject(&is_nil(elem(&1, 1)))

    items = Enum.map(entries, fn {_at, entry} -> candidate_item(entry.candidate_id) end)

    case claim_first(socket, items) do
      {nil, socket} ->
        {:none, socket}

      {item, socket} ->
        {at, %{test_id: test_id, candidate_id: candidate_id}} =
          Enum.find(entries, fn {_at, entry} -> candidate_item(entry.candidate_id) == item end)

        case open_diff(socket, test_id, candidate_id) do
          :gone ->
            open_behind(prune_behind(socket, candidate_id), slot - 1)

          opened ->
            if resolved_on_open?(opened) do
              open_behind(prune_behind(opened, candidate_id), slot - 1)
            else
              {:ok, stop_at(opened, at)}
            end
        end
    end
  end

  defp prune_behind(socket, candidate_id) do
    socket
    |> prune_from_queue(candidate_id)
    |> assign(:review_index, socket.assigns.review_index - 1)
  end

  # Takes an entry out of the queue: it is gone, or rules covered it the
  # moment a walk opened it. Rejecting by id makes the prune idempotent.
  defp prune_from_queue(socket, candidate_id) do
    cid = to_string(candidate_id)

    socket
    |> assign(:review_queue, Enum.reject(socket.assigns.review_queue, &(&1.candidate_id == cid)))
    |> assign(:review_settled, MapSet.delete(socket.assigns.review_settled, cid))
  end

  # A settled candidate keeps its slot and counts as settled.
  defp settle_in_queue(socket, candidate_id) do
    assign(
      socket,
      :review_settled,
      MapSet.put(socket.assigns.review_settled, to_string(candidate_id))
    )
  end

  defp reset_review_settled(socket) do
    socket
    |> assign(:review_settled, MapSet.new())
    |> assign(:review_decisions, %{})
  end

  # A jump to an entry that was gone leaves the review where it was; the
  # prune may have moved the shown entry's slot down.
  defp reshow_after_jump(socket) do
    case socket.assigns.diff_candidate do
      %{id: id} ->
        cid = to_string(id)
        slot = Enum.find_index(socket.assigns.review_queue, &(&1.candidate_id == cid))
        if slot, do: assign(socket, :review_index, slot), else: socket

      _ ->
        socket
    end
  end

  # A walk stops on the entry at `at`. One that was settled before the walk
  # reached it (in another tab, unannounced) counts as settled from here.
  defp stop_at(opened, at) do
    candidate = opened.assigns.diff_candidate
    opened = assign(opened, :review_index, at)

    if candidate_resolved?(candidate),
      do: settle_in_queue(opened, candidate.id),
      else: opened
  end

  # Resolved by opening it (rules cover every change), rather than settled
  # before the walk reached it.
  defp resolved_on_open?(socket) do
    candidate_resolved?(socket.assigns.diff_candidate) and
      not socket.assigns.review_opened_settled?
  end

  # Next opens the next item ahead, settled or not. Once every item is
  # settled it ends the review on the "All updates handled" panel instead;
  # with nothing ahead and something still to settle it stays put (Previous
  # is the way back; it does not wrap). That panel is only ever reached
  # HERE, by the user's own click — never automatically on resolution. This
  # is also the server-side guard behind the Next button's disabled hint.
  defp advance_review(socket) do
    if review_left(socket.assigns) == 0 do
      finish_review(socket)
    else
      current = socket.assigns.diff_candidate
      current_test = socket.assigns.diff_test

      case open_ahead(socket, socket.assigns.review_index + 1) do
        {:ok, opened} ->
          opened

        {:none, walked} ->
          if review_left(walked.assigns) == 0 do
            finish_review(walked)
          else
            reshow_current(walked, current, current_test)
          end
      end
    end
  end

  # The dismiss is committed by the time this runs, so a failure while
  # opening the NEXT candidate must not fall through to the handler's rescue
  # — that returns the pre-dismiss socket and leaves the modal showing a
  # pending candidate the DB no longer has. Keep the pruned socket instead.
  defp advance_after_dismiss(socket) do
    advance_review(socket)
  rescue
    e ->
      Logger.error(
        "Failed to open the next review candidate after a dismiss: " <>
          Exception.format(:error, e, __STACKTRACE__)
      )

      send(
        self(),
        {:tests_list_tab_notify, :error, "Update dismissed, but the next one could not be opened"}
      )

      socket
  end

  defp rewind_review(socket) do
    current = socket.assigns.diff_candidate
    current_test = socket.assigns.diff_test

    case open_behind(socket, socket.assigns.review_index - 1) do
      {:ok, opened} -> opened
      {:none, walked} -> reshow_current(walked, current, current_test)
    end
  end

  # A stay-put walk may have opened (and pruned) entries while looking for
  # somewhere to go, clobbering the diff assigns — put the candidate the
  # user was looking at back on screen. The review index is untouched:
  # forward walks only prune at or after it, and backward walks adjusted it
  # per prune already.
  defp reshow_current(walked, current, current_test) do
    cond do
      is_nil(current) ->
        walked

      walked.assigns.diff_candidate && walked.assigns.diff_candidate.id == current.id ->
        walked

      true ->
        case open_diff(walked, to_string(current_test.id), to_string(current.id)) do
          :gone -> walked
          opened -> opened
        end
    end
  end

  # The end-of-review panel. Only ever user-driven: `advance_review/1` calls
  # this when the user presses Next with nothing ahead and every item
  # settled — never as a side effect of
  # resolving, so the user always sees the resolved banner first.
  defp finish_review(socket) do
    socket
    |> assign(:review_queue, [])
    |> assign(:review_index, 0)
    |> reset_review_settled()
    |> assign(:review_complete, true)
    |> close_diff_assigns()
    |> refresh_after_review()
  end

  defp open_diff(socket, test_id, candidate_id) do
    alias Alternera.Testing.TestUpdateCandidate

    current_user = socket.assigns.current_user
    tenant_id = socket.assigns.tenant_id
    # Never left over from the last open, whatever this one returns.
    socket = assign(socket, :review_opened_settled?, false)

    with {:ok, candidate} <-
           Ash.get(TestUpdateCandidate, candidate_id, actor: current_user, tenant: tenant_id),
         {:ok, test} <- Ash.get(Test, test_id, actor: current_user, tenant: tenant_id) do
      socket
      |> assign(:review_opened_settled?, candidate_resolved?(candidate))
      |> show_diff(candidate, test, current_user, tenant_id)
    else
      {:error, reason} ->
        Logger.warning(
          "[TestsListTab] Skipping queued candidate #{candidate_id}: #{inspect(reason)}"
        )

        :gone
    end
  end

  defp do_apply_drift_sample(socket, candidate_id, test_id) do
    alias Alternera.Testing.ResponseDiffer
    alias Alternera.Testing.TestUpdateCandidate

    current_user = socket.assigns.current_user
    tenant_id = socket.assigns.tenant_id

    with {:ok, candidate} <-
           Ash.get(TestUpdateCandidate, candidate_id, actor: current_user, tenant: tenant_id),
         {:ok, exchange} <-
           Ash.get(Alternera.Proxy.HttpExchange, candidate.exchange_id,
             actor: current_user,
             tenant: tenant_id
           ),
         :ok <- ensure_pending(candidate),
         test = review_base_test(socket, test_id),
         # The recorded body may live on disk; reading the column directly
         # would write nil and leave the mock serving nothing.
         body when is_binary(body) <- ResponseDiffer.response_body(exchange),
         {:ok, updated_test} <-
           Review.write_test(
             test,
             Review.drift_sample_attrs(exchange, body),
             update_review_opts(socket, candidate, :accepted_drift_sample)
             |> Keyword.put(:notify, false)
           ),
         {:ok, settled} <- Review.settle_candidate(candidate, :applied, review_opts(socket)) do
      Logger.info(
        "[TestsListTab] Mock #{test_id} updated from drift sample #{exchange.id} " <>
          "(identity mismatch: #{Map.get(candidate.diff_summary || %{}, "representative_reason")})"
      )

      send(self(), {:tests_list_tab_notify, :success, "Mock updated from the sampled response"})

      # Same bookkeeping the dismiss path does: settling the candidate is not
      # enough on its own — `update_available` drives the row's Update chip and
      # the "Review N updates" badge, and the queue/scope still hold this test.
      # Without this the finding is gone but the badge keeps offering it, and
      # pressing Review answers "No updates to review".
      # (`Review.settle_candidate/3` refreshes the flag.) The flag write moves
      # the test's updated_at, so the modal carries the row as it is now.
      {:noreply,
       socket
       |> drop_from_updates_scope(test_id)
       |> settle_in_queue(candidate_id)
       |> assign(:diff_candidate, settled)
       |> assign(:diff_test, reread_test(updated_test, current_user, tenant_id))
       |> assign(:drift_sample, nil)}
    else
      nil ->
        Logger.error("[TestsListTab] Drift sample for candidate #{candidate_id} has no body")

        send(
          self(),
          {:tests_list_tab_notify, :error, "That response body is no longer available"}
        )

        {:noreply, socket}

      {:error, {:stale, fresh, by}} ->
        {:noreply, review_stale(socket, fresh, by)}

      {:error, {:already_settled, settled}} ->
        {:noreply, candidate_already_settled(socket, settled, test_id)}

      {:error, error} ->
        Logger.error("[TestsListTab] Failed to apply drift sample: #{inspect(error)}")
        send(self(), {:tests_list_tab_notify, :error, "Failed to update the mock"})
        {:noreply, socket}
    end
  end

  defp show_diff(socket, candidate, test, current_user, tenant_id) do
    tenant = load_diff_tenant(tenant_id)

    socket
    |> assign(:show_diff_modal, true)
    |> assign(:diff_candidate, candidate)
    |> assign(:diff_test, test)
    |> assign(:diff_tenant, tenant)
    |> assign(:diff_view, build_diff_view(candidate, test, current_user, tenant_id, tenant))
    |> assign(:drift_sample, drift_sample_view(candidate, test, current_user, tenant_id, tenant))
    |> assign(:diff_accepted?, false)
    |> assign(:skipped_headers, MapSet.new())
    |> recompute_ignored_headers()
    |> maybe_resolve_candidate()
  end

  defp candidate_resolved?(nil), do: false
  defp candidate_resolved?(c), do: c.applied_at != nil or c.dismissed_at != nil

  defp close_diff_assigns(socket) do
    socket
    |> assign(:show_diff_modal, false)
    |> assign(:diff_candidate, nil)
    |> assign(:diff_test, nil)
    |> assign(:diff_tenant, nil)
    |> assign(:diff_view, nil)
    |> assign(:drift_sample, nil)
    |> assign(:diff_accepted?, false)
    |> assign(:skipped_headers, MapSet.new())
    |> assign(:session_tenant_body_rules, MapSet.new())
  end

  # -- Shared review session (spec 060) --
  #
  # While either review modal is open the view is a process participant of the
  # tenant's `Review.Session`: everybody in the review is shown in the
  # modal, the item on screen is this view's claim (`focus`), Next and
  # Previous pass over items somebody else is on, and an agent's proposed
  # verdict on the shown item can be taken with one click. Every verdict
  # still goes to the rows directly (`Testing.Review`); the session only
  # coordinates, so a review that cannot reach it — refused by the licence,
  # no role, the process gone — carries on alone, as before sessions.

  # Joins on a review opening, keeps the claim on the shown item, leaves once
  # both reviews are closed. Runs after every event and forwarded message.
  defp sync_review_session(socket) do
    socket =
      cond do
        review_open?(socket.assigns) -> socket |> join_review_session() |> sync_review_focus()
        socket.assigns.review_join_tried? -> leave_review_session(socket)
        true -> socket
      end

    tell_assistant_review_item(socket)
  end

  # TestsLive puts the open review item into the assistant's page context.
  defp tell_assistant_review_item(socket) do
    item = review_item(socket.assigns)

    if item == socket.assigns.assistant_review_item do
      socket
    else
      send(self(), {:assistant_review_item, item})
      assign(socket, :assistant_review_item, item)
    end
  end

  defp review_open?(assigns) do
    (assigns.show_diff_modal and assigns.diff_candidate != nil) or
      (assigns.failure_queue != [] and assigns.selected_execution != nil)
  end

  @doc false
  # The review item on screen: `"candidate:<id>"` in the update review,
  # `"failure:<test_id>"` in the failure review, nil with neither open.
  def review_item(assigns) do
    cond do
      assigns.show_diff_modal and assigns.diff_candidate != nil ->
        candidate_item(assigns.diff_candidate.id)

      assigns.failure_queue != [] and assigns.selected_execution != nil ->
        failure_item(assigns.selected_execution.test_id)

      true ->
        nil
    end
  end

  defp candidate_item(candidate_id), do: "candidate:#{candidate_id}"
  defp failure_item(test_id), do: "failure:#{test_id}"

  # One attempt per review: a refusal or a session that is not there is not
  # asked again on every click, only when a review opens afresh.
  defp join_review_session(%{assigns: %{review_join_tried?: true}} = socket), do: socket

  defp join_review_session(socket) do
    if connected?(socket),
      do: socket |> assign(:review_join_tried?, true) |> attempt_review_join(),
      else: socket
  end

  defp attempt_review_join(socket) do
    tenant_id = socket.assigns.tenant_id

    # A session that idles out as it is joined is opened again
    # (`Review.Sessions.open_and_join/4`).
    case ReviewSessions.open_and_join(tenant_id, socket.assigns.current_user, pid: self()) do
      {:ok, pid, participant_id, snapshot} ->
        SessionWatch.watch(pid, {:review, tenant_id})

        assign(socket,
          review_session: pid,
          review_participant_id: participant_id,
          review_participants: snapshot.participants,
          review_proposals: snapshot.proposals,
          review_solo_with: nil
        )

      {:error, {:review_cap, names}} ->
        Logger.warning(
          "[TestsListTab] Review of tenant #{tenant_id}: not joined, #{Enum.join(names, ", ")} " <>
            "already reviewing without the collaborative editing licence; reviewing alone"
        )

        assign(socket, :review_solo_with, names)

      {:error, reason} ->
        Logger.warning(
          "[TestsListTab] Review of tenant #{tenant_id}: session not joined " <>
            "(#{inspect(reason)}); reviewing alone"
        )

        socket
    end
  catch
    :exit, reason ->
      Logger.error(
        "[TestsListTab] Review session of tenant #{socket.assigns.tenant_id} not reachable: " <>
          "#{inspect(reason)}; reviewing alone"
      )

      socket
  end

  defp leave_review_session(socket) do
    {_result, socket} = review_call(socket, "leave", &ReviewSession.leave/2)

    assign(socket,
      review_session: nil,
      review_participant_id: nil,
      review_join_tried?: false,
      review_participants: [],
      review_proposals: %{},
      review_taken: MapSet.new(),
      review_focus: nil,
      review_solo_with: nil,
      review_outside_decision: nil
    )
  end

  defp sync_review_focus(socket) do
    item = review_item(socket.assigns)

    if socket.assigns.review_participant_id && item != socket.assigns.review_focus do
      case review_call(socket, "focus", &ReviewSession.focus(&1, &2, item)) do
        {{:ok, :ok}, socket} ->
          assign(socket, :review_focus, item)

        {{:ok, {:error, reason}}, socket} ->
          Logger.warning(
            "[TestsListTab] Review session refused focus on #{inspect(item)}: #{inspect(reason)}"
          )

          assign(socket, :review_focus, item)

        {_none_or_exit, socket} ->
          socket
      end
    else
      socket
    end
  end

  # The first of `items` nobody else in the review is on (else the first),
  # claimed in the same session call so two views opening at once never pick
  # the same one. Alone (not joined, refused, session gone) it picks from the
  # view's own copy of the participants, as before. The claimed item becomes
  # `review_focus`: should the walk then fail to open it and the view show
  # something else, `sync_review_focus/1` sees the difference and claims what
  # is actually on screen.
  defp claim_first(socket, []), do: {nil, socket}

  defp claim_first(socket, items) do
    case review_call(socket, "claim_first", &ReviewSession.claim_first(&1, &2, items)) do
      {{:ok, {:ok, item}}, socket} ->
        {item, assign(socket, :review_focus, item)}

      {{:ok, {:error, reason}}, socket} ->
        Logger.warning(
          "[TestsListTab] Review session refused to claim one of #{length(items)} items: " <>
            "#{inspect(reason)}; picking from the local copy"
        )

        {first_unclaimed(socket, items), socket}

      {_none_or_exit, socket} ->
        {first_unclaimed(socket, items), socket}
    end
  end

  defp first_unclaimed(socket, items) do
    claimed = claimed_by_others(socket)
    Enum.find(items, hd(items), &(not MapSet.member?(claimed, &1)))
  end

  # A call to the joined session: `{{:ok, result}, socket}`, `{:none, socket}`
  # when not joined, `{:exit, socket}` when the session is gone — logged, and
  # the view reviews alone from then on.
  defp review_call(socket, what, fun) do
    case socket.assigns do
      %{review_session: pid, review_participant_id: participant_id}
      when is_pid(pid) and is_binary(participant_id) ->
        try do
          {{:ok, fun.(pid, participant_id)}, socket}
        catch
          :exit, reason ->
            Logger.error(
              "[TestsListTab] Review session #{what} failed: #{inspect(reason)}; reviewing alone"
            )

            {:exit,
             assign(socket,
               review_session: nil,
               review_participant_id: nil,
               review_participants: [],
               review_proposals: %{}
             )}
        end

      _ ->
        {:none, socket}
    end
  end

  # Items another participant of the review is on, as review item keys.
  defp claimed_by_others(socket) do
    me = socket.assigns.review_participant_id

    socket.assigns.review_participants
    |> Enum.reject(&(&1.id == me or is_nil(&1.focus)))
    |> MapSet.new(& &1.focus)
  end

  @doc false
  # The other participants on `item`, for the modal's "Ben is on this".
  def review_others_on(_assigns, nil), do: []

  def review_others_on(assigns, item) do
    me = assigns.review_participant_id
    Enum.filter(assigns.review_participants, &(&1.focus == item and &1.id != me))
  end

  defp handle_review_message(%{assigns: %{review_participant_id: nil}} = socket, _message),
    do: socket

  # The session went down (`Editing.SessionWatch`): let go of, so that
  # `sync_review_session/1` (after every review message) joins again while
  # the review is open and claims the item shown. One about a session
  # already left is old news.
  defp handle_review_message(
         %{assigns: %{review_session: pid}} = socket,
         {:session_down, pid, reason}
       ) do
    Logger.warning(
      "[TestsListTab] Review session of tenant #{socket.assigns.tenant_id} went down " <>
        "(#{inspect(reason)}), joining again"
    )

    assign(socket,
      review_session: nil,
      review_participant_id: nil,
      review_join_tried?: false,
      review_participants: [],
      review_focus: nil
    )
  end

  defp handle_review_message(socket, {:session_down, _pid, _reason}), do: socket

  defp handle_review_message(socket, {:presence, participants}),
    do: assign(socket, :review_participants, participants)

  defp handle_review_message(socket, {:proposals, proposals}),
    do: assign(socket, :review_proposals, proposals)

  defp handle_review_message(socket, message) do
    Logger.warning("[TestsListTab] Unexpected review session message: #{inspect(message)}")
    socket
  end

  # Somebody's verdict (`Testing.Review.notify/2`), this view's own included.
  # The row is restreamed so its badges and the "Review N" counts follow; a
  # settled candidate leaves this view's queue; the item on screen is
  # re-read when the decision moved it.
  defp handle_review_decided(socket, %{test_id: test_id, item: item} = event) do
    socket =
      socket
      |> refresh_dismissed_changes(to_string(test_id))
      |> restream_decided_test(to_string(test_id))

    case item do
      "candidate:" <> candidate_id ->
        socket
        |> note_decided_candidate(candidate_id, event)
        |> refresh_shown_candidate(candidate_id, event)

      "failure:" <> failure_test_id ->
        refresh_shown_failure(socket, failure_test_id, event)

      other ->
        Logger.warning("[TestsListTab] Review decision on an unknown item: #{inspect(other)}")
        socket
    end
  end

  defp handle_review_decided(socket, event) do
    Logger.warning("[TestsListTab] Malformed review decision: #{inspect(event)}")
    socket
  end

  # Any test of the tenant may be decided on, but only a test the list
  # shows is restreamed: a stream_insert of a row the table does not show
  # appends it, and its scopes would count it in "Review N".
  defp restream_decided_test(%{assigns: %{view_mode: :labels}} = socket, test_id) do
    if Enum.any?(socket.assigns.labels_view_tests, &(to_string(&1.id) == test_id)),
      do: force_restream_test(socket, test_id),
      else: socket
  end

  defp restream_decided_test(socket, test_id) do
    if MapSet.member?(socket.assigns.page_test_ids, test_id),
      do: force_restream_test(socket, test_id),
      else: socket
  end

  # A settled candidate keeps its slot (the positions stay the same for
  # everyone); the queue notes it as settled, and by whom for the banner.
  defp note_decided_candidate(socket, candidate_id, %{verdict: verdict} = event)
       when verdict in [:applied, :dismissed] do
    if Enum.any?(socket.assigns.review_queue, &(&1.candidate_id == candidate_id)) do
      decision = %{verdict: verdict, by: Map.get(event, :by), at: Map.get(event, :at)}

      socket
      |> settle_in_queue(candidate_id)
      |> assign(
        :review_decisions,
        Map.put(socket.assigns.review_decisions, candidate_id, decision)
      )
    else
      socket
    end
  end

  defp note_decided_candidate(socket, _candidate_id, _event), do: socket

  @doc false
  # Who settled the candidate on screen, when this view saw the decision
  # arrive: "by Ben", "by you"; nil when it was settled before.
  def review_decided_by(assigns) do
    with %{id: id} <- assigns.diff_candidate,
         %{by: by} when is_binary(by) <- Map.get(assigns.review_decisions, to_string(id)) do
      if by == Review.actor_name(assigns.current_user), do: "by you", else: "by #{by}"
    else
      _ -> nil
    end
  end

  defp refresh_shown_candidate(socket, candidate_id, event) do
    shown = socket.assigns.diff_candidate

    if socket.assigns.show_diff_modal and shown != nil and to_string(shown.id) == candidate_id do
      case Ash.get(Alternera.Testing.TestUpdateCandidate, candidate_id,
             actor: socket.assigns.current_user,
             tenant: socket.assigns.tenant_id
           ) do
        {:ok, fresh} ->
          follow_decision(socket, shown, fresh, candidate_id, event)

        {:error, error} ->
          Logger.warning(
            "[TestsListTab] Candidate #{candidate_id} not re-read after a decision: " <>
              inspect(error)
          )

          socket
      end
    else
      socket
    end
  end

  # Own decisions arrive too, after this view already showed them; they are
  # told by their `origin`, so the same person's other tab is somebody else.
  defp follow_decision(socket, shown, fresh, candidate_id, event) do
    own? = Map.get(event, :origin) == review_origin(socket)

    cond do
      not own? ->
        socket
        |> reload_shown_candidate(fresh)
        |> assign(:review_outside_decision, %{
          item: candidate_item(candidate_id),
          text: outside_decision_text(event)
        })

      Review.pending?(shown) and not Review.pending?(fresh) ->
        reload_shown_candidate(socket, fresh)

      true ->
        socket
    end
  end

  # The shown candidate and its test as they are now, the diff rebuilt
  # against them; the review index stays. Nothing is settled from here: the
  # one who decided settles it, and that decision arrives as well.
  defp reload_shown_candidate(socket, fresh) do
    socket = assign(socket, :diff_candidate, fresh)

    case Ash.get(Test, socket.assigns.diff_test.id,
           actor: socket.assigns.current_user,
           tenant: socket.assigns.tenant_id
         ) do
      {:ok, test} ->
        socket
        |> assign(:diff_test, test)
        |> rebuild_diff_view()
        |> recompute_ignored_headers()

      {:error, error} ->
        Logger.warning(
          "[TestsListTab] Test #{socket.assigns.diff_test.id} not re-read after a decision: " <>
            inspect(error)
        )

        socket
    end
  end

  defp refresh_shown_failure(socket, test_id, event) do
    own? = Map.get(event, :origin) == review_origin(socket)
    execution = socket.assigns.selected_execution

    if not own? and socket.assigns.failure_queue != [] and execution != nil and
         to_string(execution.test_id) == test_id do
      case Ash.get(Test, test_id,
             actor: socket.assigns.current_user,
             tenant: socket.assigns.tenant_id
           ) do
        {:ok, test} ->
          socket
          |> put_modal_test(test)
          |> assign(:review_outside_decision, %{
            item: failure_item(test_id),
            text: "#{Map.get(event, :by)} changed this test"
          })

        {:error, error} ->
          Logger.warning(
            "[TestsListTab] Test #{test_id} not re-read after a decision: #{inspect(error)}"
          )

          socket
      end
    else
      socket
    end
  end

  defp outside_decision_text(%{verdict: :dismissed} = event),
    do: "Dismissed by #{Map.get(event, :by)}"

  defp outside_decision_text(%{verdict: :restored} = event),
    do: "Restored by #{Map.get(event, :by)}"

  defp outside_decision_text(event), do: "Updated by #{Map.get(event, :by)}"

  # -- Agent proposals --

  @doc false
  # The open proposal on the item on screen, unless this view took it.
  def shown_review_proposal(assigns) do
    with item when is_binary(item) <- review_item(assigns),
         %{} = proposal <- Map.get(assigns.review_proposals, item),
         false <- MapSet.member?(assigns.review_taken, proposal_key(proposal)) do
      proposal
    else
      _ -> nil
    end
  end

  defp proposal_key(proposal), do: {proposal.item, proposal.verdict, proposal.at}

  @doc false
  # How a verdict reads on the Take box.
  def review_verdict_label(verdict, args \\ %{}), do: verdict_label(to_string(verdict), args)

  defp verdict_label("accept_all", _args), do: "Update mock with all changes"
  defp verdict_label("accept_body", _args), do: "Update mock body"

  defp verdict_label("accept_headers", args) do
    case List.wrap(proposal_arg(args, "skip_headers")) do
      [] -> "Update mock headers"
      skipped -> "Update mock headers, leaving out #{Enum.join(skipped, ", ")}"
    end
  end

  defp verdict_label("accept_status", _args), do: "Change the mock's status code"
  defp verdict_label("dismiss", _args), do: "Dismiss"
  defp verdict_label("mark_applied", _args), do: "Mark as applied"

  defp verdict_label("ignore_body_path", args),
    do: "Ignore #{proposal_arg(args, "path")} on this test"

  defp verdict_label("ignore_header", args),
    do: "Ignore header #{proposal_arg(args, "name")} on this test"

  defp verdict_label("accept_assertions", args) do
    case proposal_arg(args, "assertion_ids") do
      ids when is_list(ids) and ids != [] -> "Accept #{length(ids)} failing assertion(s)"
      _ -> "Accept all failing assertions"
    end
  end

  defp verdict_label(other, _args), do: other

  # Arguments arrive with string keys over MCP; a proposal made in-process
  # may carry atoms.
  @proposal_arg_atoms %{
    "path" => :path,
    "name" => :name,
    "skip_headers" => :skip_headers,
    "assertion_ids" => :assertion_ids
  }

  defp proposal_arg(args, key) when is_map(args),
    do: Map.get(args, key) || Map.get(args, Map.fetch!(@proposal_arg_atoms, key))

  defp proposal_arg(_args, _key), do: nil

  @doc false
  # Why Take is not offered for `proposal` on the modal as it stands, or nil:
  # a verdict is taken only where the modal itself offers that button.
  def review_take_blocked(assigns, proposal) do
    verdict = to_string(proposal.verdict)

    case String.split(proposal.item, ":", parts: 2) do
      ["candidate", _id] -> candidate_take_blocked(assigns, verdict, proposal.args)
      ["failure", _id] -> failure_take_blocked(assigns, verdict, proposal.args)
      _other -> "The suggestion names no review item."
    end
  end

  defp candidate_take_blocked(%{diff_candidate: candidate} = assigns, verdict, args)
       when candidate != nil do
    if candidate_resolved?(candidate) do
      "This update is already settled."
    else
      states = diff_section_states(assigns.diff_view, assigns.diff_test, assigns.diff_tenant)
      drift? = drift_finding?(candidate)
      open_take_blocked(verdict, args, assigns.diff_view, states, drift?)
    end
  end

  defp candidate_take_blocked(_assigns, _verdict, _args), do: "The update is not open."

  defp open_take_blocked("dismiss", _args, _diff_view, states, drift?) do
    if drift? or not diff_resolved?(states),
      do: nil,
      else: "Nothing is left to dismiss: every section is accepted or ignored."
  end

  defp open_take_blocked("accept_all", _args, _diff_view, _states, true),
    do: "A drift finding is never taken as a whole: dismiss it or ignore its paths."

  defp open_take_blocked("accept_all", _args, diff_view, states, _drift?) do
    cond do
      diff_view[:skipped_comparison] ->
        "Part of the response was not compared, so the whole exchange is not offered."

      diff_resolved?(states) ->
        "Nothing is left to accept."

      true ->
        nil
    end
  end

  defp open_take_blocked("accept_body", _args, _diff_view, states, _drift?),
    do: if(states.body != :none, do: nil, else: "The body has not changed.")

  defp open_take_blocked("accept_headers", _args, _diff_view, states, _drift?),
    do: if(states.headers != :none, do: nil, else: "The headers have not changed.")

  defp open_take_blocked("accept_status", _args, diff_view, states, _drift?) do
    if states.status != :none and diff_view[:status_code_new],
      do: nil,
      else: "The status code has not changed."
  end

  defp open_take_blocked("mark_applied", _args, _diff_view, _states, drift?),
    do: if(drift?, do: "A drift finding cannot be marked applied: dismiss it instead.")

  defp open_take_blocked("ignore_body_path", args, _diff_view, states, drift?) do
    cond do
      blank_arg?(proposal_arg(args, "path")) -> "The suggestion names no path."
      states.body != :none or drift? -> nil
      true -> "The body has not changed."
    end
  end

  defp open_take_blocked("ignore_header", args, _diff_view, states, _drift?) do
    cond do
      blank_arg?(proposal_arg(args, "name")) -> "The suggestion names no header."
      states.headers != :none -> nil
      true -> "The headers have not changed."
    end
  end

  defp open_take_blocked("accept_assertions", _args, _diff_view, _states, _drift?),
    do: "That verdict is for a failing test, not an update."

  defp open_take_blocked(other, _args, _diff_view, _states, _drift?),
    do: "This review has no #{other} verdict."

  defp failure_take_blocked(assigns, "accept_assertions", args) do
    case proposal_assertion_pairs(assigns.selected_execution, args) do
      [] -> "None of the assertions it names can be accepted here."
      _pairs -> nil
    end
  end

  defp failure_take_blocked(_assigns, _verdict, _args),
    do: "That verdict is for an update, not a failing test."

  defp blank_arg?(value), do: not is_binary(value) or String.trim(value) == ""

  # The acceptable assertions a proposal names; all of them when it names none.
  defp proposal_assertion_pairs(execution, args) do
    pairs = acceptable_assertions(execution)

    case proposal_arg(args, "assertion_ids") do
      ids when is_list(ids) and ids != [] ->
        ids = Enum.map(ids, &to_string/1)
        Enum.filter(pairs, fn {id, _edit} -> to_string(id) in ids end)

      _ ->
        pairs
    end
  end

  # Carries out a taken proposal through the handler the modal's own button
  # sends to, so the guards, notices and queue moves are that button's.
  defp take_review_proposal(socket, %{verdict: verdict, args: args} = proposal) do
    case String.split(proposal.item, ":", parts: 2) do
      ["candidate", _id] -> take_candidate_verdict(socket, to_string(verdict), args)
      ["failure", _id] -> take_failure_verdict(socket, to_string(verdict), args)
    end
  end

  defp take_candidate_verdict(socket, verdict, args) do
    candidate = socket.assigns.diff_candidate
    test_id = to_string(socket.assigns.diff_test.id)
    params = %{"candidate-id" => to_string(candidate.id), "test-id" => test_id}

    case verdict do
      "accept_all" ->
        do_handle_event("apply_update", params, socket)

      "accept_body" ->
        do_handle_event("apply_body_only", params, socket)

      "accept_headers" ->
        skipped = args |> proposal_arg("skip_headers") |> List.wrap() |> MapSet.new()
        do_handle_event("apply_headers_only", params, assign(socket, :skipped_headers, skipped))

      "accept_status" ->
        status = to_string(socket.assigns.diff_view[:status_code_new])

        do_handle_event(
          "apply_status_code",
          %{"test-id" => test_id, "status-code" => status},
          socket
        )

      "dismiss" ->
        do_handle_event("dismiss_update", params, socket)

      "mark_applied" ->
        {:noreply, mark_candidate_applied(socket, candidate, test_id)}

      "ignore_body_path" ->
        do_handle_event(
          "add_body_ignore_path",
          %{"test-id" => test_id, "path" => proposal_arg(args, "path")},
          socket
        )

      "ignore_header" ->
        do_handle_event(
          "ignore_single_header",
          %{"test-id" => test_id, "header-name" => proposal_arg(args, "name")},
          socket
        )
    end
  end

  defp take_failure_verdict(socket, "accept_assertions", args) do
    accept_assertion_set(
      socket,
      proposal_assertion_pairs(socket.assigns.selected_execution, args)
    )
  end

  # Settles the shown candidate as applied after partial accepts: the
  # bookkeeping of the other settling verdicts (scope, queue, banner).
  defp mark_candidate_applied(socket, candidate, test_id) do
    if staleness_blocked?("mark_applied (candidate_id=#{candidate.id})") do
      send(self(), {:tests_list_tab_notify, :error, "Test staleness updates are not available"})
      socket
    else
      case Review.mark_applied(to_string(candidate.id), review_opts(socket)) do
        {:ok, settled} ->
          send(self(), {:tests_list_tab_notify, :success, "Update marked as applied"})

          socket
          |> drop_from_updates_scope(test_id)
          |> settle_in_queue(settled.id)
          |> assign(:diff_candidate, settled)

        {:error, {:already_settled, settled}} ->
          candidate_already_settled(socket, settled, test_id)

        {:error, error} ->
          Logger.error("Failed to mark candidate #{candidate.id} applied: #{inspect(error)}")
          send(self(), {:tests_list_tab_notify, :error, "Failed to mark the update applied"})
          socket
      end
    end
  end

  # Who is in the shared review, in the modal's heading as the editors show
  # who is in a pipeline or a test, each with where they are: their item's
  # position in this view's queue (a click opens it), "here" on the item on
  # screen, or "elsewhere" outside this view's queue.
  attr :id, :string, required: true
  attr :participants, :list, required: true
  attr :me, :string, default: nil
  attr :places, :map, default: %{}
  attr :myself, :any, required: true

  defp review_participants(assigns) do
    ~H"""
    <div :if={@participants != []} id={@id} class="flex min-w-0 items-center">
      <EditingPresence.header
        participants={@participants}
        me={@me}
        noun="review"
        places={@places}
        jump="review_jump"
        jump_target={@myself}
      />
    </div>
    """
  end

  @doc false
  # Where each other participant in the review is, for its chip: by participant id,
  # `%{label, title, jump}` (see `EditingPresence.header/1`). `queue` is the
  # items of the review on screen, in order.
  def review_places(assigns, queue) do
    current = review_item(assigns)
    total = length(queue)

    for participant <- assigns.review_participants,
        participant.id != assigns.review_participant_id,
        place = review_place(participant.focus, current, queue, total),
        into: %{},
        do: {participant.id, place}
  end

  defp review_place(nil, _current, _queue, _total), do: nil

  defp review_place(item, item, _queue, _total),
    do: %{label: "here", title: "On the item you are looking at", jump: nil}

  defp review_place(item, _current, queue, total) do
    case Enum.find_index(queue, &(&1 == item)) do
      nil ->
        %{label: "elsewhere", title: "On an item outside your review", jump: nil}

      slot ->
        %{label: "#{slot + 1}", title: "On #{slot + 1} of #{total}: click to open it", jump: item}
    end
  end

  @doc false
  def review_queue_items(%{review_queue: queue}),
    do: Enum.map(queue, &candidate_item(&1.candidate_id))

  @doc false
  def failure_queue_items(%{failure_queue: queue}), do: Enum.map(queue, &failure_item/1)

  # Who else is on this item, a decision made here by somebody else, and an
  # agent's proposal for it. Shared by both review modals; who is in the
  # review shows in the modal's heading (`review_participants/1`).
  attr :id, :string, required: true
  attr :item, :string, default: nil
  attr :participants, :list, required: true
  attr :others, :list, default: []
  attr :solo_with, :list, default: nil
  attr :outside, :map, default: nil
  attr :proposal, :map, default: nil
  attr :take_blocked, :string, default: nil
  attr :myself, :any, required: true

  defp review_presence(assigns) do
    ~H"""
    <div
      :if={@participants != [] or @solo_with != nil}
      id={@id}
      data-review-item={@item}
      class="space-y-2"
    >
      <p
        :if={@others != []}
        id={@id <> "-on-item"}
        class="text-xs text-gray-700 dark:text-gray-300"
      >
        <.icon name="hero-eye" class="w-3.5 h-3.5 inline mr-1" />
        {Enum.map_join(@others, ", ", & &1.name)} {if length(@others) == 1, do: "is", else: "are"} on this
        <span :for={participant <- Enum.filter(@others, &(&1[:note] not in [nil, ""]))}>
          ({participant.name}: {participant.note})
        </span>
      </p>
      <.callout :if={@solo_with} id={@id <> "-solo"} kind={:info} size={:sm}>
        {Enum.join(@solo_with, ", ")} {if length(@solo_with) == 1, do: "is", else: "are"} already reviewing. Reviewing together needs the collaborative editing licence; you are reviewing on your own.
      </.callout>
      <.callout
        :if={@outside && @outside.item == @item}
        id={@id <> "-outside"}
        kind={:info}
        size={:sm}
      >
        <span class="font-medium">{@outside.text}</span>
      </.callout>
      <div
        :if={@proposal}
        id={@id <> "-proposal"}
        class="p-3 rounded-lg bg-white dark:bg-gray-900/60 border border-gray-200 dark:border-gray-700 border-l-4 border-l-violet-500"
      >
        <p class="text-sm text-gray-900 dark:text-gray-100">
          <.icon
            name="hero-light-bulb"
            class="w-4 h-4 inline mr-1 text-violet-600 dark:text-violet-400"
          />
          <span class="font-medium">{@proposal.by}</span>
          suggests:
          <span class="font-semibold">{review_verdict_label(@proposal.verdict, @proposal.args)}</span><span :if={
            @proposal.reason not in [nil, ""]
          }> — {@proposal.reason}</span>
        </p>
        <p
          :if={@take_blocked}
          id={@id <> "-proposal-blocked"}
          class="mt-1 text-xs text-gray-600 dark:text-gray-300"
        >
          Not offered here: {@take_blocked}
        </p>
        <div class="mt-2 flex gap-2">
          <button
            :if={!@take_blocked}
            type="button"
            id={@id <> "-take"}
            phx-click="take_review_proposal"
            phx-target={@myself}
            phx-value-item={@proposal.item}
            class="alternera-btn alternera-btn-primary alternera-btn-sm"
          >
            Take
          </button>
          <button
            type="button"
            id={@id <> "-decline"}
            phx-click="decline_review_proposal"
            phx-target={@myself}
            phx-value-item={@proposal.item}
            class="alternera-btn alternera-btn-secondary alternera-btn-sm"
          >
            Decline
          </button>
        </div>
      </div>
    </div>
    """
  end

  # -- Failure review queue --
  #
  # One item per failing TEST, not per failed execution: the queue then has a
  # natural end (the badge clears when the test is saved) and never re-serves
  # the same mock a hundred times because it was hit a hundred times.

  # Keeps the open modal pointed at the saved test, then re-checks the failed
  # assertions against it.
  defp put_modal_test(socket, test) do
    case socket.assigns.selected_execution do
      nil ->
        socket

      execution ->
        socket
        |> assign(:selected_execution, %{execution | test: test})
        |> put_assertion_states()
    end
  end

  # Re-checks the failed assertions against the test as it is now
  # (`TestExecutionView.assertion_states/2`).
  defp put_assertion_states(socket) do
    assign(
      socket,
      :assertion_states,
      TestExecutionView.assertion_states(
        socket.assigns.selected_execution,
        socket.assigns[:assertion_ignore_globals] || []
      )
    )
  end

  # A click on an execution, or on a test's latest one: a Workbench
  # tab of its own.
  defp show_execution(socket, execution) do
    Workbench.open_or_queue(socket, "test-execution:" <> execution.id)
  end

  # An accepted value, operator or normalization: the modal follows the
  # saved test, the assertion counts as settled, and a failure review moves
  # on.
  defp assertion_accepted({:ok, updated_test, message}, socket, assertion_id) do
    send(self(), {:tests_list_tab_notify, :success, message})

    {:noreply,
     socket
     |> put_modal_test(updated_test)
     |> mark_assertions_resolved([assertion_id])
     |> maybe_complete_failure_review()}
  end

  defp assertion_accepted({:error, message}, socket, _assertion_id) do
    send(self(), {:tests_list_tab_notify, :error, message})
    {:noreply, socket}
  end

  defp mark_assertions_resolved(socket, assertion_ids) do
    resolved =
      Enum.reduce(assertion_ids, socket.assigns.resolved_assertions, &MapSet.put(&2, &1))

    socket
    |> assign(:resolved_assertions, resolved)
    |> assign(:failure_review_changed?, true)
    |> remember_resolved_assertions(resolved)
  end

  # Accepting is the only thing that settles an assertion the modal cannot
  # re-check, so it has to outlive a step to the next failure and back.
  defp remember_resolved_assertions(socket, resolved) do
    case Enum.at(socket.assigns.failure_queue, socket.assigns.failure_index) do
      nil ->
        socket

      test_id ->
        assign(
          socket,
          :failure_resolved_by_test,
          Map.put(socket.assigns.failure_resolved_by_test, test_id, resolved)
        )
    end
  end

  @doc false
  # Failing assertions this modal can settle, each with the edit that settles
  # it (`Review.Assertions.acceptable/1`).
  defdelegate acceptable_assertions(execution), to: ReviewAssertions, as: :acceptable

  @doc false
  defdelegate presence_operator?(operator), to: ReviewAssertions

  @doc false
  defdelegate flip_presence(operator), to: ReviewAssertions

  @doc false
  # A failure whose observed value was redacted cannot be accepted, but it is
  # still open: it keeps the review unresolved.
  def failure_review_resolved?(execution, resolved_assertions, assertion_states \\ %{}) do
    acceptable = Enum.map(acceptable_assertions(execution), fn {id, _edit} -> id end)

    case acceptable ++ ReviewAssertions.redacted_failures(execution) do
      [] ->
        false

      ids ->
        Enum.all?(ids, &assertion_settled?(&1, resolved_assertions, assertion_states))
    end
  end

  @doc false
  # The acceptable failures not settled yet: what "Accept all values" writes.
  def open_assertions(execution, resolved_assertions, assertion_states) do
    execution
    |> acceptable_assertions()
    |> Enum.reject(fn {id, _edit} ->
      assertion_settled?(id, resolved_assertions, assertion_states)
    end)
  end

  defp assertion_settled?(id, resolved_assertions, assertion_states),
    do: Map.get(assertion_states, id) == :passing or MapSet.member?(resolved_assertions, id)

  @doc false
  # Assertion results are stored either as a bare list or wrapped in a summary
  # map, and with string or atom keys depending on the writer.
  defdelegate assertion_result_list(results), to: ReviewAssertions, as: :result_list

  @doc false
  # The test behind an execution, when it is loaded and still exists — the
  # failure header shows its labels the same way the update header does.
  defdelegate execution_test(execution), to: TestExecutionView

  @doc false
  def failure_position(%{failure_queue: queue, failure_index: index}) when length(queue) > 1 do
    "#{index + 1} of #{length(queue)}"
  end

  def failure_position(_assigns), do: nil

  defp start_failure_review(socket, []) do
    send(self(), {:tests_list_tab_notify, :info, "No failures to review"})
    socket
  end

  defp start_failure_review(socket, test_ids) do
    socket
    |> join_review_session()
    |> assign(:failure_queue, test_ids)
    |> then(fn socket ->
      {item, socket} = claim_first(socket, Enum.map(test_ids, &failure_item/1))
      first = Enum.find_index(test_ids, &(failure_item(&1) == item))
      assign(socket, :failure_index, first || 0)
    end)
    |> assign(:failure_review_complete, false)
    |> assign(:failure_resolved_by_test, %{})
    |> assign(:failure_review_changed?, false)
    |> open_current_failure()
  end

  defp open_current_failure(socket) do
    case Enum.at(socket.assigns.failure_queue, socket.assigns.failure_index) do
      nil ->
        finish_failure_review(socket)

      test_id ->
        # The test may have been fixed, deleted or pruned since the list loaded;
        # step past it rather than opening an empty modal.
        case load_latest_failed_execution(socket, test_id) do
          {:ok, execution} ->
            # Stepping back to a failure restores what was already accepted on
            # it. Assertion ids are only unique WITHIN a test, so they are kept
            # per test id rather than in one flat set.
            socket
            |> assign(:selected_execution, enrich_assertion_results(execution))
            |> assign(
              :resolved_assertions,
              Map.get(socket.assigns.failure_resolved_by_test, test_id, MapSet.new())
            )
            |> load_assertion_ignore_globals()
            |> put_assertion_states()

          :none ->
            advance_failure_review(socket)
        end
    end
  end

  defp advance_failure_review(socket) do
    {index, socket} = step_failure_index(socket, 1)

    socket
    |> assign(:failure_index, index)
    |> open_current_failure()
  end

  defp rewind_failure_review(%{assigns: %{failure_index: 0}} = socket), do: socket

  defp rewind_failure_review(socket) do
    {index, socket} = step_failure_index(socket, -1)

    socket
    |> assign(:failure_index, index)
    |> open_current_failure()
  end

  # The nearest failure in that direction nobody else in the shared review
  # is on, claimed in the same session call (`claim_first/2`); the adjacent
  # one when every failure there is claimed (or none is left: an index past
  # the end ends the review, as before).
  defp step_failure_index(socket, step) do
    queue = socket.assigns.failure_queue
    index = socket.assigns.failure_index

    slots =
      if step > 0,
        do: Range.new(index + 1, length(queue) - 1, 1),
        else: Range.new(index - 1, 0, -1)

    slotted = Enum.map(slots, &{&1, failure_item(Enum.at(queue, &1))})

    case claim_first(socket, Enum.map(slotted, &elem(&1, 1))) do
      {nil, socket} ->
        {index + step, socket}

      {item, socket} ->
        {slot, _item} = Enum.find(slotted, &(elem(&1, 1) == item))
        {slot, socket}
    end
  end

  # Settling a queued failure steps to the next one; settling the LAST one ends
  # the review on the "everything handled" panel.
  defp maybe_complete_failure_review(socket) do
    settled? =
      failure_review_resolved?(
        socket.assigns.selected_execution,
        socket.assigns.resolved_assertions,
        socket.assigns.assertion_states
      )

    cond do
      not settled? -> socket
      last_failure_item?(socket) -> finish_failure_review(socket)
      length(socket.assigns.failure_queue) > 1 -> advance_failure_review(socket)
      true -> socket
    end
  end

  # As above: a single failure review stays open on the settled execution.
  defp last_failure_item?(socket) do
    length(socket.assigns.failure_queue) > 1 and
      socket.assigns.failure_index == length(socket.assigns.failure_queue) - 1
  end

  defp finish_failure_review(socket) do
    socket
    |> assign(:selected_execution, nil)
    |> assign(:failure_queue, [])
    |> assign(:failure_index, 0)
    |> assign(:failure_review_complete, true)
    |> refresh_after_review()
  end

  defp load_latest_failed_execution(socket, test_id) do
    case Alternera.Testing.TestExecution
         |> TrafficQuery.all_history("latest FAILED execution for one test, however old")
         |> Ash.Query.filter(test_id == ^test_id and execution_result in [:error, :failure])
         |> Ash.Query.sort(inserted_at: :desc)
         |> Ash.Query.limit(1)
         |> Ash.Query.load([:test_name, :test_type, :test])
         |> Ash.read_one(actor: socket.assigns.current_user, tenant: socket.assigns.tenant_id) do
      {:ok, execution} when not is_nil(execution) ->
        {:ok, execution}

      {:ok, nil} ->
        :none

      {:error, error} ->
        Logger.error(
          "[TestsListTab] Failed to load latest failure for test #{test_id}: #{inspect(error)}"
        )

        :none
    end
  end

  # Pending candidates for the given tests, oldest first.
  defp pending_review_items([], _current_user, _tenant_id), do: []

  defp pending_review_items(test_ids, current_user, tenant_id) do
    alias Alternera.Testing.TestUpdateCandidate

    TestUpdateCandidate
    |> Ash.Query.filter(test_id in ^test_ids and is_nil(applied_at) and is_nil(dismissed_at))
    |> Ash.Query.sort(detected_at: :asc)
    |> Ash.read!(actor: current_user, tenant: tenant_id)
    |> Enum.map(&%{test_id: to_string(&1.test_id), candidate_id: to_string(&1.id)})
  end

  defp start_review(socket, test_ids) do
    items =
      pending_review_items(test_ids, socket.assigns.current_user, socket.assigns.tenant_id)

    if items == [] do
      send(self(), {:tests_list_tab_notify, :info, "No updates to review"})
      socket
    else
      begin_review(socket, items)
    end
  end

  # Opens the first reviewable candidate of `items`. The opening walk prunes
  # entries that resolve or vanish as they open (rules covered them, or they
  # were removed), so the initial count only counts things the
  # user will actually review — `review_started_count` is captured AFTER the
  # prune and gates the nav header for the whole session. When nothing at all
  # is left to show the modal never opens, but the walk may have stamped
  # candidates resolved, so the list is reloaded rather than left advertising
  # updates that no longer exist.
  defp begin_review(socket, items) do
    # Joined before the first item opens, so the opening walk already
    # passes over items somebody else is on.
    socket =
      socket
      |> join_review_session()
      |> assign(:review_queue, items)
      |> assign(:review_index, 0)
      |> reset_review_settled()
      |> assign(:review_complete, false)

    case open_ahead(socket, 0) do
      {:ok, opened} ->
        assign(opened, :review_started_count, length(opened.assigns.review_queue))

      {:none, walked} ->
        send(self(), {:tests_list_tab_notify, :info, "No updates to review"})

        walked
        |> assign(:review_queue, [])
        |> assign(:review_index, 0)
        |> assign(:review_started_count, 0)
        |> close_diff_assigns()
        |> refresh_after_review()
    end
  end

  # Resolution happens inside the modal, which never reloads the list, so the
  # toolbar scope has to be trimmed here or it keeps offering a test that has
  # nothing left to review. The test's own count is read again (a review
  # settles one candidate at a time, so this is one query per verdict).
  defp drop_from_updates_scope(socket, test_id) do
    counts = pending_counts([test_id], socket.assigns.tenant_id)

    if Map.get(counts, test_id, 0) > 0 do
      put_update_count(socket, test_id, counts[test_id])
    else
      socket
      |> assign(:updates_test_ids, List.delete(socket.assigns.updates_test_ids, test_id))
      |> put_update_count(test_id, nil)
    end
  end

  # Each test's pending candidates, by test id: what the review steps
  # through, one step per candidate. The toolbar button and the tree's group
  # badges both add these up (`update_counts`), so one mock with three
  # candidates counts three everywhere. Read in one grouped query when the
  # list loads; a row refreshed on its own counts its loaded candidates.
  defp pending_counts([], _tenant_id), do: %{}

  defp pending_counts(test_ids, tenant_id) do
    import Ecto.Query

    from(c in Alternera.Testing.TestUpdateCandidate,
      where:
        c.test_id in ^test_ids and c.tenant_id == ^tenant_id and
          is_nil(c.applied_at) and is_nil(c.dismissed_at),
      group_by: c.test_id,
      select: {c.test_id, count(c.id)}
    )
    |> Alternera.Repo.all()
    |> Map.new(fn {test_id, count} -> {to_string(test_id), count} end)
  end

  # A test's pending count from its loaded `update_candidates`, nil when they
  # are not loaded.
  defp loaded_pending_count(test) do
    case Map.get(test, :update_candidates) do
      candidates when is_list(candidates) ->
        Enum.count(candidates, &(is_nil(&1.applied_at) and is_nil(&1.dismissed_at)))

      _not_loaded ->
        nil
    end
  end

  defp put_update_count(socket, test_id, count) do
    counts =
      if count in [nil, 0],
        do: Map.delete(socket.assigns.update_counts, test_id),
        else: Map.put(socket.assigns.update_counts, test_id, count)

    socket
    |> assign(:update_counts, counts)
    |> assign_updates_total()
  end

  defp assign_updates_total(socket) do
    %{updates_test_ids: ids, update_counts: counts} = socket.assigns
    total = Enum.reduce(ids, 0, &(&2 + Map.get(counts, &1, 0)))
    assign(socket, :updates_available_count, total)
  end

  # The review scope is whatever this view has loaded — one page in the table,
  # the current tree load otherwise. The tests come from the list just read;
  # their pending counts take one grouped query.
  defp assign_updates_scope(socket, tests) do
    ids = tests |> Enum.filter(& &1.update_available) |> Enum.map(&to_string(&1.id))

    socket
    |> assign(:updates_test_ids, ids)
    |> assign(:update_counts, pending_counts(ids, socket.assigns.tenant_id))
    |> assign_updates_total()
  end

  # The toolbar counts are computed when the list loads. A row refreshed on its
  # own — an execution arriving, a staleness check finishing — has to fold its
  # own state back in, or the review buttons only show up after a page reload.
  defp sync_review_scopes(socket, test) do
    socket
    |> sync_updates_scope(test)
    |> sync_review_scope(:failing_test_ids, :failing_count, test, failing?(test))
    |> sync_views(test)
  end

  # A row in the updates scope may have gained or lost a candidate. Its
  # refresh loads them (`restream_test_into_list/2`,
  # `maybe_update_labels_view/2`), so they are counted without a query; only
  # a row read without them is counted from the database. A row that was and
  # stays out of the scope changes nothing.
  defp sync_updates_scope(socket, test) do
    id = to_string(test.id)
    in_scope? = test.update_available == true
    was? = id in (socket.assigns[:updates_test_ids] || [])

    cond do
      not in_scope? and not was? ->
        socket

      not in_scope? ->
        socket
        |> sync_review_scope(:updates_test_ids, :updates_available_count, test, false)
        |> put_update_count(id, nil)

      true ->
        count =
          loaded_pending_count(test) ||
            Map.get(pending_counts([id], socket.assigns.tenant_id), id, 0)

        socket
        |> sync_review_scope(:updates_test_ids, :updates_available_count, test, true)
        |> put_update_count(id, count)
    end
  end

  defp sync_review_scope(socket, ids_key, count_key, test, in_scope?) do
    id = to_string(test.id)
    ids = socket.assigns[ids_key] || []

    ids =
      cond do
        in_scope? and id not in ids -> ids ++ [id]
        not in_scope? -> List.delete(ids, id)
        true -> ids
      end

    socket
    |> assign(ids_key, ids)
    |> assign(count_key, length(ids))
  end

  # Same shape as the updates scope: derived from the rows this view already
  # holds, so a failure count costs no query.
  defp assign_failures_scope(socket, tests) do
    ids = tests |> Enum.filter(&failing?/1) |> Enum.map(&to_string(&1.id))

    socket
    |> assign(:failing_test_ids, ids)
    |> assign(:failing_count, length(ids))
  end

  @doc false
  # A disabled mock cannot fail again, and `last_execution_result` is scoped to
  # executions newer than the test's own `updated_at` — so saving a test clears
  # it here without any extra state to track.
  def failing?(%{enabled: true, last_execution_result: result})
      when result in [:error, :failure],
      do: true

  def failing?(_test), do: false

  @doc false
  def failures_count(nodes) do
    Enum.reduce(nodes, 0, fn
      {:group, group}, acc -> acc + failures_count(group.children)
      {:test, test, _path}, acc -> if failing?(test), do: acc + 1, else: acc
    end)
  end

  @doc false
  # The pending updates under a group, as the toolbar counts them
  # (`update_counts`, by test id): a mock flagged before its count is read
  # counts one.
  def updates_count(nodes, update_counts) do
    Enum.reduce(nodes, 0, fn
      {:group, group}, acc ->
        acc + updates_count(group.children, update_counts)

      {:test, test, _path}, acc ->
        if test.update_available,
          do: acc + max(Map.get(update_counts, to_string(test.id), 1), 1),
          else: acc
    end)
  end

  defp refresh_after_review(socket) do
    if socket.assigns.view_mode == :labels do
      socket |> load_labels_view_tests() |> build_labels_tree()
    else
      load_tests(socket)
    end
  end

  # Stamps the candidate applied/dismissed once every section is accepted or
  # covered by ignore rules — but never navigates: the resolved candidate
  # stays on screen with its applied/dismissed banner (though it gives up its
  # queue slot), and the queue only moves when the user presses Next or
  # Previous. (The one exception is OPENING a queue position: `open_ahead/2`
  # steps past a candidate that is already resolved as it opens, so a rule
  # added after detection never costs a review step.)
  defp maybe_resolve_candidate(%{assigns: %{diff_candidate: nil}} = socket), do: socket
  defp maybe_resolve_candidate(%{assigns: %{diff_view: nil}} = socket), do: socket

  defp maybe_resolve_candidate(socket) do
    candidate = socket.assigns.diff_candidate

    if drift_finding?(candidate) do
      # A finding's view has no live sections, so section states would read
      # "resolved" the moment it opens. Findings only close via an explicit
      # Dismiss here or the sweeper once every reported path is covered.
      socket
    else
      do_maybe_resolve_candidate(socket, candidate)
    end
  end

  defp do_maybe_resolve_candidate(socket, candidate) do
    states =
      diff_section_states(
        socket.assigns.diff_view,
        socket.assigns.diff_test,
        socket.assigns.diff_tenant
      )

    already_resolved? = candidate.applied_at != nil or candidate.dismissed_at != nil

    if diff_resolved?(states) and not already_resolved? do
      resolve_candidate(socket, candidate, socket.assigns.diff_accepted?)
    else
      socket
    end
  end

  defp resolve_candidate(socket, candidate, accepted?) do
    verdict = if accepted?, do: :applied, else: {:dismissed, @ignored_by_rules_reason}

    case Review.settle_candidate(candidate, verdict, review_opts(socket)) do
      {:ok, resolved} ->
        socket = drop_from_updates_scope(socket, to_string(socket.assigns.diff_test.id))

        message =
          if accepted?,
            do: "Update applied - nothing left to review",
            else: "Nothing left to review - every change is covered by ignore rules"

        send(self(), {:tests_list_tab_notify, :success, message})

        # Resolved keeps its slot in the queue and counts as settled; the
        # candidate stays on screen with its banner. One that resolves the
        # moment a walk opens it is pruned by the walk instead.
        socket
        |> settle_in_queue(resolved.id)
        |> assign(:diff_candidate, resolved)

      {:error, {:already_settled, settled}} ->
        candidate_already_settled(socket, settled, to_string(socket.assigns.diff_test.id))

      {:error, error} ->
        Logger.error("Failed to resolve update candidate #{candidate.id}: #{inspect(error)}")
        send(self(), {:tests_list_tab_notify, :error, "Failed to resolve the update"})
        socket
    end
  end

  @doc """
  The evidence line under a status finding.

  Counts come off the candidate, where the staleness run recorded them over the
  whole window; the modal must not recount from the sample it happens to hold.
  Returns nil for anything that is not a status finding.
  """
  def status_evidence(candidate, diff_view) do
    summary = (candidate && candidate.diff_summary) || %{}
    observed = Map.get(summary, "observed") || %{}
    examined = Map.get(summary, "examined")
    window = Map.get(summary, "window_hours")
    new_status = diff_view[:status_code_new]

    count = Map.get(observed, to_string(new_status))

    if Map.get(summary, "comparison") == "status_only" and is_integer(count) and
         is_integer(examined) and examined > 0 do
      "In the last #{window}h, #{count} of #{examined} matching exchanges returned " <>
        "#{new_status}.#{other_observed_statuses(observed, summary, new_status)}"
    end
  end

  defp other_observed_statuses(observed, summary, new_status) do
    recorded = Map.get(summary, "recorded_status")

    others =
      observed
      |> Enum.reject(fn {code, _n} -> code in [to_string(new_status), to_string(recorded)] end)
      |> Enum.sort_by(fn {_code, n} -> n end, :desc)
      |> Enum.map_join(", ", fn {code, n} -> "#{code} x#{n}" end)

    if others == "", do: "", else: " Also seen: #{others}."
  end

  @doc false
  # A body-drift finding: evidence that the endpoint's response shape has
  # moved, never an adoptable update. The row, the modal and the footer all
  # branch on this.
  def drift_finding?(%{diff_summary: %{"comparison" => "body_drift"}}), do: true
  def drift_finding?(_), do: false

  @doc """
  The representative sample behind a drift finding, as a real body diff
  against the mock.

  Read-only evidence, deliberately kept out of `build_diff_view/5`: feeding it
  there would light up the regular accept sections, and a drift finding is not
  an adoptable candidate. Its samples are, by construction, requests whose
  identity did NOT match this mock — `SimilarityMatcher`'s drift pool is
  template-only siblings plus relevance-gate failures — so taking one is an
  explicit human override, not an Accept. The reason is shown next to the
  button so the override is informed.

  Returns nil for anything that is not a drift finding.
  """
  def drift_sample_view(candidate, test, actor, tenant_id, tenant \\ nil)

  def drift_sample_view(candidate, test, actor, tenant_id, tenant) do
    if drift_finding?(candidate) do
      build_drift_sample_view(candidate, test, actor, tenant_id, tenant)
    end
  end

  defp build_drift_sample_view(candidate, test, actor, tenant_id, tenant) do
    alias Alternera.Testing.IgnoreRuleMatcher
    alias Alternera.Testing.ResponseDiffer

    reason = Map.get(candidate.diff_summary || %{}, "representative_reason")

    case Ash.get(Alternera.Proxy.HttpExchange, candidate.exchange_id,
           actor: actor,
           tenant: tenant_id
         ) do
      {:ok, exchange} ->
        rules = IgnoreRuleMatcher.merge_ignore_rules(test, tenant)
        view = ResponseDiffer.generate_diff(test, exchange, rules)

        %{
          gone?: false,
          reason: reason,
          exchange_id: exchange.id,
          status_code: exchange.status_code,
          response_diff: view.response_diff,
          body_available?: is_binary(ResponseDiffer.response_body(exchange))
        }

      {:error, error} ->
        Logger.warning(
          "[TestsListTab] Drift sample exchange #{candidate.exchange_id} unavailable: " <>
            "#{inspect(error)}"
        )

        %{
          gone?: true,
          reason: reason,
          exchange_id: candidate.exchange_id,
          status_code: nil,
          response_diff: nil,
          body_available?: false
        }
    end
  end

  # The `SimilarityMatcher` drift-pool reasons, each as {what differs from
  # this mock's identity, the sentence the sample caveat uses}. One table so
  # the "differs in" line and the caveat cannot drift apart.
  @drift_reasons %{
    "template_only" => {"URL", "a different URL matching the same endpoint template"},
    "conditions" =>
      {"match conditions", "a request that does not satisfy this mock's match conditions"},
    "query_values" =>
      {"query parameter values", "a request with different query parameter values"},
    "body" => {"request body", "a request with a different request body"},
    "unknown_body" =>
      {"request body (could not be read)",
       "a request whose body could not be read for comparison"}
  }

  @doc false
  # Plain-English rendering of the relevance-gate reason recorded on the
  # finding.
  def drift_reason_label(reason) do
    case Map.fetch(@drift_reasons, reason) do
      {:ok, {_differs_in, label}} -> label
      :error -> "a request that did not match this mock's identity"
    end
  end

  @doc false
  # The same reason as the part of the identity that differs, for the
  # "Same endpoint" line; nil for a reason this table does not know.
  def drift_reason_differs_in(reason) do
    case Map.fetch(@drift_reasons, reason) do
      {:ok, {differs_in, _label}} -> differs_in
      :error -> nil
    end
  end

  @doc false
  # Why the drift finding's representative sample counts as this mock's
  # endpoint, as the staleness run recorded it. Read off the candidate like
  # `candidate_match/1`. nil for findings recorded before the endpoint was
  # stored, so the line is hidden rather than half-empty.
  def drift_match(%{diff_summary: %{"representative_endpoint" => endpoint} = summary})
      when is_binary(endpoint) and endpoint != "" do
    %{
      endpoint: endpoint,
      via: drift_via_label(Map.get(summary, "representative_via")),
      differs_in: drift_reason_differs_in(Map.get(summary, "representative_reason"))
    }
  end

  def drift_match(_), do: nil

  @doc false
  # How the sample joined this endpoint's traffic (`representative_via`).
  def drift_via_label("url"), do: "has this mock's exact URL"
  def drift_via_label("url_template"), do: "same URL shape as this mock's URL"
  def drift_via_label("url_condition"), do: "matches this mock's URL pattern"
  def drift_via_label("host_path"), do: "matches this mock's host and path"
  def drift_via_label(_), do: nil

  @doc false
  # Added/removed paths off a drift summary, most frequent first, as
  # `{path, count}` tuples. Counts were taken over the sampled bodies by the
  # staleness run; the UI never recounts.
  def drift_paths(summary, key) when key in ["paths_added", "paths_removed"] do
    (Map.get(summary || %{}, key) || %{})
    |> Enum.sort_by(fn {_path, count} -> count end, :desc)
  end

  @doc false
  # "n of N": N is the number of sampled responses that actually carried the
  # path's parent container (an empty collection says nothing about its
  # elements). Findings stored before `paths_observed` existed fall back to
  # the whole window.
  def drift_observed(summary, path, sampled) do
    case get_in(summary || %{}, ["paths_observed", path]) do
      observed when is_integer(observed) and observed != sampled ->
        "#{observed} responses carrying its parent"

      _ ->
        "#{sampled} responses"
    end
  end

  @doc false
  # Contract 6.3: below five sampled bodies the finding must say how thin the
  # evidence is, prominently.
  def drift_low_sample?(summary) do
    case Map.get(summary || %{}, "sampled") do
      sampled when is_integer(sampled) -> sampled < 5
      _ -> false
    end
  end

  @doc false
  def drift_row_label(summary) do
    added = map_size(Map.get(summary || %{}, "paths_added") || %{})
    removed = map_size(Map.get(summary || %{}, "paths_removed") || %{})
    "Endpoint drift: #{added} added / #{removed} removed paths"
  end

  @doc false
  # The pairing explanation the checker recorded when it created the
  # candidate. Read off the candidate, not the rebuilt diff view - the live
  # re-diff regenerates its summary and does not carry it.
  def candidate_match(%{diff_summary: %{"match" => match}}) when is_map(match), do: match
  def candidate_match(_), do: nil

  @doc false
  # The volatile paths the checker recorded on the candidate, minus those the
  # test's and tenant's rules already cover — the list is frozen at detection
  # time, the rules are not.
  def candidate_volatile_paths(
        %{diff_summary: %{"volatile_paths" => paths}},
        test,
        tenant
      )
      when is_list(paths) do
    alias Alternera.Testing.IgnoreRuleMatcher

    rules = IgnoreRuleMatcher.merge_ignore_rules(test, tenant)
    Enum.reject(paths, &IgnoreRuleMatcher.body_value_path_ignored?(&1, rules))
  end

  def candidate_volatile_paths(_candidate, _test, _tenant), do: []

  @doc false
  def query_identity_label("equal"), do: "identical query parameters"
  def query_identity_label("no_params"), do: "no query parameters"
  def query_identity_label(other), do: to_string(other)

  @doc false
  def body_identity_label("exact"), do: "byte-identical request body"
  def body_identity_label("json_equal"), do: "JSON-equal request body"
  def body_identity_label("structural"), do: "same request body structure"
  def body_identity_label("no_body"), do: "no request body"
  def body_identity_label(other), do: to_string(other)

  @doc false
  # The set the "Allow" button would put in force: whatever the mock already
  # allows, plus the recorded status and the one observed.
  def allowed_status_codes(test, diff_view) do
    existing =
      get_in(test.ignored_diff_patterns || %{}, ["status_code", "allowed_status_codes"]) || []

    [diff_view[:status_code_old] || test.status_code, diff_view[:status_code_new]]
    |> Enum.concat(existing)
    |> Enum.reject(&is_nil/1)
    |> Enum.uniq()
    |> Enum.sort()
  end

  @doc false
  def allowed_status_codes_param(test, diff_view),
    do: test |> allowed_status_codes(diff_view) |> Enum.join(",")

  @doc false
  def allowed_status_codes_label(test, diff_view) do
    case allowed_status_codes(test, diff_view) do
      [a, b] -> "#{a} and #{b}"
      codes -> Enum.join(codes, ", ")
    end
  end

  @doc false
  # The exchange's content type, as recorded on the candidate's diff. Only the
  # headers carry it once the body comparison has been skipped.
  def exchange_content_type(diff_view) do
    diff_view
    |> Map.get(:headers_diff, %{})
    |> Enum.find_value(fn {name, change} ->
      if String.downcase(to_string(name)) == "content-type" do
        Map.get(change, "new") || Map.get(change, :new) || Map.get(change, "value") ||
          Map.get(change, :value)
      end
    end)
  end

  @doc false
  def diff_resolved?(states) do
    Enum.all?([states.status, states.headers, states.body], &(&1 in [:none, :ignored]))
  end

  attr :state, :atom, required: true

  defp section_badge(%{state: :ignored} = assigns) do
    ~H"""
    <span class="alternera-pill alternera-pill-round alternera-pill-gray">
      <.icon name="hero-eye-slash" class="w-3 h-3 mr-1" /> Covered by ignore rules
    </span>
    """
  end

  defp section_badge(assigns), do: ~H""

  @doc """
  The body diff as it should be *displayed*.

  The staleness checker evaluates the whitespace rule against a rewritten diff
  (see `IgnoreRuleMatcher.strip_whitespace_only_changes/1`), so the preview has
  to show the same rewritten diff — otherwise the modal keeps highlighting
  changes the rule has already discounted.
  """
  def display_body_diff(diff, test, tenant) when is_binary(diff) do
    alias Alternera.Testing.IgnoreRuleMatcher

    rules = IgnoreRuleMatcher.merge_ignore_rules(test, tenant)

    if get_in(rules, ["body", "ignore_whitespace"]) == true do
      IgnoreRuleMatcher.strip_whitespace_only_changes(diff)
    else
      diff
    end
  end

  def display_body_diff(diff, _test, _tenant), do: diff

  @doc false
  # Changed JSON fields of the body diff no rule covers yet, minus the ones
  # already offered as likely-volatile chips. Empty for a non-JSON body: the
  # ignore input would store the path as an XML or text rule there.
  def uncovered_body_diff_paths(diff, diff_view, candidate, test, tenant) do
    alias Alternera.Testing.IgnoreRuleMatcher

    summary = Map.get(diff_view, :diff_summary) || %{}
    content_type = Map.get(summary, :content_type) || Map.get(summary, "content_type")

    if content_type == "json" do
      volatile = candidate_volatile_paths(candidate, test, tenant)

      diff
      |> IgnoreRuleMatcher.uncovered_json_diff_paths(
        IgnoreRuleMatcher.merge_ignore_rules(test, tenant)
      )
      |> Enum.reject(&(&1 in volatile))
    else
      []
    end
  end

  @doc false
  # Lines of the shown body diff whose JSON field the merged rules ignore.
  def ignored_body_diff_lines(diff, test, tenant) do
    alias Alternera.Testing.IgnoreRuleMatcher

    IgnoreRuleMatcher.ignored_json_diff_lines(
      diff,
      IgnoreRuleMatcher.merge_ignore_rules(test, tenant)
    )
  end

  @doc false
  def get_ignored_header_names(test, cached_tenant \\ nil) do
    test_set = extract_ignored_header_set(test.ignored_diff_patterns)
    tenant_set = get_tenant_ignored_header_set(test.tenant_id, cached_tenant)
    all_names = MapSet.union(test_set, tenant_set)

    Map.new(all_names, fn name ->
      {name,
       header_ignore_source(MapSet.member?(test_set, name), MapSet.member?(tenant_set, name))}
    end)
  end

  defp extract_ignored_header_set(patterns) do
    headers = (patterns || %{})["headers"] || %{}
    ignored = headers["ignored"] || []
    MapSet.new(Enum.map(ignored, fn rule -> rule["name"] end))
  end

  defp get_tenant_ignored_header_set(_tenant_id, %Tenant{} = tenant) do
    extract_ignored_header_set(tenant.ignored_diff_patterns)
  end

  defp get_tenant_ignored_header_set(tenant_id, nil) do
    case Ash.get(Tenant, tenant_id, actor: Alternera.SystemActor.new()) do
      {:ok, tenant} when not is_nil(tenant) ->
        extract_ignored_header_set(tenant.ignored_diff_patterns)

      {:ok, nil} ->
        MapSet.new()

      {:error, error} ->
        Logger.error(
          "[TestsListTab] Failed to load tenant #{tenant_id} for header ignore rules: #{inspect(error)}"
        )

        MapSet.new()
    end
  end

  defp header_ignore_source(true, true), do: :both
  defp header_ignore_source(true, _), do: :test
  defp header_ignore_source(_, _), do: :tenant

  defp load_diff_tenant(tenant_id) do
    case Ash.get(Tenant, tenant_id, actor: Alternera.SystemActor.new()) do
      {:ok, tenant} ->
        tenant

      {:error, error} ->
        Logger.error(
          "[TestsListTab] Failed to load tenant #{tenant_id} for diff modal: #{inspect(error)}"
        )

        nil
    end
  end

  defp recompute_ignored_headers(socket) do
    if socket.assigns.diff_test do
      diff_tenant = socket.assigns[:diff_tenant]

      assign(
        socket,
        :ignored_header_names,
        get_ignored_header_names(socket.assigns.diff_test, diff_tenant)
      )
    else
      socket
    end
  end

  # Helper functions for "Add to Scenario" feature

  def filter_scenarios(scenarios, ""), do: scenarios
  def filter_scenarios(scenarios, nil), do: scenarios

  def filter_scenarios(scenarios, search) do
    search_lower = String.downcase(search)

    Enum.filter(scenarios, fn scenario ->
      String.contains?(String.downcase(scenario.name || ""), search_lower)
    end)
  end

  def default_step_type_for_test(:mock), do: "enable_mock"
  def default_step_type_for_test(:spy), do: "verify_spy"
  def default_step_type_for_test(:probe), do: "run_request"
  def default_step_type_for_test(_), do: "enable_mock"

  def format_step_type("enable_mock"), do: "Enable Mock"
  def format_step_type("disable_mock"), do: "Disable Mock"
  def format_step_type("run_request"), do: "Run Request"
  def format_step_type("verify_mock"), do: "Verify Mock"
  def format_step_type("verify_spy"), do: "Verify Spy"
  def format_step_type("wait_ms"), do: "Wait"
  def format_step_type(type), do: type

  def step_type_badge_class("enable_mock"),
    do: "alternera-pill-green"

  def step_type_badge_class("disable_mock"),
    do: "alternera-pill-yellow"

  def step_type_badge_class("run_request"),
    do: "alternera-pill-blue"

  def step_type_badge_class("verify_mock"),
    do: "alternera-pill-purple"

  def step_type_badge_class("verify_spy"),
    do: "alternera-pill-cyan"

  def step_type_badge_class("wait_ms"),
    do: "alternera-pill-gray"

  def step_type_badge_class(_),
    do: "alternera-pill-gray"

  # The licensed super admin, or a tenant admin (`TestExecutionView.tenant_admin?/2`).
  defp tenant_admin?(user, tenant_id), do: TestExecutionView.tenant_admin?(user, tenant_id)

  # The tenant's assertion-wide ignore paths, for the failure modal
  # (`TestExecutionView.ignore_globals/2`).
  defp load_assertion_ignore_globals(socket) do
    assign(
      socket,
      :assertion_ignore_globals,
      TestExecutionView.ignore_globals(socket.assigns.tenant_id, "TestsListTab")
    )
  end

  # The failure review's writes go through `Review.edit_assertions/3`, which
  # logs what failed; this only turns the answer into the flash.
  defp assertion_edit_failed(socket, :assertion_not_found, _message) do
    send(self(), {:tests_list_tab_notify, :error, "Assertion not found in test"})
    socket
  end

  defp assertion_edit_failed(socket, :busy, _message) do
    send(
      self(),
      {:tests_list_tab_notify, :error, "The test keeps changing - try again in a moment"}
    )

    socket
  end

  defp assertion_edit_failed(socket, error, message) do
    Logger.error("[TestsListTab] #{message}: #{inspect(error)}")
    send(self(), {:tests_list_tab_notify, :error, message})
    socket
  end

  defp enrich_assertion_results(execution),
    do: AssertionHelpers.enrich_assertion_results(execution)

  # The key `IgnoreRuleMatcher.remove_ignore_rule/3` takes for a body rule,
  # the same prefixes `remove_body_ignore_path` builds from the chip's kind.
  defp body_rule_identifier(%{"xml_path" => path}), do: "xml:" <> path
  defp body_rule_identifier(%{"text_line" => n}), do: "text_line:" <> to_string(n)
  defp body_rule_identifier(%{"text_regex" => regex}), do: "text_regex:" <> regex
  defp body_rule_identifier(%{"path" => path}), do: path
end
