defmodule AlterneraProxyWeb.PipelinesLive.SchemasTab do
  @moduledoc """
  The Schemas tab of the Pipelines page (`/pipelines?pipelines_tab=schemas`):
  the tenant's stored JSON Schemas (`AlterneraProxy.Pipelines.Schema`), which
  a Validate JSON step refers to as `{"$ref": "registry:<name>"}`.

  A table lists the schemas by name, each with its description, its
  revision (the count of saves that changed the body) and what refers to it
  (`SchemaRegistry.UsedBy.all/1`: steps of stored pipelines, each linked to
  its pipeline's flow, and other schemas). With the Workbench on, New and
  Edit open the schema's editor there (`Workbench.SchemaItem`, keyed by the
  tenant, as the Sites page opens `Workbench.ReverseSiteItem`); a save or
  delete, there or by any other writer, reaches the page
  (`SchemaRegistry.saved/1`), which
  hands it here as `reload: true`. With the Workbench off they open the
  form in a modal. Both draw `PipelinesLive.SchemaForm.fields/1`: the name
  (on New only: a name cannot change), the description, the labels and the
  schema's YAML text in a code editor, kept as written (JSON pasted in
  comes back as YAML, `"convert_json"`). The resource reads the text on
  save; a refused save shows its field errors under the fields (a bad
  name, a text that does not read as YAML, a body that does not build, a
  reference to a missing schema, a body too large).

  With the Workbench on and version history licensed, every row has a
  History that opens the schema's versions in a Workbench tab
  (`Workbench.SchemaHistoryItem`), for readers too.

  Delete asks first; the resource refuses it while anything refers to the
  schema, and the tab's error callout shows that refusal, which names the
  users.

  Labels and the Tree view are the Tests list's (`TestsListTab`): the form
  edits the schema's key/value labels with the pipeline editor's rows, the
  table shows them as pills, and the Tree view (the default) groups the
  schemas by the label keys picked under "Organize by:" (draggable pills, an
  "+ Add level" select), a schema without a value for a level under
  "(no <key>)", through `AlterneraExpandableTree` with this module as its
  renderer. With no key picked yet it groups by the first key any schema
  carries. Tree or Table, the keys and the open groups live in the page's
  URL (`schemas_view`, `schemas_group_by` with `none` for no grouping,
  `schemas_expanded`): the parent passes them in as `url_params`, read on the
  first render, and this component sends `{:pipelines_schemas_tab,
  {:url_params_changed, params}}` for the parent to patch them in. A leaf
  carries the table row's ids, as only one view is drawn at a time.

  The parent passes `tenant_id`, `current_user`, `timezone` and
  `write_access` (`PipelineWriteAccess.check/2`): writing a schema needs a
  tenant admin, as writing a pipeline does, so everyone else gets the table
  read-only. Every write is checked again here, carries the user as the
  actor for the resource's policies, and logs its failure. The list loads
  when the tenant changes and after every write.
  """
  use AlterneraProxyWeb, :live_component

  require Logger

  import AlterneraProxyWeb.AlterneraEmptyState

  import AlterneraProxyWeb.Components.AlterneraExpandableTree,
    only: [alternera_expandable_tree: 1]

  import AlterneraProxyWeb.Components.ListView, only: [view_toggle: 1]

  alias AlterneraProxy.Pipelines.Schema
  alias AlterneraProxy.Pipelines.SchemaRegistry.UsedBy
  alias AlterneraProxyWeb.Components.AlterneraExpandableTree
  alias AlterneraProxyWeb.Live.Shared.TreePaths
  alias AlterneraProxyWeb.NotificationHelpers
  alias AlterneraProxyWeb.PipelinesLive.SchemaForm
  alias AlterneraProxyWeb.PipelineWriteAccess
  alias AlterneraProxyWeb.Workbench
  alias AlterneraProxyWeb.Workbench.SchemaHistoryItem
  alias AlterneraProxyWeb.Workbench.SchemaItem

  @log "[PipelinesLive.SchemasTab]"

  @view_param "schemas_view"
  @group_by_param "schemas_group_by"
  @expanded_param "schemas_expanded"

  # `?schemas_group_by=none`: the user chose no grouping, which an absent
  # param (the default grouping applies) cannot say.
  @no_group_sentinel "none"

  @doc """
  The URL parameters this tab keeps its view in, for the parent to pass back
  as `url_params`.
  """
  def url_param_keys, do: [@view_param, @group_by_param, @expanded_param]

  @impl true
  def mount(socket) do
    {:ok,
     socket
     |> assign(:tenant_id, :unset)
     |> assign(:schemas, [])
     |> assign(:uses, %{})
     |> assign(:error, nil)
     |> assign(:editing, nil)
     |> assign(:form_error, nil)
     |> assign(:labels, %{})
     |> assign(:new_label, SchemaForm.empty_new_label())
     |> assign(:view_initialized, false)
     |> assign(:view_mode, :labels)
     |> assign(:group_by_keys, [])
     |> assign(:group_by_keys_initialized, false)
     |> assign(:available_label_keys, [])
     |> assign(:labels_tree, [])
     |> assign(:labels_expanded, MapSet.new())
     |> assign_form(SchemaForm.blank_params(), [])}
  end

  @impl true
  # A schema saved or deleted in the Workbench (`Workbench.SchemaItem`),
  # handed on by the page.
  def update(%{reload: true}, socket), do: {:ok, load(socket)}

  # A drag of the Organize by pills, forwarded by the page (the hook pushes
  # to the LiveView).
  def update(%{reorder_group_keys: %{"from" => from, "to" => to}}, socket) do
    keys = socket.assigns.group_by_keys
    from_idx = if is_integer(from), do: from, else: String.to_integer(from)
    to_idx = if is_integer(to), do: to, else: String.to_integer(to)
    item = Enum.at(keys, from_idx)
    keys = keys |> List.delete_at(from_idx) |> List.insert_at(to_idx, item)

    {:ok,
     socket
     |> assign(:group_by_keys, keys)
     |> assign(:group_by_keys_initialized, true)
     |> build_labels_tree()
     |> notify_url_params()}
  end

  def update(assigns, socket) do
    socket = maybe_read_url_params(socket, Map.get(assigns, :url_params, %{}))
    tenant_changed? = assigns.tenant_id != socket.assigns.tenant_id
    access = assigns.write_access

    socket =
      socket
      |> assign(:id, assigns.id)
      |> assign(:current_user, assigns.current_user)
      |> assign(:timezone, Map.get(assigns, :timezone) || "Etc/UTC")
      |> assign(:write_access, access)
      |> assign(:can_write, PipelineWriteAccess.granted?(access))
      |> assign(:tenant_id, assigns.tenant_id)
      |> assign(:workbench?, Workbench.enabled?())
      # A schema's History is a Workbench tab (`Workbench.SchemaHistoryItem`):
      # with the Workbench off, or version history not licensed, there is none.
      |> assign(
        :history?,
        Workbench.enabled?() and AlterneraProxy.Licensing.feature_enabled?(:version_history)
      )

    socket =
      if tenant_changed?,
        do: socket |> assign(:error, nil) |> assign(:editing, nil) |> load(),
        else: socket

    {:ok, socket}
  end

  ## Events

  @impl true
  def handle_event("dismiss_error", _params, socket), do: {:noreply, assign(socket, :error, nil)}

  # With the Workbench on, a schema is edited in a Workbench tab
  # (`Workbench.SchemaItem`) instead of the modal, which stays for a
  # Workbench switched off. The key names this page's tenant.
  def handle_event("new", _params, %{assigns: %{workbench?: true}} = socket) do
    with_write(socket, "create a schema", &open_editor(&1, :new))
  end

  def handle_event("edit", %{"id" => id}, %{assigns: %{workbench?: true}} = socket) do
    with_write(socket, "edit a schema", fn socket ->
      with_schema(socket, id, "edit", &open_editor(socket, &1.id))
    end)
  end

  def handle_event("new", _params, socket) do
    with_write(socket, "create a schema", fn socket ->
      socket
      |> assign(:editing, :new)
      |> assign(:form_error, nil)
      |> assign_labels(%{})
      |> assign_form(SchemaForm.blank_params(), [])
    end)
  end

  def handle_event("edit", %{"id" => id}, socket) do
    with_write(socket, "edit a schema", fn socket ->
      with_schema(socket, id, "edit", fn schema ->
        socket
        |> assign(:editing, schema)
        |> assign(:form_error, nil)
        |> assign_labels(schema.labels || %{})
        |> assign_form(SchemaForm.params_of(schema), [])
      end)
    end)
  end

  def handle_event("cancel", _params, socket) do
    {:noreply, socket |> assign(:editing, nil) |> assign(:form_error, nil)}
  end

  def handle_event("validate", %{"schema" => params} = form_params, socket) do
    {:noreply,
     socket
     |> push_diagnostics(params)
     |> assign(:labels, SchemaForm.labels_from_params(form_params, socket.assigns.labels))
     |> assign(:new_label, SchemaForm.new_label_from_params(form_params))
     |> assign_form(params, [])}
  end

  # JSON pasted into the text's editor, as YAML (`data-paste-json`).
  def handle_event("convert_json", %{"text" => text}, socket) do
    {:reply, SchemaForm.convert_json(text, "SchemasTab"), socket}
  end

  def handle_event("save", %{"schema" => params} = form_params, socket) do
    with_write(socket, "save a schema", fn socket ->
      socket
      |> assign_labels(SchemaForm.labels_to_save(form_params, socket.assigns.labels))
      |> save(params)
    end)
  end

  # The labels rows (the pipeline editor's): the new row's pair joins the
  # labels, replacing a label with the same key.
  def handle_event("add_label", _params, socket) do
    case String.trim(socket.assigns.new_label["key"]) do
      "" ->
        {:noreply, socket}

      _key ->
        {:noreply,
         assign_labels(
           socket,
           SchemaForm.put_label(socket.assigns.labels, socket.assigns.new_label)
         )}
    end
  end

  def handle_event("remove_label", %{"key" => key}, socket) do
    {:noreply, assign(socket, :labels, Map.delete(socket.assigns.labels, key))}
  end

  ## Tree / Table (the Tests list's)

  def handle_event("switch_view", %{"mode" => mode}, socket) do
    view_mode = if mode == "labels", do: :labels, else: :table
    {:noreply, socket |> assign(:view_mode, view_mode) |> notify_url_params()}
  end

  def handle_event("add_group_key_select", %{"key" => ""}, socket), do: {:noreply, socket}

  def handle_event("add_group_key_select", %{"key" => key}, socket) do
    if key in socket.assigns.group_by_keys do
      {:noreply, socket}
    else
      {:noreply,
       socket
       |> assign(:group_by_keys, socket.assigns.group_by_keys ++ [key])
       |> assign(:group_by_keys_initialized, true)
       |> build_labels_tree()
       |> notify_url_params()}
    end
  end

  def handle_event("remove_group_key", %{"key" => key}, socket) do
    {:noreply,
     socket
     |> assign(:group_by_keys, List.delete(socket.assigns.group_by_keys, key))
     |> assign(:group_by_keys_initialized, true)
     |> build_labels_tree()
     |> notify_url_params()}
  end

  # Alt/Option-click (`TreeRecursiveToggle`): the groups below the node close
  # when any is open, else they all open. See `TestsListTab`.
  def handle_event("toggle_labels_node", %{"path" => path, "recursive" => "1"} = params, socket) do
    case recursive_toggle(socket, path) do
      :unchanged -> handle_event("toggle_labels_node", Map.delete(params, "recursive"), socket)
      socket -> {:noreply, socket}
    end
  end

  # Opening a group also opens the "(no …)" levels under it
  # (`TreePaths.missing_chain/1`); a schema row has nothing to open.
  def handle_event("toggle_labels_node", %{"path" => path}, socket) do
    expanded = socket.assigns.labels_expanded

    expanded =
      if MapSet.member?(expanded, path) do
        MapSet.delete(expanded, path)
      else
        MapSet.union(expanded, MapSet.new([path | missing_chain_paths(socket, path)]))
      end

    {:noreply, apply_expanded(socket, expanded)}
  end

  def handle_event("collapse_all_labels_nodes", _params, socket) do
    {:noreply, apply_expanded(socket, MapSet.new())}
  end

  def handle_event("delete", %{"id" => id}, socket) do
    with_write(socket, "delete a schema", fn socket ->
      with_schema(socket, id, "delete", fn schema -> delete(socket, schema) end)
    end)
  end

  # The editor's YAML problems, read in a task (`SchemaForm.check_source/4`).
  @impl true
  def handle_async({:source_diagnostics, id}, result, socket),
    do: {:noreply, SchemaForm.push_diagnostics(socket, id, result)}

  ## Loading

  defp load(%{assigns: %{tenant_id: nil}} = socket),
    do: socket |> assign(:schemas, []) |> assign(:uses, %{}) |> refresh_tree()

  defp load(socket) do
    %{tenant_id: tenant_id, current_user: user} = socket.assigns

    socket =
      case Schema.list_for_tenant(tenant_id, actor: user, tenant: tenant_id) do
        {:ok, schemas} ->
          assign(socket, :schemas, schemas)

        {:error, error} ->
          Logger.error(
            "#{@log} schemas of tenant #{tenant_id} not read for #{user_id(user)}: #{inspect(error)}"
          )

          socket
          |> assign(:schemas, [])
          |> assign(:error, "The tenant's schemas could not be read.")
      end

    socket =
      case UsedBy.all(tenant_id) do
        {:ok, uses} ->
          assign(socket, :uses, uses)

        {:error, error} ->
          # `UsedBy` logged the failed read; this says what the tab does with it.
          Logger.warning(
            "#{@log} schema uses of tenant #{tenant_id} not read, shown as unknown: #{inspect(error)}"
          )

          assign(socket, :uses, :unknown)
      end

    refresh_tree(socket)
  end

  ## Tree

  # The keys any schema carries, the default grouping while the user has
  # chosen none (the first key; the Tests list's tenant default and `host`
  # have no counterpart for schemas), and the tree.
  defp refresh_tree(socket) do
    keys =
      socket.assigns.schemas
      |> Enum.flat_map(&Map.keys(&1.labels || %{}))
      |> Enum.uniq()
      |> Enum.sort()

    socket
    |> assign(:available_label_keys, keys)
    |> maybe_set_default_group_keys()
    |> build_labels_tree()
  end

  defp maybe_set_default_group_keys(socket) do
    %{group_by_keys_initialized: initialized?, available_label_keys: available} =
      socket.assigns

    if initialized? or available == [] do
      socket
    else
      socket
      |> assign(:group_by_keys, [hd(available)])
      |> assign(:group_by_keys_initialized, true)
    end
  end

  # The Tests list's tree: positional dot-joined paths, a group per value
  # of a key in value order, then "(no <key>)" for the schemas without it;
  # leaves are `s<index>`.
  defp build_labels_tree(socket) do
    assign(
      socket,
      :labels_tree,
      build_tree_level(socket.assigns.schemas, socket.assigns.group_by_keys, [])
    )
  end

  defp build_tree_level(schemas, [], path) do
    schemas
    |> Enum.with_index()
    |> Enum.map(fn {schema, idx} ->
      {:schema, schema, Enum.join(path ++ ["s#{idx}"], ".")}
    end)
  end

  defp build_tree_level(schemas, [key | remaining_keys], path) do
    {with_key, without_key} = Enum.split_with(schemas, &Map.has_key?(&1.labels || %{}, key))

    grouped =
      with_key
      |> Enum.group_by(&Map.fetch!(&1.labels, key))
      |> Enum.sort_by(fn {value, _schemas} -> value end)
      |> Enum.with_index()
      |> Enum.map(fn {{value, group_schemas}, idx} ->
        node_path = path ++ [to_string(idx)]

        {:group,
         %{
           key: key,
           value: value,
           path: Enum.join(node_path, "."),
           count: length(group_schemas),
           children: build_tree_level(group_schemas, remaining_keys, node_path)
         }}
      end)

    if without_key == [] do
      grouped
    else
      node_path = path ++ [to_string(length(grouped))]

      grouped ++
        [
          {:group,
           %{
             key: key,
             value: "(no #{key})",
             missing?: true,
             path: Enum.join(node_path, "."),
             count: length(without_key),
             children: build_tree_level(without_key, remaining_keys, node_path)
           }}
        ]
    end
  end

  defp missing_chain_paths(socket, path) do
    case TreePaths.find_group(socket.assigns.labels_tree, path) do
      nil -> []
      group -> group |> TreePaths.missing_chain() |> elem(0)
    end
  end

  defp recursive_toggle(socket, path) do
    case recursive_scope(socket.assigns.labels_tree, path) do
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

  # A group acts on its own subtree; a schema row has no toggle of its own.
  defp recursive_scope(tree, path) do
    case TreePaths.find_group(tree, path) do
      nil -> :none
      group -> {path, group.children}
    end
  end

  defp child_group_paths(children) do
    Enum.flat_map(children, fn
      {:group, group} -> [group.path | child_group_paths(group.children)]
      _leaf -> []
    end)
  end

  defp apply_expanded(socket, expanded) do
    socket
    |> assign(:labels_expanded, expanded)
    |> notify_url_params()
  end

  ## The view in the URL

  # Read once: later renders carry the URL this component itself patched.
  defp maybe_read_url_params(%{assigns: %{view_initialized: true}} = socket, _params), do: socket

  defp maybe_read_url_params(socket, params) do
    group_by = params[@group_by_param]

    socket
    |> assign(:view_initialized, true)
    |> assign(:view_mode, if(params[@view_param] == "table", do: :table, else: :labels))
    |> assign(:group_by_keys, parse_comma_list(group_by))
    |> assign(:group_by_keys_initialized, is_binary(group_by))
    |> assign(:labels_expanded, MapSet.new(parse_comma_list(params[@expanded_param])))
  end

  defp parse_comma_list(nil), do: []
  defp parse_comma_list(@no_group_sentinel), do: []
  defp parse_comma_list(text), do: String.split(text, ",", trim: true)

  # The parent patches these into the URL; nil drops a param.
  defp notify_url_params(socket) do
    %{
      view_mode: view_mode,
      group_by_keys: keys,
      group_by_keys_initialized: initialized?,
      labels_expanded: expanded
    } = socket.assigns

    group_by =
      cond do
        not initialized? -> nil
        keys == [] -> @no_group_sentinel
        true -> Enum.join(keys, ",")
      end

    send(
      self(),
      {:pipelines_schemas_tab,
       {:url_params_changed,
        %{
          @view_param => if(view_mode == :table, do: "table"),
          @group_by_param => group_by,
          @expanded_param => expanded |> Enum.sort() |> Enum.join(",")
        }}}
    )

    socket
  end

  ## Saving

  defp save(socket, params) do
    %{tenant_id: tenant_id, current_user: user, editing: editing, labels: labels} =
      socket.assigns

    case SchemaForm.save(editing, params, labels, tenant_id, user, "SchemasTab") do
      {:ok, schema} ->
        socket
        |> assign(:editing, nil)
        |> assign(:form_error, nil)
        # An earlier refusal (a delete) no longer stands once something saved.
        |> assign(:error, nil)
        |> NotificationHelpers.notify_success("Schema #{schema.name} saved")
        |> load()

      {:error, field_errors, other} ->
        socket
        |> assign(:form_error, other)
        |> assign_form(params, field_errors)
    end
  end

  ## Deleting

  defp delete(socket, schema) do
    %{tenant_id: tenant_id, current_user: user} = socket.assigns

    case SchemaForm.delete(schema, tenant_id, user, "SchemasTab") do
      :ok ->
        socket
        |> assign(:error, nil)
        |> NotificationHelpers.notify_success("Schema #{schema.name} deleted")
        |> load()

      {:error, message} ->
        socket
        |> assign(:error, message)
        |> load()
    end
  end

  ## The Workbench

  defp open_editor(socket, schema_id) do
    key = SchemaItem.key(socket.assigns.tenant_id, schema_id)
    Workbench.open_or_queue(socket, key, tenant: :key)
  end

  ## Forms

  # The text's YAML problems marked in its editor when the text changed.
  defp push_diagnostics(socket, %{"source" => text}) do
    if text == socket.assigns.form[:source].value,
      do: socket,
      else: SchemaForm.check_source(socket, "pipelines-schema-body", text)
  end

  defp push_diagnostics(socket, _params), do: socket

  defp assign_form(socket, params, errors) do
    assign(socket, :form, to_form(params, as: :schema, errors: errors))
  end

  # The labels the form edits, and the new row emptied.
  defp assign_labels(socket, labels) do
    socket
    |> assign(:labels, labels)
    |> assign(:new_label, SchemaForm.empty_new_label())
  end

  ## Guards

  defp with_write(socket, action, fun) do
    %{write_access: access, current_user: user, tenant_id: tenant_id} = socket.assigns

    if PipelineWriteAccess.granted?(access) do
      {:noreply, fun.(socket)}
    else
      PipelineWriteAccess.log_refusal("SchemasTab #{action}", user, tenant_id, access)
      {:noreply, assign(socket, :error, PipelineWriteAccess.refusal_message(access, action))}
    end
  end

  defp with_schema(socket, id, action, fun) do
    case Enum.find(socket.assigns.schemas, &(&1.id == id)) do
      nil ->
        Logger.warning(
          "#{@log} no schema #{inspect(id)} to #{action} in tenant #{socket.assigns.tenant_id}"
        )

        socket |> assign(:error, "That schema is gone; the list is read again.") |> load()

      schema ->
        fun.(schema)
    end
  end

  defp user_id(%{id: id}), do: id
  defp user_id(_user), do: "nobody"

  ## Template helpers

  defp uses_of(:unknown, _name), do: :unknown
  defp uses_of(uses, name), do: Map.get(uses, name, [])

  defp unused_group_keys(available_keys, group_by_keys),
    do: Enum.reject(available_keys, &(&1 in group_by_keys))

  # A schema's labels in key order, without the ones the tree already
  # groups it by (`group_by_keys`; none in the table).
  defp sorted_labels(schema, group_by_keys) do
    (schema.labels || %{})
    |> Map.drop(group_by_keys)
    |> Enum.sort()
  end

  # A leaf carries only its own slice of the uses and its labels, so a
  # render re-sends only the leaves whose own entry changed.
  defp tree_entries(tree, expanded, uses, group_by_keys) do
    AlterneraExpandableTree.entries(
      tree,
      expanded,
      MapSet.new(),
      fn _group -> %{} end,
      fn schema, _expanded? ->
        %{uses: uses_of(uses, schema.name), labels: sorted_labels(schema, group_by_keys)}
      end
    )
  end

  ## Components

  attr :uses, :any, required: true, doc: "`:unknown`, or the schema's uses"

  defp uses_list(assigns) do
    ~H"""
    <%= case @uses do %>
      <% :unknown -> %>
        <span class="text-gray-500 dark:text-gray-300" title="The uses could not be read">
          ?
        </span>
      <% [] -> %>
        <span class="text-gray-500 dark:text-gray-300">Nothing</span>
      <% uses -> %>
        <ul class="space-y-0.5">
          <li :for={use <- uses} class="text-xs">
            <%= if use.kind in [:step, :parameter] do %>
              <.link
                navigate={~p"/pipelines/#{use.pipeline_id}/flow"}
                class="text-blue-700 dark:text-blue-300 hover:underline"
              >
                {use.pipeline_name}
              </.link>
              <span class="text-gray-500 dark:text-gray-300">
                {if use.kind == :step,
                  do: "step #{use.step}",
                  else: "parameter #{use.parameter}"}
              </span>
            <% else %>
              <span class="text-gray-500 dark:text-gray-300">
                {if use.kind == :definition, do: "API definition", else: "schema"}
              </span>
              <span class="font-mono">
                {if use.kind == :definition, do: use.definition_name, else: use.name}
              </span>
            <% end %>
          </li>
        </ul>
    <% end %>
    """
  end

  # The Tests list's label pills (its review panels'), `key: value`.
  attr :id, :string, required: true
  attr :labels, :list, required: true, doc: "`{key, value}` pairs in order"

  defp label_pills(assigns) do
    ~H"""
    <div :if={@labels != []} id={@id} class="flex flex-wrap items-center gap-1">
      <span
        :for={{key, value} <- @labels}
        title={"#{key}: #{value}"}
        class="alternera-pill alternera-pill-indigo inline-block max-w-[14rem] truncate px-1.5 text-[10px] font-normal"
      >
        <span class="opacity-70">{key}:</span> {value}
      </span>
    </div>
    """
  end

  attr :schema, :any, required: true
  attr :target, :any, required: true
  attr :tenant_id, :string, required: true
  attr :can_write, :boolean, required: true
  attr :history, :boolean, required: true

  defp row_buttons(assigns) do
    ~H"""
    <div class="flex justify-end gap-2">
      <%!-- The schema's versions (`Workbench.SchemaHistoryItem`), for
         everyone who may read the schema; restoring one asks for write
         access there. --%>
      <button
        :if={@history}
        type="button"
        id={"pipelines-schema-history-#{@schema.id}"}
        data-workbench-open={SchemaHistoryItem.key(@tenant_id, @schema.id)}
        class="alternera-btn alternera-btn-secondary alternera-btn-xs"
      >
        History
      </button>
      <button
        :if={@can_write}
        type="button"
        id={"pipelines-schema-edit-#{@schema.id}"}
        phx-click="edit"
        phx-value-id={@schema.id}
        phx-target={@target}
        class="alternera-btn alternera-btn-secondary alternera-btn-xs"
      >
        Edit
      </button>
      <button
        :if={@can_write}
        type="button"
        id={"pipelines-schema-delete-#{@schema.id}"}
        phx-click="delete"
        phx-value-id={@schema.id}
        phx-target={@target}
        data-confirm={"Delete the schema #{@schema.name}? Its revisions stay readable for the releases that pinned them."}
        class="alternera-btn alternera-btn-danger-outline alternera-btn-xs"
      >
        Delete
      </button>
    </div>
    """
  end

  ## Tree renderer (`AlterneraExpandableTree`)

  @doc false
  # A schema row: the table row's content and ids (one view is drawn at a
  # time), laid out as the Tests list's leaf row. It opens nothing, so it
  # has no chevron; a spacer keeps the name in line with the groups'.
  def tree_leaf(assigns) do
    ~H"""
    <div
      id={"pipelines-schema-#{@item.id}"}
      class="flex flex-wrap sm:flex-nowrap items-start justify-between gap-x-4 gap-y-1 px-3 py-2 hover:bg-gray-50 dark:hover:bg-gray-700/50 rounded transition-colors"
      style={"padding-left: #{@depth * 20 + 12}px"}
    >
      <div class="flex items-start gap-2 min-w-0 grow shrink basis-full sm:basis-0">
        <span class="w-3.5 flex-shrink-0" aria-hidden="true"></span>
        <div class="min-w-0 flex-1 space-y-0.5">
          <div class="flex items-center gap-2 flex-wrap">
            <span class="font-mono text-sm text-gray-900 dark:text-white truncate">
              {@item.name}
            </span>
            <span
              id={"pipelines-schema-revision-#{@item.id}"}
              class="text-xs text-gray-500 dark:text-gray-300 tabular-nums"
            >
              revision {@item.revision}
            </span>
            <.label_pills id={"pipelines-schema-labels-#{@item.id}"} labels={@state.labels} />
          </div>
          <div
            :if={@item.description not in [nil, ""]}
            class="text-xs text-gray-500 dark:text-gray-300 truncate"
            title={@item.description}
          >
            {@item.description}
          </div>
          <div
            id={"pipelines-schema-uses-#{@item.id}"}
            class="flex items-start gap-2 text-xs"
          >
            <span class="text-gray-500 dark:text-gray-300 flex-shrink-0">Used by</span>
            <.uses_list uses={@state.uses} />
          </div>
        </div>
      </div>
      <div
        :if={@ctx.can_write or @ctx.history}
        class="flex-shrink-0 basis-full sm:basis-auto"
      >
        <.row_buttons
          schema={@item}
          target={@ctx.myself}
          tenant_id={@ctx.tenant_id}
          can_write={@ctx.can_write}
          history={@ctx.history}
        />
      </div>
    </div>
    """
  end

  @doc false
  # No bulk actions on a group of schemas.
  def tree_node_actions(assigns), do: ~H""

  @doc false
  def tree_node_badges(assigns), do: ~H""

  ## Render

  @impl true
  def render(assigns) do
    ~H"""
    <div id="pipelines-schemas-tab" class="w-full space-y-6">
      <div class="flex justify-between items-start gap-4">
        <p class="text-sm text-gray-600 dark:text-gray-300">
          Stored JSON Schemas that a Validate JSON step refers to as <code class="font-mono text-xs">{SchemaForm.ref_text("<name>")}</code>.
        </p>
        <div class="flex items-center gap-2 shrink-0">
          <.alternera_button
            :if={@can_write}
            id="pipelines-schemas-new"
            variant="primary"
            size="sm"
            phx-click="new"
            phx-target={@myself}
          >
            <.icon name="hero-plus" class="w-3.5 h-3.5 mr-1" /> New schema
          </.alternera_button>
          <.help_link topic={:pipeline_schemas} />
        </div>
      </div>

      <.callout :if={@error} id="pipelines-schemas-error" kind={:error} size={:sm}>
        <div class="flex items-start justify-between gap-2">
          <span id="pipelines-schemas-error-text">{@error}</span>
          <button
            type="button"
            phx-click="dismiss_error"
            phx-target={@myself}
            class="alternera-icon-btn"
            aria-label="Dismiss"
          >
            <.icon name="hero-x-mark" class="w-4 h-4" />
          </button>
        </div>
      </.callout>

      <div>
        <%!-- View Mode Toggle & Organize By: the Tests list's. --%>
        <div
          :if={@schemas != []}
          id="pipelines-schemas-view-bar"
          class="flex flex-wrap items-center justify-between gap-y-2 mb-3"
        >
          <div :if={@view_mode == :labels} class="flex items-center gap-2 flex-wrap">
            <span class="text-sm text-gray-600 dark:text-gray-300">Organize by:</span>
            <%!-- The hook pushes `reorder_group_keys` to the page, which
                 hands it to this component. --%>
            <div
              id="pipelines-schemas-group-by-keys"
              phx-hook="SortableGroupBy"
              class="flex flex-wrap items-center gap-2"
            >
              <div
                :for={key <- @group_by_keys}
                id={"pipelines-schemas-group-key-#{key}"}
                class={[
                  "group-key-pill inline-flex items-center gap-1 px-2.5 py-1 text-xs font-medium rounded-full bg-blue-600 text-white whitespace-nowrap",
                  length(@group_by_keys) > 1 && "drag-handle cursor-grab"
                ]}
              >
                <.icon
                  :if={length(@group_by_keys) > 1}
                  name="hero-bars-2"
                  class="w-3 h-3 opacity-60"
                />
                {key}
                <button
                  type="button"
                  phx-click="remove_group_key"
                  phx-target={@myself}
                  phx-value-key={key}
                  class="hover:bg-blue-800 rounded-full p-0.5 cursor-pointer"
                  title={"Remove grouping by #{key}"}
                >
                  <.icon name="hero-x-mark" class="w-3 h-3" />
                </button>
              </div>
            </div>
            <%= if unused_group_keys(@available_label_keys, @group_by_keys) != [] do %>
              <form
                id="pipelines-schemas-add-group-key-form"
                phx-change="add_group_key_select"
                phx-target={@myself}
                class="inline"
              >
                <select name="key" aria-label="Add a grouping level" class="alternera-input-xs">
                  <option value="">+ Add level</option>
                  <option
                    :for={key <- unused_group_keys(@available_label_keys, @group_by_keys)}
                    value={key}
                  >
                    {key}
                  </option>
                </select>
              </form>
            <% end %>
            <%!-- Keyboard-reachable counterpart to Alt-clicking a chevron. --%>
            <button
              :if={MapSet.size(@labels_expanded) > 0}
              id="pipelines-schemas-collapse-all"
              type="button"
              phx-click="collapse_all_labels_nodes"
              phx-target={@myself}
              title="Collapse every group in the tree"
              class="alternera-btn alternera-btn-secondary alternera-btn-xs gap-1"
            >
              <.icon name="hero-chevron-double-up" class="w-3.5 h-3.5" /> Collapse all
            </button>
          </div>
          <div :if={@view_mode != :labels}></div>

          <div class="flex items-center gap-2">
            <.view_toggle mode={@view_mode} target={@myself} id_prefix="pipelines-schemas-view" />
          </div>
        </div>

        <%= cond do %>
          <% @schemas == [] -> %>
            <div id="pipelines-schemas-card" class="alternera-card">
              <div id="pipelines-schemas-empty" class="p-6">
                <.alternera_empty_state
                  message="No schemas"
                  description={
                    if @can_write,
                      do:
                        "Store a JSON Schema here once and refer to it from every Validate JSON step that checks that shape.",
                      else: "This tenant has no stored schemas. Tenant admins add them here."
                  }
                  icon="hero-document-check"
                />
              </div>
            </div>
          <% @view_mode == :labels -> %>
            <div
              id="pipelines-schemas-tree"
              phx-hook="TreeRecursiveToggle"
              class="space-y-1"
            >
              <.alternera_expandable_tree
                entries={tree_entries(@labels_tree, @labels_expanded, @uses, @group_by_keys)}
                renderer={__MODULE__}
                ctx={
                  %{
                    myself: @myself,
                    can_write: @can_write,
                    history: @history?,
                    tenant_id: @tenant_id
                  }
                }
                target={@myself}
                id_prefix="pipelines-schemas-tree"
              />
            </div>
          <% true -> %>
            <div id="pipelines-schemas-card" class="alternera-card">
              <div class="overflow-x-auto">
                <table id="pipelines-schemas-table" class="alternera-table text-sm">
                  <thead>
                    <tr>
                      <th>Name</th>
                      <th>Description</th>
                      <th>Labels</th>
                      <th class="text-right">Revision</th>
                      <th>Used by</th>
                      <th :if={@can_write or @history?}><span class="sr-only">Actions</span></th>
                    </tr>
                  </thead>
                  <tbody>
                    <tr :for={schema <- @schemas} id={"pipelines-schema-#{schema.id}"}>
                      <td class="font-mono whitespace-nowrap">{schema.name}</td>
                      <td class="min-w-[12rem] text-gray-700 dark:text-gray-200">
                        {schema.description}
                      </td>
                      <td>
                        <.label_pills
                          id={"pipelines-schema-labels-#{schema.id}"}
                          labels={sorted_labels(schema, [])}
                        />
                      </td>
                      <td
                        id={"pipelines-schema-revision-#{schema.id}"}
                        class="text-right tabular-nums"
                      >
                        {schema.revision}
                      </td>
                      <td id={"pipelines-schema-uses-#{schema.id}"} class="min-w-[12rem]">
                        <.uses_list uses={uses_of(@uses, schema.name)} />
                      </td>
                      <td :if={@can_write or @history?} class="whitespace-nowrap text-right">
                        <.row_buttons
                          schema={schema}
                          target={@myself}
                          tenant_id={@tenant_id}
                          can_write={@can_write}
                          history={@history?}
                        />
                      </td>
                    </tr>
                  </tbody>
                </table>
              </div>
            </div>
        <% end %>
      </div>

      <.alternera_modal
        :if={@can_write and not @workbench?}
        id="pipelines-schema-modal"
        show={@editing != nil}
        title={if @editing == :new, do: "New schema", else: "Edit schema"}
        on_cancel="cancel"
        on_cancel_target={@myself}
        size="lg"
      >
        <:body>
          <.form
            for={@form}
            id="pipelines-schema-form"
            phx-change="validate"
            phx-submit="save"
            phx-target={@myself}
            class="space-y-4"
          >
            <SchemaForm.fields
              form={@form}
              editing={@editing}
              labels={@labels}
              new_label={@new_label}
              names={Enum.map(@schemas, & &1.name)}
              form_error={@form_error}
              target={@myself}
            />
          </.form>
        </:body>
        <:actions>
          <.alternera_button
            id="pipelines-schema-cancel"
            type="button"
            variant="secondary"
            phx-click="cancel"
            phx-target={@myself}
          >
            Cancel
          </.alternera_button>
          <.alternera_button
            id="pipelines-schema-save"
            type="submit"
            variant="primary"
            form="pipelines-schema-form"
          >
            Save
          </.alternera_button>
        </:actions>
      </.alternera_modal>
    </div>
    """
  end
end
