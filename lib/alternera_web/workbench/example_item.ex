defmodule AlterneraWeb.Workbench.ExampleItem do
  @moduledoc """
  One API example (`Alternera.Pipelines.ApiExample`, a scenario of an
  operation) as a Workbench item (`AlterneraWeb.Workbench.Item`),
  opened from its definition's Examples and Drift sub-tabs
  (`Workbench.ApiDefinitionItem`).

  ## Keys

    * `"example:<tenant id>:<example id>"`: a saved example;
    * `"example:<tenant id>:new:<definition id>:<operation>"` (the
      operation URL-encoded): a new example of that operation, which
      becomes the saved example's key in place when it is created
      (`{:rekey, key}`).

  The tenant is in the key, as in `Workbench.SchemaItem`, and the tab
  opens with `tenant: :key`; `load/2` reads the example and its definition
  as the signed-in user, so the resource policies decide what it may see
  and write.

  ## The tab

  At the top, the operation (a link that opens the definition's tab), the
  key (a field for whoever may write: typed for a new example, changed to
  rename a saved one, from `[A-Za-z0-9._-]`; text for a reader), and the
  saved summary and description. Then the scenario's YAML in the shared code
  editor (the LuaEditor hook in its `yaml` language), filling the tab's
  height; a new example starts from values made from its operation's
  schemas (`ApiDefinitions.ExampleGenerate`): every path parameter and
  each required one, the request body and the first success status (only
  the parameters, with empty values, and the media types when the
  definition does not compile). Under it, for the saved text (`ApiExamples.Listing`):
  what the document no longer has of it (a detached example, whose body
  save is refused until it fits again), the values that do not fit their
  schemas (a warning, never a refusal), and what Try could not fill in.

  The text and the typed key are the tab's state, sent as
  `{:example_item, key, state, effects}` after every change, so switching
  tabs keeps unsaved edits. The footer's Save writes the text with
  `expected_updated_at` (a save made elsewhere since refuses it; Discard
  reads it again), and the key with it when it was changed: a changed key
  is checked as a new one's, one left alone never is, so an imported
  example whose key is outside the rule still saves its text. A key
  another example of the operation has is refused under the field. **Try** opens the saved example's Replay tab
  (`Workbench.ReplayItem`, `"replay:example:<id>"`), disabled while the
  text or the key has unsaved changes; Delete asks first and closes the tab. Close
  with unsaved changes asks first. A definition, example or registry
  schema saved elsewhere reads the definition again, and the example too
  while the tab has no unsaved changes, so the checks stay current.
  Readers see the text without Save or Delete; Try needs the role that
  may create tests, which the Replay tab checks itself.
  """

  use AlterneraWeb, :live_component

  @behaviour AlterneraWeb.Workbench.Item

  require Logger

  alias Alternera.ErrorMessage
  alias Alternera.Pipelines.ApiDefinitions.ExampleGenerate
  alias Alternera.Pipelines.ApiDefinitions.Examples
  alias Alternera.Pipelines.ApiExample
  alias Alternera.Pipelines.ApiExamples.Listing
  alias Alternera.Pipelines.ApiExamples.SaveAs
  alias Alternera.Pipelines.YamlSource
  alias AlterneraWeb.Components.EditorFind
  alias AlterneraWeb.PipelinesLive.ApiDefinitionForm
  alias AlterneraWeb.PipelinesLive.SchemaForm
  alias AlterneraWeb.PipelineWriteAccess
  alias AlterneraWeb.Workbench
  alias AlterneraWeb.Workbench.ApiDefinitionItem
  alias AlterneraWeb.Workbench.EditorActions
  alias AlterneraWeb.Workbench.ReplayItem

  @log "[Workbench.ExampleItem]"
  @new_summary "What this scenario shows"

  # ---- Keys ------------------------------------------------------------------

  @doc """
  The key of `example_id`'s tab in `tenant_id`, or with `{:new,
  definition_id, operation}` a new example of that operation.
  """
  @spec key(String.t(), String.t() | {:new, String.t(), String.t()}) :: String.t()
  def key(tenant_id, {:new, definition_id, operation}),
    do: "example:#{tenant_id}:new:#{definition_id}:#{URI.encode_www_form(operation)}"

  def key(tenant_id, example_id), do: "example:#{tenant_id}:#{example_id}"

  @doc """
  **Save as example** of `request` (`ApiExamples.SaveAs.request/0`: the
  request with its response) in `tenant_id`, as `user`: the definition and
  operation it is for are found, and a new example's tab of that operation
  opens filled in from it, unsaved, listing what was left out. `{:error,
  reason}` says why none could open (no definition for the host, no
  operation, no Workbench).
  """
  @spec open_from(Phoenix.LiveView.Socket.t(), String.t(), term(), SaveAs.request()) ::
          :ok | {:error, String.t()}
  def open_from(socket, tenant_id, user, request) do
    with {:ok, found} <- SaveAs.find(tenant_id, user, request) do
      key = key(tenant_id, {:new, found.definition.id, found.operation})

      # The tab is sent what to fill in with, so it has to be there.
      # credo:disable-for-next-line Alternera.Credo.Check.ItemLink
      with :ok <- Workbench.open(socket, key),
           :ok <-
             Workbench.send_item(socket, key, {:fill_from_exchange, found.body, found.left_out}) do
        :ok
      else
        # The one refusal both give: the page has no Workbench (yet).
        {:error, :not_running} ->
          Logger.warning("#{@log} could not open #{key} to save as example: no Workbench")
          {:error, "The Workbench is not open on this page"}
      end
    end
  end

  # ---- Item ------------------------------------------------------------------

  @impl Workbench.Item
  def type, do: "example"

  # An editor: its frame is pinned from the first tab (`Tabs`).
  @impl Workbench.Item
  def pins_frame?, do: true

  @impl Workbench.Item
  def valid_id?(id), do: parse_id(id) != :error

  defp parse_id(id) do
    case String.split(id, ":") do
      [tenant_id, "new", definition_id, operation] ->
        operation = URI.decode_www_form(operation)

        if uuid?(tenant_id) and uuid?(definition_id) and operation != "",
          do: {tenant_id, {:new, definition_id, operation}},
          else: :error

      [tenant_id, example_id] ->
        if uuid?(tenant_id) and uuid?(example_id), do: {tenant_id, example_id}, else: :error

      _other ->
        :error
    end
  end

  defp uuid?(id), do: match?({:ok, _uuid}, Ecto.UUID.cast(id))

  @impl Workbench.Item
  def path(id) do
    case parse_id(id) do
      {tenant_id, {:new, definition_id, operation}} ->
        {"/pipelines/examples/new",
         definition: definition_id, operation: operation, tenant_id: tenant_id}

      {tenant_id, example_id} ->
        {"/pipelines/examples/#{example_id}", tenant_id: tenant_id}
    end
  end

  @impl Workbench.Item
  def load(id, %{current_user: user}) do
    {tenant_id, which} = parse_id(id)

    with {:ok, example} <- read_example(which, tenant_id, user),
         definition_id = definition_id(which, example),
         {:ok, definition} <- read_definition(definition_id, tenant_id, user) do
      {:ok, new_state(tenant_id, definition, example, operation(which, example), user)}
    end
  end

  defp read_example({:new, _definition_id, _operation}, _tenant_id, _user), do: {:ok, nil}

  defp read_example(id, tenant_id, user) do
    case Ash.get(ApiExample, id, actor: user, tenant: tenant_id) do
      {:ok, example} ->
        {:ok, example}

      {:error, error} ->
        {:error, "example #{id} not readable in tenant #{tenant_id} (#{inspect(error)})"}
    end
  end

  defp read_definition(id, tenant_id, user) do
    case ApiDefinitionForm.get(id, tenant_id, user) do
      {:ok, definition} ->
        {:ok, definition}

      {:error, error} ->
        {:error, "API definition #{id} not readable in tenant #{tenant_id} (#{inspect(error)})"}
    end
  end

  defp definition_id({:new, definition_id, _operation}, _example), do: definition_id
  defp definition_id(_id, example), do: example.api_definition_id

  defp operation({:new, _definition_id, operation}, _example), do: operation
  defp operation(_id, example), do: example.operation

  @impl Workbench.Item
  def key(%{tenant_id: tenant_id, example: nil, definition: definition, operation: operation}),
    do: key(tenant_id, {:new, definition.id, operation})

  def key(%{tenant_id: tenant_id, example: example}), do: key(tenant_id, example.id)

  @impl Workbench.Item
  def title(%{example: nil, operation: operation}), do: "New example of #{operation}"
  def title(%{example: example}), do: "#{example.operation} · #{example.key}"

  @impl Workbench.Item
  def heading(%{example: nil, operation: operation}), do: "New example of #{operation}"
  def heading(%{example: example}), do: "Example · #{example.operation} · #{example.key}"

  @impl Workbench.Item
  def request_close(%{state: state}) do
    if dirty?(state), do: {:ask, %{state | close_warning: true}}, else: :close
  end

  @impl Workbench.Item
  def closing?(state), do: state.close_warning

  @impl Workbench.Item
  def deactivate(%{state: state}), do: %{state | close_warning: false}

  @impl Workbench.Item
  def handle_info({:example_item, key, state, effects}, %{key: key}, _ctx),
    do: {:ok, state, effects}

  # A definition, an example or a registry schema written in the tab's
  # tenant (every tab hears it, `WorkbenchLive`): the definition is read
  # again, so the checks follow a schema save; a saved example without
  # unsaved changes is read again too, so a save made elsewhere shows.
  # Unsaved text is never replaced.
  def handle_info(
        {change, tenant_id},
        %{state: %{tenant_id: tenant_id} = state},
        %{current_user: user}
      )
      when change in [:api_definitions_changed, :pipeline_schemas_changed],
      do: {:ok, refreshed(state, user), []}

  # Save as example (`open_from/4`): a new example's text from a request
  # and its response, and what was left out of it. An open tab with text
  # of its own keeps it; a saved example is never filled.
  def handle_info({:fill_from_exchange, body, left_out}, %{state: %{example: nil} = state}, _ctx) do
    if dirty?(state) do
      Logger.info("#{@log} not filled from an exchange: the new example has unsaved text")
      {:ok, %{state | error: "Not filled in: this new example already has text of its own"}, []}
    else
      {:ok, %{state | source: YamlSource.write(body), left_out: left_out}, []}
    end
  end

  def handle_info(_message, _tab, _ctx), do: :unhandled

  defp refreshed(state, user) do
    with {:ok, definition} <- read_definition(state.definition.id, state.tenant_id, user),
         {:ok, example} <- current_example(state, user) do
      if state.example && not dirty?(state) do
        %{
          new_state(state.tenant_id, definition, example, example.operation, user)
          | close_warning: state.close_warning
        }
      else
        %{state | definition: definition, row: example && Listing.row(definition, example)}
      end
    else
      {:error, reason} ->
        Logger.warning("#{@log} not refreshed after a definition change: #{reason}")
        state
    end
  end

  # The example as stored now (the tab's own when unsaved changes keep it).
  defp current_example(%{example: nil}, _user), do: {:ok, nil}

  defp current_example(state, user) do
    if dirty?(state),
      do: {:ok, state.example},
      else: read_example(state.example.id, state.tenant_id, user)
  end

  @doc """
  The footer: Try, Delete, Discard and Save, or the question Close asks
  while the tab has unsaved changes.
  """
  attr :state, :map, required: true
  attr :target, :string, required: true
  attr :pane, :any, required: true, doc: "the pane it is in (`Workbench.pane_id/2`)"

  @impl Workbench.Item
  def actions(assigns) do
    assigns =
      Map.merge(assigns, %{
        id_prefix: Workbench.pane_id("wb-example", assigns.pane),
        dirty?: dirty?(assigns.state)
      })

    ~H"""
    <div
      :if={@state.close_warning}
      id={@id_prefix <> "-close-warning"}
      role="alertdialog"
      class="flex flex-wrap items-center gap-2"
    >
      <span class="text-sm text-gray-700 dark:text-gray-300">Discard your unsaved changes?</span>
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
      saved?={@state.example != nil}
      can_save?={@state.can_write?}
      save_label={if(@state.example, do: "Save", else: "Create example")}
    >
      <%!-- Try sends the saved example: with unsaved changes it would
           send something other than what the tab shows. --%>
      <.item_link
        :if={@state.example}
        id={@id_prefix <> "-try"}
        disabled={@dirty?}
        item={ReplayItem.key_for(%{example: %{example_id: @state.example.id}})}
        title={
          if(@dirty?,
            do: "Save first: Try sends the saved example",
            else: "Send this example's request in a Replay tab"
          )
        }
        class="alternera-btn alternera-btn-secondary w-full sm:w-auto"
      >
        <.icon name="hero-paper-airplane" class="mr-1 h-4 w-4" /> Try
      </.item_link>
      <.alternera_button
        :if={@state.example && @state.can_write?}
        id={@id_prefix <> "-delete"}
        variant="danger-outline"
        phx-click="delete"
        phx-target={@target}
        data-confirm={"Delete the example #{@state.example.key} of #{@state.example.operation}?"}
        class="w-full sm:w-auto"
      >
        <.icon name="hero-trash" class="mr-1 h-4 w-4" /> Delete
      </.alternera_button>
    </EditorActions.editor_actions>
    """
  end

  # ---- State -----------------------------------------------------------------

  defp new_state(tenant_id, definition, example, operation, user) do
    source = if example, do: example.source, else: skeleton(definition, operation)

    %{
      tenant_id: tenant_id,
      definition: definition,
      example: example,
      operation: operation,
      key_text: if(example, do: example.key, else: ""),
      source: source,
      saved_source: source,
      row: example && Listing.row(definition, example),
      left_out: [],
      error: nil,
      key_error: nil,
      close_warning: false,
      can_write?: PipelineWriteAccess.granted?(PipelineWriteAccess.check(user, tenant_id))
    }
  end

  defp dirty?(%{example: nil} = state),
    do: state.source != state.saved_source or String.trim(state.key_text) != ""

  defp dirty?(state), do: state.source != state.saved_source or renamed?(state)

  # Whether a saved example's Key field holds another key than the saved one.
  defp renamed?(%{example: example, key_text: key_text}),
    do: String.trim(key_text) != example.key

  @doc """
  A new example's text for `operation` of `definition`: made from the
  operation's schemas (`ExampleGenerate.scenario/4`) with a summary to
  replace. When the definition does not compile, the required parameters
  with empty values, the request body's first media type and the first
  success status.
  """
  @spec skeleton(map(), String.t()) :: String.t()
  def skeleton(definition, operation) do
    with %{} = compiled <- Listing.compile(definition),
         {:ok, body} <-
           ExampleGenerate.scenario(compiled, definition.document, operation, @new_summary) do
      YamlSource.write(body)
    else
      _none -> blank_skeleton(definition.document, operation)
    end
  end

  defp blank_skeleton(document, operation) do
    case Examples.operation(document || %{}, operation) do
      {:ok, %{op: op, parameters: parameters, request_body: request_body}} ->
        request =
          %{}
          |> put_section(parameters, "path", "path")
          |> put_section(parameters, "query", "query")
          |> put_section(parameters, "header", "headers")
          |> put_body(request_body)

        %{"summary" => @new_summary}
        |> then(&if(request == %{}, do: &1, else: Map.put(&1, "request", request)))
        |> Map.put("responses", [response(op["responses"])])
        |> YamlSource.write()

      :error ->
        YamlSource.write(%{"summary" => @new_summary})
    end
  end

  defp put_section(request, parameters, in_, section) do
    names =
      for %{"in" => ^in_, "name" => name} = parameter <- parameters,
          in_ == "path" or parameter["required"] == true,
          do: {name, ""}

    if names == [], do: request, else: Map.put(request, section, Map.new(names))
  end

  defp put_body(request, %{"content" => %{} = content}) when map_size(content) > 0 do
    media_type = content |> Map.keys() |> Enum.sort_by(&(&1 != "application/json")) |> hd()
    Map.put(request, "body", %{"mediaType" => media_type, "value" => %{}})
  end

  defp put_body(request, _request_body), do: request

  defp response(%{} = responses) when map_size(responses) > 0 do
    status =
      responses
      |> Map.keys()
      |> Enum.map(&to_string/1)
      |> Enum.sort_by(&{not String.starts_with?(&1, "2"), &1})
      |> hd()

    case get_in(responses, [status, "content"]) do
      %{} = content when map_size(content) > 0 ->
        media_type = content |> Map.keys() |> Enum.sort_by(&(&1 != "application/json")) |> hd()
        %{"status" => status, "mediaType" => media_type}

      _none ->
        %{"status" => status}
    end
  end

  defp response(_responses), do: %{"status" => "200"}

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
  def handle_event("change", %{"example" => params}, socket),
    do: push_state(socket, take_form(socket.assigns.state, params))

  # JSON pasted into the editor, as YAML (`data-paste-json`).
  def handle_event("convert_json", %{"text" => text}, socket),
    do: {:reply, SchemaForm.convert_json(text, "ExampleItem"), socket}

  # The text's Format button (`data-format-yaml`).
  def handle_event("format_yaml", %{"text" => text}, socket),
    do: {:reply, SchemaForm.format_yaml(text, "ExampleItem"), socket}

  def handle_event("save", %{"example" => params}, socket),
    do: save(socket, take_form(socket.assigns.state, params))

  def handle_event("save", _params, socket), do: save(socket, socket.assigns.state)

  def handle_event("discard", _params, socket) do
    %{state: state, current_user: user} = socket.assigns

    case read_example(state.example.id, state.tenant_id, user) do
      {:ok, example} ->
        push_state(
          socket,
          new_state(state.tenant_id, state.definition, example, example.operation, user)
        )

      {:error, reason} ->
        Logger.error("#{@log} not reloaded: #{reason}")

        push_state(socket, %{
          state
          | source: state.saved_source,
            key_text: state.example.key,
            key_error: nil,
            error:
              "The saved example could not be read again; this shows it as the tab opened it."
        })
    end
  end

  def handle_event("keep_editing", _params, socket),
    do: push_state(socket, %{socket.assigns.state | close_warning: false})

  def handle_event("discard_and_close", _params, socket),
    do: push_state(socket, socket.assigns.state, [:close])

  def handle_event("delete", _params, socket) do
    %{state: %{example: %ApiExample{} = example} = state, current_user: user} = socket.assigns

    case ApiExample.destroy(example, actor: user, tenant: state.tenant_id) do
      :ok ->
        Logger.info("#{@log} example #{example.id} of tenant #{state.tenant_id} deleted")
        push_state(socket, state, [{:notify, :success, "Example #{example.key} deleted"}, :close])

      {:error, error} ->
        Logger.error(
          "#{@log} example #{example.id} of tenant #{state.tenant_id} not deleted: " <>
            inspect(error)
        )

        push_state(socket, state, [{:notify, :error, ErrorMessage.human(error)}])
    end
  end

  def handle_event(event, params, socket) do
    Logger.warning(
      "#{@log} Ignoring #{inspect(event)} (#{inspect(params)}): the example tab does not offer it"
    )

    {:noreply, socket}
  end

  defp take_form(state, params) do
    %{
      state
      | source: Map.get(params, "source", state.source),
        key_text: Map.get(params, "key", state.key_text),
        error: nil,
        key_error: nil
    }
  end

  defp push_state(socket, state, effects \\ []) do
    send(self(), {:example_item, socket.assigns.key, state, effects})
    {:noreply, assign(socket, :state, state)}
  end

  # ---- Save ----

  defp save(socket, %{can_write?: false} = state) do
    Logger.warning("#{@log} save refused: the user may not write examples")
    push_state(socket, %{state | error: "You may read this example, not save it."})
  end

  defp save(socket, %{example: nil} = state) do
    key = String.trim(state.key_text)

    if ApiExample.valid_new_key?(key) do
      write(socket, state, fn user ->
        ApiExample.create(
          %{
            tenant_id: state.tenant_id,
            api_definition_id: state.definition.id,
            operation: state.operation,
            key: key,
            source: state.source
          },
          actor: user,
          tenant: state.tenant_id
        )
      end)
    else
      push_state(socket, %{
        state
        | key_error: ApiExample.new_key_rule("name")
      })
    end
  end

  # A saved example: the key goes along only when it was changed, and only
  # a changed key is held to the rule for new ones (an imported example's
  # may be any).
  defp save(socket, state) do
    key = String.trim(state.key_text)

    cond do
      not renamed?(state) ->
        write_saved(socket, state, %{})

      ApiExample.valid_new_key?(key) ->
        write_saved(socket, state, %{key: key})

      true ->
        push_state(socket, %{state | key_error: ApiExample.new_key_rule("name")})
    end
  end

  defp write_saved(socket, state, rename) do
    write(socket, state, fn user ->
      ApiExample.update(
        state.example,
        Map.merge(
          %{source: state.source, expected_updated_at: state.example.updated_at},
          rename
        ),
        actor: user,
        tenant: state.tenant_id
      )
    end)
  end

  defp write(socket, state, fun) do
    user = socket.assigns.current_user

    case fun.(user) do
      {:ok, example} ->
        Logger.info(
          "#{@log} example #{example.id} of tenant #{state.tenant_id} saved at revision " <>
            "#{example.revision}"
        )

        fresh = new_state(state.tenant_id, state.definition, example, example.operation, user)

        effects =
          [{:notify, :success, "Example #{example.key} saved"}] ++
            if(is_nil(state.example), do: [{:rekey, key(fresh)}], else: [])

        push_state(socket, fresh, effects)

      {:error, error} ->
        Logger.error(
          "#{@log} example #{state.operation} #{state.key_text} of tenant #{state.tenant_id} " <>
            "not saved: #{inspect(error)}"
        )

        {key_error, other} = split_errors(error)
        push_state(socket, %{state | key_error: key_error, error: other})
    end
  end

  # What a refused save says of the key, for its field, and the rest in one
  # sentence (nil for none).
  defp split_errors(%Ash.Error.Invalid{errors: errors}) do
    {of_key, rest} = Enum.split_with(errors, &match?(%{field: :key}, &1))

    {if(of_key != [], do: Enum.map_join(of_key, "; ", &key_message/1)),
     if(rest != [], do: Enum.map_join(rest, "; ", &ErrorMessage.human/1))}
  end

  defp split_errors(error), do: {nil, ErrorMessage.human(error)}

  defp key_message(error),
    do: "The name " <> ErrorMessage.field_message(error) <> "."

  # ---- Render ----------------------------------------------------------------

  @impl Phoenix.LiveComponent
  def render(assigns) do
    assigns =
      assign(
        assigns,
        :form,
        to_form(%{"key" => assigns.state.key_text, "source" => assigns.state.source},
          as: :example,
          errors: if(assigns.state.key_error, do: [key: {assigns.state.key_error, []}], else: [])
        )
      )

    ~H"""
    <%!-- data-example-fill: app.css gives the frame all the height it may
         have, as for a schema, and the column below hands what the lines
         above leave to the code editor. --%>
    <div
      id={Workbench.item_dom_id(@key, @pane)}
      data-workbench-item={@key}
      data-example-fill
      class="flex min-h-full flex-col text-sm"
    >
      <.form
        for={@form}
        id={@dom_prefix <> "api-example-form"}
        phx-change="change"
        phx-submit="save"
        phx-target={@myself}
        class="flex flex-1 flex-col gap-3"
      >
        <div id={@dom_prefix <> "api-example-head"} class="shrink-0 space-y-1">
          <p class="flex flex-wrap items-center gap-2">
            <span
              id={@dom_prefix <> "api-example-operation"}
              class="font-mono text-gray-900 dark:text-gray-100"
            >
              {@state.operation}
            </span>
            <span class="text-gray-500 dark:text-gray-300">in</span>
            <.item_link
              id={@dom_prefix <> "api-example-definition"}
              item={ApiDefinitionItem.key(@state.tenant_id, @state.definition.id)}
              class="text-blue-700 dark:text-blue-300 hover:underline"
            >
              {@state.definition.name}
            </.item_link>
            <.help_link topic={:api_definition_examples} />
          </p>
          <%= if @state.example do %>
            <%= if @state.can_write? do %>
              <.input
                field={@form[:key]}
                id={@dom_prefix <> "api-example-key-input"}
                label="Name"
                placeholder="open-orders"
                autocomplete="off"
                control_size="sm"
                class="mt-1 block w-64 font-mono"
              />
              <p id={@dom_prefix <> "api-example-revision"} class="text-gray-500 dark:text-gray-300">
                Revision {@state.example.revision}
              </p>
            <% else %>
              <p class="text-gray-500 dark:text-gray-300">
                Name
                <span id={@dom_prefix <> "api-example-key"} class="font-mono">{@state.example.key}</span>
                · revision {@state.example.revision}
              </p>
            <% end %>
            <p
              :if={@state.row && @state.row.summary}
              id={@dom_prefix <> "api-example-summary"}
              class="font-medium text-gray-800 dark:text-gray-100"
            >
              {@state.row.summary}
            </p>
            <p
              :if={is_binary((@state.example.body || %{})["description"])}
              id={@dom_prefix <> "api-example-description"}
              class="whitespace-pre-line text-gray-600 dark:text-gray-300"
            >
              {@state.example.body["description"]}
            </p>
          <% else %>
            <.input
              field={@form[:key]}
              id={@dom_prefix <> "api-example-key-input"}
              label="Name"
              placeholder="open-orders"
              autocomplete="off"
              control_size="sm"
              class="mt-1 block w-64 font-mono"
            />
          <% end %>
        </div>

        <.callout
          :if={@state.error}
          id={@dom_prefix <> "api-example-error"}
          kind={:error}
          size={:sm}
          class="shrink-0"
        >
          {@state.error}
        </.callout>

        <.callout
          :if={@state.left_out != []}
          id={@dom_prefix <> "api-example-left-out"}
          kind={:info}
          size={:sm}
          class="shrink-0"
        >
          <:title>Filled in from a request; left out</:title>
          <ul class="list-disc pl-5">
            <li :for={what <- @state.left_out}>{what}</li>
          </ul>
        </.callout>

        <div id={@dom_prefix <> "api-example-body-block"} class="flex flex-1 flex-col">
          <div class="flex flex-wrap items-center justify-between gap-2">
            <label
              id={@dom_prefix <> "api-example-body-label"}
              for={@dom_prefix <> "api-example-body"}
              class="block text-sm font-medium text-gray-700 dark:text-gray-200"
            >
              Scenario (YAML)
            </label>
            <div class="flex items-center gap-1">
              <SchemaForm.format_button
                id={@dom_prefix <> "api-example-body-format"}
                textarea={@dom_prefix <> "api-example-body"}
                title="Format the example's YAML, comments kept"
              />
              <EditorFind.editor_find
                id={@dom_prefix <> "api-example-body-find"}
                target_id={@dom_prefix <> "api-example-body"}
                placeholder="Find in example"
              />
            </div>
          </div>
          <p class="text-xs text-gray-500 dark:text-gray-300">
            summary, description, request (path, query, headers, cookies, body) and responses
            (status, mediaType, value, headers). JSON pasted in is turned into YAML.
          </p>
          <%!-- The code editor (LuaEditor, CodeMirror) draws into this
               element and hides the textarea, which stays the form's field. --%>
          <div
            id={@dom_prefix <> "api-example-body-cm"}
            class="mt-2 min-h-64 flex-1 basis-0"
            phx-update="ignore"
          >
          </div>
          <textarea
            id={@dom_prefix <> "api-example-body"}
            name={@form[:source].name}
            rows="16"
            spellcheck="false"
            phx-hook="LuaEditor"
            data-language="yaml"
            data-paste-json="convert_json"
            data-format-yaml="format_yaml"
            data-format-error={@dom_prefix <> "api-example-body-format-error"}
            data-format-changed={@dom_prefix <> "api-example-body-format-changed"}
            data-format-too-large={@dom_prefix <> "api-example-body-format-too-large"}
            data-format-failed={@dom_prefix <> "api-example-body-format-failed"}
            data-find="true"
            data-editor-parent={@dom_prefix <> "api-example-body-cm"}
            data-editor-src={~p"/assets/js/lua_editor.js"}
            data-labelled-by={@dom_prefix <> "api-example-body-label"}
            data-read-only={if(@state.can_write?, do: "false", else: "true")}
            data-fill="true"
            class="alternera-input mt-2 block w-full font-mono text-xs"
          >{Phoenix.HTML.Form.normalize_value("textarea", @state.source)}</textarea>
          <SchemaForm.format_notes prefix={@dom_prefix <> "api-example-body"} />
        </div>

        <.checks :if={@state.row} row={@state.row} id={@dom_prefix <> "api-example-checks"} />
      </.form>
    </div>
    """
  end

  attr :row, :map, required: true
  attr :id, :string, required: true

  @doc """
  What `ApiExamples.Listing` found in a saved example: detached parts,
  values that do not fit, gaps Try leaves; a line that all is well when
  there is none.
  """
  def checks(assigns) do
    ~H"""
    <div id={@id} class="shrink-0 space-y-2">
      <.callout
        :if={@row.missing != []}
        id={@id <> "-missing"}
        kind={:warning}
        size={:sm}
      >
        <:title>Out of date: the definition no longer has</:title>
        <ul class="list-disc pl-5">
          <li :for={what <- @row.missing}>{what}</li>
        </ul>
        <p class="mt-1">Download and Serve API leave it out until it fits its operation again.</p>
      </.callout>
      <.callout
        :if={@row.misfits != []}
        id={@id <> "-misfits"}
        kind={:warning}
        size={:sm}
      >
        <:title>Values that do not fit their schemas</:title>
        <ul class="list-disc pl-5">
          <li :for={misfit <- @row.misfits}>
            {misfit.at}<span :if={misfit.path != "$"} class="font-mono"> {misfit.path}</span>: {misfit.message}
          </li>
        </ul>
      </.callout>
      <.callout
        :if={@row.gaps != []}
        id={@id <> "-gaps"}
        kind={:info}
        size={:sm}
      >
        <:title>Try leaves these to fill in</:title>
        <ul class="list-disc pl-5">
          <li :for={gap <- @row.gaps}>{gap}</li>
        </ul>
      </.callout>
      <p
        :if={@row.missing == [] and @row.misfits == [] and @row.gaps == []}
        id={@id <> "-ok"}
        class="text-xs text-gray-500 dark:text-gray-300"
      >
        As saved, every value fits its schema and Try fills in the whole request.
      </p>
    </div>
    """
  end
end
