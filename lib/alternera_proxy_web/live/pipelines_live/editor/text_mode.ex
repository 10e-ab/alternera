defmodule AlterneraProxyWeb.PipelinesLive.Editor.TextMode do
  @moduledoc """
  The pipeline editor's text mode (`text_mode: true`, the flow's Text
  layout, `FlowParallel`): the pipeline as YAML (`Pipelines.PipelineText`)
  in a CodeMirror editor in place of the form's fields and cards, the
  preview beside it as ever.

  The text is a view of the editor's draft, like the cards are:

    * it opens on the editing session's document (`text/1`), or the stored
      pipeline while there is none;
    * each change the browser sends (`pipeline_text_change`, debounced by
      the `PipelineText` hook) is read back (`PipelineText.parse/2`); text
      that reads becomes the editor's state (`SessionBridge.show_document/2`)
      and the editor's own event path sends it to the session and runs the
      preview again. Text that does not read changes nothing: its errors
      go back to the browser, each on its line;
    * the save check (`Pipelines.Validation`) runs on text that reads, and
      its errors and warnings go back the same way. They do not stop the
      change, as a card's do not: Save refuses what it refuses;
    * a change another member of the draft makes (`after_session_message/2`)
      replaces the text (`"pipeline_text:set"`), so the text never shows an
      older draft than the session holds.

  Branches, catches and conditions carry editing ids in the session's
  document (`Editing.Document`) that the text does not show; each one read
  back takes the id of the one at its place in the document (a node by its
  id, the rest by position), so an unchanged branch is not sent as a new
  one. Comments and the user's own layout of the text stay in the browser
  until the text is replaced; the draft keeps data, not text.

  Save submits the editor's form as in the other modes: a hidden form here,
  holding the pipeline's fields as the text last set them.
  """

  use AlterneraProxyWeb, :html

  import Phoenix.LiveView, only: [push_event: 3, start_async: 3]

  require Logger

  alias AlterneraProxy.Assistant.Completion
  alias AlterneraProxy.Editing.Document
  alias AlterneraProxy.Pipelines.Catalogue
  alias AlterneraProxy.Pipelines.Pipeline
  alias AlterneraProxy.Pipelines.PipelineText
  alias AlterneraProxy.Pipelines.Validation
  alias AlterneraProxyWeb.PipelinesLive.Editor
  alias AlterneraProxyWeb.PipelinesLive.Editor.PreviewRuntime
  alias AlterneraProxyWeb.PipelinesLive.Editor.SessionBridge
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
    "over_limit" => ~w(refuse bypass),
    "failure_log_level" => ~w(off debug info warning error)
  }
  @node [
    {"id", "The step's id, unique in the pipeline; Save gives one to a step without.", nil},
    {"plugin", "The plugin the step runs.", nil},
    {"type", "A container instead of a step.", ~w(choice try cache)},
    {"description", "What the step does, in words.", nil},
    {"enabled", "A disabled step, or container, is skipped.", ~w(true false)},
    {"on_error", "What a failure of the step does: fail the pipeline, or continue.",
     ~w(fail continue)},
    {"timeout_ms", "How long the step may run, in milliseconds.", nil},
    {"configuration", "The step's settings, as its plugin takes them.", nil}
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
    "cache" => [
      {"steps", "The steps run on a miss; their result is stored and replayed on a hit.", nil},
      {"key", "The cache key, a template.", nil},
      {"ttl", "How long an entry lives, in seconds.", nil},
      {"store", "The store the entries are kept in.", nil},
      {"skip_lookup_when", "Conditions under which the cache is not read.", nil},
      {"store_when", "Conditions under which a result is stored.", nil},
      {"wait_ms", "How long a request waits for another's miss to fill the entry.", nil},
      {"limits", "The cache's size limits.", nil},
      {"response", "A response cache's rules.", nil}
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
             over_limit failure_log_level)a

  @doc "The text mode's events, for `Editor.Events`."
  @spec events() :: [String.t()]
  def events, do: @events

  @doc "The DOM id of the text editor (its hook's element)."
  @spec dom_id(map()) :: String.t()
  def dom_id(assigns), do: assigns.dom_prefix <> "pipeline-text"

  @doc "The editor's draft as text."
  @spec text(map()) :: String.t()
  def text(assigns), do: render(assigns, document(assigns))

  defp render(assigns, doc) do
    doc
    |> Document.to_stored()
    |> PipelineText.render(Map.new(assigns.call_targets, &{to_string(&1.id), &1.name}))
  end

  # The session's document, else the stored pipeline's.
  defp document(%{editing: %{doc: doc}}), do: doc
  defp document(assigns), do: Document.from_stored(assigns.given_pipeline)

  @doc "A text mode event: `pipeline_text_change` (`text`), the text as typed."
  def handle("pipeline_text_change", %{"text" => text}, socket) when is_binary(text) do
    names = Map.new(socket.assigns.call_targets, &{&1.name, to_string(&1.id)})

    case PipelineText.parse(text, names) do
      {:ok, fields} ->
        doc = document_for(socket.assigns, fields)

        socket =
          socket
          |> SessionBridge.show_document(doc)
          |> then(&Editor.put_sections(&1, &1.assigns.sections))
          |> PreviewRuntime.refresh_preview()

        {:noreply, push_diagnostics(socket, PipelineText.diagnostics(text, check(socket, doc)))}

      {:error, diagnostics} ->
        Logger.info(
          "PipelinesLive.Editor: the text of pipeline #{inspect(socket.assigns.pipeline.id)} " <>
            "does not read: #{Enum.map_join(diagnostics, "; ", & &1.message)}"
        )

        {:noreply, push_diagnostics(socket, diagnostics)}
    end
  end

  # A suggestion for the text at the cursor (`Assistant.Completion`), off
  # the editor's process; `request` comes back with it, so the browser can
  # drop an answer to a text it no longer has.
  def handle(
        "pipeline_text_suggest",
        %{"before" => before, "after" => after_text} = params,
        socket
      )
      when is_binary(before) and is_binary(after_text) do
    %{current_user: user, tenant_id: tenant_id} = socket.assigns
    request = Map.get(params, "request")

    cond do
      not socket.assigns[:text_ai] ->
        Logger.warning(
          "PipelinesLive.Editor: a suggestion asked for where the assistant is not offered " <>
            "(user #{inspect(user && user.id)}, tenant #{tenant_id})"
        )

        {:noreply, push_suggestion(socket, request, {:error, :not_available})}

      # One request at a time per editor: each is a call the tenant's or
      # the installation's key pays for, so one asked for while another is
      # on its way is answered at once, without calling the backend.
      socket.assigns[:text_suggesting] ->
        Logger.info(
          "PipelinesLive.Editor: a suggestion asked for while one is on its way " <>
            "(user #{inspect(user && user.id)}, tenant #{tenant_id})"
        )

        {:noreply, push_suggestion(socket, request, {:error, :busy})}

      true ->
        {:noreply,
         socket
         |> Phoenix.Component.assign(:text_suggesting, {:request, request})
         |> start_async(:text_suggestion, fn ->
           {request, Completion.suggest(user, tenant_id, before, after_text)}
         end)}
    end
  end

  # The hook opened: the text as the draft is now, and what completion and
  # hover offer. The text the element was first rendered with can be the
  # stored pipeline's (the first render comes before the editing session
  # is joined), and the element is never patched after.
  def handle("pipeline_text_open", _params, socket) do
    %{assigns: assigns} = socket

    {:noreply,
     socket
     |> push_event("pipeline_text:set", %{id: dom_id(assigns), text: text(assigns)})
     |> push_event("pipeline_text:schema", %{id: dom_id(assigns), schema: schema(assigns)})}
  end

  def handle(event, params, socket) do
    Logger.warning(
      "PipelinesLive.Editor: text mode event #{event} with #{inspect(params, limit: 5)} ignored"
    )

    {:noreply, socket}
  end

  @doc """
  A suggestion's answer (`start_async(:text_suggestion, …)`), to the
  browser. One refused as switched off (a switch turned off since the
  editor opened) takes the Suggest button away too.
  """
  def handle_async({:ok, {request, {:error, :not_available} = result}}, socket),
    do:
      {:noreply,
       socket
       |> done_suggesting()
       |> Phoenix.Component.assign(:text_ai, false)
       |> push_suggestion(request, result)}

  def handle_async({:ok, {request, result}}, socket),
    do: {:noreply, socket |> done_suggesting() |> push_suggestion(request, result)}

  # A crash answers the request that was on its way (`text_suggesting`), so
  # the browser, which waits for that one, stops waiting.
  def handle_async({:exit, reason}, socket) do
    Logger.error(
      "PipelinesLive.Editor: the text suggestion crashed: #{inspect(reason, limit: 20)}"
    )

    request =
      case socket.assigns[:text_suggesting] do
        {:request, request} -> request
        _none -> nil
      end

    {:noreply, socket |> done_suggesting() |> push_suggestion(request, {:error, :crashed})}
  end

  defp done_suggesting(socket), do: Phoenix.Component.assign(socket, :text_suggesting, nil)

  defp push_suggestion(socket, request, {:ok, text}),
    do:
      push_event(socket, "pipeline_text:suggestion", %{
        id: dom_id(socket.assigns),
        request: request,
        text: text
      })

  defp push_suggestion(socket, request, {:error, reason}) do
    push_event(socket, "pipeline_text:suggestion", %{
      id: dom_id(socket.assigns),
      request: request,
      error: suggestion_error(reason)
    })
  end

  defp suggestion_error(:not_available),
    do: "Suggestions are switched off here, or need the assistant on an API backend."

  defp suggestion_error(:busy), do: "A suggestion is still on its way."
  defp suggestion_error(:no_key), do: "The assistant's API backend has no key."
  defp suggestion_error(_reason), do: "No suggestion: the assistant's backend did not answer."

  @doc """
  Whether this editor offers suggestions (`:text_ai`), worked out once the
  editor is in text mode: the assistant offered to the user in the tenant
  on an API backend (`Assistant.Completion.available?/2`).
  """
  @spec assign_ai(Phoenix.LiveView.Socket.t()) :: Phoenix.LiveView.Socket.t()
  def assign_ai(%{assigns: %{text_mode: true} = assigns} = socket)
      when not is_map_key(assigns, :text_ai) do
    Phoenix.Component.assign(
      socket,
      :text_ai,
      Completion.available?(assigns[:current_user], assigns[:tenant_id])
    )
  end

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
      branch: Enum.map(@branch, &field/1),
      catch: Enum.map(@catch_keys, &field/1),
      parameter: Enum.map(@parameter, &field/1),
      plugins:
        Enum.map(
          Catalogue.plugins(),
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
    ~w(private host_pattern deadline_ms body_max_bytes over_limit failure_log_level labels parameters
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
    current = document(assigns)

    fields
    |> Map.put("source_exchange_id", assigns.linked_exchange_id)
    |> Document.from_stored()
    |> strip_eids()
    |> carry_eids(current)
  end

  defp strip_eids(map) when is_map(map),
    do: map |> Map.drop(["_eid", "_seq"]) |> Map.new(fn {k, v} -> {k, strip_eids(v)} end)

  defp strip_eids(list) when is_list(list), do: Enum.map(list, &strip_eids/1)
  defp strip_eids(value), do: value

  defp carry_eids(new, old) when is_map(new) and is_map(old) do
    new =
      case old do
        %{"_eid" => eid} -> Map.put(new, "_eid", eid)
        _none -> new
      end

    Map.new(new, fn {key, value} -> {key, carry_eids(value, Map.get(old, key))} end)
  end

  # A node by its id, anything else by its place in the list.
  defp carry_eids(new, old) when is_list(new) and is_list(old) do
    by_id = for %{"id" => id} = item <- old, is_binary(id), into: %{}, do: {id, item}

    new
    |> Enum.with_index()
    |> Enum.map(fn
      {%{"id" => id} = item, _index} when is_binary(id) ->
        carry_eids(item, Map.get(by_id, id))

      {item, index} ->
        carry_eids(item, Enum.at(old, index))
    end)
  end

  defp carry_eids(new, _old), do: new

  # The save check of the document, as the update (or, for a pipeline not
  # stored yet, the create) would run it.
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
      actor: socket.assigns.current_user
    )
  end

  defp push_diagnostics(socket, diagnostics) do
    push_event(socket, "pipeline_text:diagnostics", %{
      id: dom_id(socket.assigns),
      diagnostics: diagnostics
    })
  end

  @doc """
  After a message of the editing session, given the session's document
  before it (`before`): when another member's change, or the session's
  copy read again (a save, a draft another instance moved), changed what
  the text shows, the text is replaced. The session also sends this
  client its own changes back, and a save's copy differs from the one
  before in editing ids alone; neither changes the text, so it stays as
  typed, with the user's layout and their place in it.
  """
  @spec after_session_message(Phoenix.LiveView.Socket.t(), term(), map() | nil) ::
          Phoenix.LiveView.Socket.t()
  def after_session_message(%{assigns: %{text_mode: true} = assigns} = socket, message, before)
      when is_tuple(message) and elem(message, 0) in [:ops, :resync] do
    text = text(assigns)

    if document(assigns) == before or (before != nil and text == render(assigns, before)) do
      socket
    else
      push_event(socket, "pipeline_text:set", %{id: dom_id(assigns), text: text})
    end
  end

  def after_session_message(socket, _message, _before), do: socket

  @doc """
  The text column: the text editor (the `PipelineText` hook, CodeMirror in
  the `lua_editor.js` bundle) and the editor's form, hidden, for Save.
  """
  attr :form, :any, required: true
  attr :text, :string, required: true
  attr :read_only, :boolean, required: true
  attr :session_form_errors, :list, required: true
  attr :ai, :boolean, default: false, doc: "whether suggestions are offered (`assign_ai/1`)"
  attr :myself, :any, required: true
  attr :dom_prefix, :string, required: true

  def text_column(assigns) do
    assigns = assign(assigns, :posted, @posted)

    ~H"""
    <div
      id={@dom_prefix <> "pipeline-editor-column-text"}
      data-editor-column="text"
      class="min-w-0 space-y-2 xl:pr-2"
    >
      <form
        id={@dom_prefix <> "pipeline-editor-form"}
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
      <.callout
        :if={@session_form_errors != []}
        id={@dom_prefix <> "editing-session-errors"}
        kind={:error}
        size={:sm}
      >
        <p :for={message <- @session_form_errors}>{message}</p>
      </.callout>
      <div class="flex flex-wrap items-center gap-2">
        <p class="flex-1 text-xs text-gray-500 dark:text-gray-400">
          The pipeline as YAML, as the export writes it. Changes go into the draft as you type;
          comments are not kept.
        </p>
        <%!-- A suggestion at the cursor (`Assistant.Completion`); the
             PipelineText hook sends it and shows the answer as ghost text. --%>
        <span
          :if={@ai and not @read_only}
          id={@dom_prefix <> "pipeline-text-suggest-status"}
          data-text-suggest-status
          class="text-xs text-gray-500 dark:text-gray-400"
          aria-live="polite"
        ></span>
        <button
          :if={@ai and not @read_only}
          type="button"
          id={@dom_prefix <> "pipeline-text-suggest"}
          data-text-suggest
          class="ap-btn ap-btn-outline ap-btn-xs"
          title="Ask the assistant for the text at the cursor (Alt+\); Tab takes it, Esc drops it"
        >
          <.icon name="hero-sparkles" class="w-3.5 h-3.5 mr-1" /> Suggest
        </button>
      </div>
      <div
        id={@dom_prefix <> "pipeline-text"}
        phx-hook="PipelineText"
        phx-update="ignore"
        phx-target={@myself}
        data-editor-src={~p"/assets/js/lua_editor.js"}
        data-read-only={to_string(@read_only)}
        data-ai={to_string(@ai and not @read_only)}
        data-editor-parent={@dom_prefix <> "pipeline-text-editor"}
      >
        <textarea
          id={@dom_prefix <> "pipeline-text-source"}
          aria-label="Pipeline as YAML"
          spellcheck="false"
          readonly={@read_only}
          class="ap-input font-mono text-xs w-full min-h-[24rem]"
        >{@text}</textarea>
        <div id={@dom_prefix <> "pipeline-text-editor"}></div>
      </div>
    </div>
    """
  end

  defp hidden_value(nil), do: ""
  defp hidden_value(value), do: to_string(value)
end
