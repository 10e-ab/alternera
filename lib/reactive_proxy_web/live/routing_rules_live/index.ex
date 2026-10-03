defmodule ReactiveProxyWeb.RoutingRulesLive.Index do
  use ReactiveProxyWeb, :live_view

  import ReactiveProxyWeb.Components.ReactiveDetailsView
  use ReactiveProxyWeb.PaletteAction
  import ReactiveProxyWeb.NotificationHelpers
  require Logger
  require Ash.Query

  @page_size 20

  @unlicensed_activation_message "Compiled rules are not covered by the current licence. " <>
                                   "Only None (Use Interpreted) can be activated."

  # Memory check interval (5 seconds)
  @memory_check_interval 30_000

  # Fields selected for list/table rows. Includes everything the expanded
  # details panel renders (labels, conditions, transformations) so a
  # re-streamed row always has its data.
  @rule_list_fields [
    :id,
    :name,
    :description,
    :host_pattern,
    :priority,
    :enabled,
    :continue,
    :metadata,
    :labels,
    :conditions,
    :request_transformations,
    :response_transformations,
    :inserted_at,
    :updated_at
  ]

  on_mount {ReactiveProxyWeb.LiveUserAuth, :live_user_required}

  alias ReactiveProxy.RoutingRules
  alias ReactiveProxy.RoutingRules.Overrides
  alias ReactiveProxy.StreamTypes
  alias ReactiveProxyWeb.Components.ReactiveExpandableTree
  alias ReactiveProxyWeb.Live.Hooks.VisibilityHook
  alias ReactiveProxyWeb.Live.Shared.CompiledVersions
  alias ReactiveProxyWeb.Live.Shared.ExpansionIds
  alias ReactiveProxyWeb.Live.Shared.FrozenWindow
  alias ReactiveProxyWeb.Live.Shared.TreePaths
  alias ReactiveProxyWeb.ProxyMonitor.Shared.DatetimeHelpers
  alias ReactiveProxyWeb.RoutingRulesLive.ExecutionsTab
  alias ReactiveProxyWeb.RuleWriteAccess
  alias RoutingRules.{CompilationSupervisor, RoutingRule, Runtime, Storage}

  import ReactiveProxyWeb.Components.ReactiveExpandableTree

  @impl true
  def mount(params, session, socket) do
    # Get the current user from socket assigns (set by LiveUserAuth)
    current_user = socket.assigns[:current_user]
    tenant_id = get_tenant_id(session, current_user)

    # Attach visibility hook and start timers if connected
    socket =
      if connected?(socket) do
        # The tenant's topic carries compilation results and every committed
        # rule write, from any surface (ClearCacheAfterChange broadcasts it
        # after the transaction); the writes keep the "Rules changed" badge
        # honest, see handle_info below. A tenant switch resubscribes.
        if tenant_id do
          Phoenix.PubSub.subscribe(ReactiveProxy.PubSub, "routing_rules:#{tenant_id}")

          # Live rule-execution updates for the Executions tab (batched via
          # StreamBuffer). handle_params activates/deactivates the stream
          # based on the visible tab.
          ReactiveProxy.StreamBuffer.subscribe([rule_executions_stream(tenant_id)], self())
        end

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

    # Build current_uri from params to preserve query params from other pages
    current_uri = build_rules_uri(params)

    # Initialize filters
    initial_filters = %{
      "enabled" => "all",
      "continue" => "all",
      "name" => "",
      "pattern" => ""
    }

    socket =
      socket
      |> assign(:memory_usage, format_memory(get_memory()))
      |> assign(:tenant_id, tenant_id)
      |> assign_rule_write_access()
      |> assign(:timezone, (current_user && current_user.timezone) || "UTC")
      # Tab navigation state - nil until handle_params resolves the rules_tab
      # param, so the first handle_params always syncs the active streams
      |> assign(:active_tab, nil)
      |> assign(:page_title, "Routing Rules")
      |> assign(:current_scope, current_user)
      |> assign(:current_uri, current_uri)
      |> assign(:selected_rule, nil)
      |> assign(:show_editor, false)
      |> assign(:show_test, false)
      |> assign(:compilation_status, nil)
      |> assign(:available_versions, [])
      |> assign(:version_names, %{})
      |> assign(:active_version, nil)
      |> assign(:selected_version, nil)
      |> assign(:compiled_rules_licensed, compiled_rules_licensed?())
      |> assign(:compiling, false)
      |> assign(:show_compile_modal, false)
      |> assign(:compile_options, %{
        version_name: "",
        record_execution: true,
        record_exchanges: true,
        debug_mode: false
      })
      |> assign(:compilation_task, nil)
      |> assign(:enabled_rules_count, 0)
      # Filter and pagination assigns
      |> assign(:filters, initial_filters)
      |> assign(:active_filter_count, 0)
      |> assign(:filters_collapsed, false)
      |> assign(:current_page, 1)
      |> assign(:per_page, @page_size)
      |> assign(:total_pages, 0)
      |> assign(:total_count, 0)
      |> assign(:displayed_count, 0)
      |> assign(:rules_changed_since_compilation, false)
      |> stream(:rules, [])
      # Sorting
      |> assign(:sort_field, :priority)
      |> assign(:sort_direction, :asc)
      # Tree view / labels state
      |> assign(:view_mode, :labels)
      |> assign(:group_by_keys, [])
      |> assign(:group_by_keys_initialized, false)
      |> assign(:available_label_keys, [])
      |> assign(:labels_tree, [])
      |> assign(:labels_view_rules, [])
      |> assign(:labels_expanded, MapSet.new())
      |> assign(:label_filters, %{})
      # Table row expansion + tree node bulk-action state
      |> assign(:expanded_ids, MapSet.new())
      |> assign(:node_bulk_running, MapSet.new())
      |> then(fn s ->
        if tenant_id do
          s
          |> load_compilation_status()
          |> maybe_load_view()
        else
          s
        end
      end)

    {:ok, socket}
  end

  @impl true
  def handle_params(params, _url, socket) do
    # Check for tenant change from URL param (per-tab tenant support)
    socket = maybe_handle_tenant_change(socket, params)

    # Update current_uri to preserve query params
    current_uri = build_rules_uri(params)

    # Parse sort params from URL
    sort_field = parse_sort_field(params["sort_by"])
    sort_direction = parse_sort_direction(params["sort_dir"])

    # Parse filters_collapsed from URL params
    filters_collapsed = params["rules_filters_collapsed"] == "true"

    # Parse tree view params from URL (only override assigns when params are present)
    view_mode = if params["rules_view"] == "table", do: :table, else: :labels

    socket =
      socket
      |> assign(:current_uri, current_uri)
      |> assign(:sort_field, sort_field)
      |> assign(:sort_direction, sort_direction)
      |> assign(:filters_collapsed, filters_collapsed)
      |> assign(:view_mode, view_mode)
      |> assign_list_params(params)
      |> maybe_assign_from_param(
        :group_by_keys,
        params["rules_group_by"],
        &parse_comma_list/1,
        init_flag: :group_by_keys_initialized
      )
      |> maybe_assign_from_param(:labels_expanded, params["rules_expanded"], &parse_comma_set/1)
      |> maybe_assign_from_param(
        :expanded_ids,
        params["rules_row_expanded"],
        &parse_comma_set/1
      )
      |> upgrade_expanded_ids()

    # Tab navigation: "rules" (default) | "executions"
    new_tab = if params["rules_tab"] == "executions", do: "executions", else: "rules"
    tab_changed = new_tab != socket.assigns.active_tab

    socket =
      socket
      |> assign(:active_tab, new_tab)
      |> assign(:exec_filters, exec_filters_from_params(params))
      |> assign(:exec_time_range, DatetimeHelpers.parse_time_range(params["time_range"], 60))
      |> assign(:exec_date_from, params["rules_date_from"] || "")
      |> assign(:exec_date_to, params["rules_date_to"] || "")
      |> assign(:exec_expanded_rows, params["rules_exec_expanded"] || "")
      |> assign(:exec_page, parse_page(params["rules_exec_page"]))

    socket =
      if tab_changed do
        sync_rule_execution_streams(socket, new_tab)
      else
        socket
      end

    # Shared `paused_at` URL param (same key the monitor uses) is the source of
    # truth for the Executions tab pause state and its frozen query window.
    socket = sync_executions_pause(socket, FrozenWindow.parse(params))

    socket =
      socket
      |> apply_action(socket.assigns.live_action, params)

    {:noreply, socket}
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
        ReactiveProxy.StreamBuffer.update_pause_state(
          self(),
          rule_executions_stream(socket.assigns.tenant_id),
          new_paused
        )
      end

      if previous_paused != nil and socket.assigns.active_tab == "executions" do
        send_update(ExecutionsTab,
          id: "rule-executions-tab",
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
      ReactiveProxy.StreamBuffer.unsubscribe(self())
    end

    :ok
  end

  # The rules list's panel filters, label filters and page live in the URL, so
  # a reload, a shared link or the editor's return path keeps them. They are
  # read on every pass and fall back to the defaults when absent: every event
  # that changes them patches the URL and lets this reload the list, which is
  # also what `apply_action(:index)` does. The `rules_list_` prefix keeps them
  # apart from the Executions tab's `rules_*` filters on the same page.
  @list_filter_params %{
    "name" => "rules_list_name",
    "pattern" => "rules_list_pattern",
    "enabled" => "rules_list_enabled",
    "continue" => "rules_list_continue"
  }
  @list_labels_param "rules_list_labels"
  @list_page_param "rules_list_page"

  defp default_list_filters do
    %{"enabled" => "all", "continue" => "all", "name" => "", "pattern" => ""}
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
  # string inside `rules_list_labels` rather than as nested params, which
  # `build_rules_uri/1` and every other URL builder on this page drop.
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

    push_patch(socket, to: rules_path_with_params(params), replace: true)
  end

  defp current_query_params(socket) do
    case URI.parse(socket.assigns[:current_uri] || "/routing-rules") do
      %URI{query: nil} -> %{}
      %URI{query: query} -> URI.decode_query(query)
    end
  end

  # Initial Executions-tab filters from URL params ("rules_" prefix, matching
  # the params the ExecutionsTab component emits via url_params_changed)
  defp exec_filters_from_params(params) do
    %{
      "rule_name" => Map.get(params, "rules_rule_name", ""),
      "host" => Map.get(params, "rules_host", ""),
      "exchange_id" => Map.get(params, "rules_exchange_id", ""),
      "status" => Map.get(params, "rules_status", "all"),
      "path" => Map.get(params, "rules_path", "")
    }
  end

  defp rule_executions_stream(tenant_id) do
    StreamTypes.rule_executions(StreamTypes.normalize_tenant_id(tenant_id))
  end

  # Only consume the rule_executions stream while the Executions tab is visible
  defp sync_rule_execution_streams(socket, tab) do
    if connected?(socket) and socket.assigns.tenant_id do
      streams =
        if tab == "executions",
          do: [rule_executions_stream(socket.assigns.tenant_id)],
          else: []

      ReactiveProxy.StreamBuffer.update_active_streams(self(), streams)
    end

    socket
  end

  # Sentinel used in `?rules_group_by=` to mean "user explicitly chose no grouping".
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

  defp apply_action(socket, :edit, %{"id" => id} = params) do
    rule = RoutingRules.get_rule!(id, actor: socket.assigns.current_user)

    socket
    |> assign(:page_title, if(socket.assigns.can_write_rules, do: "Edit Rule", else: "View Rule"))
    |> assign(:selected_rule, rule)
    |> assign(:show_editor, true)
    |> assign(:return_to, Map.get(params, "return_to"))
  rescue
    Ash.Error.Query.NotFound ->
      socket
      |> put_flash(:error, "Rule not found")
      |> push_navigate(to: ~p"/routing-rules")

    error ->
      Logger.error("Failed to load rule #{id} for editing: #{inspect(error)}")

      socket
      |> put_flash(:error, "Could not load that rule")
      |> push_navigate(to: ~p"/routing-rules")
  end

  # A member who may not write rules has nothing to do on the New Rule form;
  # the list is where they can read. The access is the one computed at mount
  # or on the tenant change `handle_params` just applied.
  defp apply_action(%{assigns: %{rule_write_access: access}} = socket, :new, _params)
       when access != :granted do
    %{current_user: user, tenant_id: tenant_id} = socket.assigns
    RuleWriteAccess.log_refusal("RoutingRulesLive /routing-rules/new", user, tenant_id, access)

    socket
    |> put_flash(:error, RuleWriteAccess.refusal_message(access, "create rules"))
    |> push_navigate(to: ~p"/routing-rules")
  end

  defp apply_action(socket, :new, _params) do
    socket
    |> assign(:page_title, "New Rule")
    |> assign(:selected_rule, %RoutingRule{
      tenant_id: socket.assigns.tenant_id,
      priority: 100,
      enabled: true,
      conditions: %{},
      request_transformations: %{},
      response_transformations: %{}
    })
    |> assign(:show_editor, true)
    |> assign(:return_to, nil)
  end

  defp apply_action(socket, :index, _params) do
    socket
    |> assign(:page_title, "Routing Rules")
    |> assign(:selected_rule, nil)
    |> assign(:show_editor, false)
    |> assign(:return_to, nil)
    |> then(fn s ->
      # The Executions tab owns its own data - skip reloading the (hidden)
      # rules view; switching back re-enters here with active_tab == "rules"
      if s.assigns.active_tab == "executions", do: s, else: maybe_load_view(s)
    end)
  end

  @palette_events ~w[show_compile_modal clear_filters]

  @impl true
  def handle_event("delete", %{"id" => id}, socket) do
    with_rule_write(socket, "delete", "delete rules", fn -> delete_rule(socket, id) end)
  end

  @impl true
  def handle_event("toggle_enabled", %{"rule_id" => id}, socket) do
    with_rule_write(socket, "toggle_enabled", "enable or disable rules", fn ->
      toggle_rule_enabled(socket, id)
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
  def handle_event("test_rule", %{"id" => id}, socket) do
    rule = RoutingRules.get_rule!(id, actor: socket.assigns.current_user)

    socket =
      socket
      |> assign(:selected_rule, rule)
      |> assign(:show_test, true)

    {:noreply, socket}
  rescue
    Ash.Error.Query.NotFound ->
      socket = notify_error(socket, "Rule not found")
      {:noreply, socket}

    error ->
      Logger.error("Failed to test rule #{id}: #{inspect(error)}")
      socket = notify_error(socket, "Could not test the rule")
      {:noreply, socket}
  end

  @impl true
  def handle_event("close_editor", _params, socket) do
    return_path = get_return_path(socket)

    socket =
      socket
      |> assign(:show_editor, false)
      |> assign(:selected_rule, nil)
      |> push_navigate(to: return_path)

    {:noreply, socket}
  end

  @impl true
  def handle_event("close_test", _params, socket) do
    socket =
      socket
      |> assign(:show_test, false)
      |> assign(:selected_rule, nil)

    {:noreply, socket}
  end

  @impl true
  def handle_event("reorder", %{"from" => from, "to" => to}, socket) do
    with_rule_write(socket, "reorder", "reorder rules", fn ->
      reorder_rules_event(socket, from, to)
    end)
  end

  def handle_event("show_compile_modal", _params, socket) do
    %{current_user: current_user, tenant_id: tenant_id} = socket.assigns

    if has_compile_permission?(current_user, tenant_id) do
      {:noreply, assign(socket, :show_compile_modal, true)}
    else
      log_compile_refusal("show_compile_modal", current_user, tenant_id)

      {:noreply,
       notify_error(socket, compile_refusal_message(current_user, tenant_id, "compile rules"))}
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
    Logger.info(
      "[RoutingRules] Performing search with filters: #{inspect(socket.assigns.filters)}"
    )

    socket =
      socket
      |> assign(:current_page, 1)
      |> maybe_load_view()

    {:noreply, socket}
  end

  # A filter change sends the list back to page 1, so the page goes too.
  def handle_event("update_filters", %{"filters" => filters}, socket) do
    Logger.info("[RoutingRules] Updating filters: #{inspect(filters)}")

    changes = filters |> list_filter_changes() |> Map.put(@list_page_param, nil)
    {:noreply, patch_list_params(socket, changes)}
  end

  # Clears the panel's four fields. Label filters have their own "Clear all".
  def handle_event("clear_filters", _params, socket) do
    changes =
      default_list_filters() |> list_filter_changes() |> Map.put(@list_page_param, nil)

    {:noreply, patch_list_params(socket, changes)}
  end

  def handle_event("toggle_filters", _params, socket) do
    new_collapsed = !socket.assigns.filters_collapsed

    # Build URL with new collapsed state
    current_uri = socket.assigns.current_uri
    base_path = "/routing-rules"

    # Parse existing query params
    query_params =
      case URI.parse(current_uri) do
        %URI{query: nil} -> %{}
        %URI{query: query} -> URI.decode_query(query)
      end

    # Update or remove the collapsed param
    query_params =
      if new_collapsed do
        Map.put(query_params, "rules_filters_collapsed", "true")
      else
        Map.delete(query_params, "rules_filters_collapsed")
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
  # thing that drops `rules_expanded` from the URL in one step.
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
        MapSet.put(labels_expanded, path)
      end

    socket = assign(socket, :labels_expanded, labels_expanded)
    {:noreply, push_view_state_to_url(socket)}
  end

  # Table view: server-side row expansion (reactive_expandable_table)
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
      case fetch_rule_for_row(id, socket.assigns.tenant_id, socket.assigns.current_user) do
        {:ok, rule} ->
          stream_insert(socket, :rules, rule)

        {:error, error} ->
          Logger.error(
            "[RoutingRulesLive] Failed to reload rule #{id} for row expansion: #{inspect(error)}"
          )

          notify_error(socket, "Failed to load rule details")
      end

    # Mirror the expansion in the URL so it survives modals, navigation, reloads
    {:noreply, push_view_state_to_url(socket)}
  end

  # Tree view: expand/collapse an individual rule row (shares labels_expanded
  # with group paths — rule paths like "0.r1" are distinct strings)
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

  def handle_event("node_enable_rules", %{"path" => path}, socket) do
    start_node_bulk_update(socket, path, :enable)
  end

  def handle_event("node_disable_rules", %{"path" => path}, socket) do
    start_node_bulk_update(socket, path, :disable)
  end

  def handle_event("node_delete_rules", %{"path" => path}, socket) do
    start_node_bulk_update(socket, path, :delete)
  end

  def handle_event("filter_by_label", %{"key" => key, "value" => value}, socket) do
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
        Logger.warning("[RoutingRulesLive] Ignoring goto_page with page #{inspect(page_str)}")
        {:noreply, socket}
    end
  end

  def handle_event("compile_rules", _params, socket) do
    tenant_id = socket.assigns.tenant_id
    current_user = socket.assigns.current_user
    options = socket.assigns.compile_options

    # Compiling needs the tenant-admin role AND the compiled_rules licence.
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
            Logger.info("Compiling rules with debug mode enabled for tenant #{tenant_id}")
            Logger.info("Options: #{inspect(options)}")
          end

          result
        end)

      # Store the task reference so we can handle its completion
      # Button shows progress indicator, no notification needed
      socket = assign(socket, :compilation_task, task)
      {:noreply, socket}
    else
      log_compile_refusal("compile_rules", current_user, tenant_id)

      {:noreply,
       notify_error(socket, compile_refusal_message(current_user, tenant_id, "compile rules"))}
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
          filename = "routing_rules_#{clean_tenant_id}_v#{version}.ex"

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

    {:noreply, assign(socket, :selected_version, selected_version)}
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

      not compiled_rules_licensed?() ->
        Logger.warning(
          "delete_version refused for tenant #{tenant_id}: compiled rules are not " <>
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
    # default and must stay open after the compiled_rules licence lapses.
    cond do
      not compile_role?(current_user, tenant_id) ->
        Logger.warning(
          "set_active_version refused for tenant #{tenant_id}: user is not a tenant admin"
        )

        {:noreply,
         put_flash(socket, :error, "You don't have permission to change the active version")}

      not is_nil(active_version) and not compiled_rules_licensed?() ->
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

  def handle_event("select_rules_tab", %{"tab" => tab}, socket) do
    current_uri = socket.assigns[:current_uri] || "/routing-rules"

    existing_params =
      case URI.parse(current_uri) do
        %URI{query: nil} -> %{}
        %URI{query: q} -> URI.decode_query(q)
      end

    updated_params =
      put_or_remove(existing_params, "rules_tab", if(tab == "executions", do: "executions"))

    {:noreply, push_patch(socket, to: rules_path_with_params(updated_params))}
  end

  # Row expand/collapse pushed by the RowExpander hook (Executions tab table)
  def handle_event("client_expanded_row", %{"id" => row_id}, socket) do
    if socket.assigns.active_tab == "executions" do
      send_update(ExecutionsTab, id: "rule-executions-tab", expand_row: row_id)
    end

    {:noreply, socket}
  end

  def handle_event("client_collapsed_row", %{"id" => row_id}, socket) do
    if socket.assigns.active_tab == "executions" do
      send_update(ExecutionsTab, id: "rule-executions-tab", collapse_row: row_id)
    end

    {:noreply, socket}
  end

  defp delete_rule(socket, id) do
    # Need to pass actor for authorization
    actor = socket.assigns.current_user

    try do
      # Get the rule - this will raise if not found
      rule = RoutingRules.get_rule!(id, actor: actor)

      # Delete the rule
      case RoutingRules.delete_rule(rule, actor: actor) do
        :ok ->
          # Clear the cache for this tenant
          RoutingRules.clear_cache(socket.assigns.tenant_id)

          socket =
            socket
            |> notify_success("Rule deleted successfully")
            |> maybe_load_view()
            |> mark_rules_changed()

          {:noreply, socket}

        {:error, error} ->
          Logger.error("Failed to delete rule #{id}: #{inspect(error)}")
          socket = notify_error(socket, "Failed to delete the rule")
          {:noreply, socket}
      end
    rescue
      Ash.Error.Query.NotFound ->
        socket = notify_error(socket, "Rule not found")
        {:noreply, socket}

      error ->
        Logger.error("Failed to delete rule #{id}: #{inspect(error)}")
        socket = notify_error(socket, "Failed to delete the rule")
        {:noreply, socket}
    end
  end

  defp toggle_rule_enabled(socket, id) do
    actor = socket.assigns.current_user

    # Direct database update using Ash API
    try do
      # Get a fresh copy from the database - don't use cached state
      fresh_rule = RoutingRules.get_rule!(id, actor: actor)

      # Toggle based on the fresh database state
      new_enabled = !fresh_rule.enabled

      result =
        fresh_rule
        |> Ash.Changeset.for_update(
          :update,
          %{enabled: new_enabled},
          actor: actor
        )
        |> Ash.update()

      case result do
        {:ok, updated_rule} ->
          # Cache clearing happens automatically via ClearCacheAfterChange module
          enabled_count = fetch_enabled_count(socket.assigns.tenant_id, actor)

          socket =
            if socket.assigns.view_mode == :labels do
              socket
              |> assign(:enabled_rules_count, enabled_count)
              |> mark_rules_changed()
              |> maybe_load_view()
            else
              socket
              |> stream_insert(:rules, updated_rule)
              |> assign(:enabled_rules_count, enabled_count)
              |> mark_rules_changed()
            end

          {:noreply, socket}

        {:error, error} ->
          Logger.error("Failed to update rule: #{inspect(error)}")
          socket = notify_error(socket, "Failed to update the rule")
          {:noreply, socket}
      end
    rescue
      Ash.Error.Query.NotFound ->
        Logger.error("Rule not found with ID: #{id}")
        socket = notify_error(socket, "Rule not found")
        {:noreply, socket}

      e ->
        Logger.error("Exception in toggle_enabled: #{inspect(e)}")
        socket = notify_error(socket, "An error occurred while toggling the rule")
        {:noreply, socket}
    end
  end

  defp reorder_rules_event(socket, from, to) do
    rules = socket.assigns.rules
    actor = socket.assigns.current_user

    # Reorder rules and update priorities
    reordered = reorder_rules(rules, from, to)

    # Update priorities in database
    Task.async(fn ->
      Enum.with_index(reordered, fn rule, index ->
        RoutingRules.update_rule(rule, %{priority: (index + 1) * 10}, actor: actor)
      end)
    end)

    socket =
      socket
      |> assign(:rules, reordered)
      |> put_flash(:info, "Rule order updated")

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
    case RoutingRules.get_compilation_status_by_tenant(tenant_id,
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

    case RoutingRules.update_compilation_status(status, %{active_version: active_version},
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
              "✅ Rules compiled successfully! Version #{socket.assigns.active_version} is now ready to be used."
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
  def handle_info({:rule_saved, action}, socket) do
    message =
      case action do
        :created -> "Rule created successfully"
        :updated -> "Rule updated successfully"
        _ -> "Rule saved successfully"
      end

    return_path = get_return_path(socket)

    socket =
      socket
      |> notify_success(message)
      |> assign(:show_editor, false)
      |> assign(:selected_rule, nil)
      |> maybe_load_view()
      |> mark_rules_changed()
      |> push_navigate(to: return_path)

    {:noreply, socket}
  end

  @impl true
  def handle_info({:rule_tested, result}, socket) do
    socket =
      socket
      |> put_flash(:info, "Test completed: #{result}")

    {:noreply, socket}
  end

  def handle_info({:compilation_completed, payload}, socket) do
    # Handle the compilation completed broadcast
    socket =
      case payload.status do
        :success ->
          socket
          |> assign(:compiling, false)
          # Reload status and versions
          |> load_compilation_status()
          # Reload rules to update hash
          |> maybe_load_view()
          |> push_event("notification", %{
            type: "success",
            message:
              "✅ Rules compiled successfully! Version #{payload.version} is now ready to be used."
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

  # Node-level bulk enable/disable/delete finished. Replicates the single-rule
  # handlers' post-change bookkeeping ONCE: cache clear (delete), enabled count +
  # rules_changed_since_compilation refresh, full view reload, one summary flash.
  def handle_info(
        {:rules_node_bulk_complete, path, action, %{total: total, errors: errors}},
        socket
      ) do
    socket =
      assign(
        socket,
        :node_bulk_running,
        MapSet.delete(socket.assigns.node_bulk_running, node_bulk_key(path, action))
      )

    # Single-rule delete clears the cache explicitly (ClearCacheAfterChange also
    # ran per record, but mirror the handler); update path relies on the change hook.
    if action == :delete do
      RoutingRules.clear_cache(socket.assigns.tenant_id)
    end

    # maybe_load_view refreshes enabled_rules_count; the rules did change,
    # deletions included, which updated_at could never show.
    socket =
      socket
      |> maybe_load_view()
      |> mark_rules_changed()

    socket =
      if errors > 0 do
        verb =
          case action do
            :enable -> "enable"
            :disable -> "disable"
            :delete -> "delete"
          end

        notify_error(socket, "#{errors} of #{total} rules failed to #{verb}")
      else
        past =
          case action do
            :enable -> "Enabled"
            :disable -> "Disabled"
            :delete -> "Deleted"
          end

        notify_success(socket, "#{past} #{total} rules")
      end

    {:noreply, socket}
  end

  # Batched rule executions from StreamBuffer - forward to the Executions tab
  def handle_info({:stream_batch, stream_type, batch}, socket) do
    if StreamTypes.extract_base_type(stream_type) == :rule_executions and
         socket.assigns.active_tab == "executions" do
      send_update(ExecutionsTab, id: "rule-executions-tab", rule_batch: batch)
    end

    {:noreply, socket}
  end

  # URL sync from the Executions tab component (filters, time range, expanded
  # rows). The component republishes its expanded rows after every load, so
  # patch only when a param actually changed - otherwise identical patches
  # would spam the browser.
  def handle_info({:rule_executions_tab, {:url_params_changed, params}}, socket) do
    current_uri = socket.assigns[:current_uri] || "/routing-rules"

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
      {:noreply, push_patch(socket, to: rules_path_with_params(updated_params), replace: true)}
    end
  end

  # Pause/resume from the Executions tab - sync the shared `paused` URL param;
  # handle_params then applies the StreamBuffer pause state.
  def handle_info({:rule_executions_pause_changed, paused}, socket) do
    current_uri = socket.assigns[:current_uri] || "/routing-rules"

    existing_params =
      case URI.parse(current_uri) do
        %URI{query: nil} -> %{}
        %URI{query: q} -> URI.decode_query(q)
      end

    updated_params =
      FrozenWindow.put_param(existing_params, if(paused, do: FrozenWindow.anchor_now()))

    {:noreply, push_patch(socket, to: rules_path_with_params(updated_params), replace: true)}
  end

  # A rule written anywhere — another tab, MCP, the JSON:API, an import — after
  # the commit. The topic is the tenant's own; the id is still compared, since a
  # tenant switch unsubscribes the old topic and a message sent before that can
  # already be in the mailbox.
  def handle_info({event, tenant_id}, socket)
      when event in [:rule_changed, :rules_deleted] do
    if tenant_id == socket.assigns[:tenant_id] do
      {:noreply, mark_rules_changed(socket)}
    else
      {:noreply, socket}
    end
  end

  def handle_info({:version_restored, _resource_id}, socket) do
    {:noreply, put_flash(socket, :info, "Version restored successfully")}
  end

  def handle_info({:version_restore_failed, _resource_id}, socket) do
    {:noreply, put_flash(socket, :error, "Failed to restore version")}
  end

  # The editor refused an event (logged there) and hands over the message.
  def handle_info({:rule_write_refused, message}, socket) do
    {:noreply, notify_error(socket, message)}
  end

  # The version history panel refused a restore (logged there): the editor
  # was opened read-only. The message follows why it is read-only.
  def handle_info({:version_restore_refused, _resource_id}, socket) do
    message =
      case socket.assigns.rule_write_access do
        :unknown -> RuleWriteAccess.refusal_message(:unknown, "restore rule versions")
        _ -> RuleWriteAccess.refusal_message(:denied, "restore rule versions")
      end

    {:noreply, notify_error(socket, message)}
  end

  # Catch-all for unexpected messages - helps diagnose wake-up issues
  def handle_info(unexpected_msg, socket) do
    Logger.error(
      "[RoutingRulesLive] Received unexpected message: #{inspect(unexpected_msg, limit: 200)}"
    )

    {:noreply, socket}
  end

  defp maybe_load_view(socket) do
    case socket.assigns[:view_mode] do
      :labels ->
        socket
        |> load_available_label_keys()
        |> maybe_set_default_group_keys()
        |> load_labels_view_rules()
        |> build_labels_tree()

      _ ->
        load_rules(socket)
    end
  end

  # Synthetic label keys auto-derived from rule attributes so the tree view is
  # immediately useful even when no explicit labels have been added.
  @synthetic_label_keys ["host", "name"]

  defp load_available_label_keys(socket) do
    tenant_id = socket.assigns.tenant_id
    current_user = socket.assigns.current_user

    if is_nil(tenant_id) do
      assign(socket, :available_label_keys, [])
    else
      try do
        rules =
          RoutingRule
          |> Ash.Query.filter(tenant_id == ^tenant_id)
          |> Ash.Query.select([:labels, :host_pattern, :name])
          |> Ash.read!(actor: current_user)

        explicit_keys =
          rules
          |> Enum.flat_map(fn rule -> Map.keys(rule.labels || %{}) end)
          |> Enum.uniq()

        synthetic_keys =
          @synthetic_label_keys
          |> Enum.filter(fn key ->
            Enum.any?(rules, fn rule -> effective_has_key?(rule, key) end)
          end)

        label_keys =
          (synthetic_keys ++ Enum.reject(explicit_keys, &(&1 in @synthetic_label_keys)))
          |> Enum.uniq()

        assign(socket, :available_label_keys, label_keys)
      rescue
        e ->
          Logger.error("[RoutingRulesLive] Failed to load label keys: #{inspect(e)}")
          assign(socket, :available_label_keys, [])
      end
    end
  end

  defp effective_has_key?(rule, "host"),
    do: is_binary(rule.host_pattern) and rule.host_pattern != ""

  defp effective_has_key?(rule, "name"),
    do: is_binary(rule.name) and rule.name != ""

  defp effective_has_key?(rule, key),
    do: Map.has_key?(rule.labels || %{}, key)

  defp effective_label_value(rule, "host"), do: rule.host_pattern
  defp effective_label_value(rule, "name"), do: rule.name
  defp effective_label_value(rule, key), do: (rule.labels || %{})[key]

  defp maybe_set_default_group_keys(socket) do
    cond do
      socket.assigns.group_by_keys_initialized ->
        socket

      socket.assigns.available_label_keys == [] ->
        socket

      true ->
        available = socket.assigns.available_label_keys
        default_keys = if "host" in available, do: ["host"], else: [hd(available)]

        socket
        |> assign(:group_by_keys, default_keys)
        |> assign(:group_by_keys_initialized, true)
    end
  end

  defp load_labels_view_rules(socket) do
    tenant_id = socket.assigns.tenant_id
    current_user = socket.assigns.current_user
    filters = socket.assigns.filters
    label_filters = socket.assigns.label_filters
    sort_field = socket.assigns.sort_field
    sort_direction = socket.assigns.sort_direction

    if is_nil(tenant_id) do
      assign(socket, :labels_view_rules, [])
    else
      query =
        RoutingRule
        |> Ash.Query.filter(tenant_id == ^tenant_id)
        |> apply_query_filters(filters)
        |> maybe_filter_by_labels(label_filters)
        |> Ash.Query.sort([{sort_field, sort_direction}])
        |> Ash.Query.select(@rule_list_fields)

      rules =
        case Ash.read(query, actor: current_user) do
          {:ok, results} ->
            results

          {:error, error} ->
            Logger.error(
              "[RoutingRulesLive] Failed to load rules for labels view: #{inspect(error)}"
            )

            []
        end

      enabled_count = fetch_enabled_count(tenant_id, current_user)

      socket
      |> assign(:labels_view_rules, rules)
      |> assign(:total_count, length(rules))
      |> assign(:displayed_count, length(rules))
      |> assign(:enabled_rules_count, enabled_count)
    end
  end

  defp maybe_filter_by_labels(query, filters) when map_size(filters) == 0, do: query

  defp maybe_filter_by_labels(query, label_filters) do
    Enum.reduce(label_filters, query, fn {key, value}, q ->
      case key do
        "host" -> Ash.Query.filter(q, host_pattern == ^value)
        "name" -> Ash.Query.filter(q, name == ^value)
        _ -> Ash.Query.filter(q, fragment("?->>? = ?", labels, ^key, ^value))
      end
    end)
  end

  defp build_labels_tree(socket) do
    rules = socket.assigns[:labels_view_rules] || []
    group_by_keys = socket.assigns.group_by_keys

    tree =
      if group_by_keys == [] do
        rules
        |> Enum.with_index()
        |> Enum.map(fn {rule, idx} -> {:rule, rule, "r#{idx}"} end)
      else
        build_tree_level(rules, group_by_keys, [])
      end

    assign(socket, :labels_tree, tree)
  end

  defp build_tree_level(rules, [], path) do
    rules
    |> Enum.with_index()
    |> Enum.map(fn {rule, idx} ->
      node_path = path ++ ["r#{idx}"]
      {:rule, rule, Enum.join(node_path, ".")}
    end)
  end

  defp build_tree_level(rules, [key | remaining_keys], path) do
    {with_key, without_key} =
      Enum.split_with(rules, fn rule -> effective_has_key?(rule, key) end)

    grouped =
      with_key
      |> Enum.group_by(fn rule -> effective_label_value(rule, key) end)
      |> Enum.sort_by(fn {value, _rules} -> value end)
      |> Enum.with_index()
      |> Enum.map(fn {{value, group_rules}, idx} ->
        node_path = path ++ [to_string(idx)]
        path_string = Enum.join(node_path, ".")
        children = build_tree_level(group_rules, remaining_keys, node_path)

        {:group,
         %{
           key: key,
           value: value,
           path: path_string,
           count: length(group_rules),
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
    current_uri = socket.assigns[:current_uri] || "/routing-rules"

    existing_params =
      case URI.parse(current_uri) do
        %URI{query: nil} -> %{}
        %URI{query: q} -> URI.decode_query(q)
      end

    updated_params =
      existing_params
      |> put_or_remove("rules_view", view_mode_to_param(socket.assigns.view_mode))
      |> put_group_by_keys(socket.assigns)
      |> put_or_remove(
        "rules_expanded",
        socket.assigns.labels_expanded |> Enum.sort() |> Enum.join(",")
      )
      |> put_or_remove(
        "rules_row_expanded",
        ExpansionIds.to_param(socket.assigns.expanded_ids)
      )

    url =
      if map_size(updated_params) == 0 do
        "/routing-rules"
      else
        "/routing-rules?" <> URI.encode_query(updated_params)
      end

    push_patch(socket, to: url, replace: true)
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

  defp rules_path_with_params(params) when map_size(params) == 0, do: "/routing-rules"
  defp rules_path_with_params(params), do: "/routing-rules?" <> URI.encode_query(params)

  # Persist `rules_group_by` in the URL using a `none` sentinel when the user has
  # explicitly chosen no grouping, so the choice survives URL round-trips
  # (bare nav link → default re-applied) without needing client-side storage.
  defp put_group_by_keys(params, assigns) do
    cond do
      not assigns.group_by_keys_initialized ->
        Map.delete(params, "rules_group_by")

      assigns.group_by_keys == [] ->
        Map.put(params, "rules_group_by", @no_group_sentinel)

      true ->
        Map.put(params, "rules_group_by", Enum.join(assigns.group_by_keys, ","))
    end
  end

  # Labels tree view component
  # -- Node-level bulk actions (tree view) --

  # `:unchanged` sends the caller back to the node's plain click — see
  # `TestsListTab` for the case that needs it (a closed leaf row with no open
  # siblings, where the recursive rule has nothing to do).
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

  # Collects the rule structs under the group node identified by target_path.
  # Paths are positional dot-joined strings, so this snapshots at click time.
  defp collect_subtree_rules(nodes, target_path) do
    Enum.flat_map(nodes, fn
      {:group, group} ->
        cond do
          group.path == target_path ->
            collect_all_rules(group.children)

          String.starts_with?(target_path, group.path <> ".") ->
            collect_subtree_rules(group.children, target_path)

          true ->
            []
        end

      {:rule, _rule, _path} ->
        []
    end)
  end

  defp collect_all_rules(nodes) do
    Enum.flat_map(nodes, fn
      {:group, group} -> collect_all_rules(group.children)
      {:rule, rule, _path} -> [rule]
    end)
  end

  defp start_node_bulk_update(socket, path, action) when action in [:enable, :disable, :delete] do
    permission =
      case action do
        :enable -> "enable rules"
        :disable -> "disable rules"
        :delete -> "delete rules"
      end

    with_rule_write(socket, "node_#{action}_rules", permission, fn ->
      do_start_node_bulk_update(socket, path, action)
    end)
  end

  defp do_start_node_bulk_update(socket, path, action) do
    if node_busy?(socket.assigns.node_bulk_running, path) do
      {:noreply, socket}
    else
      rules = collect_subtree_rules(socket.assigns.labels_tree, path)

      cond do
        rules == [] ->
          {:noreply, notify_info(socket, "No rules in this group")}

        action == :enable and Enum.all?(rules, & &1.enabled) ->
          {:noreply, notify_info(socket, "All rules already enabled")}

        action == :disable and not Enum.any?(rules, & &1.enabled) ->
          {:noreply, notify_info(socket, "All rules already disabled")}

        true ->
          opts = %{
            tenant_id: socket.assigns.tenant_id,
            current_user: socket.assigns.current_user,
            liveview_pid: self()
          }

          Task.start(fn -> run_node_bulk_action(rules, path, action, opts) end)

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
  defp run_node_bulk_action(rules, path, action, opts) do
    total = length(rules)

    {done_total, error_count} =
      try do
        result =
          case action do
            :delete ->
              Ash.bulk_destroy(rules, :destroy, %{},
                actor: opts.current_user,
                tenant: opts.tenant_id,
                strategy: :stream,
                return_errors?: true
              )

            _ ->
              Ash.bulk_update(rules, :update, %{enabled: action == :enable},
                actor: opts.current_user,
                tenant: opts.tenant_id,
                strategy: :stream,
                return_records?: false,
                return_errors?: true
              )
          end

        error_count = result.error_count

        if error_count > 0 do
          Logger.error(
            "[RoutingRulesLive] Node bulk #{action} failed for #{error_count} of #{total} rules (path=#{path}): #{inspect(Enum.take(result.errors || [], 3))}"
          )
        end

        {total, error_count}
      rescue
        e ->
          Logger.error(
            "[RoutingRulesLive] Node bulk #{action} crashed (path=#{path}): #{Exception.message(e)}"
          )

          {total, total}
      end

    send(
      opts.liveview_pid,
      {:rules_node_bulk_complete, path, action, %{total: done_total, errors: error_count}}
    )
  end

  attr :nodes, :list, required: true
  attr :expanded, :any, required: true
  attr :node_bulk_running, :any, default: MapSet.new()
  attr :ctx, :map, default: %{can_write?: false}

  def labels_tree_nodes(assigns) do
    ~H"""
    <.reactive_expandable_tree
      entries={ReactiveExpandableTree.entries(@nodes, @expanded, @node_bulk_running)}
      renderer={__MODULE__}
      ctx={@ctx}
      id_prefix="rules-tree"
    />
    """
  end

  defp all_enabled?(node), do: node.enabled_count == node.total_count and node.total_count > 0

  @doc false
  def tree_node_actions(assigns) do
    ~H"""
    <button
      :if={@ctx.can_write?}
      type="button"
      phx-click="node_enable_rules"
      phx-value-path={@node.group.path}
      disabled={@node.busy? or all_enabled?(@node)}
      aria-label={"Enable all rules in group #{@node.group.key}: #{@node.group.value}"}
      title={
        if all_enabled?(@node),
          do: "All rules already enabled",
          else: "Enable all rules in this group"
      }
      class={[
        "inline-flex items-center text-green-600 hover:text-green-800 dark:text-green-400 dark:hover:text-green-300",
        (@node.busy? or all_enabled?(@node)) && "cursor-default opacity-60"
      ]}
    >
      <.icon
        name={if "enable" in @node.running, do: "hero-arrow-path", else: "hero-play-circle"}
        class={["h-4 w-4", "enable" in @node.running && "animate-spin"]}
      />
    </button>
    <button
      :if={@ctx.can_write?}
      type="button"
      phx-click="node_disable_rules"
      phx-value-path={@node.group.path}
      disabled={@node.busy? or @node.enabled_count == 0}
      aria-label={"Disable all rules in group #{@node.group.key}: #{@node.group.value}"}
      title={
        if @node.enabled_count == 0,
          do: "All rules already disabled",
          else: "Disable all rules in this group"
      }
      class={[
        "inline-flex items-center text-yellow-600 hover:text-yellow-800 dark:text-yellow-400 dark:hover:text-yellow-300",
        (@node.busy? or @node.enabled_count == 0) && "cursor-default opacity-60"
      ]}
    >
      <.icon
        name={if "disable" in @node.running, do: "hero-arrow-path", else: "hero-pause-circle"}
        class={["h-4 w-4", "disable" in @node.running && "animate-spin"]}
      />
    </button>
    <button
      :if={@ctx.can_write?}
      type="button"
      phx-click="node_delete_rules"
      phx-value-path={@node.group.path}
      disabled={@node.busy?}
      data-confirm={"Delete all #{@node.group.count} rules under #{@node.group.key}: #{@node.group.value}? This cannot be undone."}
      aria-label={"Delete all rules in group #{@node.group.key}: #{@node.group.value}"}
      title="Delete all rules in this group"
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
  def tree_node_badges(assigns), do: ~H""

  @doc false
  def tree_leaf(assigns) do
    ~H"""
    <%!-- `main-row-content` with `data-row-id`, `data-expanded` and
             `data-expand-label` is what the command palette reads to offer
             the row as "Expand: <name>", the name the table view gives it. --%>
    <div
      class="main-row-content flex flex-wrap sm:flex-nowrap items-center justify-between gap-y-1 px-3 py-2 hover:bg-gray-50 dark:hover:bg-gray-700/50 rounded transition-colors cursor-pointer"
      style={"padding-left: #{@depth * 20 + 12}px"}
      phx-click="toggle_tree_expand"
      phx-value-path={@path}
      data-tree-node="leaf"
      data-row-id={@path}
      data-expanded={@expanded? && "true"}
      data-expand-label={@item.name}
      aria-label={"Expand rule: #{@item.name}"}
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
            <span class="flex-shrink-0 inline-flex items-center px-1.5 py-0.5 text-[10px] font-semibold rounded bg-gray-100 text-gray-700 dark:bg-gray-700 dark:text-gray-300">
              P{@item.priority}
            </span>
            <span class="text-sm text-gray-900 dark:text-white truncate">
              {@item.name}
            </span>
            <code
              :if={@item.host_pattern}
              class="hidden sm:inline text-xs bg-gray-100 dark:bg-gray-700 px-1.5 py-0.5 rounded truncate"
            >
              {@item.host_pattern}
            </code>
            <span
              :if={Map.get(@item, :continue, false)}
              class="flex-shrink-0 inline-flex items-center px-1.5 py-0.5 text-[10px] font-medium rounded bg-blue-100 text-blue-800 dark:bg-blue-900 dark:text-blue-200"
              title="Continue processing"
            >
              <.icon name="hero-arrow-right" class="w-2.5 h-2.5 mr-0.5" />Continue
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
      <div
        class="flex items-center gap-3 sm:gap-2 basis-full justify-end sm:basis-auto sm:justify-start"
        phx-click="noop"
      >
        <button
          :if={@ctx.can_write?}
          id={"rule-tree-toggle-#{@item.id}"}
          phx-click="toggle_enabled"
          phx-value-rule_id={@item.id}
          aria-label={
            if @item.enabled,
              do: "Disable rule: #{@item.name}",
              else: "Enable rule: #{@item.name}"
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
        <button
          phx-click="test_rule"
          phx-value-id={@item.id}
          class="text-indigo-600 hover:text-indigo-900 dark:text-indigo-400 dark:hover:text-indigo-300 p-1 rounded hover:bg-indigo-50 dark:hover:bg-indigo-900/20"
          title="Test Rule"
          aria-label={"Test rule: #{@item.name}"}
        >
          <.icon name="hero-beaker" class="h-4 w-4" />
        </button>
        <.link
          :if={@ctx.can_write?}
          id={"rule-tree-edit-#{@item.id}"}
          patch={~p"/routing-rules/#{@item}/edit"}
          class="text-indigo-600 hover:text-indigo-900 dark:text-indigo-400 dark:hover:text-indigo-300"
          aria-label={"Edit rule: #{@item.name}"}
        >
          <.icon name="hero-pencil" class="h-4 w-4" />
        </.link>
        <%!-- Without the role the same route opens the rule read-only. --%>
        <.link
          :if={not @ctx.can_write?}
          id={"rule-tree-view-#{@item.id}"}
          patch={~p"/routing-rules/#{@item}/edit"}
          class="text-indigo-600 hover:text-indigo-900 dark:text-indigo-400 dark:hover:text-indigo-300"
          aria-label={"View rule: #{@item.name}"}
        >
          <.icon name="hero-eye" class="h-4 w-4" />
        </.link>
        <button
          :if={@ctx.can_write?}
          id={"rule-tree-delete-#{@item.id}"}
          phx-click="delete"
          phx-value-id={@item.id}
          data-confirm="Are you sure you want to delete this rule?"
          class="text-red-600 hover:text-red-900 dark:text-red-400 dark:hover:text-red-300"
          aria-label={"Delete rule: #{@item.name}"}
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
      <.rule_details rule={@item} />
    </div>
    """
  end

  # Shared expanded-details panel used by BOTH the table :expanded slot and the
  # tree expanded rule row. Read-only summary; no Recent Executions.
  attr :rule, :any, required: true

  defp rule_details(assigns) do
    ~H"""
    <div class="space-y-4">
      <.details_field label="ID" value={@rule.id} id={"copy-rule-id-#{@rule.id}"} copy monospace />

      <.details_field
        :if={@rule.description && @rule.description != ""}
        label="Description"
        value={@rule.description}
      />

      <div>
        <span class="text-sm font-medium text-gray-700 dark:text-gray-300">Settings:</span>
        <div class="mt-1 text-sm text-gray-600 dark:text-gray-300">
          Priority {@rule.priority} · {if Map.get(@rule, :continue, false),
            do: "Continue",
            else: "Terminal"} · {if @rule.enabled, do: "Enabled", else: "Disabled"}
        </div>
      </div>

      <.label_filter_chips labels={@rule.labels} />

      <div :if={@rule.metadata && map_size(@rule.metadata) > 0 && Overrides.licensed?()}>
        <span class="text-sm font-medium text-gray-700 dark:text-gray-300">Metadata:</span>
        <.rule_metadata_badges rule={@rule} />
      </div>

      <.rule_detail_box label="Match Conditions" lines={condition_lines(@rule)} />
      <.rule_detail_box
        label="Request Transformations"
        lines={transformation_lines(@rule.request_transformations)}
      />
      <.rule_detail_box
        label="Response Transformations"
        lines={transformation_lines(@rule.response_transformations)}
      />

      <div class="text-xs text-gray-600 dark:text-gray-300">
        Created {format_rule_datetime(@rule.inserted_at)} · Updated {format_rule_datetime(
          @rule.updated_at
        )}
      </div>
    </div>
    """
  end

  attr :labels, :map, default: nil

  # A rule's labels, each a button that narrows the list to rules carrying
  # that label. The active label filters show above the list, where each can
  # be removed again. `data-no-expand` keeps a click in an expanded table row
  # from also collapsing the row.
  defp label_filter_chips(assigns) do
    ~H"""
    <div :if={is_map(@labels) && map_size(@labels) > 0}>
      <span class="text-sm font-medium text-gray-700 dark:text-gray-300">Labels:</span>
      <div class="flex flex-wrap gap-1 mt-1">
        <button
          :for={{key, value} <- Enum.sort(@labels)}
          type="button"
          data-no-expand="true"
          phx-click="filter_by_label"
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

  # Bordered key/value box in the style of the Tests details "Match Conditions"
  # panel, but taking an ORDERED list of {label, text} lines (maps can't
  # guarantee the "Host first" ordering).
  attr :label, :string, required: true
  attr :lines, :list, required: true

  defp rule_detail_box(assigns) do
    ~H"""
    <div :if={@lines != []}>
      <span class="text-sm font-medium text-gray-700 dark:text-gray-300">{@label}:</span>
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
  defp condition_lines(rule) do
    # conditions is {:array, :map} on the resource
    conditions =
      case rule.conditions do
        conditions when is_list(conditions) ->
          Enum.map(conditions, &format_condition_line/1)

        _ ->
          []
      end

    [{"Host", rule.host_pattern || "*"} | conditions]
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

  # The detail panel renders from the rule alone, so it names the user by id;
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

  # One line per body transformation (`RoutingRules.BodyTransform`): the
  # action, then what it reads. A json_set value is shown as stored (JSON
  # text), masked when the field names a credential.
  defp body_transformation_text(%{"action" => "regex_replace"} = t),
    do: "regex_replace /#{t["pattern"]}/ → #{t["replacement"]}"

  defp body_transformation_text(%{"action" => "json_set"} = t),
    do:
      "json_set #{t["field"]} = #{mask_sensitive(last_field_segment(t["field"]), to_string(t["value"] || ""))}"

  defp body_transformation_text(%{"action" => "json_remove"} = t),
    do: "json_remove #{t["field"]}"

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
  defp format_rule_datetime(%DateTime{} = datetime),
    do: Calendar.strftime(datetime, "%Y-%m-%d %H:%M:%S UTC")

  defp format_rule_datetime(_), do: "-"

  defp load_rules(socket) do
    tenant_id = socket.assigns.tenant_id

    if tenant_id do
      load_rules_for_tenant(socket, tenant_id)
    else
      assign_empty_rules(socket)
    end
  end

  defp load_rules_for_tenant(socket, tenant_id) do
    %{
      filters: filters,
      label_filters: label_filters,
      per_page: per_page,
      sort_field: sort_field,
      sort_direction: sort_direction,
      current_user: current_user
    } = socket.assigns

    base_query = Ash.Query.filter(RoutingRule, tenant_id == ^tenant_id)

    filtered_query =
      base_query
      |> apply_query_filters(filters)
      |> maybe_filter_by_labels(label_filters)

    total_count = fetch_count(filtered_query, current_user)
    total_pages = if total_count > 0, do: ceil(total_count / per_page), else: 1

    # The page comes from the URL, so it may point past the end after rules
    # were deleted or a link was shared; show the last page rather than none.
    page = socket.assigns.current_page |> max(1) |> min(total_pages)
    offset = (page - 1) * per_page

    paginated_rules =
      fetch_paginated_rules(
        filtered_query,
        sort_field,
        sort_direction,
        offset,
        per_page,
        current_user
      )

    enabled_count = fetch_enabled_count(tenant_id, current_user)

    socket = prune_expanded_ids(socket, paginated_rules)

    socket
    |> stream(:rules, expand_rows_for_stream(socket, paginated_rules), reset: true)
    |> assign(:current_page, page)
    |> assign(:total_count, total_count)
    |> assign(:displayed_count, length(paginated_rules))
    |> assign(:total_pages, total_pages)
    |> assign(:enabled_rules_count, enabled_count)
  end

  # Table-row expansion is kept to rows on the current page, so the URL mirrors
  # what is on screen instead of accumulating ids from earlier pages.
  defp prune_expanded_ids(socket, rules) do
    live_ids = MapSet.new(rules, &to_string(&1.id))

    socket
    |> assign(:expanded_ids, ExpansionIds.resolve(socket.assigns.expanded_ids, live_ids))
    |> assign(:page_row_ids, live_ids)
  end

  # Keeps the "assigns hold full ids" invariant true between passes.
  #
  # `handle_params` re-reads `rules_row_expanded` whenever the param is present,
  # but only the :index action on the rules tab reloads rules — and the reload is
  # what resolves short ids back to full ones. Every route the UI itself patches
  # to either reloads (:index) or drops the query string entirely (the Edit link
  # is `~p"/routing-rules/#{rule}/edit"`, so `maybe_assign_from_param` leaves
  # `:expanded_ids` alone), so no screen today renders from a short id. This
  # guard is here so that stays true if a param-preserving patch is ever added:
  # it costs one pass over the loaded page and removes the trap.
  defp upgrade_expanded_ids(socket) do
    page_ids = socket.assigns[:page_row_ids] || MapSet.new()

    assign(socket, :expanded_ids, ExpansionIds.upgrade(socket.assigns.expanded_ids, page_ids))
  end

  # Swaps fully loaded rules in for expanded rows BEFORE the stream reset. A
  # stream_insert after a reset appends, which would move every expanded row to
  # the bottom of the page.
  defp expand_rows_for_stream(socket, rules) do
    expanded = socket.assigns.expanded_ids

    if MapSet.size(expanded) == 0 do
      rules
    else
      tenant_id = socket.assigns.tenant_id
      current_user = socket.assigns.current_user

      Enum.map(rules, fn rule ->
        if MapSet.member?(expanded, to_string(rule.id)) do
          case fetch_rule_for_row(rule.id, tenant_id, current_user) do
            {:ok, loaded} ->
              loaded

            {:error, error} ->
              Logger.warning(
                "[RoutingRulesLive] Failed to load expanded rule #{rule.id}: #{inspect(error)}"
              )

              rule
          end
        else
          rule
        end
      end)
    end
  end

  defp assign_empty_rules(socket) do
    socket
    |> stream(:rules, [], reset: true)
    |> assign(:expanded_ids, MapSet.new())
    |> assign(:total_count, 0)
    |> assign(:displayed_count, 0)
    |> assign(:total_pages, 1)
    |> assign(:enabled_rules_count, 0)
    |> assign(:rules_changed_since_compilation, false)
  end

  defp fetch_count(query, current_user) do
    case Ash.count(query, actor: current_user) do
      {:ok, count} ->
        count

      {:error, error} ->
        Logger.error("[RoutingRulesLive] Failed to count routing rules: #{inspect(error)}")
        0
    end
  end

  defp fetch_paginated_rules(query, sort_field, sort_direction, offset, per_page, current_user) do
    # Only select fields needed for the list view to reduce memory usage
    # Full rule data (conditions, transformations) is loaded on-demand for editor
    paginated_query =
      query
      |> Ash.Query.sort([{sort_field, sort_direction}])
      |> Ash.Query.offset(offset)
      |> Ash.Query.limit(per_page)
      |> Ash.Query.select(@rule_list_fields)

    case Ash.read(paginated_query, actor: current_user) do
      {:ok, rules} ->
        rules

      {:error, error} ->
        Logger.error("Failed to load routing rules: #{inspect(error)}")
        []
    end
  end

  # Re-fetches a single rule with the list-row field set, scoped to the current
  # tenant, for re-streaming its table row after an expand/collapse toggle.
  defp fetch_rule_for_row(id, tenant_id, current_user) do
    query =
      RoutingRule
      |> Ash.Query.filter(id == ^id and tenant_id == ^tenant_id)
      |> Ash.Query.select(@rule_list_fields)

    case Ash.read_one(query, actor: current_user) do
      {:ok, %RoutingRule{} = rule} -> {:ok, rule}
      {:ok, nil} -> {:error, :not_found}
      {:error, error} -> {:error, error}
    end
  end

  defp fetch_enabled_count(tenant_id, current_user) do
    query = Ash.Query.filter(RoutingRule, tenant_id == ^tenant_id and enabled == true)

    case Ash.count(query, actor: current_user) do
      {:ok, count} -> count
      _ -> 0
    end
  end

  # "Rules changed" means the version SERVING traffic is stale. With a version
  # active that is the time its module was stored; `compiled_at` on the
  # status is the latest compile of any version, so compiling v5 while v4
  # stays active must not clear the badge. Without an active version the
  # tenant is interpreted and serves every rule as it is saved, so there is
  # nothing to be stale and no reference; comparing with the latest compile
  # raised a warning that recompiling could not clear.
  defp rules_changed_since_compilation?(socket) do
    tenant_id = socket.assigns.tenant_id
    current_user = socket.assigns.current_user

    case rules_changed_reference(socket) do
      nil -> false
      reference -> any_rules_changed_since?(tenant_id, reference, current_user)
    end
  end

  defp rules_changed_reference(socket) do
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

  defp any_rules_changed_since?(tenant_id, compiled_at, current_user) do
    # Check if any rule was updated after the last compilation via database query
    # This is much more efficient than loading all rules into memory
    query =
      RoutingRule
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
    |> maybe_filter_by_continue(filters["continue"])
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

  defp maybe_filter_by_continue(query, "all"), do: query
  defp maybe_filter_by_continue(query, nil), do: query

  defp maybe_filter_by_continue(query, "yes") do
    Ash.Query.filter(query, continue == true)
  end

  defp maybe_filter_by_continue(query, "no") do
    Ash.Query.filter(query, continue == false)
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

        case ReactiveProxyWeb.LiveUserAuth.resolve_tenant_from_params(params, user) do
          {:ok, tenant} ->
            Logger.info(
              "[RoutingRulesLive] Switching tenant from #{current_tenant_id} to #{tenant.id}"
            )

            # Unsubscribe from old tenant and subscribe to new one. A page that
            # mounted without a tenant has nothing to leave but must still
            # join, or it would never hear the new tenant's rule writes.
            if connected?(socket) do
              if current_tenant_id do
                Phoenix.PubSub.unsubscribe(
                  ReactiveProxy.PubSub,
                  "routing_rules:#{current_tenant_id}"
                )
              end

              Phoenix.PubSub.subscribe(ReactiveProxy.PubSub, "routing_rules:#{tenant.id}")
            end

            socket
            |> assign(:tenant_id, tenant.id)
            |> assign(:current_tenant, tenant)
            |> assign(
              :current_user,
              %{user | current_tenant: tenant, current_tenant_id: tenant.id}
            )
            |> assign_rule_write_access()
            |> stream(:rules, [], reset: true)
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

  defp reorder_rules(rules, from_index, to_index) do
    from_index = String.to_integer(from_index)
    to_index = String.to_integer(to_index)

    {moved_rule, remaining} = List.pop_at(rules, from_index)
    List.insert_at(remaining, to_index, moved_rule)
  end

  # The "Rules changed" badge has two inputs, and each has one place that
  # updates it. A compile, activate or version delete moves the reference, so a
  # status reload re-derives the flag from the database. A rule write moves the
  # other side, and it does not need the database to know the answer: a write
  # that just committed is newer than any compile that exists. The view loaders
  # used to re-derive it too, which cost two queries on every filter, sort and
  # page change for an answer none of them could change — and could never see a
  # deletion, which leaves no updated_at behind. Only a tenant with a version
  # active can be stale; an interpreted one serves the write it just made.
  defp mark_rules_changed(socket) do
    assign(socket, :rules_changed_since_compilation, is_integer(socket.assigns[:active_version]))
  end

  # The "Rules changed" reference follows the active version, so every
  # status reload (compile, activate, delete) re-derives the flag.
  defp load_compilation_status(socket) do
    socket = do_load_compilation_status(socket)
    assign(socket, :rules_changed_since_compilation, rules_changed_since_compilation?(socket))
  end

  defp do_load_compilation_status(socket) do
    tenant_id = socket.assigns.tenant_id
    current_user = socket.assigns.current_user

    # Re-read with every status load (mount and after each compile, activate
    # or delete) so the bar follows a licence that lapses while the page is
    # open. The handlers never trust this assign; they ask Licensing again.
    socket = assign(socket, :compiled_rules_licensed, compiled_rules_licensed?())

    # CompilationStatus uses attribute-strategy multitenancy: without tenant:
    # the read raises and every compiled version disappears from the UI.
    case RoutingRules.get_compilation_status_by_tenant(tenant_id,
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
        |> assign(:selected_version, status.active_version)

      {:ok, []} ->
        # No compilation status yet
        socket
        |> assign(:compilation_status, nil)
        |> assign(:available_versions, [])
        |> assign(:version_names, %{})
        |> assign(:active_version, nil)
        |> assign(:selected_version, nil)

      error ->
        # A read failure is NOT "no versions": log it instead of silently
        # rendering an empty dropdown that looks like a lost compile.
        Logger.error(
          "Failed to load rule compilation status for tenant #{tenant_id}: #{inspect(error)}"
        )

        socket
        |> assign(:compilation_status, nil)
        |> assign(:available_versions, [])
        |> assign(:version_names, %{})
        |> assign(:active_version, nil)
        |> assign(:selected_version, nil)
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
    compiled_rules_licensed?() and compile_role?(user, tenant_id)
  end

  # Role only (super admin or tenant admin). Enough for the writes that move
  # back towards the free tier: switching to interpreted mode and deleting
  # stored versions. The super admin is the licensed one: without the
  # super_admin_bypass gate the flag is an ordinary account's
  # (Policies.SuperAdminCheck), held to its membership like any other.
  # The same role a rule write needs. A membership that could not be read
  # answers false here (logged by TenantRole): these call sites hide or refuse.
  defp compile_role?(user, tenant_id) do
    RuleWriteAccess.granted?(RuleWriteAccess.check(user, tenant_id))
  end

  # Computed at mount and on a tenant change, never per render. `:unknown`
  # (the membership read failed) renders read-only like `:denied`; the two
  # differ only in what a refused event tells the user. The tree context is
  # kept as one assign so the tree's renderer components get the same map on
  # every render and nothing is re-sent.
  defp assign_rule_write_access(socket) do
    access = RuleWriteAccess.check(socket.assigns[:current_user], socket.assigns[:tenant_id])
    can_write? = RuleWriteAccess.granted?(access)

    socket
    |> assign(:rule_write_access, access)
    |> assign(:can_write_rules, can_write?)
    |> assign(:rules_tree_ctx, %{can_write?: can_write?})
  end

  # Every rule-writing event goes through here. The role is read again rather
  # than taken from the assigns: hiding a control stops nobody from pushing
  # its event, and a role can change while the page is open.
  defp with_rule_write(socket, event, action, fun) do
    %{current_user: user, tenant_id: tenant_id} = socket.assigns

    case RuleWriteAccess.check(user, tenant_id) do
      :granted ->
        fun.()

      access ->
        RuleWriteAccess.log_refusal("RoutingRulesLive #{event}", user, tenant_id, access)
        {:noreply, notify_error(socket, RuleWriteAccess.refusal_message(access, action))}
    end
  end

  defp compiled_rules_licensed?, do: ReactiveProxy.Licensing.feature_enabled?(:compiled_rules)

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
  defp show_compilation_bar?(can_write_rules, licensed, active_version) do
    can_write_rules and (licensed or not is_nil(active_version))
  end

  defp log_compile_refusal(event, user, tenant_id) do
    reason =
      if compile_role?(user, tenant_id),
        do: "compiled rules are not covered by the current licence",
        else: "user is not a tenant admin"

    Logger.warning("#{event} refused for tenant #{tenant_id}: #{reason}")
  end

  defp compile_refusal_message(user, tenant_id, action) do
    if compile_role?(user, tenant_id),
      do: "Compiled rules are not covered by the current licence",
      else: "You don't have permission to #{action}"
  end

  defp format_datetime(datetime) do
    Calendar.strftime(datetime, "%Y-%m-%d %H:%M:%S")
  end

  defp get_version_compiler_options(tenant_id, version) do
    case Storage.get_module(tenant_id, version) do
      {:ok, module_data} when is_map(module_data.metadata) ->
        # Try both atom and string keys since metadata might have string keys
        Map.get(module_data.metadata, :compiler_options) ||
          Map.get(module_data.metadata, "compiler_options", %{})

      _ ->
        %{}
    end
  end

  # Allowed sort fields for routing rules
  @sort_fields ~w(priority name host_pattern enabled continue inserted_at)a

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
  attr :enabled_rules_count, :integer, required: true
  attr :selected_version, :integer, default: nil
  attr :active_version, :integer, default: nil
  attr :available_versions, :list, default: []
  attr :version_names, :map, default: %{}
  attr :compilation_status, :map, default: nil
  attr :rules_changed, :boolean, default: false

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
      class="bg-white dark:bg-gray-800 rounded-lg shadow mb-4"
    >
      <div class="p-4">
        <p
          :if={!@licensed}
          id="compiled-rules-lapsed-notice"
          class="mb-3 text-sm text-amber-800 dark:text-amber-200"
        >
          <.icon name="hero-exclamation-triangle" class="h-4 w-4 mr-1 inline" />
          Licensing no longer covers compiled rules. Version {@active_version} keeps serving until you switch to None (Use Interpreted).
        </p>
        <div class="flex flex-wrap items-center gap-3">
          <button
            :if={@licensed}
            id="compile-rules-button"
            phx-click="show_compile_modal"
            disabled={@compiling || @enabled_rules_count == 0}
            class={[
              "inline-flex items-center px-4 py-2 text-sm font-medium rounded-md shadow-sm",
              if(@compiling || @enabled_rules_count == 0,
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
              <.icon name="hero-cpu-chip" class="h-4 w-4 mr-2" /> Compile Rules
            <% end %>
          </button>

          <form phx-change="select_version" id="version-selector-form" class="flex items-center gap-2">
            <select
              name="version"
              id="version-select"
              aria-label="Select compiled version"
              disabled={@compiling}
              class="block w-48 px-3 py-2 text-sm border border-gray-300 dark:border-gray-600 rounded-md shadow-sm focus:outline-none focus:ring-indigo-500 focus:border-indigo-500 dark:bg-gray-700 dark:text-white"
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
                class="inline-flex items-center p-2 border border-red-300 dark:border-red-600 text-sm leading-4 font-medium rounded-md text-red-700 dark:text-red-300 bg-white dark:bg-gray-700 hover:bg-red-50 dark:hover:bg-red-900/20 focus:outline-none focus:ring-2 focus:ring-offset-2 focus:ring-red-500"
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
              class="inline-flex items-center px-3 py-2 border border-gray-300 dark:border-gray-600 text-sm leading-4 font-medium rounded-md text-gray-700 dark:text-gray-300 bg-white dark:bg-gray-700 hover:bg-gray-50 dark:hover:bg-gray-600 focus:outline-none focus:ring-2 focus:ring-offset-2 focus:ring-indigo-500"
              title={"Download source code for Version #{@selected_version}"}
            >
              <.icon name="hero-arrow-down-tray" class="h-4 w-4" />
              <span class="ml-1">Source</span>
            </button>
          <% end %>

          <.version_status_badges
            compiling={@compiling}
            selected_version={@selected_version}
            active_version={@active_version}
            tenant_id={@tenant_id}
            compilation_status={@compilation_status}
            rules_changed={@rules_changed}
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
  attr :active_version, :integer, default: nil
  attr :tenant_id, :string, required: true
  attr :compilation_status, :map, default: nil
  attr :rules_changed, :boolean, default: false

  def version_status_badges(assigns) do
    ~H"""
    <div class="flex flex-wrap items-center gap-2">
      <%= cond do %>
        <% @compiling -> %>
          <span class="inline-flex items-center px-2.5 py-0.5 rounded-full text-xs font-medium bg-yellow-100 text-yellow-800 dark:bg-yellow-900 dark:text-yellow-200">
            <svg class="animate-pulse -ml-0.5 mr-1 h-2 w-2" fill="currentColor" viewBox="0 0 8 8">
              <circle cx="4" cy="4" r="3" />
            </svg>
            Compiling
          </span>
        <% @selected_version -> %>
          <% selected_options = get_version_compiler_options(@tenant_id, @selected_version) %>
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
              class="inline-flex items-center px-2 py-0.5 rounded-full text-xs font-medium bg-green-100 text-green-700 dark:bg-green-900 dark:text-green-300"
              title="This version is currently active"
            >
              <.icon name="hero-check-circle" class="h-3 w-3 mr-1" /> Active
            </span>
          <% end %>
          <%= if record_execution do %>
            <span
              class="inline-flex items-center px-2 py-0.5 rounded-full text-xs font-medium bg-blue-100 text-blue-700 dark:bg-blue-900 dark:text-blue-300"
              title="Recording rule execution metrics"
            >
              <.icon name="hero-chart-bar" class="h-3 w-3 mr-1" /> Metrics
            </span>
          <% end %>
          <%= if record_exchanges do %>
            <span
              class="inline-flex items-center px-2 py-0.5 rounded-full text-xs font-medium bg-purple-100 text-purple-700 dark:bg-purple-900 dark:text-purple-300"
              title="Recording HTTP exchanges"
            >
              <.icon name="hero-arrows-right-left" class="h-3 w-3 mr-1" /> Recording
            </span>
          <% end %>
          <%= if debug_mode do %>
            <span
              class="inline-flex items-center px-2 py-0.5 rounded-full text-xs font-medium bg-yellow-100 text-yellow-700 dark:bg-yellow-900 dark:text-yellow-300"
              title="Debug mode enabled"
            >
              <.icon name="hero-bug-ant" class="h-3 w-3 mr-1" /> Debug
            </span>
          <% end %>
          <%= if !record_execution && !record_exchanges do %>
            <span
              class="inline-flex items-center px-2 py-0.5 rounded-full text-xs font-medium bg-gray-100 text-gray-700 dark:bg-gray-700 dark:text-gray-300"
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
          class="inline-flex items-center px-2.5 py-0.5 rounded-full text-xs font-medium bg-red-100 text-red-800 dark:bg-red-900 dark:text-red-200"
          title={@compilation_status.error_message}
        >
          <svg class="-ml-0.5 mr-1 h-2 w-2" fill="currentColor" viewBox="0 0 8 8">
            <circle cx="4" cy="4" r="3" />
          </svg>
          Last compile failed
        </span>
      <% end %>
      <%= if !@compiling && @rules_changed do %>
        <span
          class="inline-flex items-center px-2.5 py-0.5 rounded-full text-xs font-medium bg-orange-100 text-orange-800 dark:bg-orange-900 dark:text-orange-200"
          title={"A rule was saved after Version #{@active_version} was compiled"}
        >
          <.icon name="hero-exclamation-circle" class="h-3 w-3 mr-1" /> Rules changed
        </span>
      <% end %>
    </div>
    """
  end

  def compilation_progress(assigns) do
    ~H"""
    <div
      class="bg-blue-50 dark:bg-blue-900/20 rounded-lg shadow mb-4 compilation-status"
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
            <h3 class="text-sm font-medium text-blue-800 dark:text-blue-200">
              Compilation in progress...
            </h3>
            <div class="mt-2 text-sm text-blue-700 dark:text-blue-300">
              <p>Compiling routing rules for optimal performance</p>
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

  # The rule's configuration overrides (`RoutingRules.Overrides`) as badges.
  # Nothing is rendered when the `rule_overrides` feature is not licensed,
  # since a stored override does nothing then; a value the parser cannot
  # read is shown as such instead of being echoed as if it applied.
  attr :rule, :map, required: true

  def rule_metadata_badges(assigns) do
    {overrides, invalid} = Overrides.parse(assigns.rule.metadata)

    assigns =
      assign(assigns,
        overrides: overrides,
        invalid: invalid,
        licensed?: Overrides.licensed?()
      )

    ~H"""
    <div :if={@licensed?} class="flex flex-wrap gap-1 mt-2">
      <.reactive_badge
        :if={@overrides[:retry_policy]}
        variant="small"
        color="orange"
        title={"Retry policy override: #{@overrides[:retry_policy]}"}
      >
        <.icon name="hero-arrow-path" class="h-3 w-3 mr-1" /> retry: {@overrides[:retry_policy]}
      </.reactive_badge>
      <.reactive_badge
        :if={@overrides[:timeout_ms]}
        variant="small"
        color="blue"
        title={"Timeout override: #{@overrides[:timeout_ms]}ms"}
      >
        <.icon name="hero-clock" class="h-3 w-3 mr-1" /> {@overrides[:timeout_ms]}ms
      </.reactive_badge>
      <.reactive_badge
        :if={@overrides[:protocol_preference]}
        variant="small"
        color="purple"
        title={"Protocol override: #{@overrides[:protocol_preference]}"}
      >
        <.icon name="hero-server-stack" class="h-3 w-3 mr-1" /> {@overrides[:protocol_preference]}
      </.reactive_badge>
      <.reactive_badge
        :for={{key, raw} <- @invalid}
        variant="small"
        color="red"
        title={"#{key}=#{inspect(raw)} cannot be read and is ignored"}
      >
        <.icon name="hero-exclamation-triangle" class="h-3 w-3 mr-1" /> {key}: invalid
      </.reactive_badge>
    </div>
    """
  end

  attr :show_compile_modal, :boolean, required: true
  attr :compile_options, :map, required: true

  def compile_options_modal(assigns) do
    ~H"""
    <.reactive_modal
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
              class="mt-1 block w-full px-3 py-2 border border-gray-300 dark:border-gray-600 rounded-md shadow-sm placeholder-gray-400 focus:outline-none focus:ring-green-500 focus:border-green-500 dark:bg-gray-700 dark:text-white sm:text-sm"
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
                class="focus:ring-green-500 h-4 w-4 text-green-600 border-gray-300 rounded dark:border-gray-600 dark:bg-gray-700"
              />
            </div>
            <div class="ml-3 text-sm">
              <label for="record-execution" class="font-medium text-gray-700 dark:text-gray-300">
                Record rule execution
              </label>
              <p class="text-gray-500 dark:text-gray-300">
                Save detailed rule execution records to the database for performance analysis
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
                class="focus:ring-green-500 h-4 w-4 text-green-600 border-gray-300 rounded dark:border-gray-600 dark:bg-gray-700"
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
                class="focus:ring-green-500 h-4 w-4 text-green-600 border-gray-300 rounded dark:border-gray-600 dark:bg-gray-700"
              />
            </div>
            <div class="ml-3 text-sm">
              <label for="debug-mode" class="font-medium text-gray-700 dark:text-gray-300">
                Enable debug mode
              </label>
              <p class="text-gray-500 dark:text-gray-300">
                Generate detailed compilation logs for troubleshooting rule issues
              </p>
            </div>
          </div>
        </div>
      </:body>
      <:actions>
        <button
          type="button"
          phx-click="close_compile_modal"
          class="px-4 py-2 text-sm font-medium text-gray-700 bg-white border border-gray-300 rounded-md hover:bg-gray-50 dark:bg-gray-700 dark:text-gray-300 dark:border-gray-600 dark:hover:bg-gray-600"
        >
          Cancel
        </button>
        <button
          type="button"
          phx-click="compile_rules"
          class="px-4 py-2 text-sm font-medium text-white bg-blue-600 rounded-md hover:bg-blue-700"
        >
          Compile Rules
        </button>
      </:actions>
    </.reactive_modal>
    """
  end

  # Build current URI to preserve query params from other pages
  defp build_rules_uri(params) do
    # Filter out params that are used for routing (like "id" for edit action)
    # and keep other params like filters from other pages
    # Note: Exclude lists and maps as URI.encode_query doesn't support them
    query_params =
      params
      |> Map.drop(["id"])
      |> Enum.filter(fn
        {_key, value} when is_map(value) -> false
        {_key, list} when is_list(list) -> false
        {_key, ""} -> false
        {_key, nil} -> false
        {_key, _value} -> true
      end)
      |> Enum.into(%{})

    if map_size(query_params) > 0 do
      "/routing-rules?" <> URI.encode_query(query_params)
    else
      "/routing-rules"
    end
  end

  # The editor opens as a `patch` on this same LiveView, so its URL has to carry
  # the current query string. `handle_params` re-reads the view mode, sort,
  # collapsed-filters flag and active tab from params on EVERY pass and falls
  # back to defaults when they are missing, so a bare `/routing-rules/:id/edit`
  # resets all of them behind the modal — and rebuilds `current_uri` (the target
  # `close_editor` returns to) as an unfiltered, default-view list.
  defp editor_path(current_uri, path) do
    case String.split(to_string(current_uri), "?", parts: 2) do
      [_path, query] when query != "" -> path <> "?" <> query
      _ -> path
    end
  end

  # Get the return path from socket assigns, defaulting to current_uri so
  # view-state query params (e.g. rules_group_by=) survive editor close.
  defp get_return_path(socket) do
    case Map.get(socket.assigns, :return_to) do
      nil -> Map.get(socket.assigns, :current_uri) || ~p"/routing-rules"
      return_to when is_binary(return_to) -> return_to
      _ -> Map.get(socket.assigns, :current_uri) || ~p"/routing-rules"
    end
  end

  defp count_active_filters(filters) do
    Enum.count(filters, fn {key, value} ->
      key not in ["row_limit"] and
        value not in [nil, "", "all", []]
    end)
  end

  defp get_memory do
    {:memory, memory} = Process.info(self(), :memory)
    memory
  end

  defp format_memory(bytes) when bytes < 1024, do: "#{bytes} B"
  defp format_memory(bytes) when bytes < 1_048_576, do: "#{Float.round(bytes / 1024, 1)} KB"
  defp format_memory(bytes), do: "#{Float.round(bytes / 1_048_576, 2)} MB"
end
