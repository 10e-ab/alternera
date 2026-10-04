defmodule ReactiveProxyWeb.Tests.TestsListTab do
  @moduledoc """
  LiveComponent for managing tests (mocks, spies, probes).
  Extracted from TestsLive for tab-based architecture.
  """

  use ReactiveProxyWeb, :live_component

  import ReactiveProxyWeb.Components.ReactiveDetailsView
  require Logger
  require Ash.Query
  import ReactiveProxyWeb.NotificationHelpers
  alias ReactiveProxy.Accounts.Tenant
  alias ReactiveProxy.Accounts.TenantRole
  alias ReactiveProxy.Policies.SuperAdminCheck
  alias ReactiveProxy.Proxy.TrafficQuery
  alias ReactiveProxy.Testing.Assertions.Evaluator
  alias ReactiveProxy.Testing.Assertions.IgnoreFields
  alias ReactiveProxy.Testing.ProbeExecutor
  alias ReactiveProxy.Testing.Scenario
  alias ReactiveProxy.Testing.Test
  alias ReactiveProxy.Testing.TestExecution
  alias ReactiveProxy.Testing.TestMatcher
  alias ReactiveProxy.Testing.TestsRuntime
  alias ReactiveProxy.Testing.TestsStorage
  alias ReactiveProxy.Workers.TestStalenessChecker
  alias ReactiveProxyWeb.Components.ReactiveExpandableTree
  alias ReactiveProxyWeb.Components.TestExecutionComponents
  alias ReactiveProxyWeb.{JsonFormatter, XmlFormatter}
  alias ReactiveProxyWeb.Live.Shared.ExpansionIds
  alias ReactiveProxyWeb.Live.Shared.TestDisplayMasking
  alias ReactiveProxyWeb.Live.Shared.TreePaths
  alias ReactiveProxyWeb.Tests.AssertionHelpers
  alias ReactiveProxyWeb.TestWriteAccess

  import ReactiveProxyWeb.Components.ReactiveExpandableTree

  @page_size 20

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
     |> assign(:initialized, false)
     |> assign(:can_create_test, false)
     |> assign(:total_count, 0)
     |> assign(:displayed_count, 0)
     |> assign(:filters, %{"enabled" => "all", "priority" => "all", "name" => ""})
     |> assign(:active_filter_count, 0)
     |> assign(:filters_collapsed, false)
     |> assign(:expanded_rows, MapSet.new())
     |> assign(:expanded_sections, %{})
     |> assign(:test_executions, %{})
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
     |> assign(:review_complete, false)
     |> assign(:updates_available_count, 0)
     |> assign(:updates_test_ids, [])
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
     |> assign(:labels_view_tests, [])
     |> assign(:labels_expanded, MapSet.new())
     |> assign(:selected_execution, nil)
     # Masked until the tab knows its viewer (`assign_masking_scope/3`).
     |> assign(:masking_scope, nil)
     |> assign(:assertion_ignore_globals, [])
     |> assign(:resolved_assertions, MapSet.new())
     |> assign(:assertion_states, %{})
     |> assign(:execution_return_to, nil)
     |> assign(:execution_from_exchange, false)
     |> assign(:running_probes, MapSet.new())
     |> assign(:staleness_checking, MapSet.new())
     |> assign(:node_bulk_running, MapSet.new())
     |> assign(:show_add_to_scenario_modal, false)
     |> assign(:add_to_scenario_test, nil)
     |> assign(:available_scenarios, [])
     |> assign(:scenario_search, "")
     |> stream(:tests, [], reset: true)}
  end

  @impl true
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

    socket
    |> assign(:id, assigns[:id])
    |> assign(:tenant_id, tenant_id)
    |> assign(:current_user, current_user)
    |> assign(:timezone, assigns[:timezone] || "UTC")
    |> assign(:test_type, assigns[:test_type] || :mock)
    |> assign(:url_params, url_params)
    |> assign(:scenarios_enabled, assigns[:scenarios_enabled] || false)
    # Read by the page at mount and on a tenant change (TestWriteAccess). It
    # gates the create controls and the row menu's Run Probe: both need the
    # same role.
    |> assign(:can_create_test, assigns[:can_create_test] == true)
    |> assign_new(:is_tenant_admin, fn -> tenant_admin?(current_user, tenant_id) end)
    |> assign_masking_scope(current_user, tenant_id)
    |> maybe_refresh_after_editor_close(assigns)
  end

  defp maybe_update_core_assigns(socket, _), do: socket

  # The scope the viewer is shown a test's stored values under
  # (`TestDisplayMasking`): what the tab holds are the records, and what it
  # renders of them passes this scope first. Read when the tab gets its
  # viewer and again when the viewer or the tenant changes, not on every
  # update of the tab.
  defp assign_masking_scope(socket, current_user, tenant_id) do
    viewer = {current_user && Map.get(current_user, :id), tenant_id}

    if socket.assigns[:masking_viewer] == viewer do
      socket
    else
      socket
      |> assign(:masking_viewer, viewer)
      |> assign(:masking_scope, TestDisplayMasking.scope(current_user, tenant_id))
    end
  end

  defp maybe_refresh_after_editor_close(socket, _assigns), do: socket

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

  defp maybe_open_execution_from_url(
         %{assigns: %{selected_execution: %{id: id}}} = socket,
         %{"execution_id" => execution_id}
       )
       when id == execution_id,
       do: socket

  defp maybe_open_execution_from_url(socket, %{"execution_id" => execution_id} = params)
       when is_binary(execution_id) and execution_id != "" do
    tenant_id = socket.assigns.tenant_id
    current_user = socket.assigns.current_user

    return_to = params["return_to"]
    return_to = if return_to && return_to != "", do: return_to, else: nil

    case Ash.get(ReactiveProxy.Testing.TestExecution, execution_id,
           load: [:test_name, :test_type, :test],
           actor: current_user,
           tenant: tenant_id
         ) do
      {:ok, execution} ->
        execution = enrich_assertion_results(execution)

        socket
        |> assign(:selected_execution, execution)
        |> assign(:resolved_assertions, MapSet.new())
        |> put_assertion_states()
        |> assign(:execution_return_to, return_to)
        # Deep links come from an exchange's details — hide the circular
        # "View Exchange" action in the modal for this case.
        |> assign(:execution_from_exchange, true)

      {:error, error} ->
        Logger.error(
          "[TestsListTab] Failed to load execution from URL #{execution_id}: #{inspect(error)}"
        )

        socket
    end
  end

  defp maybe_open_execution_from_url(socket, _params), do: socket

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
        |> load_tests()
        |> maybe_open_execution_from_url(assigns[:url_params] || %{})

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

  defp apply_expanded(socket, expanded) do
    send(self(), {:tests_list_tab_expanded_changed, expanded})
    assign(socket, :labels_expanded, expanded)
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
    |> assign(:group_by_keys, parse_comma_list(params["tests_group_by"]))
    |> assign(:group_by_keys_initialized, group_by_initialized?)
    |> assign(:labels_expanded, parse_comma_set(params["tests_expanded"]))
    # Read once at init, so the short ids the URL carries are still short here;
    # sync_expanded_rows resolves them against the first page it loads.
    |> assign(:expanded_rows, ExpansionIds.parse(params[@row_expanded_param]))
    |> assign(:filters_collapsed, params["tests_filters_collapsed"] == "true")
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

  defp apply_body_rule_update(socket, test, updated_rules, current_user, tenant_id, path) do
    case Test.update(test, %{ignored_diff_patterns: updated_rules},
           actor: current_user,
           tenant: tenant_id
         ) do
      {:ok, updated_test} ->
        socket = after_rule_change(socket, updated_test)

        send(
          self(),
          {:tests_list_tab_notify, :success,
           "Path '#{path}' will be ignored in future diff checks"}
        )

        {:noreply, socket}

      {:error, error} ->
        Logger.error("Failed to add body ignore path: #{inspect(error)}")
        send(self(), {:tests_list_tab_notify, :error, "Failed to add ignore path"})
        {:noreply, socket}
    end
  end

  # Tenant scope writes the SAME rule shape to the tenant's
  # `ignored_diff_patterns`, exactly as the headers section's
  # "Ignore for all tests" does — the diff engine reads both.
  defp add_body_ignore_rule("tenant", socket, _test, rule, path) do
    alias ReactiveProxy.Testing.IgnoreRuleMatcher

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

  defp add_body_ignore_rule(_scope, socket, test, rule, path) do
    alias ReactiveProxy.Testing.IgnoreRuleMatcher

    updated_rules = IgnoreRuleMatcher.add_ignore_rule(test, "body", rule)

    apply_body_rule_update(
      socket,
      test,
      updated_rules,
      socket.assigns.current_user,
      socket.assigns.tenant_id,
      path
    )
  end

  defp validate_body_rule(%{"text_regex" => regex}) when is_binary(regex) do
    case Regex.compile(regex) do
      {:ok, _} ->
        :ok

      {:error, {message, position}} ->
        {:error, "Invalid regex at position #{position}: #{message}"}

      {:error, reason} ->
        {:error, "Invalid regex: #{inspect(reason)}"}
    end
  end

  defp validate_body_rule(_), do: :ok

  # Event handlers

  @impl true
  def handle_event("update_filters", %{"filters" => filters}, socket) do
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

  def handle_event("refresh_list", _params, socket) do
    {:noreply, maybe_load_labels_view(socket)}
  end

  def handle_event("clear_filters", _params, socket) do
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

  def handle_event("toggle_filters", _params, socket) do
    new_collapsed = !socket.assigns.filters_collapsed
    send(self(), {:tests_list_tab_filters_collapsed, new_collapsed})
    {:noreply, assign(socket, :filters_collapsed, new_collapsed)}
  end

  def handle_event("sort", %{"field" => field, "direction" => direction}, socket) do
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

  def handle_event("prev_page", _, socket) do
    page = max(1, socket.assigns.current_page - 1)

    socket =
      socket
      |> assign(:current_page, page)
      |> load_tests()
      |> notify_page_changed()

    {:noreply, socket}
  end

  def handle_event("next_page", _, socket) do
    page = min(socket.assigns.total_pages, socket.assigns.current_page + 1)

    socket =
      socket
      |> assign(:current_page, page)
      |> load_tests()
      |> notify_page_changed()

    {:noreply, socket}
  end

  def handle_event("goto_page", %{"page" => page_str}, socket) do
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

  def handle_event("filter_by_label", %{"key" => key, "value" => value}, socket) do
    label_filters = Map.put(socket.assigns.label_filters, key, value)

    socket =
      socket
      |> assign(:label_filters, label_filters)
      |> assign(:current_page, 1)
      |> load_tests()
      |> notify_label_filters_changed()

    {:noreply, socket}
  end

  def handle_event("remove_label_filter", %{"key" => key}, socket) do
    label_filters = Map.delete(socket.assigns.label_filters, key)

    socket =
      socket
      |> assign(:label_filters, label_filters)
      |> assign(:current_page, 1)
      |> load_tests()
      |> notify_label_filters_changed()

    {:noreply, socket}
  end

  def handle_event("clear_label_filters", _, socket) do
    socket =
      socket
      |> assign(:label_filters, %{})
      |> assign(:current_page, 1)
      |> load_tests()
      |> notify_label_filters_changed()

    {:noreply, socket}
  end

  def handle_event("switch_view", %{"mode" => mode}, socket) do
    view_mode = if mode == "labels", do: :labels, else: :table

    socket =
      socket
      |> assign(:view_mode, view_mode)
      |> maybe_load_labels_view()

    send(self(), {:tests_list_tab_view_mode_changed, view_mode})
    notify_group_by_changed(socket)

    {:noreply, socket}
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

    notify_group_by_changed(socket)
    {:noreply, socket}
  end

  def handle_event("remove_group_key", %{"key" => key}, socket) do
    group_by_keys = List.delete(socket.assigns.group_by_keys, key)

    socket =
      socket
      |> assign(:group_by_keys, group_by_keys)
      |> assign(:group_by_keys_initialized, true)
      |> build_labels_tree()

    notify_group_by_changed(socket)
    {:noreply, socket}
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

    notify_group_by_changed(socket)
    {:noreply, socket}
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

  # Toolbar button. The keyboard-reachable counterpart to Alt-click, and the
  # only way to clear the whole tree at once — which also drops `tests_expanded`
  # from the URL entirely, since TestsLive deletes the key on an empty set.
  def handle_event("collapse_all_labels_nodes", _params, socket) do
    tree = socket.assigns[:labels_tree] || []
    labels_expanded = MapSet.new()

    socket =
      socket
      |> drop_test_execution_cache(collect_subtree_test_ids(tree))
      |> assign(:labels_expanded, labels_expanded)

    send(self(), {:tests_list_tab_expanded_changed, labels_expanded})
    {:noreply, socket}
  end

  def handle_event("toggle_labels_node", %{"path" => path}, socket) do
    labels_expanded = socket.assigns.labels_expanded

    labels_expanded =
      if MapSet.member?(labels_expanded, path) do
        MapSet.delete(labels_expanded, path)
      else
        MapSet.put(labels_expanded, path)
      end

    socket = assign(socket, :labels_expanded, labels_expanded)
    send(self(), {:tests_list_tab_expanded_changed, labels_expanded})
    {:noreply, socket}
  end

  def handle_event("noop", _, socket), do: {:noreply, socket}

  def handle_event("toggle_tree_expand", %{"path" => path, "test-id" => test_id}, socket) do
    labels_expanded = socket.assigns.labels_expanded
    is_expanding = not MapSet.member?(labels_expanded, path)

    labels_expanded =
      if is_expanding,
        do: MapSet.put(labels_expanded, path),
        else: MapSet.delete(labels_expanded, path)

    socket = assign(socket, :labels_expanded, labels_expanded)
    send(self(), {:tests_list_tab_expanded_changed, labels_expanded})

    socket =
      if is_expanding do
        socket =
          if Map.has_key?(socket.assigns.test_executions, test_id),
            do: socket,
            else: load_test_executions(socket, test_id)

        # Reload the test with update_candidates so the expanded view can show diffs
        load_tree_test_with_candidates(socket, test_id)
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
  def handle_event("run_probe", %{"test-id" => test_id}, socket) do
    running_tests = socket.assigns.running_probes
    current_user = socket.assigns.current_user
    tenant_id = socket.assigns.tenant_id
    access = TestWriteAccess.check(current_user, tenant_id)

    cond do
      # The Run button is hidden with probes off; refuse a crafted event too.
      not ReactiveProxy.Features.probes_enabled?() ->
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

  def handle_event("toggle_enabled", %{"test-id" => test_id}, socket) do
    current_user = socket.assigns.current_user
    tenant_id = socket.assigns.tenant_id

    try do
      fresh_test = Ash.get!(Test, test_id, actor: current_user, tenant: tenant_id)
      new_enabled = !fresh_test.enabled

      result =
        fresh_test
        |> Ash.Changeset.for_update(:update, %{enabled: new_enabled}, actor: current_user)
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
                 ReactiveProxyWeb.TestsLive.static_version_toggle_warning(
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

  def handle_event("delete_test", %{"test-id" => test_id}, socket) do
    current_user = socket.assigns.current_user
    tenant_id = socket.assigns.tenant_id

    try do
      test = Ash.get!(Test, test_id, actor: current_user, tenant: tenant_id)

      case Ash.destroy(test, actor: current_user, tenant: tenant_id) do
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

  def handle_event("toggle_expand", %{"id" => test_id}, socket) do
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
        |> force_restream_test(test_id)
      end

    {:noreply, socket}
  end

  def handle_event("client_expanded_row", %{"id" => test_id}, socket) do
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

  def handle_event("client_collapsed_row", %{"id" => test_id}, socket) do
    expanded_rows = MapSet.delete(socket.assigns.expanded_rows, test_id)
    # Clean up test_executions to free memory when row is collapsed
    test_executions = Map.delete(socket.assigns.test_executions, test_id)
    notify_row_expansion(expanded_rows)

    socket =
      socket
      |> assign(:expanded_rows, expanded_rows)
      |> assign(:test_executions, test_executions)
      |> force_restream_test(test_id)

    {:noreply, socket}
  end

  def handle_event("client_collapsed_rule", %{"id" => test_id}, socket) do
    expanded_rows = MapSet.delete(socket.assigns.expanded_rows, test_id)
    # Clean up test_executions to free memory when row is collapsed
    test_executions = Map.delete(socket.assigns.test_executions, test_id)
    notify_row_expansion(expanded_rows)

    socket =
      socket
      |> assign(:expanded_rows, expanded_rows)
      |> assign(:test_executions, test_executions)
      |> force_restream_test(test_id)

    {:noreply, socket}
  end

  def handle_event("toggle_section", %{"test-id" => test_id, "section" => section}, socket) do
    expanded_sections = socket.assigns.expanded_sections
    test_sections = Map.get(expanded_sections, test_id, %{})
    is_expanded = Map.get(test_sections, section, false)
    is_expanding = !is_expanded

    updated_test_sections = Map.put(test_sections, section, is_expanding)
    updated_expanded_sections = Map.put(expanded_sections, test_id, updated_test_sections)

    socket = assign(socket, :expanded_sections, updated_expanded_sections)

    # Load executions when expanding the executions section
    socket =
      if is_expanding and section == "executions" do
        load_test_executions(socket, test_id)
      else
        socket
      end

    socket = force_restream_test(socket, test_id)

    {:noreply, socket}
  end

  def handle_event("refresh_executions", %{"test-id" => test_id}, socket) do
    socket = load_test_executions(socket, test_id)
    socket = force_restream_test(socket, test_id)
    {:noreply, socket}
  end

  def handle_event("show_latest_execution", %{"test-id" => test_id}, socket) do
    tenant_id = socket.assigns.tenant_id
    current_user = socket.assigns.current_user

    case ReactiveProxy.Testing.TestExecution
         |> TrafficQuery.all_history("latest execution for one test, however old")
         |> Ash.Query.filter(test_id: test_id)
         |> Ash.Query.sort(inserted_at: :desc)
         |> Ash.Query.limit(1)
         |> Ash.Query.load([:test_name, :test_type, :test])
         |> Ash.read_one(actor: current_user, tenant: tenant_id) do
      {:ok, execution} when not is_nil(execution) ->
        execution = enrich_assertion_results(execution)

        {:noreply,
         socket
         |> assign(:selected_execution, execution)
         |> assign(:resolved_assertions, MapSet.new())
         |> put_assertion_states()
         |> assign(:execution_from_exchange, false)}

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

  def handle_event("show_execution_details", %{"execution-id" => execution_id}, socket) do
    tenant_id = socket.assigns.tenant_id
    current_user = socket.assigns.current_user

    case Ash.get(ReactiveProxy.Testing.TestExecution, execution_id,
           load: [:test_name, :test_type, :test],
           actor: current_user,
           tenant: tenant_id
         ) do
      {:ok, execution} ->
        execution = enrich_assertion_results(execution)

        {:noreply,
         socket
         |> assign(:selected_execution, execution)
         |> assign(:resolved_assertions, MapSet.new())
         |> put_assertion_states()
         |> assign(:execution_from_exchange, false)}

      {:error, error} ->
        Logger.error("[TestsListTab] Failed to load execution #{execution_id}: #{inspect(error)}")
        {:noreply, socket}
    end
  end

  # Body-display controls (Prettify / Raw / nested JSON) for the execution
  # details modal, targeted here by the shared `body_display` markup. Without
  # these clauses the buttons raise: the component always targets its caller.
  # The content is the execution's stored response snapshot, already in
  # assigns, so nothing is reloaded.
  def handle_event("prettify_body", params, socket) do
    payload =
      case execution_response_body(socket) do
        nil ->
          %{"body_id" => body_id_param(params), "is_prettified" => true}

        body ->
          %{
            "body_id" => body_id_param(params),
            "is_prettified" => true,
            "has_nested" => json_has_nested?(body)
          }
      end

    {:noreply, push_event(socket, "update_body_display", payload)}
  end

  # Fetches the raw body instead of the modal carrying a second copy of it
  # (see the same handler in HttpTab for the measurements).
  def handle_event("show_raw_body", params, socket) do
    body_id = body_id_param(params)

    payload =
      case execution_response_body(socket) do
        body when is_binary(body) ->
          %{"body_id" => body_id, "is_prettified" => false, "content" => body}

        _ ->
          %{"body_id" => body_id, "is_prettified" => false}
      end

    {:noreply, push_event(socket, "update_body_display", payload)}
  end

  def handle_event("expand_nested_json", params, socket) do
    socket =
      with body when is_binary(body) <- execution_response_body(socket),
           {:ok, expanded} <- JsonFormatter.prettify_json_with_nested(body, true) do
        push_event(socket, "update_body_display", %{
          "body_id" => body_id_param(params),
          "content" => expanded,
          "is_expanded" => true,
          "is_prettified" => true
        })
      else
        nil ->
          # Nothing recorded to expand: the button is only rendered for a body
          # that exists, so reaching here means the execution changed underneath
          # the open modal.
          Logger.warning(
            "[TestsListTab] Expand nested JSON with no recorded body for execution " <>
              "#{inspect(socket.assigns[:selected_execution] && socket.assigns.selected_execution.id)}"
          )

          socket

        other ->
          # A malformed or truncated recorded body. Say so rather than letting
          # the click do nothing with no trace for support to search for.
          Logger.warning(
            "[TestsListTab] Failed to expand nested JSON for execution " <>
              "#{inspect(socket.assigns[:selected_execution] && socket.assigns.selected_execution.id)}: " <>
              inspect(other)
          )

          notify_error(
            socket,
            "Could not expand nested JSON — the recorded body is not valid JSON"
          )
      end

    {:noreply, socket}
  end

  def handle_event("collapse_nested_json", params, socket) do
    {:noreply,
     push_event(socket, "update_body_display", %{
       "body_id" => body_id_param(params),
       "is_collapsed" => true
     })}
  end

  def handle_event("close_execution_details", _params, socket) do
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

    case socket.assigns[:execution_return_to] do
      nil ->
        {:noreply, assign(socket, :selected_execution, nil)}

      return_to ->
        {:noreply,
         socket
         |> assign(:selected_execution, nil)
         |> assign(:execution_return_to, nil)
         |> push_navigate(to: return_to)}
    end
  end

  def handle_event(
        "update_assertion",
        %{"assertion-id" => assertion_id, "actual" => actual},
        socket
      ) do
    execution = socket.assigns.selected_execution
    test = execution.test
    current_user = socket.assigns.current_user
    tenant_id = socket.assigns.tenant_id

    if is_nil(test) do
      Logger.error("[TestsListTab] Cannot update assertion: test not loaded")
      send(self(), {:tests_list_tab_notify, :error, "Could not load test"})
      {:noreply, socket}
    else
      # The observed value is read from the execution, not from the page:
      # the page is sent it masked, and what is accepted is what was seen.
      parsed_actual =
        execution
        |> TestDisplayMasking.observed_actual(assertion_id, actual)
        |> AssertionHelpers.accepted_assertion_value()

      updated_assertions = update_assertion_value(test.assertions, assertion_id, parsed_actual)

      if updated_assertions == test.assertions do
        send(self(), {:tests_list_tab_notify, :error, "Assertion not found in test"})
        {:noreply, socket}
      else
        case Test.update(test, %{assertions: updated_assertions},
               tenant: tenant_id,
               actor: current_user
             ) do
          {:ok, updated_test} ->
            send(
              self(),
              {:tests_list_tab_notify, :success, "Assertion updated to match actual value"}
            )

            # The modal has to carry the SAVED test forward: a second accept
            # built from the stale struct would write the old assertions back
            # and silently undo the first one.
            {:noreply,
             socket
             |> put_modal_test(updated_test)
             |> mark_assertions_resolved([assertion_id])
             |> maybe_complete_failure_review()}

          {:error, error} ->
            Logger.error("[TestsListTab] Failed to update assertion: #{inspect(error)}")
            send(self(), {:tests_list_tab_notify, :error, "Failed to update assertion"})
            {:noreply, socket}
        end
      end
    end
  end

  def handle_event("accept_all_assertions", _params, socket) do
    execution = socket.assigns.selected_execution
    test = execution && execution.test
    pairs = acceptable_assertions(execution)

    cond do
      is_nil(test) ->
        Logger.error("[TestsListTab] Cannot accept assertions: test not loaded")
        send(self(), {:tests_list_tab_notify, :error, "Could not load test"})
        {:noreply, socket}

      pairs == [] ->
        send(self(), {:tests_list_tab_notify, :info, "Nothing to accept"})
        {:noreply, socket}

      true ->
        # One write for the whole set — folding first keeps the accepts from
        # overwriting each other.
        updated_assertions =
          Enum.reduce(pairs, test.assertions, fn {id, edit}, acc ->
            apply_assertion_edit(acc, id, edit)
          end)

        case Test.update(test, %{assertions: updated_assertions},
               tenant: socket.assigns.tenant_id,
               actor: socket.assigns.current_user
             ) do
          {:ok, updated_test} ->
            send(
              self(),
              {:tests_list_tab_notify, :success,
               "#{length(pairs)} assertion(s) updated to match actual values"}
            )

            {:noreply,
             socket
             |> put_modal_test(updated_test)
             |> mark_assertions_resolved(Enum.map(pairs, fn {id, _edit} -> id end))
             |> maybe_complete_failure_review()}

          {:error, error} ->
            Logger.error("[TestsListTab] Failed to accept assertions: #{inspect(error)}")
            send(self(), {:tests_list_tab_notify, :error, "Failed to update assertions"})
            {:noreply, socket}
        end
    end
  end

  # An emptiness assertion has no value to copy: accepting it means asserting
  # what the request actually did.
  def handle_event(
        "accept_assertion_operator",
        %{"assertion-id" => assertion_id, "operator" => operator},
        socket
      ) do
    execution = socket.assigns.selected_execution
    test = execution && execution.test

    if is_nil(test) do
      Logger.error("[TestsListTab] Cannot update assertion operator: test not loaded")
      send(self(), {:tests_list_tab_notify, :error, "Could not load test"})
      {:noreply, socket}
    else
      updated_assertions = update_assertion_operator(test.assertions, assertion_id, operator)

      if updated_assertions == test.assertions do
        send(self(), {:tests_list_tab_notify, :error, "Assertion not found in test"})
        {:noreply, socket}
      else
        case Test.update(test, %{assertions: updated_assertions},
               tenant: socket.assigns.tenant_id,
               actor: socket.assigns.current_user
             ) do
          {:ok, updated_test} ->
            send(self(), {:tests_list_tab_notify, :success, "Assertion updated to #{operator}"})

            {:noreply,
             socket
             |> put_modal_test(updated_test)
             |> mark_assertions_resolved([assertion_id])
             |> maybe_complete_failure_review()}

          {:error, error} ->
            Logger.error("[TestsListTab] Failed to update assertion operator: #{inspect(error)}")
            send(self(), {:tests_list_tab_notify, :error, "Failed to update assertion"})
            {:noreply, socket}
        end
      end
    end
  end

  def handle_event("enable_normalize_json", %{"assertion-id" => assertion_id}, socket) do
    execution = socket.assigns.selected_execution
    test = execution.test
    current_user = socket.assigns.current_user
    tenant_id = socket.assigns.tenant_id

    if is_nil(test) do
      Logger.error("[TestsListTab] Cannot enable normalize_json: test not loaded")
      send(self(), {:tests_list_tab_notify, :error, "Could not load test"})
      {:noreply, socket}
    else
      updated_assertions =
        enable_normalize_json_on_assertion(test.assertions, assertion_id)

      if updated_assertions == test.assertions do
        send(self(), {:tests_list_tab_notify, :error, "Assertion not found in test"})
        {:noreply, socket}
      else
        case Test.update(test, %{assertions: updated_assertions},
               tenant: tenant_id,
               actor: current_user
             ) do
          {:ok, updated_test} ->
            send(
              self(),
              {:tests_list_tab_notify, :success, "JSON normalization enabled on assertion"}
            )

            {:noreply,
             socket
             |> put_modal_test(updated_test)
             |> mark_assertions_resolved([assertion_id])
             |> maybe_complete_failure_review()}

          {:error, error} ->
            Logger.error("[TestsListTab] Failed to enable normalize_json: #{inspect(error)}")

            send(self(), {:tests_list_tab_notify, :error, "Failed to update assertion"})
            {:noreply, socket}
        end
      end
    end
  end

  # Stop comparing one or more JSON paths on a failing body assertion. The
  # paths arrive comma-separated so a single chip and "Ignore all" share this
  # handler; they are appended to whatever the assertion already ignores.
  def handle_event(
        "ignore_assertion_field",
        %{"assertion-id" => assertion_id, "path" => path},
        socket
      ) do
    execution = socket.assigns.selected_execution
    test = execution.test
    current_user = socket.assigns.current_user
    tenant_id = socket.assigns.tenant_id
    paths = IgnoreFields.parse(path)

    cond do
      is_nil(test) ->
        Logger.error("[TestsListTab] Cannot ignore assertion field: test not loaded")
        send(self(), {:tests_list_tab_notify, :error, "Could not load test"})
        {:noreply, socket}

      paths == [] ->
        Logger.error("[TestsListTab] ignore_assertion_field got no usable path: #{inspect(path)}")
        send(self(), {:tests_list_tab_notify, :error, "No field to ignore"})
        {:noreply, socket}

      true ->
        apply_ignore_fields(socket, test, assertion_id, paths, current_user, tenant_id)
    end
  end

  # The tenant-wide twin of "ignore_assertion_field": the same paths, written to
  # the tenant so every test stops comparing them, rather than to this one
  # assertion.
  #
  # The button is hidden from non-admins, but that is only a hint — the real
  # gate is Tenant's `action_type(:update)` policy, which requires tenant_admin
  # membership and runs because the write passes `actor: current_user`.
  def handle_event(
        "globally_ignore_assertion_field",
        %{"path" => path},
        socket
      ) do
    current_user = socket.assigns.current_user
    tenant_id = socket.assigns.tenant_id
    paths = IgnoreFields.parse(path)

    if paths == [] do
      Logger.error(
        "[TestsListTab] globally_ignore_assertion_field got no usable path: #{inspect(path)}"
      )

      send(self(), {:tests_list_tab_notify, :error, "No field to ignore"})
      {:noreply, socket}
    else
      apply_global_ignore_fields(socket, paths, current_user, tenant_id)
    end
  end

  def handle_event("check_staleness", %{"test-id" => test_id}, socket) do
    if staleness_blocked?("check_staleness (test_id=#{test_id})") do
      send(self(), {:tests_list_tab_notify, :error, "Test staleness checks are not available"})
      {:noreply, socket}
    else
      tenant_id = socket.assigns.tenant_id
      liveview_pid = self()
      component_id = socket.assigns.id

      # Start async staleness check
      Task.start(fn ->
        fake_job = %Oban.Job{
          args: %{"tenant_id" => tenant_id, "test_id" => test_id},
          worker: "ReactiveProxy.Workers.TestStalenessChecker"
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

      {:noreply, socket}
    end
  end

  def handle_event("node_check_staleness", %{"path" => path}, socket) do
    cond do
      node_busy?(socket.assigns.node_bulk_running, path) ->
        {:noreply, socket}

      staleness_blocked?("node_check_staleness (path=#{path})") ->
        send(self(), {:tests_list_tab_notify, :error, "Test staleness checks are not available"})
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
                          worker: "ReactiveProxy.Workers.TestStalenessChecker"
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

            summary = %{
              checked: length(results),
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

  def handle_event("node_enable_tests", %{"path" => path}, socket) do
    start_node_bulk_update(socket, path, :enable)
  end

  def handle_event("node_disable_tests", %{"path" => path}, socket) do
    start_node_bulk_update(socket, path, :disable)
  end

  def handle_event("node_delete_tests", %{"path" => path}, socket) do
    start_node_bulk_update(socket, path, :delete)
  end

  def handle_event("node_review_updates", %{"path" => path}, socket) do
    test_ids =
      socket.assigns.labels_tree
      |> collect_subtree_tests(path)
      |> Enum.filter(& &1.update_available)
      |> Enum.map(&to_string(&1.id))

    {:noreply, start_review(socket, test_ids)}
  end

  def handle_event("review_updates", _params, socket) do
    {:noreply, start_review(socket, socket.assigns.updates_test_ids)}
  end

  def handle_event("review_failures", _params, socket) do
    {:noreply, start_failure_review(socket, socket.assigns.failing_test_ids)}
  end

  def handle_event("node_review_failures", %{"path" => path}, socket) do
    test_ids =
      socket.assigns.labels_tree
      |> collect_subtree_tests(path)
      |> Enum.filter(&failing?/1)
      |> Enum.map(&to_string(&1.id))

    {:noreply, start_failure_review(socket, test_ids)}
  end

  def handle_event("failure_next", _params, socket) do
    {:noreply, advance_failure_review(socket)}
  end

  def handle_event("failure_previous", _params, socket) do
    {:noreply, rewind_failure_review(socket)}
  end

  def handle_event("review_next", _params, socket) do
    {:noreply, advance_review(socket)}
  end

  def handle_event("review_previous", _params, socket) do
    {:noreply, rewind_review(socket)}
  end

  def handle_event("view_diff", %{"candidate-id" => candidate_id, "test-id" => test_id}, socket) do
    # A single review is a queue of one, so both paths share the same code.
    {:noreply, begin_review(socket, [%{test_id: test_id, candidate_id: candidate_id}])}
  rescue
    error ->
      Logger.error("Failed to load diff data: #{inspect(error)}")
      send(self(), {:tests_list_tab_notify, :error, "Failed to load diff data"})
      {:noreply, socket}
  end

  def handle_event("close_diff_modal", _, socket) do
    # Refresh so changes made in the modal are visible. Closing part-way through
    # a queue (Close, Escape, backdrop) after items were resolved — the queue
    # shrank — or after navigating means earlier rows may show stale badges, so
    # the whole list is reloaded rather than just the open row.
    socket =
      cond do
        socket.assigns.review_index > 0 or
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
      |> assign(:review_complete, false)
      |> close_diff_assigns()

    {:noreply, socket}
  end

  def handle_event("skip_header", %{"header-name" => header_name}, socket) do
    skipped = MapSet.put(socket.assigns.skipped_headers, header_name)
    {:noreply, assign(socket, :skipped_headers, skipped)}
  end

  def handle_event("unskip_header", %{"header-name" => header_name}, socket) do
    skipped = MapSet.delete(socket.assigns.skipped_headers, header_name)
    {:noreply, assign(socket, :skipped_headers, skipped)}
  end

  def handle_event(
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
        alias ReactiveProxy.Testing.TestUpdateCandidate

        candidate =
          Ash.get!(TestUpdateCandidate, candidate_id, actor: current_user, tenant: tenant_id)

        exchange =
          Ash.get!(ReactiveProxy.Proxy.HttpExchange, candidate.exchange_id,
            actor: current_user,
            tenant: tenant_id
          )

        test = Ash.get!(Test, test_id, actor: current_user, tenant: tenant_id)

        update_params = %{
          status_code: exchange.status_code,
          response_headers: exchange.response_headers,
          response_text_body: exchange.response_text_body,
          response_binary_body: exchange.response_binary_body,
          response_content_type: exchange.response_content_type,
          response_body_size: exchange.response_body_size,
          last_updated_from_exchange_id: exchange.id
        }

        case Test.update(test, update_params, actor: current_user, tenant: tenant_id) do
          {:ok, _updated_test} ->
            # The candidate is stamped by `refresh_diff_modal/2` once every
            # section has gone quiet, not here — accepting is per-section now.
            {:noreply, refresh_diff_modal(socket, true)}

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
  def handle_event(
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

  def handle_event(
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
        alias ReactiveProxy.Testing.TestUpdateCandidate

        candidate =
          Ash.get!(TestUpdateCandidate, candidate_id, actor: current_user, tenant: tenant_id)

        case TestUpdateCandidate.dismiss_update(
               candidate,
               %{dismissed_reason: "User dismissed"},
               actor: current_user,
               tenant: tenant_id
             ) do
          {:ok, dismissed_candidate} ->
            update_test_update_available_flag(test_id, current_user, tenant_id)

            # Dismiss is a "not this one" verdict, so in a queued review it
            # moves straight on to the next pending item (and to the end
            # panel when nothing is left). Outside a queued review the modal
            # stays on the dismissed state, banner visible.
            socket =
              socket
              |> drop_from_updates_scope(test_id)
              |> prune_from_queue(candidate_id)
              |> assign(:diff_candidate, dismissed_candidate)

            if socket.assigns.review_started_count > 1 do
              {:noreply, advance_after_dismiss(socket)}
            else
              {:noreply, socket}
            end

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

  def handle_event(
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
        alias ReactiveProxy.Testing.TestUpdateCandidate

        candidate =
          Ash.get!(TestUpdateCandidate, candidate_id, actor: current_user, tenant: tenant_id)

        exchange =
          Ash.get!(ReactiveProxy.Proxy.HttpExchange, candidate.exchange_id,
            actor: current_user,
            tenant: tenant_id
          )

        test = Ash.get!(Test, test_id, actor: current_user, tenant: tenant_id)

        update_params = %{
          response_text_body: exchange.response_text_body,
          response_binary_body: exchange.response_binary_body,
          response_content_type: exchange.response_content_type,
          response_body_size: exchange.response_body_size,
          last_updated_from_exchange_id: exchange.id
        }

        case Test.update(test, update_params, actor: current_user, tenant: tenant_id) do
          {:ok, _updated_test} ->
            # Body only. The header and status changes stay on screen — this no
            # longer stamps the candidate or closes the modal.
            {:noreply, refresh_diff_modal(socket, true)}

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

  def handle_event(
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

  def handle_event("ignore_header_diff", %{"test-id" => test_id} = params, socket) do
    current_user = socket.assigns.current_user
    tenant_id = socket.assigns.tenant_id
    ignore_type = Map.get(params, "ignore-type", "all")

    try do
      alias ReactiveProxy.Testing.IgnoreRuleMatcher

      test = Ash.get!(Test, test_id, actor: current_user, tenant: tenant_id)

      rule =
        case ignore_type do
          "value_changes" -> %{"ignore_value_changes" => true}
          _ -> %{"ignore_all" => true}
        end

      updated_rules = IgnoreRuleMatcher.add_ignore_rule(test, "headers", rule)

      case Test.update(test, %{ignored_diff_patterns: updated_rules},
             actor: current_user,
             tenant: tenant_id
           ) do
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

  def handle_event(
        "unignore_header_for_test",
        %{"test-id" => test_id, "header-name" => header_name},
        socket
      ) do
    current_user = socket.assigns.current_user
    tenant_id = socket.assigns.tenant_id

    alias ReactiveProxy.Testing.IgnoreRuleMatcher

    case Ash.get(Test, test_id, actor: current_user, tenant: tenant_id) do
      {:ok, nil} ->
        Logger.error("[TestsListTab] Test #{test_id} not found for unignore_header_for_test")
        send(self(), {:tests_list_tab_notify, :error, "Test not found"})
        {:noreply, socket}

      {:ok, test} ->
        updated_rules = IgnoreRuleMatcher.remove_ignore_rule(test, "headers", header_name)

        case Test.update(test, %{ignored_diff_patterns: updated_rules},
               actor: current_user,
               tenant: tenant_id
             ) do
          {:ok, updated_test} ->
            socket =
              socket
              |> assign(:diff_test, updated_test)
              |> recompute_ignored_headers()

            {:noreply, socket}

          {:error, error} ->
            Logger.error("Failed to remove test header ignore rule: #{inspect(error)}")
            send(self(), {:tests_list_tab_notify, :error, "Failed to remove ignore rule"})
            {:noreply, socket}
        end

      {:error, error} ->
        Logger.error(
          "[TestsListTab] Failed to load test #{test_id} for unignore_header_for_test: #{inspect(error)}"
        )

        send(self(), {:tests_list_tab_notify, :error, "Failed to load test"})
        {:noreply, socket}
    end
  end

  def handle_event(
        "unignore_header_for_tenant",
        %{"test-id" => _test_id, "header-name" => header_name},
        socket
      ) do
    current_user = socket.assigns.current_user
    tenant_id = socket.assigns.tenant_id

    if tenant_admin?(current_user, tenant_id) do
      alias ReactiveProxy.Testing.IgnoreRuleMatcher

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

  def handle_event(
        "ignore_single_header",
        %{"test-id" => test_id, "header-name" => header_name},
        socket
      ) do
    current_user = socket.assigns.current_user
    tenant_id = socket.assigns.tenant_id

    try do
      alias ReactiveProxy.Testing.IgnoreRuleMatcher

      test = Ash.get!(Test, test_id, actor: current_user, tenant: tenant_id)

      rule = %{"name" => header_name}
      updated_rules = IgnoreRuleMatcher.add_ignore_rule(test, "headers", rule)

      case Test.update(test, %{ignored_diff_patterns: updated_rules},
             actor: current_user,
             tenant: tenant_id
           ) do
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
  end

  def handle_event(
        "ignore_header_for_tenant",
        %{"header-name" => header_name},
        socket
      ) do
    current_user = socket.assigns.current_user
    tenant_id = socket.assigns.tenant_id

    try do
      # Check if user is tenant admin
      if tenant_admin?(current_user, tenant_id) do
        alias ReactiveProxy.Testing.IgnoreRuleMatcher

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

  def handle_event(
        "apply_status_code",
        %{"test-id" => test_id, "status-code" => status_code_str},
        socket
      ) do
    if staleness_blocked?("apply_status_code (test_id=#{test_id})") do
      send(self(), {:tests_list_tab_notify, :error, "Test staleness updates are not available"})
      {:noreply, socket}
    else
      current_user = socket.assigns.current_user
      tenant_id = socket.assigns.tenant_id

      try do
        test = Ash.get!(Test, test_id, actor: current_user, tenant: tenant_id)
        status_code = String.to_integer(status_code_str)

        case Test.update(test, %{status_code: status_code},
               actor: current_user,
               tenant: tenant_id
             ) do
          {:ok, _updated_test} ->
            {:noreply, refresh_diff_modal(socket, true)}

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
  def handle_event(
        "allow_status_codes",
        %{"test-id" => test_id, "status-codes" => codes_param},
        socket
      ) do
    current_user = socket.assigns.current_user
    tenant_id = socket.assigns.tenant_id

    case parse_status_codes(codes_param) do
      [] ->
        Logger.error("[TestsListTab] allow_status_codes got no usable codes: #{codes_param}")
        send(self(), {:tests_list_tab_notify, :error, "Failed to allow those status codes"})
        {:noreply, socket}

      codes ->
        allow_status_codes_for_test(socket, test_id, codes, current_user, tenant_id)
    end
  end

  def handle_event("ignore_status_code_diff", %{"test-id" => test_id}, socket) do
    current_user = socket.assigns.current_user
    tenant_id = socket.assigns.tenant_id

    try do
      alias ReactiveProxy.Testing.IgnoreRuleMatcher

      test = Ash.get!(Test, test_id, actor: current_user, tenant: tenant_id)
      rule = %{"ignore_changes" => true}
      updated_rules = IgnoreRuleMatcher.add_ignore_rule(test, "status_code", rule)

      case Test.update(test, %{ignored_diff_patterns: updated_rules},
             actor: current_user,
             tenant: tenant_id
           ) do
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
  end

  def handle_event("toggle_body_ignore", %{"test-id" => test_id} = params, socket) do
    current_user = socket.assigns.current_user
    tenant_id = socket.assigns.tenant_id
    ignore_type = Map.get(params, "ignore-type", "all")

    try do
      test = Ash.get!(Test, test_id, actor: current_user, tenant: tenant_id)
      rule_key = body_ignore_rule_key(ignore_type)

      updated_rules = build_body_ignore_toggle(test, rule_key)

      case Test.update(test, %{ignored_diff_patterns: updated_rules},
             actor: current_user,
             tenant: tenant_id
           ) do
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
  def handle_event(
        "add_body_ignore_path",
        %{"test-id" => test_id, "path" => path} = params,
        socket
      ) do
    current_user = socket.assigns.current_user
    tenant_id = socket.assigns.tenant_id
    path = String.trim(path)

    if path == "" do
      send(self(), {:tests_list_tab_notify, :error, "Path cannot be empty"})
      {:noreply, socket}
    else
      try do
        test = Ash.get!(Test, test_id, actor: current_user, tenant: tenant_id)
        # Route to the right bucket based on the test's response content type so
        # the same input box can be used for JSON paths, XML element paths,
        # `line:N`, or text regex patterns.
        rule = build_per_test_body_rule(test.response_content_type, path)

        case validate_body_rule(rule) do
          :ok ->
            add_body_ignore_rule(params["scope"], socket, test, rule, path)

          {:error, message} ->
            send(self(), {:tests_list_tab_notify, :error, message})
            {:noreply, socket}
        end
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

  def handle_event(
        "remove_body_ignore_path",
        %{"test-id" => test_id, "path" => path} = params,
        socket
      ) do
    current_user = socket.assigns.current_user
    tenant_id = socket.assigns.tenant_id

    try do
      alias ReactiveProxy.Testing.IgnoreRuleMatcher

      test = Ash.get!(Test, test_id, actor: current_user, tenant: tenant_id)

      identifier =
        case params["kind"] do
          "xml" -> "xml:" <> path
          "text_line" -> "text_line:" <> path
          "text_regex" -> "text_regex:" <> path
          _ -> path
        end

      updated_rules = IgnoreRuleMatcher.remove_ignore_rule(test, "body", identifier)

      case Test.update(test, %{ignored_diff_patterns: updated_rules},
             actor: current_user,
             tenant: tenant_id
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
  end

  # Only a tenant-wide path added in this review window can be removed from
  # here; the identifier must be one this window recorded, so a crafted event
  # cannot strip older tenant rules.
  def handle_event("remove_tenant_body_ignore_path", %{"identifier" => identifier}, socket) do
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
        alias ReactiveProxy.Testing.IgnoreRuleMatcher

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

  def handle_event(
        "add_allowed_status_codes",
        %{"test-id" => test_id, "codes" => codes_json},
        socket
      ) do
    current_user = socket.assigns.current_user
    tenant_id = socket.assigns.tenant_id

    try do
      alias ReactiveProxy.Testing.IgnoreRuleMatcher

      test = Ash.get!(Test, test_id, actor: current_user, tenant: tenant_id)
      codes = Jason.decode!(codes_json)

      current_rules = test.ignored_diff_patterns || %{}
      status_rules = Map.get(current_rules, "status_code", %{})
      current_allowed = Map.get(status_rules, "allowed_status_codes", [])
      new_allowed = Enum.uniq(current_allowed ++ codes)

      rule = %{"set_allowed_status_codes" => new_allowed}
      updated_rules = IgnoreRuleMatcher.add_ignore_rule(test, "status_code", rule)

      case Test.update(test, %{ignored_diff_patterns: updated_rules},
             actor: current_user,
             tenant: tenant_id
           ) do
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
  end

  # The page reads the role again before it opens the editor, and refuses
  # there (`TestsLive`, `{:tests_list_tab_navigate, :new, _}`).
  def handle_event("new_test", %{"type" => type}, socket) when type in ["mock", "spy"] do
    test_type = String.to_existing_atom(type)
    send(self(), {:tests_list_tab_navigate, :new, test_type})
    {:noreply, socket}
  end

  def handle_event("new_test", _params, socket) do
    # Fallback for single-type tabs (probes)
    test_type =
      case socket.assigns.test_type do
        types when is_list(types) -> hd(types)
        type -> type
      end

    send(self(), {:tests_list_tab_navigate, :new, test_type})
    {:noreply, socket}
  end

  def handle_event("edit_test", %{"test-id" => test_id}, socket) do
    send(self(), {:tests_list_tab_navigate, {:edit, test_id}})
    {:noreply, socket}
  end

  def handle_event("show_history", %{"test-id" => test_id}, socket) do
    send(self(), {:tests_list_tab_navigate, {:history, test_id}})
    {:noreply, socket}
  end

  # The "Add to Scenario" button is hidden with scenarios off; refuse the
  # events themselves so a crafted push cannot reach the scenario code.
  def handle_event(event, params, socket)
      when event in ["show_add_to_scenario", "add_test_to_scenario"] do
    if ReactiveProxy.Features.scenarios_enabled?() do
      handle_scenario_event(event, params, socket)
    else
      Logger.warning("[TestsListTab] Refused #{event}: scenarios feature is disabled")
      send(self(), {:tests_list_tab_notify, :error, "Scenarios are not enabled"})
      {:noreply, socket}
    end
  end

  def handle_event("close_add_to_scenario", _params, socket) do
    socket =
      socket
      |> assign(:show_add_to_scenario_modal, false)
      |> assign(:add_to_scenario_test, nil)
      |> assign(:available_scenarios, [])
      |> assign(:scenario_search, "")

    {:noreply, socket}
  end

  def handle_event("search_scenarios", %{"scenario_search" => search}, socket) do
    {:noreply, assign(socket, :scenario_search, search)}
  end

  def handle_event("stop_propagation", _params, socket) do
    {:noreply, socket}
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

  defp allow_status_codes_for_test(socket, test_id, codes, current_user, tenant_id) do
    alias ReactiveProxy.Testing.IgnoreRuleMatcher

    test = Ash.get!(Test, test_id, actor: current_user, tenant: tenant_id)

    updated_rules =
      IgnoreRuleMatcher.add_ignore_rule(test, "status_code", %{
        "set_allowed_status_codes" => codes
      })

    case Test.update(test, %{ignored_diff_patterns: updated_rules},
           actor: current_user,
           tenant: tenant_id
         ) do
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

  # Predicate form so the staleness handlers keep their deny branch first
  # without a negated if-else condition.
  defp staleness_blocked?(context) do
    if ReactiveProxy.Licensing.feature_enabled?(:test_staleness) do
      false
    else
      Logger.warning("[TestsListTab] #{context} blocked: :test_staleness feature not licensed")
      true
    end
  end

  defp do_apply_headers_only(
         socket,
         candidate_id,
         test_id,
         current_user,
         tenant_id,
         skipped_headers
       ) do
    alias ReactiveProxy.Testing.TestUpdateCandidate

    candidate =
      Ash.get!(TestUpdateCandidate, candidate_id, actor: current_user, tenant: tenant_id)

    exchange =
      Ash.get!(ReactiveProxy.Proxy.HttpExchange, candidate.exchange_id,
        actor: current_user,
        tenant: tenant_id
      )

    test = Ash.get!(Test, test_id, actor: current_user, tenant: tenant_id)

    new_headers = build_new_headers(test, exchange, candidate, skipped_headers)
    update_params = %{response_headers: new_headers, last_updated_from_exchange_id: exchange.id}

    case Test.update(test, update_params, actor: current_user, tenant: tenant_id) do
      {:ok, _updated_test} ->
        # Headers only. Body and status changes stay on screen — this no longer
        # stamps the candidate or closes the modal.

        {:noreply, refresh_diff_modal(socket, true)}

      {:error, error} ->
        Logger.error("Failed to apply headers update: #{inspect(error)}")
        send(self(), {:tests_list_tab_notify, :error, "Failed to apply headers update"})
        {:noreply, socket}
    end
  end

  defp build_new_headers(_test, exchange, _candidate, skipped_headers)
       when map_size(skipped_headers.map) == 0 do
    exchange.response_headers
  end

  defp build_new_headers(test, _exchange, candidate, skipped_headers) do
    current_headers = test.response_headers || %{}
    headers_diff = candidate.headers_diff || %{}

    Enum.reduce(headers_diff, current_headers, fn {header_name, change}, acc ->
      if MapSet.member?(skipped_headers, header_name) do
        acc
      else
        apply_header_change(acc, header_name, change)
      end
    end)
  end

  defp apply_header_change(headers, header_name, change) do
    change_type = Map.get(change, "change") || Map.get(change, :change)

    case change_type do
      "added" ->
        value = Map.get(change, "value") || Map.get(change, :value)
        Map.put(headers, header_name, value)

      "changed" ->
        value = Map.get(change, "new") || Map.get(change, :new)
        Map.put(headers, header_name, value)

      "removed" ->
        Map.delete(headers, header_name)

      _ ->
        headers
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

  defp build_body_ignore_toggle(test, rule_key) do
    alias ReactiveProxy.Testing.IgnoreRuleMatcher
    body_rules = get_in(test.ignored_diff_patterns || %{}, ["body"]) || %{}

    if body_rules[rule_key] == true do
      IgnoreRuleMatcher.remove_ignore_rule(test, "body", rule_key)
    else
      IgnoreRuleMatcher.add_ignore_rule(test, "body", %{rule_key => true})
    end
  end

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

          update_fn = fn t -> if t.id == test_id, do: updated_test, else: t end
          tree = update_tree_test(socket.assigns[:labels_tree] || [], update_fn)

          socket
          |> assign(:labels_view_tests, updated_tests)
          |> assign(:labels_tree, tree)
          |> sync_review_scopes(updated_test)

        _ ->
          socket |> load_labels_view_tests() |> build_labels_tree()
      end
    else
      socket
    end
  end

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

  defp update_test_update_available_flag(test_id, current_user, tenant_id) do
    import Ecto.Query

    has_pending =
      ReactiveProxy.Repo.exists?(
        from(c in ReactiveProxy.Testing.TestUpdateCandidate,
          where:
            c.test_id == ^test_id and
              c.tenant_id == ^tenant_id and
              is_nil(c.applied_at) and
              is_nil(c.dismissed_at)
        )
      )

    case Ash.get(Test, test_id, actor: current_user, tenant: tenant_id) do
      {:ok, test} ->
        Test.record_staleness_state(test, %{update_available: has_pending},
          actor: current_user,
          tenant: tenant_id
        )

      {:error, error} ->
        Logger.error("Failed to get test #{test_id} for flag update: #{inspect(error)}")
        {:error, error}
    end
  end

  defp load_tests(socket) do
    if socket.assigns.view_mode == :labels do
      maybe_load_labels_view(socket)
    else
      load_tests_table(socket)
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

    base_query =
      Test
      |> apply_query_filters(filters)
      |> filter_by_test_type(test_type)
      |> maybe_filter_by_labels(label_filters)

    total_count =
      case Ash.count(base_query, actor: current_user, tenant: tenant_id) do
        {:ok, count} ->
          count

        {:error, error} ->
          Logger.error("Failed to count tests: #{inspect(error)}")
          0
      end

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
          ReactiveProxy.Settings.get_default_test_organize_by(socket.assigns.tenant_id)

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

    assign(socket, :labels_tree, tree)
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
      context: %{matcher_refresh: :deferred},
      strategy: :stream,
      return_errors?: true
    )
  end

  defp run_node_bulk(tests, action, opts) do
    Ash.bulk_update(tests, :update, %{enabled: action == :enable},
      actor: opts.current_user,
      tenant: opts.tenant_id,
      context: %{matcher_refresh: :deferred},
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
            [ReactiveProxyWeb.TestsLive.static_version_toggle_warning(type, version)]

          :runtime_toggled ->
            []
        end
      end)
    else
      []
    end
  end

  defp load_test_executions(socket, test_id) do
    tenant_id = socket.assigns.tenant_id
    current_user = socket.assigns.current_user

    try do
      # Only select fields needed for display to minimize memory usage
      # The UI only needs: id, execution_result, triggered_by, inserted_at, failure_reason
      executions =
        TestExecution
        |> TrafficQuery.all_history("last 10 executions of one test, however old")
        |> Ash.Query.for_read(:read, %{},
          actor: current_user,
          tenant: tenant_id
        )
        |> Ash.Query.filter(test_id == ^test_id)
        |> Ash.Query.sort(inserted_at: :desc)
        |> Ash.Query.limit(10)
        |> Ash.Query.select([
          :id,
          :execution_result,
          :triggered_by,
          :inserted_at,
          :failure_reason
        ])
        |> Ash.read!()

      test_executions = Map.put(socket.assigns.test_executions, test_id, executions)
      assign(socket, :test_executions, test_executions)
    rescue
      e ->
        Logger.error(
          "[TestsListTab] Failed to load executions for test #{test_id}: #{inspect(e)}"
        )

        test_executions = Map.put(socket.assigns.test_executions, test_id, [])
        assign(socket, :test_executions, test_executions)
    end
  end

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
  attr :staleness_checking, :any, default: MapSet.new()
  attr :node_bulk_running, :any, default: MapSet.new()
  attr :expanded_sections, :map, default: %{}
  attr :test_executions, :map, default: %{}
  attr :timezone, :string, default: "UTC"
  attr :masking_scope, :any, default: nil

  def labels_tree_nodes(assigns) do
    ~H"""
    <.reactive_expandable_tree
      entries={
        tree_entries(
          @nodes,
          @expanded,
          @node_bulk_running,
          @staleness_checking,
          @expanded_sections,
          @test_executions
        )
      }
      renderer={__MODULE__}
      ctx={
        %{
          myself: @myself,
          scenarios_enabled: @scenarios_enabled,
          timezone: @timezone,
          masking_scope: @masking_scope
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
         expanded_sections,
         test_executions
       ) do
    ReactiveExpandableTree.entries(
      nodes,
      expanded,
      node_bulk_running,
      fn group ->
        %{updates: updates_count(group.children), failures: failures_count(group.children)}
      end,
      fn test, expanded? ->
        %{
          staleness_checking?: MapSet.member?(staleness_checking, test.id),
          expanded_sections: if(expanded?, do: Map.take(expanded_sections, [test.id]), else: %{}),
          test_executions: if(expanded?, do: Map.take(test_executions, [test.id]), else: %{})
        }
      end
    )
  end

  defp unused_group_keys(available_keys, group_by_keys),
    do: Enum.reject(available_keys, &(&1 in group_by_keys))

  defp all_enabled?(node), do: node.enabled_count == node.total_count and node.total_count > 0

  @doc false
  def tree_node_actions(assigns) do
    ~H"""
    <button
      :if={
        ReactiveProxy.Licensing.feature_enabled?(:test_staleness) and
          @node.updates > 0
      }
      type="button"
      phx-click="node_review_updates"
      phx-target={@ctx.myself}
      phx-value-path={@node.group.path}
      aria-label={"Review updates in group #{@node.group.key}: #{@node.group.value}"}
      title="Review the pending updates in this group"
      class="inline-flex items-center text-amber-600 hover:text-amber-800 dark:text-amber-400 dark:hover:text-amber-300"
    >
      <.icon name="hero-clipboard-document-check" class="h-4 w-4" />
    </button>
    <button
      :if={@node.failures > 0}
      type="button"
      phx-click="node_review_failures"
      phx-target={@ctx.myself}
      phx-value-path={@node.group.path}
      aria-label={"Review failures in group #{@node.group.key}: #{@node.group.value}"}
      title="Review the failing mocks in this group"
      class="inline-flex items-center text-red-600 hover:text-red-800 dark:text-red-400 dark:hover:text-red-300"
    >
      <.icon name="hero-x-circle" class="h-4 w-4" />
    </button>
    <button
      :if={ReactiveProxy.Licensing.feature_enabled?(:test_staleness)}
      type="button"
      phx-click="node_check_staleness"
      phx-target={@ctx.myself}
      phx-value-path={@node.group.path}
      disabled={@node.busy?}
      aria-label={"Check staleness for all tests in group #{@node.group.key}: #{@node.group.value}"}
      title="Check staleness for all tests in this group"
      class={[
        "inline-flex items-center text-gray-400 hover:text-gray-600 dark:text-gray-500 dark:hover:text-gray-300",
        @node.busy? && "cursor-default opacity-60"
      ]}
    >
      <.icon
        name="hero-arrow-path-rounded-square"
        class={["h-4 w-4", "staleness" in @node.running && "animate-spin"]}
      />
    </button>
    <button
      type="button"
      phx-click="node_enable_tests"
      phx-target={@ctx.myself}
      phx-value-path={@node.group.path}
      disabled={@node.busy? or all_enabled?(@node)}
      aria-label={"Enable all tests in group #{@node.group.key}: #{@node.group.value}"}
      title={
        if all_enabled?(@node),
          do: "All tests already enabled",
          else: "Enable all tests in this group"
      }
      class={[
        "inline-flex items-center text-gray-400 hover:text-gray-600 dark:text-gray-500 dark:hover:text-gray-300",
        (@node.busy? or all_enabled?(@node)) && "cursor-default opacity-60"
      ]}
    >
      <.icon
        name={if "enable" in @node.running, do: "hero-arrow-path", else: "hero-play-circle"}
        class={["h-4 w-4", "enable" in @node.running && "animate-spin"]}
      />
    </button>
    <button
      type="button"
      phx-click="node_disable_tests"
      phx-target={@ctx.myself}
      phx-value-path={@node.group.path}
      disabled={@node.busy? or @node.enabled_count == 0}
      aria-label={"Disable all tests in group #{@node.group.key}: #{@node.group.value}"}
      title={
        if @node.enabled_count == 0,
          do: "All tests already disabled",
          else: "Disable all tests in this group"
      }
      class={[
        "inline-flex items-center text-gray-400 hover:text-gray-600 dark:text-gray-500 dark:hover:text-gray-300",
        (@node.busy? or @node.enabled_count == 0) && "cursor-default opacity-60"
      ]}
    >
      <.icon
        name={if "disable" in @node.running, do: "hero-arrow-path", else: "hero-pause-circle"}
        class={["h-4 w-4", "disable" in @node.running && "animate-spin"]}
      />
    </button>
    <button
      type="button"
      phx-click="node_delete_tests"
      phx-target={@ctx.myself}
      phx-value-path={@node.group.path}
      disabled={@node.busy?}
      data-confirm={"Delete all #{@node.group.count} tests under #{@node.group.key}: #{@node.group.value}? This cannot be undone."}
      aria-label={"Delete all tests in group #{@node.group.key}: #{@node.group.value}"}
      title="Delete all tests in this group"
      class={[
        "inline-flex items-center text-red-600 hover:text-red-900 dark:text-red-400 dark:hover:text-red-300",
        @node.busy? && "cursor-default opacity-60"
      ]}
    >
      <.icon
        name={if "delete" in @node.running, do: "hero-arrow-path", else: "hero-trash"}
        class={["h-4 w-4", "delete" in @node.running && "animate-spin"]}
      />
    </button>
    """
  end

  @doc false
  def tree_node_badges(assigns) do
    ~H"""
    <span
      :if={@node.failures > 0}
      phx-click="toggle_labels_node"
      phx-target={@ctx.myself}
      phx-value-path={@node.group.path}
      class="inline-flex items-center gap-1 px-1.5 py-0.5 text-xs font-medium rounded-full bg-red-100 dark:bg-red-900/40 text-red-800 dark:text-red-200 cursor-pointer hover:bg-red-200 dark:hover:bg-red-900/60"
      title={"#{@node.failures} mock(s) in this group are failing"}
    >
      <.icon name="hero-x-circle" class="w-3 h-3" />{@node.failures}
    </span>
    <span
      :if={@node.updates > 0}
      phx-click="toggle_labels_node"
      phx-target={@ctx.myself}
      phx-value-path={@node.group.path}
      class="inline-flex items-center gap-1 px-1.5 py-0.5 text-xs font-medium rounded-full bg-amber-100 dark:bg-amber-900/40 text-amber-800 dark:text-amber-200 cursor-pointer hover:bg-amber-200 dark:hover:bg-amber-900/60"
      title={"#{@node.updates} mock(s) in this group have updates to review"}
    >
      <.icon name="hero-exclamation-circle" class="w-3 h-3" />{@node.updates}
    </span>
    """
  end

  @doc false
  def tree_leaf(assigns) do
    ~H"""
    <%!-- `main-row-content` with `data-row-id`, `data-expanded` and
             `data-expand-label` is what the command palette reads to offer
             the row as "Expand: <name>", the name the table view gives it. --%>
    <div
      class="main-row-content flex flex-wrap sm:flex-nowrap items-center justify-between gap-y-1 px-3 py-2 hover:bg-gray-50 dark:hover:bg-gray-700/50 rounded transition-colors group/test cursor-pointer"
      style={"padding-left: #{@depth * 20 + 12}px"}
      phx-click="toggle_tree_expand"
      phx-target={@ctx.myself}
      phx-value-path={@path}
      phx-value-test-id={@item.id}
      data-tree-node="leaf"
      data-row-id={@path}
      data-expanded={@expanded? && "true"}
      data-expand-label={@item.name}
      aria-label={"Expand test: #{@item.name}"}
    >
      <div class="flex items-center gap-2 min-w-0 grow shrink basis-full sm:basis-0">
        <.icon
          name="hero-chevron-right"
          class={
                "delayed-spin w-3.5 h-3.5 text-gray-400 flex-shrink-0 transition-transform duration-150 " <>
                  if(@expanded?, do: "rotate-90", else: "")
              }
        />
        <span class={[
          "w-2 h-2 rounded-full flex-shrink-0",
          @item.enabled && "bg-green-500",
          !@item.enabled && "bg-gray-300 dark:bg-gray-600"
        ]} />
        <div class="min-w-0 flex-1">
          <div class="flex items-center gap-2">
            <span class={[
              "flex-shrink-0 inline-flex items-center px-1.5 py-0.5 text-[10px] font-semibold rounded",
              @item.type == :mock &&
                "bg-purple-100 text-purple-700 dark:bg-purple-900/50 dark:text-purple-300",
              @item.type == :spy &&
                "bg-cyan-100 text-cyan-700 dark:bg-cyan-900/50 dark:text-cyan-300",
              @item.type not in [:mock, :spy] &&
                "bg-gray-100 text-gray-700 dark:bg-gray-700 dark:text-gray-300"
            ]}>
              {case @item.type do
                :mock -> "Mock"
                :spy -> "Spy"
                _ -> "?"
              end}
            </span>
            <span class="text-sm text-gray-900 dark:text-white truncate">
              {@item.name || "Unnamed Test"}
            </span>
            <%= if @item.update_available do %>
              <span
                class="flex-shrink-0 inline-flex items-center px-1.5 py-0.5 text-xs font-semibold rounded-full bg-yellow-100 text-yellow-800 dark:bg-yellow-900 dark:text-yellow-200"
                title="Update available - newer exchange found"
              >
                <.icon name="hero-exclamation-circle" class="w-3 h-3 mr-0.5" />Update
              </span>
            <% end %>
            <%= if @item.enabled and @item.last_execution_result in [:error, :failure] do %>
              <button
                type="button"
                phx-click="show_latest_execution"
                phx-target={@ctx.myself}
                phx-value-test-id={@item.id}
                aria-label={"View latest execution: #{@item.name}"}
                class={[
                  "flex-shrink-0 inline-flex items-center px-1.5 py-0.5 text-xs font-semibold rounded-full cursor-pointer hover:opacity-80",
                  @item.last_execution_result == :error &&
                    "bg-red-100 text-red-800 dark:bg-red-900 dark:text-red-200",
                  @item.last_execution_result == :failure &&
                    "bg-orange-100 text-orange-800 dark:bg-orange-900 dark:text-orange-200"
                ]}
                title="View latest execution details"
              >
                <.icon name="hero-x-circle" class="w-3 h-3 mr-0.5" />
                {if @item.last_execution_result == :error, do: "Error", else: "Failed"}
              </button>
            <% end %>
            <span
              :if={@item.match_count && @item.match_count > 0}
              class="text-xs text-gray-600 dark:text-gray-300 tabular-nums flex-shrink-0"
            >
              {@item.match_count} executions
            </span>
          </div>
          <div
            :if={@item.description && @item.description != ""}
            class="text-xs text-gray-500 dark:text-gray-300 truncate"
          >
            {@item.description}
          </div>
        </div>
      </div>
      <%!-- pl-3 keeps the first action clear of a long, truncated URL,
               which otherwise runs straight into the icon. --%>
      <div
        class="flex items-center gap-3 sm:gap-2 pl-3 basis-full justify-end sm:basis-auto sm:justify-start"
        phx-click="noop"
        phx-target={@ctx.myself}
      >
        <button
          :if={
            @item.type == :mock and
              ReactiveProxy.Licensing.feature_enabled?(:test_staleness)
          }
          phx-click="check_staleness"
          phx-target={@ctx.myself}
          phx-value-test-id={@item.id}
          aria-label={"Check staleness: #{@item.name}"}
          disabled={@state.staleness_checking?}
          class={[
            "text-gray-400 hover:text-gray-600 dark:text-gray-500 dark:hover:text-gray-300",
            @state.staleness_checking? && "cursor-default opacity-60"
          ]}
          title="Check staleness"
        >
          <.icon
            name="hero-arrow-path-rounded-square"
            class={[
              "h-4 w-4",
              @state.staleness_checking? && "animate-spin"
            ]}
          />
        </button>
        <button
          :if={@ctx.scenarios_enabled}
          phx-click="show_add_to_scenario"
          phx-target={@ctx.myself}
          phx-value-test-id={@item.id}
          aria-label={"Add to scenario: #{@item.name}"}
          title="Add to scenario"
          class="text-purple-600 hover:text-purple-900 dark:text-purple-400 dark:hover:text-purple-300"
        >
          <.icon name="hero-plus-circle" class="h-4 w-4" />
        </button>
        <button
          phx-click="toggle_enabled"
          phx-target={@ctx.myself}
          phx-value-test-id={@item.id}
          aria-label={
            if @item.enabled,
              do: "Disable test: #{@item.name}",
              else: "Enable test: #{@item.name}"
          }
          class={[
            "cursor-pointer",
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
        <button
          :if={ReactiveProxy.Licensing.feature_enabled?(:version_history)}
          phx-click="show_history"
          phx-target={@ctx.myself}
          phx-value-test-id={@item.id}
          aria-label={"Version history: #{@item.name}"}
          title="Version history"
          class="text-gray-400 hover:text-gray-600 dark:text-gray-500 dark:hover:text-gray-300"
        >
          <.icon name="hero-clock" class="h-4 w-4" />
        </button>
        <button
          phx-click="edit_test"
          phx-target={@ctx.myself}
          phx-value-test-id={@item.id}
          aria-label={"Edit test: #{@item.name}"}
          class="text-gray-400 hover:text-gray-600 dark:text-gray-500 dark:hover:text-gray-300"
          title="Edit"
        >
          <.icon name="hero-pencil" class="h-4 w-4" />
        </button>
        <button
          phx-click="delete_test"
          phx-target={@ctx.myself}
          phx-value-test-id={@item.id}
          data-confirm="Are you sure you want to delete this test?"
          aria-label={"Delete test: #{@item.name}"}
          class="text-red-600 hover:text-red-900 dark:text-red-400 dark:hover:text-red-300"
          title="Delete"
        >
          <.icon name="hero-trash" class="h-4 w-4" />
        </button>
      </div>
    </div>
    <%!-- Expanded details --%>
    <div
      :if={@expanded?}
      class="px-4 py-3 bg-gray-50 dark:bg-gray-800/50 rounded-b-lg mb-1 border-l-2 border-blue-400"
      style={"margin-left: #{@depth * 20 + 12}px"}
    >
      <.tree_test_details
        test={@item}
        myself={@ctx.myself}
        expanded_sections={@state.expanded_sections}
        test_executions={@state.test_executions}
        timezone={@ctx.timezone}
        scenarios_enabled={@ctx.scenarios_enabled}
        masking_scope={Map.get(@ctx, :masking_scope)}
      />
    </div>
    """
  end

  attr :labels, :map, default: nil
  attr :myself, :any, required: true

  @doc """
  A test's labels, each a button that narrows the list to tests carrying
  that label. The active label filters show above the list, where each can
  be removed again.
  """
  def label_filter_chips(assigns) do
    ~H"""
    <div :if={@labels && map_size(@labels) > 0}>
      <span class="text-sm font-medium text-gray-700 dark:text-gray-300">Labels:</span>
      <div class="flex flex-wrap gap-1 mt-1">
        <button
          :for={{key, value} <- Enum.sort(@labels)}
          type="button"
          data-no-expand="true"
          phx-click="filter_by_label"
          phx-target={@myself}
          phx-value-key={key}
          phx-value-value={value}
          class="inline-flex items-center px-1.5 py-0.5 text-xs rounded bg-indigo-100 text-indigo-700 dark:bg-indigo-900 dark:text-indigo-300 hover:bg-indigo-200 dark:hover:bg-indigo-800 cursor-pointer"
          title={"Filter by #{key}: #{value}"}
        >
          {key}: {value}
        </button>
      </div>
    </div>
    """
  end

  # Tree view expanded test details component
  attr :test, :any, required: true
  attr :myself, :any, required: true
  attr :expanded_sections, :map, required: true
  attr :test_executions, :map, required: true
  attr :timezone, :string, default: "UTC"
  attr :scenarios_enabled, :boolean, default: false
  attr :masking_scope, :any, default: nil

  def tree_test_details(assigns) do
    ~H"""
    <%!-- Details Content --%>
    <div class="space-y-4">
      <%!-- Test ID --%>
      <.details_field
        label="ID"
        value={@test.id}
        id={"copy-tree-test-id-#{@test.id}"}
        copy
        monospace
      />

      <.label_filter_chips labels={@test.labels} myself={@myself} />

      <%!-- Conditions --%>
      <.details_kv_list
        :if={
          is_map(@test.conditions) && !is_struct(@test.conditions) && map_size(@test.conditions) > 0
        }
        items={conditions_to_kv_list(TestDisplayMasking.typed(@test.conditions, @masking_scope))}
        id={"tree-conditions-#{@test.id}"}
        label="Match Conditions"
        show_filter_buttons={false}
      />
      <div :if={
        !is_map(@test.conditions) || is_struct(@test.conditions) || map_size(@test.conditions) == 0
      }>
        <span class="text-sm font-medium text-gray-700 dark:text-gray-300">Match Conditions:</span>
        <.details_empty message="No conditions configured" icon="hero-adjustments-horizontal" />
      </div>

      <%!-- Pending Updates --%>
      <%= if @test.update_available && Ash.Resource.loaded?(@test, :update_candidates) && is_list(@test.update_candidates) do %>
        <% pending = dedup_pending_candidates(@test.update_candidates) %>
        <%= if length(pending) > 0 do %>
          <div>
            <div class="flex items-center gap-2">
              <span class="text-sm font-medium text-gray-700 dark:text-gray-300">
                Updates Available:
              </span>
              <span class="px-1.5 py-0.5 text-xs font-semibold rounded-full bg-yellow-100 text-yellow-800 dark:bg-yellow-900 dark:text-yellow-200">
                {length(pending)}
              </span>
            </div>
            <div class="mt-1 bg-white dark:bg-gray-800 border border-gray-200 dark:border-gray-700 rounded p-3 space-y-2">
              <%= for candidate <- pending do %>
                <div class="flex items-center justify-between text-sm">
                  <%= if drift_finding?(candidate) do %>
                    <span
                      id={"drift-finding-#{candidate.id}"}
                      class="text-gray-600 dark:text-gray-300"
                    >
                      {drift_row_label(candidate.diff_summary)}
                    </span>
                  <% else %>
                    <span class="text-gray-600 dark:text-gray-300">
                      <% changes =
                        [
                          if(has_diff_changes?(candidate.response_diff), do: "Body"),
                          if(candidate.headers_diff != %{}, do: "Headers"),
                          if(candidate.status_code_changed, do: "Status")
                        ]
                        |> Enum.reject(&is_nil/1)
                        |> Enum.join(", ") %> Changes: {changes}
                    </span>
                  <% end %>
                  <button
                    type="button"
                    phx-click="view_diff"
                    phx-target={@myself}
                    phx-value-candidate-id={candidate.id}
                    phx-value-test-id={@test.id}
                    class="px-2 py-1 text-xs bg-blue-600 text-white rounded hover:bg-blue-700"
                  >
                    Review
                  </button>
                </div>
              <% end %>
            </div>
          </div>
        <% end %>
      <% end %>

      <%!-- Recent Executions Section --%>
      <div>
        <div class="flex items-center justify-between mb-2">
          <button
            type="button"
            phx-click="toggle_section"
            phx-target={@myself}
            phx-value-test-id={@test.id}
            phx-value-section="executions"
            class="flex items-center gap-1 text-sm font-semibold text-gray-700 dark:text-gray-300 hover:text-gray-900 dark:hover:text-gray-100"
          >
            <% is_exec_expanded =
              get_in(@expanded_sections, [@test.id, "executions"]) || false %>
            <.icon
              name="hero-chevron-right"
              class={
                "delayed-spin w-4 h-4 transition-transform duration-150 " <>
                  if(is_exec_expanded, do: "rotate-90", else: "")
              }
            /> Recent Executions
          </button>
          <button
            type="button"
            phx-click="refresh_executions"
            phx-target={@myself}
            phx-value-test-id={@test.id}
            aria-label="Refresh recent executions"
            title="Refresh recent executions"
            class="text-xs text-gray-500 hover:text-gray-700 dark:text-gray-300 dark:hover:text-gray-200"
          >
            <.icon name="hero-arrow-path" class="w-4 h-4" />
          </button>
        </div>

        <% is_exec_expanded = get_in(@expanded_sections, [@test.id, "executions"]) || false %>
        <%= if is_exec_expanded do %>
          <% executions = Map.get(@test_executions, @test.id, []) %>
          <%= if length(executions) > 0 do %>
            <div class="space-y-2">
              <%= for execution <- executions do %>
                <div
                  class={[
                    "flex items-center justify-between p-2 rounded text-sm cursor-pointer hover:bg-blue-50 dark:hover:bg-blue-900/20",
                    execution.execution_result == :success &&
                      "bg-blue-50 dark:bg-blue-900/20",
                    execution.execution_result == :failure &&
                      "bg-orange-50 dark:bg-orange-900/20",
                    execution.execution_result == :error &&
                      "bg-red-50 dark:bg-red-900/20"
                  ]}
                  phx-click="show_execution_details"
                  phx-target={@myself}
                  phx-value-execution-id={execution.id}
                >
                  <div class="flex items-center gap-2">
                    <%= case execution.execution_result do %>
                      <% :success -> %>
                        <.icon name="hero-check-circle" class="w-4 h-4 text-blue-600" />
                      <% :failure -> %>
                        <.icon name="hero-x-circle" class="w-4 h-4 text-orange-600" />
                      <% :error -> %>
                        <.icon
                          name="hero-exclamation-triangle"
                          class="w-4 h-4 text-red-600"
                        />
                      <% _ -> %>
                        <.icon
                          name="hero-question-mark-circle"
                          class="w-4 h-4 text-gray-400"
                        />
                    <% end %>
                    <span class="text-gray-600 dark:text-gray-300">
                      {format_datetime(execution.inserted_at, @timezone)}
                    </span>
                  </div>
                  <span class="text-xs text-gray-500">
                    {execution.triggered_by || "manual"}
                  </span>
                </div>
              <% end %>
            </div>
          <% else %>
            <.details_empty message="No executions yet" icon="hero-clock" />
          <% end %>
        <% end %>
      </div>
    </div>
    """
  end

  # Colorized diff component
  attr :diff, :string, required: true
  attr :class, :string, default: ""
  attr :context_lines, :integer, default: nil

  attr :ignored_lines, :any,
    default: MapSet.new(),
    doc: "indexes of changed lines covered by ignore rules, rendered muted"

  def colorized_diff(assigns) do
    all_lines =
      (assigns.diff || "")
      |> String.split("\n")
      |> Enum.with_index()
      |> Enum.map(fn {line, index} ->
        type =
          cond do
            String.starts_with?(line, "+ ") -> :added
            String.starts_with?(line, "- ") -> :removed
            true -> :unchanged
          end

        {type, line, MapSet.member?(assigns.ignored_lines, index)}
      end)

    lines =
      if assigns.context_lines do
        filter_diff_context(all_lines, assigns.context_lines)
      else
        all_lines
      end

    assigns = assign(assigns, :lines, lines)

    ~H"""
    <pre
      tabindex="0"
      role="region"
      aria-label="Diff"
      class={["p-4 text-xs font-mono overflow-x-auto whitespace-pre", @class]}
    ><code><%= for {type, line, ignored?} <- @lines do %><span class={line_class(type, ignored?)}>{line}<span
      :if={ignored?}
      class="ml-3 text-[10px] uppercase tracking-wide text-gray-500"
    >ignored</span>
    </span><% end %></code></pre>
    """
  end

  defp line_class(type, true) when type in [:added, :removed], do: "text-gray-500 line-through"
  defp line_class(:added, _), do: "text-blue-400 bg-blue-900/20"
  defp line_class(:removed, _), do: "text-red-400 bg-red-900/20"
  defp line_class(:separator, _), do: "text-gray-600"
  defp line_class(_, _), do: "text-gray-400"

  defp filter_diff_context(lines, context) do
    indexed = Enum.with_index(lines)

    change_indices =
      indexed
      |> Enum.filter(fn {{type, _, _}, _idx} -> type in [:added, :removed] end)
      |> Enum.map(fn {_, idx} -> idx end)
      |> MapSet.new()

    if MapSet.size(change_indices) == 0 do
      []
    else
      visible =
        Enum.reduce(change_indices, MapSet.new(), fn idx, acc ->
          range = max(0, idx - context)..min(length(lines) - 1, idx + context)
          Enum.reduce(range, acc, &MapSet.put(&2, &1))
        end)

      indexed
      |> Enum.filter(fn {_, idx} -> MapSet.member?(visible, idx) end)
      |> Enum.reduce({[], -1}, fn {line, idx}, {acc, last_idx} ->
        acc =
          if last_idx >= 0 and idx > last_idx + 1 do
            [{:separator, "\u00b7\u00b7\u00b7", false} | acc]
          else
            acc
          end

        {[line | acc], idx}
      end)
      |> elem(0)
      |> Enum.reverse()
    end
  end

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
      skipped_comparison: nil
    }
  end

  def build_diff_view(candidate, test, actor, tenant_id, tenant) do
    alias ReactiveProxy.Testing.{IgnoreRuleMatcher, ResponseDiffer}

    # The same merged rules the checker and the sweeper use, so all three agree
    # on what was compared - notably whether the statuses are close enough for
    # the body and headers to mean anything.
    rules = IgnoreRuleMatcher.merge_ignore_rules(test, tenant)

    case Ash.get(ReactiveProxy.Proxy.HttpExchange, candidate.exchange_id,
           actor: actor,
           tenant: tenant_id
         ) do
      {:ok, exchange} ->
        ResponseDiffer.generate_diff(test, exchange, rules)

      {:error, reason} ->
        Logger.warning(
          "[TestsListTab] Exchange #{candidate.exchange_id} unavailable, " <>
            "falling back to the stored diff: #{inspect(reason)}"
        )

        %{
          status_code_changed: candidate.status_code_changed,
          status_code_old: test.status_code,
          status_code_new: nil,
          response_diff: candidate.response_diff,
          headers_diff: candidate.headers_diff || %{},
          diff_summary: candidate.diff_summary || %{},
          skipped_comparison: nil
        }
    end
  end

  @doc """
  State of each reviewable section: `:none` (nothing differs), `:ignored`
  (differs, but the test's and tenant's rules cover it) or `:changed`.

  A candidate is resolved once no section is `:changed`.
  """
  def diff_section_states(diff_view, test, tenant) do
    alias ReactiveProxy.Testing.IgnoreRuleMatcher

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
  # session, even once the queue shrinks below two. While the displayed
  # candidate still holds its queue slot the label reads "N of M"; resolving
  # removes it from the queue, so the label switches to what is left:
  # "K remaining".
  def review_position(%{review_started_count: started} = assigns) when started > 1 do
    queue = assigns.review_queue

    if candidate_resolved?(assigns.diff_candidate) do
      "#{length(queue)} remaining"
    else
      "#{assigns.review_index + 1} of #{length(queue)}"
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
    if candidate_resolved?(assigns.diff_candidate) do
      index < length(queue) or queue == []
    else
      index < length(queue) - 1
    end
  end

  # The queue holds only still-pending items; a candidate leaves it the
  # moment it resolves (see `prune_from_queue/2`), while the resolved
  # candidate keeps the screen. `review_index` is therefore either the
  # displayed pending candidate's own slot, or — once it resolved and left —
  # the gap it left behind: Next reads the slot AT the index, Previous the
  # one before it.

  # Opens the first still-pending entry at or after `slot`, pruning entries
  # that cannot or need not be shown as it walks: ones removed or resolved in
  # another tab, and ones the rules already cover — those resolve as they
  # open, so a rule added after detection never costs a review step. Returns
  # {:none, socket} when nothing at or after `slot` opens; the prunes made
  # along the way survive either way.
  defp open_ahead(socket, slot) do
    case Enum.at(socket.assigns.review_queue, slot) do
      nil ->
        {:none, socket}

      %{test_id: test_id, candidate_id: candidate_id} ->
        case open_diff(socket, test_id, candidate_id) do
          # Queued ids are captured up front, so by the time we reach one it
          # may have been removed by cleanup. Prune it rather than letting
          # Ash.get! take the LiveView down mid-review.
          :gone ->
            open_ahead(prune_from_queue(socket, candidate_id), slot)

          opened ->
            if candidate_resolved?(opened.assigns.diff_candidate) do
              # Pruning shifts the next entry down into this same slot.
              open_ahead(prune_from_queue(opened, candidate_id), slot)
            else
              {:ok, assign(opened, :review_index, slot)}
            end
        end
    end
  end

  # The backward twin of `open_ahead/2`. Resolved items are never navigated
  # back to — they left the queue — so Previous lands on the nearest item
  # that is still pending. Pruning an entry BEHIND the current slot shifts
  # the slot itself down, hence the index adjustment.
  defp open_behind(socket, slot) when slot < 0, do: {:none, socket}

  defp open_behind(socket, slot) do
    case Enum.at(socket.assigns.review_queue, slot) do
      nil ->
        {:none, socket}

      %{test_id: test_id, candidate_id: candidate_id} ->
        case open_diff(socket, test_id, candidate_id) do
          :gone ->
            open_behind(prune_behind(socket, candidate_id), slot - 1)

          opened ->
            if candidate_resolved?(opened.assigns.diff_candidate) do
              open_behind(prune_behind(opened, candidate_id), slot - 1)
            else
              {:ok, assign(opened, :review_index, slot)}
            end
        end
    end
  end

  defp prune_behind(socket, candidate_id) do
    socket
    |> prune_from_queue(candidate_id)
    |> assign(:review_index, socket.assigns.review_index - 1)
  end

  # A resolving candidate keeps the screen but gives up its queue slot, so
  # the position label reflects the removal immediately. Rejecting by id
  # makes the resolution-time and walk-time prunes idempotent.
  defp prune_from_queue(socket, candidate_id) do
    cid = to_string(candidate_id)

    assign(
      socket,
      :review_queue,
      Enum.reject(socket.assigns.review_queue, &(&1.candidate_id == cid))
    )
  end

  # Next opens the nearest still-queued item ahead, pruning out-of-band
  # resolutions on the way past. With nothing left ahead the review stays
  # put — except when the user is looking at a resolved candidate and the
  # queue is completely empty, where Next ends the review on the "All
  # updates handled" panel. That panel is only ever reached HERE, by the
  # user's own click — never automatically on resolution. This is also the
  # server-side guard behind the Next button's disabled hint.
  defp advance_review(socket) do
    current = socket.assigns.diff_candidate
    current_test = socket.assigns.diff_test

    slot =
      if candidate_resolved?(current),
        do: socket.assigns.review_index,
        else: socket.assigns.review_index + 1

    case open_ahead(socket, slot) do
      {:ok, opened} ->
        opened

      {:none, walked} ->
        if candidate_resolved?(current) and walked.assigns.review_queue == [] do
          finish_review(walked)
        else
          reshow_current(walked, current, current_test)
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
  # this when the user presses Next while looking at a resolved candidate
  # and nothing at all remains in the queue — never as a side effect of
  # resolving, so the user always sees the resolved banner first.
  defp finish_review(socket) do
    socket
    |> assign(:review_queue, [])
    |> assign(:review_index, 0)
    |> assign(:review_complete, true)
    |> close_diff_assigns()
    |> refresh_after_review()
  end

  defp open_diff(socket, test_id, candidate_id) do
    alias ReactiveProxy.Testing.TestUpdateCandidate

    current_user = socket.assigns.current_user
    tenant_id = socket.assigns.tenant_id

    with {:ok, candidate} <-
           Ash.get(TestUpdateCandidate, candidate_id, actor: current_user, tenant: tenant_id),
         {:ok, test} <- Ash.get(Test, test_id, actor: current_user, tenant: tenant_id) do
      show_diff(socket, candidate, test, current_user, tenant_id)
    else
      {:error, reason} ->
        Logger.warning(
          "[TestsListTab] Skipping queued candidate #{candidate_id}: #{inspect(reason)}"
        )

        :gone
    end
  end

  defp do_apply_drift_sample(socket, candidate_id, test_id) do
    alias ReactiveProxy.Testing.ResponseDiffer
    alias ReactiveProxy.Testing.TestUpdateCandidate

    current_user = socket.assigns.current_user
    tenant_id = socket.assigns.tenant_id

    with {:ok, candidate} <-
           Ash.get(TestUpdateCandidate, candidate_id, actor: current_user, tenant: tenant_id),
         {:ok, exchange} <-
           Ash.get(ReactiveProxy.Proxy.HttpExchange, candidate.exchange_id,
             actor: current_user,
             tenant: tenant_id
           ),
         {:ok, test} <- Ash.get(Test, test_id, actor: current_user, tenant: tenant_id),
         # The recorded body may live on disk; reading the column directly
         # would write nil and leave the mock serving nothing.
         body when is_binary(body) <- ResponseDiffer.response_body(exchange),
         {:ok, updated_test} <- write_drift_sample(test, exchange, body, current_user, tenant_id),
         {:ok, settled} <-
           TestUpdateCandidate.apply_update(candidate, tenant: tenant_id, actor: current_user) do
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
      update_test_update_available_flag(test_id, current_user, tenant_id)

      {:noreply,
       socket
       |> drop_from_updates_scope(test_id)
       |> prune_from_queue(candidate_id)
       |> assign(:diff_candidate, settled)
       |> assign(:diff_test, updated_test)
       |> assign(:drift_sample, nil)}
    else
      nil ->
        Logger.error("[TestsListTab] Drift sample for candidate #{candidate_id} has no body")

        send(
          self(),
          {:tests_list_tab_notify, :error, "That response body is no longer available"}
        )

        {:noreply, socket}

      {:error, error} ->
        Logger.error("[TestsListTab] Failed to apply drift sample: #{inspect(error)}")
        send(self(), {:tests_list_tab_notify, :error, "Failed to update the mock"})
        {:noreply, socket}
    end
  end

  # Body, status and content type only. Response HEADERS are deliberately left
  # alone: a drift sample answers a different request, so its date /
  # request-id / cache headers describe that request, not this mock.
  # `Testing.Test` re-spills an over-threshold body to its own file, so the
  # nil-ing here only takes effect for a body that stays inline.
  defp write_drift_sample(test, exchange, body, current_user, tenant_id) do
    Test.update(
      test,
      %{
        status_code: exchange.status_code,
        response_text_body: body,
        response_binary_body: nil,
        response_body_file_path: nil,
        response_body_size: byte_size(body),
        response_content_type: exchange.response_content_type,
        last_updated_from_exchange_id: exchange.id
      },
      actor: current_user,
      tenant: tenant_id
    )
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

  defp put_assertion_states(socket) do
    assign(
      socket,
      :assertion_states,
      reevaluate_failed_assertions(
        socket.assigns.selected_execution,
        socket.assigns[:assertion_ignore_globals] || []
      )
    )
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
  # Re-runs each failed assertion's CURRENT config against the value that was
  # actually observed, so the modal can say whether the condition passes now —
  # the failure-side equivalent of re-deriving the diff sections against the
  # current test. Types whose observed value cannot be reconstructed from the
  # execution record stay `:unknown` and fall back to the accepted marker.
  #
  # `globals` are the tenant-wide ignore paths. They change what an assertion
  # compares without touching the test, so the re-check has to see them or a
  # "globally ignore" click would leave the row saying "still fails" against a
  # rule that is no longer in force.
  def reevaluate_failed_assertions(execution, globals \\ [])

  def reevaluate_failed_assertions(nil, _globals), do: %{}

  def reevaluate_failed_assertions(execution, globals) do
    case execution_test(execution) do
      nil ->
        %{}

      test ->
        execution
        |> assertion_result_list()
        |> Enum.reject(&(&1["passed"] == true or &1[:passed] == true))
        |> Enum.reduce(%{}, fn item, acc ->
          id = item["assertion_id"] || item[:assertion_id]
          actual = item["actual"] || item[:actual]

          if id do
            Map.put(acc, id, assertion_state(test.assertions, id, actual, globals))
          else
            acc
          end
        end)
    end
  end

  defp assertion_state(assertions, id, actual, globals) do
    with config when is_map(config) <- find_assertion_config(assertions, id),
         config = IgnoreFields.apply_global(config, globals),
         {:ok, request, response} <- synthetic_exchange(config, actual) do
      case Evaluator.evaluate_single_assertion(config, request, response) do
        {:ok, _details} -> :passing
        {:error, _details} -> :failing
      end
    else
      _ -> :unknown
    end
  end

  defp find_assertion_config(assertions, id),
    do: AssertionHelpers.find_assertion_by_id(assertions, id)

  # Only the observed value is available, so the request/response pair handed
  # to the evaluator is the smallest one that assertion type reads. Request
  # assertions read the REQUEST — handing them an empty one would fail every
  # body check regardless of what was seen.
  # A request that carried no body is a real, re-checkable state (`is_empty`
  # passes) — but a value `body_string/1` cannot render is NOT: reporting it
  # as an empty body would answer "passes now" for something never evaluated.
  defp synthetic_exchange(%{"type" => "request_body"}, nil), do: {:ok, %{body: nil}, %{}}

  defp synthetic_exchange(%{"type" => "request_body"}, actual) do
    case body_string(actual) do
      nil -> :unsupported
      body -> {:ok, %{body: body}, %{}}
    end
  end

  defp synthetic_exchange(%{"type" => "response_body"}, actual) when not is_nil(actual) do
    case body_string(actual) do
      nil -> :unsupported
      body -> {:ok, %{}, %{response_text_body: body}}
    end
  end

  defp synthetic_exchange(%{"type" => "status_code"}, actual) when is_integer(actual),
    do: {:ok, %{}, %{status: actual}}

  defp synthetic_exchange(%{"type" => "status_code"}, actual) when is_binary(actual) do
    case Integer.parse(actual) do
      {status, ""} -> {:ok, %{}, %{status: status}}
      _ -> :unsupported
    end
  end

  defp synthetic_exchange(%{"type" => "response_header", "header_name" => name}, actual)
       when is_binary(name) and is_binary(actual),
       do: {:ok, %{}, %{headers: %{name => actual}}}

  defp synthetic_exchange(_config, _actual), do: :unsupported

  defp body_string(nil), do: nil
  defp body_string(actual) when is_binary(actual), do: actual

  defp body_string(actual) do
    case Jason.encode(actual) do
      {:ok, encoded} -> encoded
      {:error, _} -> nil
    end
  end

  @presence_operators ~w(is_empty not_empty)

  @doc false
  # Failing assertions this modal can settle, each with the edit that settles
  # it: a new expected value, or — for an emptiness check, where there is no
  # value to copy — the opposite operator, since the observation is exactly
  # what the assertion said would not happen.
  def acceptable_assertions(nil), do: []

  def acceptable_assertions(execution) do
    execution
    |> assertion_result_list()
    |> Enum.reject(&(&1["passed"] == true or &1[:passed] == true))
    |> Enum.flat_map(fn item ->
      id = item["assertion_id"] || item[:assertion_id]
      operator = item["operator"] || item[:operator]
      actual = item["actual"] || item[:actual]

      cond do
        is_nil(id) -> []
        operator in @presence_operators -> [{id, {:operator, flip_presence(operator)}}]
        not is_nil(actual) -> [{id, {:value, actual}}]
        true -> []
      end
    end)
  end

  @doc false
  def presence_operator?(operator), do: operator in @presence_operators

  @doc false
  def flip_presence("is_empty"), do: "not_empty"
  def flip_presence("not_empty"), do: "is_empty"
  def flip_presence(operator), do: operator

  @doc false
  def failure_review_resolved?(execution, resolved_assertions, assertion_states \\ %{}) do
    case acceptable_assertions(execution) do
      [] ->
        false

      pairs ->
        Enum.all?(pairs, fn {id, _} ->
          Map.get(assertion_states, id) == :passing or MapSet.member?(resolved_assertions, id)
        end)
    end
  end

  @doc false
  # Assertion results are stored either as a bare list or wrapped in a summary
  # map, and with string or atom keys depending on the writer.
  def assertion_result_list(%{assertion_results: results}), do: assertion_result_list(results)
  def assertion_result_list(nil), do: []
  def assertion_result_list(results) when is_list(results), do: results

  # Includes assertions nested in groups: this list drives re-evaluation and
  # "Accept all values", so a grouped failure that is missing here is one the
  # modal can neither re-check nor settle.
  def assertion_result_list(results) when is_map(results),
    do: AssertionHelpers.flatten_assertion_results(results)

  def assertion_result_list(_results), do: []

  @doc false
  # The test behind an execution, when it is loaded and still exists — the
  # failure header shows its labels the same way the update header does.
  def execution_test(%{test: %Test{} = test}), do: test
  def execution_test(_execution), do: nil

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
    |> assign(:failure_queue, test_ids)
    |> assign(:failure_index, 0)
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
            |> assign(:execution_from_exchange, false)

          :none ->
            advance_failure_review(socket)
        end
    end
  end

  defp advance_failure_review(socket) do
    socket
    |> assign(:failure_index, socket.assigns.failure_index + 1)
    |> open_current_failure()
  end

  defp rewind_failure_review(%{assigns: %{failure_index: 0}} = socket), do: socket

  defp rewind_failure_review(socket) do
    socket
    |> assign(:failure_index, socket.assigns.failure_index - 1)
    |> open_current_failure()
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
    case ReactiveProxy.Testing.TestExecution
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
    alias ReactiveProxy.Testing.TestUpdateCandidate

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
  # entries that resolve or vanish as they open (rules covered them, or
  # another tab got there first), so the initial count only counts things the
  # user will actually review — `review_started_count` is captured AFTER the
  # prune and gates the nav header for the whole session. When nothing at all
  # is left to show the modal never opens, but the walk may have stamped
  # candidates resolved, so the list is reloaded rather than left advertising
  # updates that no longer exist.
  defp begin_review(socket, items) do
    socket =
      socket
      |> assign(:review_queue, items)
      |> assign(:review_index, 0)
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
  # nothing left to review.
  defp drop_from_updates_scope(socket, test_id) do
    if test_has_pending_candidates?(test_id, socket.assigns.tenant_id) do
      socket
    else
      ids = List.delete(socket.assigns.updates_test_ids, test_id)

      socket
      |> assign(:updates_test_ids, ids)
      |> assign(:updates_available_count, length(ids))
    end
  end

  defp test_has_pending_candidates?(test_id, tenant_id) do
    import Ecto.Query

    ReactiveProxy.Repo.exists?(
      from(c in ReactiveProxy.Testing.TestUpdateCandidate,
        where:
          c.test_id == ^test_id and c.tenant_id == ^tenant_id and
            is_nil(c.applied_at) and is_nil(c.dismissed_at)
      )
    )
  end

  # The review scope is whatever this view has loaded — one page in the table,
  # the current tree load otherwise. Derived from tests already in hand, so it
  # costs no query and stays correct as the list grows.
  defp assign_updates_scope(socket, tests) do
    ids = tests |> Enum.filter(& &1.update_available) |> Enum.map(&to_string(&1.id))

    socket
    |> assign(:updates_test_ids, ids)
    |> assign(:updates_available_count, length(ids))
  end

  # The toolbar counts are computed when the list loads. A row refreshed on its
  # own — an execution arriving, a staleness check finishing — has to fold its
  # own state back in, or the review buttons only show up after a page reload.
  defp sync_review_scopes(socket, test) do
    socket
    |> sync_review_scope(
      :updates_test_ids,
      :updates_available_count,
      test,
      test.update_available == true
    )
    |> sync_review_scope(:failing_test_ids, :failing_count, test, failing?(test))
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
  def updates_count(nodes) do
    Enum.reduce(nodes, 0, fn
      {:group, group}, acc -> acc + updates_count(group.children)
      {:test, test, _path}, acc -> if test.update_available, do: acc + 1, else: acc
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
    alias ReactiveProxy.Testing.TestUpdateCandidate

    current_user = socket.assigns.current_user
    tenant_id = socket.assigns.tenant_id

    result =
      if accepted? do
        TestUpdateCandidate.apply_update(candidate, actor: current_user, tenant: tenant_id)
      else
        TestUpdateCandidate.dismiss_update(
          candidate,
          %{dismissed_reason: @ignored_by_rules_reason},
          actor: current_user,
          tenant: tenant_id
        )
      end

    case result do
      {:ok, resolved} ->
        update_test_update_available_flag(
          to_string(socket.assigns.diff_test.id),
          current_user,
          tenant_id
        )

        socket = drop_from_updates_scope(socket, to_string(socket.assigns.diff_test.id))

        message =
          if accepted?,
            do: "Update applied - nothing left to review",
            else: "Nothing left to review - every change is covered by ignore rules"

        send(self(), {:tests_list_tab_notify, :success, message})

        # Resolved means out of the queue — the count drops immediately,
        # while the candidate itself stays on screen with its banner.
        socket
        |> prune_from_queue(resolved.id)
        |> assign(:diff_candidate, resolved)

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
    alias ReactiveProxy.Testing.IgnoreRuleMatcher
    alias ReactiveProxy.Testing.ResponseDiffer

    reason = Map.get(candidate.diff_summary || %{}, "representative_reason")

    case Ash.get(ReactiveProxy.Proxy.HttpExchange, candidate.exchange_id,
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

  @doc false
  # Plain-English rendering of the relevance-gate reason recorded on the
  # finding. These are the `SimilarityMatcher` drift-pool reasons.
  def drift_reason_label("template_only"),
    do: "a different URL matching the same endpoint template"

  def drift_reason_label("conditions"),
    do: "a request that does not satisfy this mock's match conditions"

  def drift_reason_label("query_values"), do: "a request with different query parameter values"
  def drift_reason_label("body"), do: "a request with a different request body"

  def drift_reason_label("unknown_body"),
    do: "a request whose body could not be read for comparison"

  def drift_reason_label(_), do: "a request that did not match this mock's identity"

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
    alias ReactiveProxy.Testing.IgnoreRuleMatcher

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
    <span class="inline-flex items-center px-2 py-0.5 text-xs font-medium rounded-full bg-gray-200 dark:bg-gray-700 text-gray-600 dark:text-gray-300">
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
    alias ReactiveProxy.Testing.IgnoreRuleMatcher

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
    alias ReactiveProxy.Testing.IgnoreRuleMatcher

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
    alias ReactiveProxy.Testing.IgnoreRuleMatcher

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
    case Ash.get(Tenant, tenant_id, actor: ReactiveProxy.SystemActor.new()) do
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
    case Ash.get(Tenant, tenant_id, actor: ReactiveProxy.SystemActor.new()) do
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
    do: "bg-green-100 text-green-800 dark:bg-green-900/30 dark:text-green-400"

  def step_type_badge_class("disable_mock"),
    do: "bg-yellow-100 text-yellow-800 dark:bg-yellow-900/30 dark:text-yellow-400"

  def step_type_badge_class("run_request"),
    do: "bg-blue-100 text-blue-800 dark:bg-blue-900/30 dark:text-blue-400"

  def step_type_badge_class("verify_mock"),
    do: "bg-purple-100 text-purple-800 dark:bg-purple-900/30 dark:text-purple-400"

  def step_type_badge_class("verify_spy"),
    do: "bg-cyan-100 text-cyan-800 dark:bg-cyan-900/30 dark:text-cyan-400"

  def step_type_badge_class("wait_ms"),
    do: "bg-gray-100 text-gray-800 dark:bg-gray-700 dark:text-gray-300"

  def step_type_badge_class(_),
    do: "bg-gray-100 text-gray-800 dark:bg-gray-700 dark:text-gray-300"

  # The body_display buttons send the id hyphenated or underscored depending
  # on whether the markup or the JS hook rewrote them.
  defp body_id_param(params), do: params["body_id"] || params["body-id"]

  # The modal shows exactly one body: the selected execution's response.
  defp execution_response_body(socket) do
    case socket.assigns[:selected_execution] do
      nil ->
        nil

      execution ->
        # Masked as `body_display` shows it: the modal's Raw, Prettify and
        # nested-JSON controls send this text to the page.
        case TestExecutionComponents.response_body_record(execution) do
          %{response_text_body: body} -> TestDisplayMasking.body(body, socket.assigns.tenant_id)
          _ -> nil
        end
    end
  end

  defp json_has_nested?(text) do
    case Jason.decode(text) do
      {:ok, json} -> JsonFormatter.has_nested_json?(json)
      _ -> false
    end
  end

  # The licensed super admin, or a tenant admin: without the
  # super_admin_bypass gate the flag alone grants nothing
  # (Policies.SuperAdminCheck).
  defp tenant_admin?(user, tenant_id) do
    SuperAdminCheck.match?(user, %{}, []) or
      TenantRole.tenant_admin?(user, tenant_id)
  end

  defp apply_assertion_edit(assertions, id, {:value, value}),
    do: update_assertion_value(assertions, id, value)

  defp apply_assertion_edit(assertions, id, {:operator, operator}),
    do: update_assertion_operator(assertions, id, operator)

  defp update_assertion_operator(assertions, assertion_id, operator),
    do: AssertionHelpers.update_assertion_operator(assertions, assertion_id, operator)

  defp update_assertion_value(assertions, assertion_id, new_value),
    do: AssertionHelpers.update_assertion_value(assertions, assertion_id, new_value)

  # The tenant's assertion-wide ignore paths, for the failure modal. Read from
  # the record rather than the settings ETS cache: the cache is refreshed
  # asynchronously, and this has to reflect a "globally ignore" click
  # immediately.
  defp load_assertion_ignore_globals(socket) do
    assign(
      socket,
      :assertion_ignore_globals,
      case load_diff_tenant(socket.assigns.tenant_id) do
        nil -> []
        tenant -> IgnoreFields.paths(tenant.assertion_ignored_field_patterns || [])
      end
    )
  end

  # Adds paths to the TENANT's assertion ignore list, so every test stops
  # comparing them. The per-assertion twin is `apply_ignore_fields/6`; this one
  # writes nothing to the test itself.
  defp apply_global_ignore_fields(socket, paths, current_user, tenant_id) do
    case load_diff_tenant(tenant_id) do
      nil ->
        Logger.error("[TestsListTab] Cannot globally ignore: tenant #{tenant_id} not loaded")
        send(self(), {:tests_list_tab_notify, :error, "Could not load tenant"})
        {:noreply, socket}

      tenant ->
        existing = IgnoreFields.paths(tenant.assertion_ignored_field_patterns || [])

        merged =
          (existing ++ paths)
          |> Enum.uniq()
          |> Enum.map(fn path -> %{"path" => path, "reason" => "Ignored from failure review"} end)

        write_global_ignore_fields(socket, tenant, merged, paths, current_user, tenant_id)
    end
  end

  defp write_global_ignore_fields(socket, tenant, merged, paths, current_user, tenant_id) do
    result =
      tenant
      |> Ash.Changeset.for_update(:update_testing, %{assertion_ignored_field_patterns: merged},
        actor: current_user
      )
      |> Ash.update(actor: current_user)

    case result do
      {:ok, _updated} ->
        send(
          self(),
          {:tests_list_tab_notify, :success,
           "Now ignoring #{Enum.join(paths, ", ")} in every test in this tenant"}
        )

        # The settings ETS cache feeds the serving path and refreshes on its own
        # schedule; the modal re-reads the record so the panel is correct now.
        {:noreply,
         socket
         |> touch_reviewed_test(current_user, tenant_id)
         |> load_assertion_ignore_globals()
         |> refresh_selected_execution_states(tenant_id)}

      {:error, error} ->
        Logger.error("[TestsListTab] Failed to write tenant ignore fields: #{inspect(error)}")
        send(self(), {:tests_list_tab_notify, :error, "Failed to update tenant ignore rules"})
        {:noreply, socket}
    end
  end

  # `failing?/1` reads `last_execution_result`, which only counts executions
  # NEWER than the test's own `updated_at` — so saving a test is what clears its
  # failing state. The per-assertion ignore gets that for free because it writes
  # to the test; a tenant-level rule writes to the TENANT, so without this the
  # settled assertion kept coming back in the failure queue forever.
  #
  # Only the test under review is touched. The tenant rule applies to every
  # test, but the others have not been reviewed and may be failing for entirely
  # different reasons — they clear on their next run, when the new rule is
  # actually applied to them.
  defp touch_reviewed_test(socket, current_user, tenant_id) do
    case socket.assigns.selected_execution do
      %{test: %Test{} = test} ->
        result =
          test
          |> Ash.Changeset.for_update(:update, %{}, actor: current_user, tenant: tenant_id)
          |> Ash.Changeset.force_change_attribute(:updated_at, DateTime.utc_now())
          |> Ash.update(actor: current_user, tenant: tenant_id)

        case result do
          {:ok, updated} ->
            put_modal_test(socket, updated)

          {:error, error} ->
            Logger.error(
              "[TestsListTab] Tenant ignore rule saved, but clearing the failing state " <>
                "of test #{test.id} failed: #{inspect(error)}"
            )

            socket
        end

      _ ->
        socket
    end
  end

  # A tenant-level rule changes what the assertion compares without touching the
  # test, so the re-check has to run against the test PLUS the new globals.
  defp refresh_selected_execution_states(socket, _tenant_id) do
    socket
    |> assign(:failure_review_changed?, true)
    |> put_assertion_states()
    |> maybe_complete_failure_review()
  end

  # Writes the merged ignore_fields back onto the test.
  #
  # Deliberately does NOT mark the assertion resolved the way accepting a value
  # does. Ignoring one path out of several changes what gets compared without
  # necessarily settling anything, and `resolved_assertions` suppresses the
  # "still fails" badge — so marking it here would leave a live failure looking
  # handled. `put_modal_test/2` re-runs the new config against the value that
  # was actually observed instead, and the badge reports that verdict:
  # "passes now" when the ignore genuinely fixed it, "still fails" when a real
  # difference is left.
  defp apply_ignore_fields(socket, test, assertion_id, paths, current_user, tenant_id) do
    updated_assertions =
      AssertionHelpers.add_ignore_fields_to_assertion(test.assertions, assertion_id, paths)

    if updated_assertions == test.assertions do
      send(self(), {:tests_list_tab_notify, :error, "Assertion not found in test"})
      {:noreply, socket}
    else
      case Test.update(test, %{assertions: updated_assertions},
             tenant: tenant_id,
             actor: current_user
           ) do
        {:ok, updated_test} ->
          send(
            self(),
            {:tests_list_tab_notify, :success,
             "Now ignoring #{Enum.join(paths, ", ")} on this assertion"}
          )

          {:noreply,
           socket
           |> put_modal_test(updated_test)
           |> assign(:failure_review_changed?, true)
           |> maybe_complete_failure_review()}

        {:error, error} ->
          Logger.error("[TestsListTab] Failed to add ignore_fields: #{inspect(error)}")
          send(self(), {:tests_list_tab_notify, :error, "Failed to update assertion"})
          {:noreply, socket}
      end
    end
  end

  defp enrich_assertion_results(execution),
    do: AssertionHelpers.enrich_assertion_results(execution)

  defp enable_normalize_json_on_assertion(assertions, assertion_id),
    do: AssertionHelpers.enable_normalize_json_on_assertion(assertions, assertion_id)

  defp xml_content_type?(content_type) when is_binary(content_type) do
    String.contains?(String.downcase(content_type), "xml")
  end

  defp xml_content_type?(_), do: false

  defp text_content_type?(content_type) when is_binary(content_type) do
    lower = String.downcase(content_type)
    String.contains?(lower, "text/") or String.contains?(lower, "javascript")
  end

  defp text_content_type?(_), do: false

  # Decide which body rule shape to send to IgnoreRuleMatcher based on the test's
  # response content type and the input string. For text bodies, `line:N` becomes
  # a line-number pattern; anything else becomes a regex pattern.
  # The key `IgnoreRuleMatcher.remove_ignore_rule/3` takes for a body rule,
  # the same prefixes `remove_body_ignore_path` builds from the chip's kind.
  defp body_rule_identifier(%{"xml_path" => path}), do: "xml:" <> path
  defp body_rule_identifier(%{"text_line" => n}), do: "text_line:" <> to_string(n)
  defp body_rule_identifier(%{"text_regex" => regex}), do: "text_regex:" <> regex
  defp body_rule_identifier(%{"path" => path}), do: path

  defp build_per_test_body_rule(content_type, input) do
    cond do
      xml_content_type?(content_type) ->
        %{"xml_path" => input, "reason" => "User ignored"}

      text_content_type?(content_type) ->
        case input do
          "line:" <> rest ->
            case Integer.parse(String.trim(rest)) do
              {n, ""} -> %{"text_line" => n, "reason" => "User ignored"}
              _ -> %{"text_regex" => input, "reason" => "User ignored"}
            end

          _ ->
            %{"text_regex" => input, "reason" => "User ignored"}
        end

      true ->
        %{"path" => input, "reason" => "User ignored"}
    end
  end

  defp format_datetime(datetime, timezone) do
    case DateTime.shift_zone(datetime, timezone) do
      {:ok, shifted} -> Calendar.strftime(shifted, "%Y-%m-%d %H:%M:%S")
      {:error, _} -> Calendar.strftime(datetime, "%Y-%m-%d %H:%M:%S")
    end
  end
end
