defmodule AlterneraWeb.PipelinesLive.Editor.TextMode do
  @moduledoc """
  The pipeline editor's text mode (`text_mode: true`, the flow's Text
  layout, `FlowParallel`): the pipeline as YAML (`ExportImport.PipelineText`)
  in a CodeMirror editor in place of the form's fields and cards, the
  preview beside it as ever.

  The text is a view of the editor's draft, like the cards are:

    * it opens on the editing session's document (`text/1`), or the stored
      pipeline while there is none;
    * each change the browser sends (`pipeline_text_change`, debounced by
      the `YamlText` hook) is read back (`PipelineText.parse/2`); text
      that reads becomes the editor's state (`SessionBridge.show_document/2`)
      and the editor's own event path sends it to the session and runs the
      preview again. Text that does not read changes nothing: its errors
      go back to the browser, each on its line;
    * the save check (`Pipelines.Validation`) runs on text that reads, and
      its errors and warnings go back the same way. They do not stop the
      change, as a card's do not: Save refuses what it refuses. The banner
      over the text says what the last change's errors were (`banner/2`):
      the session's own check cannot, as it knows nothing of text that does
      not read;
    * a change another member of the draft makes (`after_session_message/2`)
      replaces the text (`"pipeline_text:set"`), so the text never shows an
      older draft than the session holds;
    * where the others are and what an agent changed go on the text's lines
      (`push_marks/1`, `EditingTextMarks`), as a card's chips and pills do.

  Branches, catches and conditions carry editing ids in the session's
  document (`Editing.Document`) that the text does not show; each one read
  back takes the id of the one at its place in the document (a node by its
  id, the rest by position), so an unchanged branch is not sent as a new
  one. Comments and the user's own layout of the text stay in the browser
  until the text is replaced; the draft keeps data, not text.

  Save submits the editor's form as in the other modes: a hidden form here,
  holding the pipeline's fields as the text last set them.
  """

  use AlterneraWeb, :html

  import Phoenix.LiveView, only: [push_event: 3]
  import AlterneraWeb.Components.YamlTextEditor, only: [yaml_text_editor: 1]

  require Logger

  alias Alternera.Editing.Document
  alias Alternera.ExportImport.Exporter
  alias Alternera.ExportImport.PipelineText
  alias Alternera.Pipelines.Catalogue
  alias Alternera.Pipelines.Guards
  alias Alternera.Pipelines.Pipeline
  alias Alternera.Pipelines.Validation
  alias Alternera.Plugins.Configuration.StepDefaults
  alias AlterneraWeb.EditingTextMarks
  alias AlterneraWeb.PipelinesLive.Editor
  alias AlterneraWeb.PipelinesLive.Editor.PreviewRuntime
  alias AlterneraWeb.PipelinesLive.Editor.SessionBridge
  alias AlterneraWeb.TextSuggestions
  alias Ash.Resource.Info

  @events ~w(pipeline_text_change pipeline_text_open pipeline_text_suggest)

  # What completion and hover offer for the keys the pipeline's own
  # attributes do not describe (`schema/1`); the rest are the attributes'
  # descriptions (`Pipeline`) and the plugins' settings (`Catalogue`).
  @own_fields [
    {"name", "The pipeline's name, unique in the tenant.", nil},
    {"description", "What the pipeline is for.", nil},
    {"enabled", "Whether the pipeline matches traffic.", ~w(true false)},
    {"conditions", "The match conditions, all of which must hold for a request.", nil},
    {"priority", "Pipelines with a higher priority are tried first.", nil}
  ]
  @values %{
    "over_limit" => ~w(refuse bypass warn),
    "failure_log_level" => ~w(off debug info warning error),
    "request_body_index" => ~w(auto always off),
    "response_body_index" => ~w(auto always off)
  }
  @node [
    {"id", "The step's id, unique in the pipeline; Save gives one to a step without.", nil},
    {"plugin", "The plugin the step runs, or the plugin an around container runs its steps in.",
     nil},
    {"type", "A container, or a step of the language itself, instead of a plugin's step.",
     ~w(choice try around for_each async continue upstream)},
    {"description", "What the step does, in words.", nil},
    {"enabled", "A disabled step, or container, is skipped.", ~w(true false)},
    {"on_error", "What a failure of the step does: fail the pipeline, or continue.",
     ~w(fail continue)},
    {"timeout_ms", "How long the step may run, in milliseconds.", nil},
    {"configuration", "The step's settings, as its plugin takes them.", nil},
    {"steps",
     "A For each's or an Async's own steps, instead of a pipeline_id in its configuration.", nil}
  ]
  @containers %{
    "choice" => [
      {"branches", "The branches, tried in order; the first whose when holds runs.", nil},
      {"otherwise", "The steps run when no branch holds.", nil}
    ],
    "try" => [
      {"steps", "The steps whose failures the catches handle.", nil},
      {"catches", "Handlers for the errors of the steps, tried in order.", nil}
    ],
    "around" => [
      {"plugin", "The plugin the steps run in.", ~w(response_cache throttle circuit_breaker)},
      {"configuration", "The container's settings, as its plugin takes them.", nil},
      {"steps", "The steps the plugin runs.", nil}
    ]
  }
  # An around container's settings, by its plugin: what completion offers
  # under its `configuration`.
  @around %{
    "response_cache" => [
      {"key", "The cache key, a template.", nil},
      {"ttl", "How long an entry lives, in seconds.", nil},
      {"store", "The store the entries are kept in.", nil},
      {"skip_lookup_when", "Conditions under which the cache is not read.", nil},
      {"store_when", "Conditions under which a result is stored.", nil},
      {"wait_ms", "How long a request waits for another's miss to fill the entry.", nil},
      {"limits", "The cache's size limits.", nil},
      {"response", "A response cache's rules.", nil}
    ],
    "throttle" => [
      {"name", "Shares the turns with every throttle of the tenant by this name.", nil},
      {"calls", "How many calls per per_ms; goes with per_ms.", nil},
      {"per_ms", "The period calls counts in, in milliseconds.", nil},
      {"max_concurrent", "How many calls may be under way at a time.", nil},
      {"max_wait_ms", "How long a call waits for its turn, in milliseconds.", nil}
    ],
    "circuit_breaker" => [
      {"name", "Shares the circuit with every breaker of the tenant by this name.", nil},
      {"failures", "Failed calls in a row that open the circuit.", nil},
      {"open_ms", "How long the circuit stays open, in milliseconds.", nil},
      {"trial_calls", "Calls let through to test a partner after the open time.", nil},
      {"on", "The outcomes counted as failures.", Guards.failure_kinds()}
    ]
  }
  @branch [
    {"id", "The branch's id, optional.", nil},
    {"description", "What the branch is for.", nil},
    {"when", "The conditions, all of which must hold for the branch to run.", nil},
    {"steps", "The branch's steps.", nil}
  ]
  @catch_keys [
    {"errors", "The error types the catch handles; none for every type.", nil},
    {"when", "Conditions the error must also meet.", nil},
    {"steps", "The steps run on the error.", nil},
    {"then", "After the steps: continue the pipeline, or propagate the error.",
     ~w(continue propagate)}
  ]
  @parameter [
    {"name", "The parameter's name: a letter or _ first.", nil},
    {"description", "What the parameter is.", nil},
    {"type", "The value's type.", ~w(text number boolean json)},
    {"kind", "input: passed by a caller; inner: filled by the pipelines inside.",
     ~w(input inner)},
    {"required", "Whether a caller must pass it.", ~w(true false)},
    {"default", "What an omitted optional parameter gets.", nil}
  ]

  # The pipeline fields the hidden form posts, for Save.
  @posted ~w(name description host_pattern priority enabled private deadline_ms body_max_bytes
             over_limit failure_log_level request_body_index response_body_index)a

  @doc "The text mode's events, for `Editor.Events`."
  @spec events() :: [String.t()]
  def events, do: @events

  @doc "The DOM id of the text editor (its hook's element)."
  @spec dom_id(map()) :: String.t()
  def dom_id(assigns), do: assigns.dom_prefix <> "pipeline-text"

  @doc """
  The editor's draft as text. The proxy users' names are the ones kept in
  `:text_user_names` (`with_user_names/3`), never read here: the editor's
  template calls this on every render.
  """
  @spec text(map()) :: String.t()
  def text(assigns), do: render(assigns, document(assigns))

  defp render(assigns, doc) do
    users = assigns |> Map.get(:text_user_names, %{seen: MapSet.new(), names: %{}})

    doc
    |> stored(assigns)
    |> PipelineText.render(
      Map.new(assigns.call_targets, &{to_string(&1.id), &1.name}),
      users.names
    )
  end

  # The draft carries no tenant: the editor's, so the names are read from it.
  defp stored(doc, assigns),
    do: doc |> Document.to_stored() |> Map.put(:tenant_id, Map.get(assigns, :tenant_id))

  # The names of the proxy users `docs` name, kept in `:text_user_names`:
  # read again when one names an id not seen yet, or always with `force?`
  # (the text opened: a user renamed since shows by its new name).
  defp with_user_names(socket, docs, force?) do
    %{assigns: assigns} = socket
    kept = Map.get(assigns, :text_user_names, %{seen: MapSet.new(), names: %{}})
    pipelines = docs |> Enum.reject(&is_nil/1) |> Enum.map(&stored(&1, assigns))
    ids = MapSet.new(Exporter.proxy_user_ids_of(pipelines))

    if force? or not MapSet.subset?(ids, kept.seen) do
      names = Exporter.proxy_user_names_of(pipelines)
      seen = if force?, do: ids, else: MapSet.union(kept.seen, ids)
      kept_names = if force?, do: %{}, else: kept.names
      assign(socket, :text_user_names, %{seen: seen, names: Map.merge(kept_names, names)})
    else
      socket
    end
  end

  # The session's document, else the stored pipeline's.
  defp document(%{editing: %{doc: doc}}), do: doc
  defp document(assigns), do: Document.from_stored(assigns.given_pipeline)

  @doc "A text mode event: `pipeline_text_change` (`text`), the text as typed."
  def handle("pipeline_text_change", %{"text" => text}, socket) when is_binary(text) do
    names = Map.new(socket.assigns.call_targets, &{&1.name, to_string(&1.id)})

    case PipelineText.parse(text, names) do
      {:ok, fields} ->
        read = document_for(socket.assigns, fields)
        stamped = Map.get(socket.assigns, :text_stamped, MapSet.new())
        doc = StepDefaults.stamp_ids(read, stamped)
        behind? = doc != read

        socket =
          socket
          |> assign(:text_stamped, if(behind?, do: stamped, else: MapSet.new()))
          |> assign(:text_behind, behind?)
          |> assign(:text_typed, text)
          |> assign(:text_unreadable, false)
          |> SessionBridge.show_document(doc)
          |> then(&Editor.put_sections(&1, &1.assigns.sections))
          |> PreviewRuntime.refresh_preview()
          |> push_marks()

        {:noreply, push_diagnostics(socket, PipelineText.diagnostics(text, check(socket, doc)))}

      {:error, diagnostics} ->
        Logger.info(
          "PipelinesLive.Editor: the text of pipeline #{inspect(socket.assigns.pipeline.id)} " <>
            "does not read: #{Enum.map_join(diagnostics, "; ", & &1.message)}"
        )

        {:noreply, socket |> assign(:text_unreadable, true) |> push_diagnostics(diagnostics)}
    end
  end

  # A suggestion for the text at the cursor (`AlterneraWeb.TextSuggestions`).
  def handle("pipeline_text_suggest", params, socket),
    do: TextSuggestions.suggest(socket, params, suggestion_opts(socket.assigns))

  # The hook opened: the text as the draft is now, and what completion and
  # hover offer. The text the element was first rendered with can be the
  # stored pipeline's (the first render comes before the editing session
  # is joined), and the element is never patched after.
  def handle("pipeline_text_open", _params, socket) do
    socket = with_user_names(socket, [document(socket.assigns)], true)
    %{assigns: assigns} = socket

    {:noreply,
     socket
     |> assign(:text_errors, nil)
     |> assign(:text_unreadable, false)
     |> push_event("pipeline_text:set", %{id: dom_id(assigns), text: text(assigns)})
     |> push_event("pipeline_text:schema", %{id: dom_id(assigns), schema: schema(assigns)})
     |> assign(:text_marks, nil)
     |> push_marks()}
  end

  def handle(event, params, socket) do
    Logger.warning(
      "PipelinesLive.Editor: text mode event #{event} with #{inspect(params, limit: 5)} ignored"
    )

    {:noreply, socket}
  end

  @doc "A suggestion's answer (`start_async(:text_suggestion, …)`), to the browser."
  def handle_async(result, socket),
    do: TextSuggestions.handle_async(result, socket, suggestion_opts(socket.assigns))

  defp suggestion_opts(assigns),
    do: [
      id: dom_id(assigns),
      events: "pipeline_text",
      kind: :pipeline,
      log: "PipelinesLive.Editor"
    ]

  @doc """
  Whether this editor offers suggestions (`:text_ai`), worked out once the
  editor is in text mode (`TextSuggestions.assign_ai/1`).
  """
  @spec assign_ai(Phoenix.LiveView.Socket.t()) :: Phoenix.LiveView.Socket.t()
  def assign_ai(%{assigns: %{text_mode: true}} = socket), do: TextSuggestions.assign_ai(socket)
  def assign_ai(socket), do: socket

  @doc """
  What the text editor's completion and hover offer
  (`assets/js/lua_editor/pipeline_completions.js`): each mapping's keys
  with a description and, for a closed set, its values; the plugins with
  their settings and sides (`Catalogue.plugins/0`); the condition and
  error types (`Catalogue.vocabulary/0`); the tenant's pipeline names, for
  a Call step.
  """
  @spec schema(map()) :: map()
  def schema(assigns) do
    vocabulary = Catalogue.vocabulary()

    %{
      fields: Enum.map(@own_fields, &field/1) ++ Enum.map(attribute_fields(), &field/1),
      node: Enum.map(@node, &field/1),
      containers: Map.new(@containers, fn {type, keys} -> {type, Enum.map(keys, &field/1)} end),
      around: Map.new(@around, fn {plugin, keys} -> {plugin, Enum.map(keys, &field/1)} end),
      branch: Enum.map(@branch, &field/1),
      catch: Enum.map(@catch_keys, &field/1),
      parameter: Enum.map(@parameter, &field/1),
      plugins:
        Enum.map(
          Catalogue.plugins(assigns.tenant_id),
          &Map.take(&1, [:id, :name, :description, :sides, :settings])
        ),
      conditions:
        (vocabulary.conditions.match ++ vocabulary.conditions.node)
        |> Enum.uniq_by(& &1.type)
        |> Enum.map(&Map.take(&1, [:type, :operators, :keys])),
      error_types: Enum.map(vocabulary.error_types, &Map.take(&1, [:type, :description])),
      pipelines: assigns.call_targets |> Enum.map(& &1.name) |> Enum.sort()
    }
  end

  # The pipeline's fields its attributes describe, and the lists.
  defp attribute_fields do
    ~w(private host_pattern deadline_ms body_max_bytes over_limit failure_log_level
       request_body_index response_body_index access_groups access_proxy_users access_scopes
       labels parameters
       context before implementation after on_error)
    |> Enum.map(fn key ->
      attribute = Info.attribute(Pipeline, String.to_existing_atom(key))
      {key, attribute.description, Map.get(@values, key)}
    end)
  end

  defp field({key, description, nil}), do: %{key: key, description: description}

  defp field({key, description, values}),
    do: %{key: key, description: description, type: "enum", values: values}

  # The fields read back as a document: the linked exchange the text does
  # not show kept, and the editing ids of the session's document carried
  # to what is at their place (see the moduledoc).
  defp document_for(assigns, fields) do
    fields
    |> Map.put("source_exchange_id", assigns.linked_exchange_id)
    |> Document.from_fields(document(assigns))
  end

  # The save check of the document, as the update (or, for a pipeline not
  # stored yet, the create) would run it, but for the plugins' own checks.
  defp check(socket, doc) do
    pipeline =
      case socket.assigns.given_pipeline do
        %Pipeline{id: id} = pipeline when not is_nil(id) -> pipeline
        _new -> nil
      end

    doc
    |> Document.to_stored()
    |> Validation.validate(
      tenant_id: socket.assigns.tenant_id,
      pipeline: pipeline,
      actor: socket.assigns.current_user,
      # Checked on every change of the text: a plugin host's round trip
      # would hold each one up, so the save itself makes those checks.
      plugin_checks: false
    )
  end

  defp push_diagnostics(socket, diagnostics) do
    socket
    |> assign(:text_errors, Enum.filter(diagnostics, &(&1.severity == "error")))
    |> push_event("pipeline_text:diagnostics", %{
      id: dom_id(socket.assigns),
      diagnostics: diagnostics
    })
  end

  # What the banner over the text says: the last change's errors (nil
  # before one, or once the text was replaced: the session's check then
  # speaks for the draft), one in its own words, several as a count of the
  # lines marked.
  defp banner(nil, session_errors), do: session_errors
  defp banner([], _session_errors), do: []
  defp banner([%{message: message}], _session_errors), do: [message]

  defp banner(errors, _session_errors) do
    case errors |> Enum.uniq_by(& &1.line) |> length() do
      1 -> ["Fix the marked line."]
      lines -> ["Fix the #{lines} marked lines."]
    end
  end

  @doc """
  Where the others are and what an agent changed, on the text as the
  browser holds it (`EditingTextMarks`). Nothing outside text mode.
  """
  @spec push_marks(Phoenix.LiveView.Socket.t()) :: Phoenix.LiveView.Socket.t()
  def push_marks(%{assigns: %{text_mode: true} = assigns} = socket) do
    EditingTextMarks.push(socket, Editor.collab(assigns),
      id: dom_id(assigns),
      events: "pipeline_text",
      text: fn -> assigns[:text_typed] || text(assigns) end,
      line: &PipelineText.place_line/2
    )
  end

  def push_marks(socket), do: socket

  @doc """
  After the editor's change went to the session (`SessionBridge`), which
  wrote the pipeline's step defaults into the steps `ids` it inserted
  (`Plugins.Configuration.StepDefaults`): the text is replaced with the
  draft's, so it shows their On error and timeout. Without that, the next
  change of the text, still without them, would take them out again.
  Until the text holds them (the replacement is dropped while a change
  of the browser's waits to go out), a change that arrives without them
  gets them back (`handle/3`) and the text is replaced again. Nothing
  outside text mode.
  """
  @spec show_stamped(Phoenix.LiveView.Socket.t(), [String.t()]) :: Phoenix.LiveView.Socket.t()
  def show_stamped(%{assigns: %{text_mode: true} = assigns} = socket, ids) do
    if ids == [] and not Map.get(assigns, :text_behind, false) do
      socket
    else
      socket
      |> assign(
        :text_stamped,
        MapSet.union(Map.get(assigns, :text_stamped, MapSet.new()), MapSet.new(ids))
      )
      |> assign(:text_behind, false)
      |> push_event("pipeline_text:set", %{id: dom_id(assigns), text: text(assigns)})
      |> assign(:text_typed, nil)
      |> push_marks()
    end
  end

  def show_stamped(socket, _ids), do: socket

  @doc """
  After a message of the editing session, given the session's document
  before it (`before`): when another member's change, or the session's
  copy read again (a save, a draft another instance moved), changed what
  the text shows, the text is replaced. The session also sends this
  client its own changes back, and a save's copy differs from the one
  before in editing ids alone; neither changes the text, so it stays as
  typed, with the user's layout and their place in it. The marks follow.
  """
  @spec after_session_message(Phoenix.LiveView.Socket.t(), term(), map() | nil) ::
          Phoenix.LiveView.Socket.t()
  def after_session_message(%{assigns: %{text_mode: true} = assigns} = socket, message, before)
      when is_tuple(message) and elem(message, 0) in [:ops, :resync] do
    socket = with_user_names(socket, [document(assigns), before], false)
    assigns = socket.assigns
    text = text(assigns)

    if document(assigns) == before or (before != nil and text == render(assigns, before)) do
      push_marks(socket)
    else
      socket
      |> assign(:text_errors, nil)
      |> assign(:text_unreadable, false)
      |> push_event("pipeline_text:set", %{id: dom_id(assigns), text: text})
      |> assign(:text_typed, nil)
      |> push_marks()
    end
  end

  def after_session_message(socket, message, _before)
      when is_tuple(message) and elem(message, 0) in [:presence, :changes],
      do: push_marks(socket)

  def after_session_message(socket, _message, _before), do: socket

  @doc """
  The text column: the text editor (`YamlTextEditor`, CodeMirror in the
  `lua_editor.js` bundle) and the editor's form, hidden, for Save.
  """
  attr :form, :any, required: true
  attr :text, :string, required: true
  attr :read_only, :boolean, required: true
  attr :session_form_errors, :list, required: true
  attr :text_errors, :list, default: nil, doc: "the last change's errors, nil before one"
  attr :unreadable, :boolean, default: false, doc: "the last change's text did not read"
  attr :ai, :boolean, default: false, doc: "whether suggestions are offered (`assign_ai/1`)"
  attr :myself, :any, required: true
  attr :dom_prefix, :string, required: true

  def text_column(assigns) do
    assigns =
      assign(assigns,
        posted: @posted,
        banner: banner(assigns.text_errors, assigns.session_form_errors)
      )

    ~H"""
    <div
      id={@dom_prefix <> "pipeline-editor-column-text"}
      data-palette-section="Text"
      data-editor-column="text"
      class="min-w-0 space-y-2 xl:pr-2"
    >
      <form
        id={@dom_prefix <> "pipeline-editor-form"}
        phx-hook="EditingFocus"
        data-presence-id={@dom_prefix <> "editing-presence"}
        phx-target={@myself}
        phx-submit="save"
        class="hidden"
      >
        <input
          :for={field <- @posted}
          type="hidden"
          name={@form[field].name}
          value={hidden_value(@form[field].value)}
        />
      </form>
      <%!-- Always rendered: a keyed callout that came and went ahead of the
           editor would make LiveView's patch move the editor's element, and
           a moved element loses the focus mid-typing. --%>
      <div id={@dom_prefix <> "editing-session-errors-slot"} class={@banner == [] && "hidden"}>
        <.callout
          :if={@banner != []}
          id={@dom_prefix <> "editing-session-errors"}
          kind={:error}
          size={:sm}
        >
          <p :for={message <- @banner}>{message}</p>
        </.callout>
      </div>
      <.yaml_text_editor
        id={@dom_prefix <> "pipeline-text"}
        events="pipeline_text"
        language="pipeline_yaml"
        text={@text}
        label="Pipeline as YAML"
        read_only={@read_only}
        ai={@ai}
        unreadable={@unreadable}
        target={@myself}
      >
        <:note>
          The pipeline as YAML, as the export writes it. Changes go into the draft as you type;
          comments are not kept.
        </:note>
      </.yaml_text_editor>
    </div>
    """
  end

  defp hidden_value(nil), do: ""
  defp hidden_value(value), do: to_string(value)
end
