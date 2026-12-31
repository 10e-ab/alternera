defmodule AlterneraWeb.Workbench.SchemaItem do
  @moduledoc """
  A stored JSON Schema's editor as a Workbench item
  (`AlterneraWeb.Workbench.Item`): one schema in one tab, opened from
  its API definition's Schemas sub-tab (`Workbench.ApiDefinitionItem`) or
  the APIs tab's schemas outside a definition
  (`PipelinesLive.ApiDefinitionsTab`).

  ## Keys

    * `"schema:<tenant id>:<schema id>"`: a saved schema;
    * `"schema:<tenant id>:new"`: a schema not created yet, which becomes
      the saved schema's key in place when it is created (`{:rekey, key}`);
    * `"schema:<tenant id>:new:<namespace>"` (the namespace URL-encoded):
      a new schema of the definition with that namespace, the namespace
      fixed and the user typing the short name after it.

  Above the form, the API definition that owns the schema (the one whose
  namespace its name is under, `SchemaForm.owner/3`) is a link that opens
  its tab; a name stored before names took a namespace says it is not in a
  definition.

  The tenant is in the key, as in `Workbench.ReverseSiteItem`, and the tab
  opens with `tenant: :key`; `load/2` reads the schema and the names of the
  tenant's schemas (which a body's `$ref` may take) as the signed-in user,
  so the resource policies decide what it may see and write.

  ## The tab

  The form's params, its labels and the new label row are the tab's state,
  kept by the component, which sends `{:schema_item, key, state, effects}`
  to the Workbench after every change (`handle_info/3`); switching to
  another tab and back keeps unsaved edits. The inputs are the modal's
  (`PipelinesLive.SchemaForm.fields/1`), their ids under the pane's
  `Workbench.dom_prefix/1`. The JSON Schema's YAML code editor fills the tab's
  height (`fill`): a flex column from the item's root down hands it what
  the fields above leave, and `app.css` gives the frame all the height it
  may have (`data-schema-fill`), as it does for Replay. Save (the footer,
  or Enter in a field) writes
  through `SchemaForm.save/6`; a refusal shows each field's message under
  its field and any other in the error callout. Delete acts at once and
  closes the tab; the resource's refusal (the schema is in use) is a toast.

  Close with unsaved changes asks first (`request_close/1`). Every write
  tells the pages listing the tenant's schemas
  (`SchemaRegistry.saved/1`, which the resource calls).
  """

  use AlterneraWeb, :live_component

  @behaviour AlterneraWeb.Workbench.Item

  require Logger

  alias Alternera.Pipelines.ApiDefinitions
  alias Alternera.Pipelines.Schema
  alias AlterneraWeb.PipelinesLive.SchemaForm
  alias AlterneraWeb.PipelineWriteAccess
  alias AlterneraWeb.Workbench
  alias AlterneraWeb.Workbench.ApiDefinitionItem
  alias AlterneraWeb.Workbench.EditorActions
  alias AlterneraWeb.Workbench.SchemaHistoryItem

  @log "[Workbench.SchemaItem]"

  # ---- Keys ------------------------------------------------------------------

  @doc """
  The key of `schema_id`'s tab in `tenant_id`; `:new` for a schema not
  created yet, `{:new, namespace}` for a new one under `namespace`.
  """
  @spec key(String.t(), String.t() | :new | {:new, String.t()}) :: String.t()
  def key(tenant_id, :new), do: "schema:#{tenant_id}:new"

  def key(tenant_id, {:new, namespace}),
    do: "schema:#{tenant_id}:new:#{URI.encode_www_form(namespace)}"

  def key(tenant_id, schema_id), do: "schema:#{tenant_id}:#{schema_id}"

  # ---- Item ------------------------------------------------------------------

  @impl Workbench.Item
  def type, do: "schema"

  # An editor: its frame is pinned from the first tab (`Tabs`).
  @impl Workbench.Item
  def pins_frame?, do: true

  @impl Workbench.Item
  def valid_id?(id), do: parse_id(id) != :error

  defp parse_id(id) do
    case String.split(id, ":") do
      [tenant_id, "new"] ->
        if uuid?(tenant_id), do: {tenant_id, :new}, else: :error

      [tenant_id, "new", namespace] ->
        namespace = URI.decode_www_form(namespace)

        if uuid?(tenant_id) and String.trim(namespace) != "",
          do: {tenant_id, {:new, namespace}},
          else: :error

      [tenant_id, schema_id] ->
        if uuid?(tenant_id) and uuid?(schema_id), do: {tenant_id, schema_id}, else: :error

      _other ->
        :error
    end
  end

  defp uuid?(id), do: match?({:ok, _uuid}, Ecto.UUID.cast(id))

  @impl Workbench.Item
  def path(id) do
    case parse_id(id) do
      {tenant_id, :new} ->
        {"/pipelines/schemas/new", tenant_id: tenant_id}

      {tenant_id, {:new, namespace}} ->
        {"/pipelines/schemas/new", namespace: namespace, tenant_id: tenant_id}

      {tenant_id, schema_id} ->
        {"/pipelines/schemas/#{schema_id}", tenant_id: tenant_id}
    end
  end

  @impl Workbench.Item
  def load(id, %{current_user: current_user}) do
    {tenant_id, schema_id} = parse_id(id)

    case read_schema(schema_id, tenant_id, current_user) do
      {:ok, schema} ->
        {:ok, new_state(tenant_id, schema, current_user, new_namespace(schema_id))}

      {:error, :not_found} ->
        {:error, "schema #{schema_id} not found in tenant #{tenant_id}"}

      {:error, error} ->
        {:error, "schema #{schema_id} not readable in tenant #{tenant_id} (#{inspect(error)})"}
    end
  end

  defp read_schema(:new, _tenant_id, _current_user), do: {:ok, nil}
  defp read_schema({:new, _namespace}, _tenant_id, _current_user), do: {:ok, nil}

  defp read_schema(schema_id, tenant_id, current_user),
    do: SchemaForm.get(schema_id, tenant_id, current_user)

  defp new_namespace({:new, namespace}), do: namespace
  defp new_namespace(_schema_id), do: nil

  @impl Workbench.Item
  def key(%{tenant_id: tenant_id, schema: nil, namespace: namespace}) when is_binary(namespace),
    do: key(tenant_id, {:new, namespace})

  def key(%{tenant_id: tenant_id, schema: nil}), do: key(tenant_id, :new)
  def key(%{tenant_id: tenant_id, schema: schema}), do: key(tenant_id, schema.id)

  @impl Workbench.Item
  def title(%{schema: nil, namespace: namespace}) when is_binary(namespace),
    do: "New schema in #{namespace}"

  def title(%{schema: nil}), do: "New schema"
  def title(%{schema: schema}), do: schema.name

  @impl Workbench.Item
  def heading(%{schema: nil, namespace: namespace}) when is_binary(namespace),
    do: "New schema in #{namespace}"

  def heading(%{schema: nil}), do: "New schema"
  def heading(%{schema: schema}), do: "Schema · " <> schema.name

  @impl Workbench.Item
  def request_close(%{state: state}) do
    if dirty?(state), do: {:ask, %{state | close_warning: true}}, else: :close
  end

  @impl Workbench.Item
  def closing?(state), do: state.close_warning

  @impl Workbench.Item
  def deactivate(%{state: state}), do: %{state | close_warning: false}

  # The component's change: the tab's next state and what the Workbench does.
  @impl Workbench.Item
  def handle_info({:schema_item, key, state, effects}, %{key: key}, _ctx),
    do: {:ok, state, effects}

  # The History sub-tab's restore (`VersionHistory`, embedded): the schema
  # read again, as a save reads it, on the History sub-tab still.
  # With unsaved changes on the Schema sub-tab they stay, and the tab says
  # what happened: Discard shows the restored schema (its Save would be
  # refused as saved elsewhere).
  def handle_info({:version_restored, id}, %{state: %{schema: %{id: id}} = state}, ctx) do
    if dirty?(state),
      do:
        {:ok,
         %{
           state
           | error:
               "The schema was restored, and your unsaved changes are kept. Discard shows " <>
                 "the restored schema; Save would be refused as saved elsewhere."
         }, [{:notify, :success, "Schema #{state.schema.name} restored"}]},
      else: restored(state, id, ctx)
  end

  def handle_info({:version_restore_failed, id}, %{state: %{schema: %{id: id}} = state}, _ctx),
    do: {:ok, state, [{:notify, :error, "Failed to restore the schema #{state.schema.name}"}]}

  def handle_info({:version_restore_refused, id}, %{state: %{schema: %{id: id}} = state}, _ctx),
    do:
      {:ok, state,
       [{:notify, :error, PipelineWriteAccess.refusal_message(state.write_access, "restore")}]}

  def handle_info(_message, _tab, _ctx), do: :unhandled

  defp restored(state, id, ctx) do
    case SchemaForm.get(id, state.tenant_id, ctx.current_user) do
      {:ok, schema} ->
        fresh = %{new_state(state.tenant_id, schema, ctx.current_user) | view: "history"}
        {:ok, fresh, [{:notify, :success, "Schema #{schema.name} restored"}]}

      {:error, error} ->
        Logger.error("#{@log} schema #{id} restored, but not read again: #{inspect(error)}")
        {:ok, state, [{:notify, :success, "Schema #{state.schema.name} restored"}]}
    end
  end

  @doc """
  The footer: Save (with Discard while there are unsaved changes), or the
  question Close asks while the tab has unsaved changes. The frame's Close
  is beside it.
  """
  attr :state, :map, required: true
  attr :target, :string, required: true
  attr :pane, :any, required: true, doc: "the pane it is in (`Workbench.pane_id/2`)"

  @impl Workbench.Item
  def actions(assigns) do
    # Called as a function with a plain map (`WorkbenchLive`), not as a
    # component: no change tracking to keep.
    assigns =
      Map.merge(assigns, %{
        id_prefix: Workbench.pane_id("wb-schema", assigns.pane),
        dirty?: dirty?(assigns.state)
      })

    # One row: the footer lays its children out right to left
    # (`flex-row-reverse`), with Close after them.
    ~H"""
    <div
      :if={@state.close_warning}
      id={@id_prefix <> "-close-warning"}
      role="alertdialog"
      class="flex flex-wrap items-center gap-2"
    >
      <span id={@id_prefix <> "-close-question"} class="text-sm text-gray-700 dark:text-gray-300">
        Discard your unsaved changes?
      </span>
      <button
        type="button"
        id={@id_prefix <> "-keep-editing"}
        phx-click="keep_editing"
        phx-target={@target}
        class="alternera-btn alternera-btn-secondary w-full sm:w-auto"
      >
        Keep editing
      </button>
      <button
        type="button"
        id={@id_prefix <> "-discard-close"}
        phx-click="discard_and_close"
        phx-target={@target}
        class="alternera-btn alternera-btn-danger w-full sm:w-auto"
      >
        Discard and close
      </button>
    </div>
    <EditorActions.editor_actions
      :if={not @state.close_warning}
      id_prefix={@id_prefix}
      target={@target}
      dirty?={@dirty?}
      saved?={@state.schema != nil}
      can_save?={true}
      save_label={if(@state.schema, do: "Save", else: "Create schema")}
    >
      <%!-- Delete in the footer, not a section of the form: the text keeps
           the height. Refused while a step or another schema refers to
           the schema; its revisions stay readable for the releases that
           pinned them. --%>
      <.alternera_button
        :if={@state.schema}
        id={@id_prefix <> "-delete"}
        variant="danger-outline"
        phx-click="delete"
        phx-target={@target}
        title="Delete the schema (refused while a step or another schema refers to it)"
        data-confirm={"Delete the schema #{@state.schema.name}? Its revisions stay readable for the releases that pinned them."}
        class="w-full sm:w-auto"
      >
        <.icon name="hero-trash" class="mr-1 h-4 w-4" /> Delete
      </.alternera_button>
    </EditorActions.editor_actions>
    """
  end

  # ---- State -----------------------------------------------------------------

  # Everything the editor shows, read as `current_user` in `tenant_id`;
  # `namespace` is a new schema's fixed one (nil for a saved schema, or a
  # new one named in full).
  defp new_state(tenant_id, schema, current_user, namespace \\ nil) do
    params = if schema, do: SchemaForm.params_of(schema), else: SchemaForm.blank_params()
    labels = if schema, do: schema.labels || %{}, else: %{}
    namespace = if schema, do: nil, else: namespace

    owner_namespace =
      if schema, do: ApiDefinitions.namespace_of(schema.name), else: namespace

    %{
      tenant_id: tenant_id,
      schema: schema,
      namespace: namespace,
      owner_namespace: owner_namespace,
      owner: owner(owner_namespace, tenant_id, current_user),
      params: params,
      labels: labels,
      new_label: SchemaForm.empty_new_label(),
      saved_params: params,
      saved_labels: labels,
      field_errors: [],
      error: nil,
      close_warning: false,
      names: SchemaForm.names(tenant_id, current_user),
      # Schema or History (a saved schema's versions, with version history
      # licensed), and the access History's restores ask for.
      view: "schema",
      write_access: PipelineWriteAccess.check(current_user, tenant_id)
    }
  end

  # The owning definition, or `:unknown` when it could not be read
  # (`SchemaForm.owner/3` logged it).
  defp owner(namespace, tenant_id, current_user) do
    case SchemaForm.owner(namespace, tenant_id, current_user) do
      {:ok, definition} -> definition
      :error -> :unknown
    end
  end

  @form_keys ~w(name description source)

  defp dirty?(state) do
    Map.take(state.params, @form_keys) != Map.take(state.saved_params, @form_keys) or
      state.labels != state.saved_labels or
      String.trim(state.new_label["key"]) != ""
  end

  # ---- Component -------------------------------------------------------------

  @impl Phoenix.LiveComponent
  def update(assigns, socket) do
    %{tab: tab, current_user: current_user} = assigns

    {:ok,
     socket
     |> assign(:key, tab.key)
     |> assign(:pane, assigns[:pane] || 0)
     |> assign(:state, tab.state)
     |> assign(:current_user, current_user)
     |> assign(:dom_prefix, Workbench.dom_prefix(assigns[:pane] || 0))}
  end

  @impl Phoenix.LiveComponent
  def handle_event("change", %{"schema" => params} = form_params, socket) do
    socket
    |> push_diagnostics(params)
    |> push_state(take_form(socket.assigns.state, params, form_params))
  end

  # JSON pasted into the text's editor, as YAML (`data-paste-json`).
  def handle_event("convert_json", %{"text" => text}, socket) do
    {:reply, SchemaForm.convert_json(text, "SchemaItem"), socket}
  end

  # The text's Format button (`data-format-yaml`): the text formatted,
  # which the editor puts in as an edit.
  def handle_event("format_yaml", %{"text" => text}, socket) do
    {:reply, SchemaForm.format_yaml(text, "SchemaItem"), socket}
  end

  # Enter in a field submits the form, with what it holds.
  def handle_event("save", %{"schema" => params} = form_params, socket) do
    save(socket, take_form(socket.assigns.state, params, form_params))
  end

  # The footer's Save: what the form last posted.
  def handle_event("save", _params, socket), do: save(socket, socket.assigns.state)

  def handle_event("add_label", _params, socket) do
    state = socket.assigns.state

    case String.trim(state.new_label["key"]) do
      "" ->
        {:noreply, socket}

      _key ->
        push_state(socket, %{
          state
          | labels: SchemaForm.put_label(state.labels, state.new_label),
            new_label: SchemaForm.empty_new_label()
        })
    end
  end

  def handle_event("remove_label", %{"key" => key}, socket) do
    state = socket.assigns.state
    push_state(socket, %{state | labels: Map.delete(state.labels, key)})
  end

  # Discard loads the schema as it is saved now, which may be a save made
  # elsewhere since the tab opened (the refusal of a stale save says so).
  def handle_event("discard", _params, socket) do
    %{state: state, current_user: user} = socket.assigns

    case SchemaForm.get(state.schema.id, state.tenant_id, user) do
      {:ok, schema} ->
        push_state(socket, new_state(state.tenant_id, schema, user))

      {:error, error} ->
        Logger.error(
          "#{@log} schema #{state.schema.id} of tenant #{state.tenant_id} not reloaded: " <>
            inspect(error)
        )

        push_state(socket, %{
          state
          | params: state.saved_params,
            labels: state.saved_labels,
            new_label: SchemaForm.empty_new_label(),
            field_errors: [],
            error: "The saved schema could not be read again; this shows it as the tab opened it."
        })
    end
  end

  def handle_event("keep_editing", _params, socket),
    do: push_state(socket, %{socket.assigns.state | close_warning: false})

  def handle_event("discard_and_close", _params, socket),
    do: push_state(socket, socket.assigns.state, [:close])

  def handle_event("delete", _params, socket) do
    %{state: %{schema: %Schema{} = schema, tenant_id: tenant_id} = state, current_user: user} =
      socket.assigns

    case SchemaForm.delete(schema, tenant_id, user, "SchemaItem") do
      :ok ->
        push_state(socket, state, [{:notify, :success, "Schema #{schema.name} deleted"}, :close])

      {:error, message} ->
        push_state(socket, state, [{:notify, :error, message}])
    end
  end

  def handle_event("select_view", %{"tab" => view}, socket) when view in ["schema", "history"],
    do: push_state(socket, Map.put(socket.assigns.state, :view, view))

  def handle_event(event, params, socket) do
    Logger.warning(
      "#{@log} Ignoring #{inspect(event)} (#{inspect(params)}): the schema tab does not offer it"
    )

    {:noreply, socket}
  end

  # The editor's YAML problems, read in a task (`SchemaForm.check_source/4`).
  @impl true
  def handle_async({:source_diagnostics, id}, result, socket),
    do: {:noreply, SchemaForm.push_diagnostics(socket, id, result)}

  # The text's YAML problems marked in its editor when the text changed.
  defp push_diagnostics(socket, %{"source" => text}) do
    if text == socket.assigns.state.params["source"] do
      socket
    else
      SchemaForm.check_source(socket, socket.assigns.dom_prefix <> "pipelines-schema-body", text)
    end
  end

  defp push_diagnostics(socket, _params), do: socket

  # The posted form into the state; a change clears the last refusal.
  defp take_form(state, params, form_params) do
    %{
      state
      | params: Map.merge(state.params, Map.take(params, @form_keys)),
        labels: SchemaForm.labels_from_params(form_params, state.labels),
        new_label: SchemaForm.new_label_from_params(form_params),
        field_errors: [],
        error: nil
    }
  end

  # The tab's next state, and what the Workbench does with it.
  defp push_state(socket, state, effects \\ []) do
    send(self(), {:schema_item, socket.assigns.key, state, effects})
    {:noreply, assign(socket, :state, state)}
  end

  # ---- Save ----

  defp save(socket, state) do
    %{current_user: user} = socket.assigns
    # A pair typed into the new row and not yet added goes with the save.
    labels = SchemaForm.put_label(state.labels, state.new_label)
    editing = state.schema || :new
    params = params_to_save(state)

    case SchemaForm.save(editing, params, labels, state.tenant_id, user, "SchemaItem") do
      {:ok, schema} ->
        fresh = new_state(state.tenant_id, schema, user)

        effects =
          [{:notify, :success, "Schema #{schema.name} saved"}] ++
            if(is_nil(state.schema), do: [{:rekey, key(fresh)}], else: [])

        push_state(socket, fresh, effects)

      {:error, field_errors, other} ->
        push_state(socket, %{
          state
          | labels: labels,
            new_label: SchemaForm.empty_new_label(),
            field_errors: field_errors,
            error: other
        })
    end
  end

  # A new schema under a fixed namespace is saved by its whole name.
  defp params_to_save(%{schema: nil, namespace: namespace, params: params})
       when is_binary(namespace),
       do: Map.put(params, "name", SchemaForm.full_name(namespace, params["name"]))

  defp params_to_save(state), do: state.params

  # ---- Render ----------------------------------------------------------------

  @impl Phoenix.LiveComponent
  def render(assigns) do
    assigns =
      assign(
        assigns,
        :form,
        to_form(assigns.state.params, as: :schema, errors: assigns.state.field_errors)
      )

    ~H"""
    <%!-- data-schema-fill: app.css gives the frame all the height it may
         have, as for Replay, and the column below hands what the fields
         leave to the JSON Schema editor. --%>
    <div
      id={Workbench.item_dom_id(@key, @pane)}
      data-workbench-item={@key}
      data-schema-fill
      class="flex min-h-full flex-col text-sm"
    >
      <.alternera_tabs
        :if={history?(@state)}
        id={@dom_prefix <> "pipelines-schema-tabs"}
        active={view(@state)}
        on_change="select_view"
        target={@myself}
        size="sm"
        class="mb-3 shrink-0"
      >
        <:tab id="schema" label="Schema" />
        <:tab id="history" label="History" />
      </.alternera_tabs>

      <%!-- The schema's versions (`SchemaHistoryItem`, embedded): a
           sub-tab, as a pipeline's History is. --%>
      <div
        :if={history?(@state) and view(@state) == "history"}
        id={@dom_prefix <> "pipelines-schema-history"}
      >
        <.live_component
          module={SchemaHistoryItem}
          id={@dom_prefix <> "pipelines-schema-history-panel"}
          tab={
            %{
              key: SchemaHistoryItem.key(@state.tenant_id, @state.schema.id),
              state:
                SchemaHistoryItem.embedded_state(
                  @state.tenant_id,
                  @state.schema,
                  Map.get(@state, :write_access, :unknown)
                )
            }
          }
          current_user={@current_user}
          embedded
        />
      </div>

      <.form
        :if={view(@state) == "schema"}
        for={@form}
        id={@dom_prefix <> "pipelines-schema-form"}
        phx-change="change"
        phx-submit="save"
        phx-target={@myself}
        class="flex flex-1 flex-col gap-4"
      >
        <%!-- A new schema's owner above the form; a saved one's leads its
             line of facts (`SchemaForm.fields`'s `lead`). --%>
        <.owner_line
          :if={is_nil(@state.schema)}
          id={@dom_prefix <> "pipelines-schema-owner"}
          tenant_id={@state.tenant_id}
          namespace={@state.owner_namespace}
          owner={@state.owner}
        />

        <SchemaForm.fields
          form={@form}
          editing={@state.schema || :new}
          labels={@state.labels}
          new_label={@state.new_label}
          names={@state.names}
          form_error={@state.error}
          dom_prefix={@dom_prefix}
          target={@myself}
          namespace={@state.namespace}
          fill
        >
          <:lead>
            <.owner_line
              id={@dom_prefix <> "pipelines-schema-owner"}
              tenant_id={@state.tenant_id}
              namespace={@state.owner_namespace}
              owner={@state.owner}
            />
          </:lead>
        </SchemaForm.fields>
      </.form>
    </div>
    """
  end

  defp view(state), do: Map.get(state, :view, "schema")

  # A saved schema's History sub-tab, with version history licensed.
  defp history?(state),
    do: state.schema != nil and Alternera.Licensing.feature_enabled?(:version_history)

  # Which API definition owns the schema: a link that opens its tab, the
  # namespace when it has no definition (yet: a new schema's save makes
  # one), or none for a name without a namespace.
  attr :id, :string, required: true
  attr :tenant_id, :string, required: true
  attr :namespace, :string, default: nil
  attr :owner, :any, required: true, doc: "the definition, nil, or `:unknown`"

  defp owner_line(assigns) do
    ~H"""
    <p id={@id} class="shrink-0 text-sm text-gray-500 dark:text-gray-300">
      <%= cond do %>
        <% is_nil(@namespace) -> %>
          <span id={@id <> "-none"}>Not in an API definition: its name has no namespace.</span>
        <% @owner == :unknown -> %>
          In namespace <span class="font-mono">{@namespace}</span>; its API definition could not be read.
        <% is_nil(@owner) -> %>
          In namespace <span class="font-mono">{@namespace}</span>, which has no API definition yet.
        <% true -> %>
          API definition
          <.item_link
            id={@id <> "-link"}
            item={ApiDefinitionItem.key(@tenant_id, @owner.id)}
            class="text-blue-700 dark:text-blue-300 hover:underline"
          >
            {@owner.name}
          </.item_link>
          <span class="text-xs">
            (namespace <span class="font-mono">{@namespace}</span>)
          </span>
      <% end %>
    </p>
    """
  end
end
