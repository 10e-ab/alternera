defmodule AlterneraWeb.TestsLive.Editor.FlowMode do
  @moduledoc """
  The test editor's Horizontal and Vertical layouts: one mock or spy on a
  canvas, drawn like a pipeline's flow (`PipelinesLive.FlowComponents`) on
  the same `FlowCanvas` hook and `alternera-flow` classes, which pan, zoom, fit and
  go fullscreen. A probe has no such path, and keeps Parallel and Text.

  The nodes follow a request through the test:

    * a mock: Request, Match, the request's Assertions, Mock answer, Response;
    * a spy: Request, Match, the request's Assertions, Whoever answers (a
      spy never does), the answer's Assertions, Response.

  Configuration always edits: a click on a node opens its form column beside
  the canvas (`column/1`, the `alternera-test-flow-edit` wrapper; Match alone of the
  test's column, as the pipeline's Match box has its own), the other columns
  hidden and
  still in the form that Save submits. It draws the editor's working copy with the values the tenant masks masked, as Text
  does (`TextMode.display/2`), so an edit made there is on the canvas when
  the layout comes back. The outcomes are the test's last execution's, read
  once when the layout opens.

  The orientation is the layout, `?test_layout=horizontal` or `vertical`
  (`TextMode.layout_switch/1`), so the hook is handed it as
  `data-url-orientation` and the canvas's id names it: a change of
  orientation mounts the hook again, which fits the flow to it.

  The panel reads as the pipeline test's step panel
  (`Workbench.PipelineTestEditorStep`) does read only: the answer in a card
  of disabled fields (they have no name, so the form posts none of them),
  the assertions folding rows, a failure's holding its diff and reason as
  the execution's details do (`TestDisplayMasking.assertion_results/2`).

  The Text layout's sidebar (`sidebar/1`) is what the test puts out and what
  its assertions say, on what the text holds now.

  On Configuration the assertions also answer for the exchange the form
  previews (`assign_live/2`, the rows' Pass and Fail), over the last run's
  outcomes, so the canvas and the form agree while a draft changes them.

  Executions and History draw a mock or spy in the layout picked too, read
  only: the canvas, the same panels side by side in Parallel (`columns/1`),
  or the text. Executions draws the test as it is now with the outcomes of
  the run picked (`Tabs.picked/2`), History a version, and a comparison the
  newer one with the nodes that changed marked (`changed_nodes/2`, in words
  as well as the border's colour).

  On Configuration the nodes show who else is in them and what an agent
  changed (`collab`, `EditingPresence.node_badges/1`): the session's places
  as the canvas's nodes (`on_canvas/2`). The form's fields beside it open
  the before and after, as in Parallel.
  """

  use AlterneraWeb, :html

  require Logger

  alias Alternera.Testing.AssertionHelpers
  alias Alternera.Testing.Review.Assertions, as: ReviewAssertions
  alias Alternera.Testing.TestDisplayMasking
  alias AlterneraWeb.Components.AssertionBuilder
  alias AlterneraWeb.Components.AssertionDiff
  alias AlterneraWeb.Components.EditorFind
  alias AlterneraWeb.Components.TestExecutionComponents
  alias AlterneraWeb.DiffHelper
  alias AlterneraWeb.Live.Shared.TestExecutionView
  alias AlterneraWeb.PipelinesLive.EditingPresence
  alias AlterneraWeb.PipelinesLive.FlowComponents
  alias AlterneraWeb.PipelinesLive.FlowHistoryPanel
  alias AlterneraWeb.PipelinesLive.TestsPanel
  alias AlterneraWeb.ProxyMonitor.Shared.FormatHelpers
  alias AlterneraWeb.TestsLive.Editor.Tabs
  alias AlterneraWeb.TestsLive.Editor.TextMode

  @layouts [:horizontal, :vertical]
  @types ~w(mock spy)

  # A body is shown to read, not to work on: Text holds all of it.
  @body_shown 20_000
  @value_shown 200

  @doc "Whether `layout` is one of the canvas's."
  def layout?(layout), do: layout in @layouts

  @doc "Whether this test can be drawn on the canvas."
  def offered?(test), do: to_string(Map.get(test, :type)) in @types

  @doc "Whether the editor draws the canvas now."
  def drawn?(%{editor_tab: :configuration, editor_layout: layout, test: %{} = test})
      when layout in @layouts,
      do: offered?(test)

  def drawn?(_assigns), do: false

  @doc "Whether the editor holds the canvas's or the Text layout's sidebar copy."
  def shown?(%{editor_tab: :configuration, editor_layout: :text, test: %{} = test}),
    do: offered?(test)

  def shown?(%{editor_tab: tab, test: %{} = test}) when tab in [:executions, :history],
    do: offered?(test) and not is_nil(Map.get(test, :id))

  def shown?(assigns), do: drawn?(assigns)

  @doc "Whether the canvas is being edited: Edit was pressed, the form holds the node."
  def editing?(assigns), do: drawn?(assigns) and assigns[:read_only] != true

  @doc "Whether the tab only shows, so the footer has no Save: Executions, History, Activity."
  def viewing?(assigns), do: assigns[:editor_tab] in [:executions, :history, :activity]

  @doc "Whether the canvas is drawn for someone who only reads or watches: no form."
  def reading?(assigns), do: drawn?(assigns) and assigns[:read_only] == true

  @doc "The form's column that holds a node (`data-test-column`)."
  def column(node) when node in ["answer", "response_assertions"], do: "answer"
  def column(node) when node in ["request", "request_assertions"], do: "request"
  def column("match"), do: "match"
  def column(node) when node in [nil, "upstream", "response"], do: "none"
  def column(_node), do: "test"

  @doc """
  The working copy `doc` as the canvas shows it (`:flow_doc`), the node
  picked (`:flow_selected`, what the test does by default) and the last
  execution (`:flow_run`, read once per test; `:flow_run` set to nil reads
  it again).
  """
  @spec assign_flow(Phoenix.LiveView.Socket.t(), map()) :: Phoenix.LiveView.Socket.t()
  def assign_flow(socket, doc) do
    socket
    |> assign(:flow_doc, TextMode.display(doc, socket.assigns.masking))
    |> assign_new(:flow_mask, fn ->
      TestDisplayMasking.scope(socket.assigns.current_user, socket.assigns.tenant_id)
    end)
    |> assign_new(:flow_selected, fn ->
      if doc["type"] |> to_string() == "spy", do: "response_assertions", else: "answer"
    end)
    |> assign_run()
    |> assign_live(doc)
  end

  # What the working copy's assertions say of the exchange the form previews,
  # the rows' Pass and Fail: on the canvas too, so the two agree.
  defp assign_live(socket, doc) do
    exchange = socket.assigns[:exchange_data]

    live =
      for assertion <- assertions(doc, :request) ++ assertions(doc, :response),
          assertion["enabled"] != false,
          id = assertion["id"],
          %{passed: passed} <- [AssertionBuilder.evaluate_assertion_live(assertion, exchange)],
          into: %{},
          do: {id, passed}

    update(socket, :flow_run, &Map.put(&1, :live, live))
  end

  defp assign_run(socket) do
    %{test: test, current_user: user, tenant_id: tenant_id} = socket.assigns
    id = Map.get(test, :id)

    case socket.assigns[:flow_run] do
      %{test_id: ^id} ->
        socket

      _other ->
        assign(socket, :flow_run, %{
          test_id: id,
          execution: last_run(id, user, tenant_id),
          mask: socket.assigns.flow_mask
        })
    end
  end

  defp last_run(nil, _user, _tenant_id), do: nil

  defp last_run(id, user, tenant_id) do
    case TestExecutionView.recent(id, user, tenant_id, 1) do
      {:ok, [execution]} ->
        AssertionHelpers.enrich_assertion_results(execution)

      {:ok, []} ->
        nil

      {:error, error} ->
        Logger.error("Failed to read the last execution of test #{id}: #{inspect(error)}")
        nil
    end
  end

  @doc """
  The test's assertions on `side`, `:request` or `:response`, groups
  flattened. A mock parks those on the request under `"request"`, as a
  group or a plain list, and has none on its own answer.
  """
  @spec assertions(map(), :request | :response) :: [map()]
  def assertions(doc, :request), do: flatten((doc["assertions"] || %{})["request"])

  def assertions(doc, :response) do
    if to_string(doc["type"]) == "spy",
      do: flatten(Map.delete(doc["assertions"] || %{}, "request")),
      else: []
  end

  defp flatten(list) when is_list(list), do: list

  defp flatten(%{} = group) do
    flatten(group["assertions"]) ++ Enum.flat_map(group["groups"] || [], &flatten/1)
  end

  defp flatten(_none), do: []

  # What each node shows, for telling two versions apart.
  @node_fields %{
    "test" => ~w(name description enabled priority labels),
    "match" => ~w(host_pattern conditions),
    "request" => ~w(request_headers query_params request_text_body),
    "answer" => ~w(status_code response_headers response_text_body response_delay_ms
                   concurrency_limit queue_size queue_timeout_ms over_limit_status
                   response_script)
  }

  @doc "The nodes of `newer` that read differently in `older`."
  @spec changed_nodes(map(), map()) :: [String.t()]
  def changed_nodes(older, newer) do
    fields =
      for {node, fields} <- @node_fields,
          Enum.any?(fields, &(comparable(older[&1]) != comparable(newer[&1]))),
          do: node

    sides =
      for {node, side} <- [request_assertions: :request, response_assertions: :response],
          comparable(assertions(older, side)) != comparable(assertions(newer, side)),
          do: to_string(node)

    fields ++ sides
  end

  # The editor's ids differ from one read of a document to the next.
  defp comparable(list) when is_list(list), do: Enum.map(list, &comparable/1)

  defp comparable(%{} = map),
    do: map |> Map.drop(~w(_eid _key)) |> Map.new(fn {key, value} -> {key, comparable(value)} end)

  defp comparable(value), do: value

  # The session's places as the canvas's nodes, so its chips and marks read
  # them as a card's read the document's.
  defp on_canvas(nil, _doc), do: nil

  defp on_canvas(collab, doc) do
    spy? = to_string(doc["type"]) == "spy"

    %{
      collab
      | participants:
          Enum.map(collab.participants, &%{&1 | focus: canvas_node(&1.focus, &1[:field], spy?)}),
        marks: Enum.map(collab.marks, &%{&1 | node: canvas_node(&1.node, &1.field, spy?)})
    }
  end

  defp canvas_node(nil, _field, _spy?), do: nil
  defp canvas_node("match", _field, _spy?), do: "match"
  defp canvas_node("labels", _field, _spy?), do: "test"

  defp canvas_node(list, _field, _spy?) when list in ["request_headers", "query_params"],
    do: "request"

  defp canvas_node(_eid, "condition", _spy?), do: "match"
  defp canvas_node(_id, "header", _spy?), do: "answer"
  defp canvas_node("meta", "assertions", true), do: "response_assertions"
  defp canvas_node("meta", "assertions", false), do: "request_assertions"

  defp canvas_node("meta", field, _spy?) do
    Enum.find_value(@node_fields, "test", fn {node, fields} -> if field in fields, do: node end)
  end

  defp canvas_node(_node, _field, _spy?), do: "test"

  @doc "The id of the canvas `canvas/1` draws, for `controls/1`'s `for`."
  @spec canvas_id(String.t(), atom(), String.t()) :: String.t()
  def canvas_id(dom_prefix, layout, scope \\ ""),
    do: dom_prefix <> "test-flow-#{scope}#{layout}"

  @doc """
  The canvas's zoom, Fit and Fullscreen buttons, as the pipeline flow's
  toolbar has them. Inside the canvas without `for`; in a toolbar of the
  page with `for` naming the canvas (`canvas_id/3`), whose `FlowCanvas`
  hook then answers them (`data-flow-controls-for`).
  """
  attr :id, :string, required: true
  attr :for, :string, default: nil
  attr :class, :any, default: nil

  attr :fullscreen_only, :boolean,
    default: false,
    doc: "shown only while the canvas is fullscreen (app.css sets its display, so no `flex`)"

  def controls(assigns) do
    ~H"""
    <div
      id={@id}
      phx-update="ignore"
      data-flow-controls-for={@for}
      class={[
        if(@fullscreen_only, do: "alternera-flow-fullscreen-only", else: "flex"),
        "flex-wrap items-center gap-2",
        @class
      ]}
    >
      <button
        type="button"
        data-flow-action="zoom-out"
        class="alternera-icon-btn"
        aria-label="Zoom out"
        title="Zoom out (-)"
      >
        <.icon name="hero-minus" class="w-4 h-4" />
      </button>
      <button
        type="button"
        data-flow-action="reset"
        data-flow-zoom-label
        class="alternera-btn alternera-btn-outline alternera-btn-xs min-w-[3.5rem] tabular-nums"
        title="Actual size (0)"
      >
        100%
      </button>
      <button
        type="button"
        data-flow-action="zoom-in"
        class="alternera-icon-btn"
        aria-label="Zoom in"
        title="Zoom in (+)"
      >
        <.icon name="hero-plus" class="w-4 h-4" />
      </button>
      <button
        type="button"
        data-flow-action="fit"
        class="alternera-btn alternera-btn-secondary alternera-btn-xs"
        title="Fit to view (F)"
      >
        <.icon name="hero-arrows-pointing-in" class="w-4 h-4 mr-1" /> Fit
      </button>
      <button
        type="button"
        data-flow-action="fullscreen"
        class="alternera-btn alternera-btn-secondary alternera-btn-xs"
        title="Fullscreen"
      >
        <.icon name="hero-arrows-pointing-out" class="w-4 h-4 mr-1" />
        <span data-flow-fullscreen-label>Fullscreen</span>
      </button>
    </div>
    """
  end

  attr :doc, :map, required: true
  attr :layout, :atom, required: true
  attr :run, :any, required: true
  attr :selected, :string, default: nil
  attr :editing, :boolean, default: false, doc: "the form holds the node, beside the canvas"
  attr :scope, :string, default: "", doc: "a tab's prefix in the canvas's id"
  attr :changed, :list, default: [], doc: "the nodes a comparison marks"
  attr :run_label, :any, default: "Last run", doc: "what `run` is; nil when a run has no place"
  attr :collab, :map, default: nil, doc: "who is where, `EditingFeedback.collab/7`"
  attr :user, :any, required: true
  attr :myself, :any, required: true
  attr :dom_prefix, :string, required: true

  attr :outer_controls, :boolean,
    default: false,
    doc: "the page draws the zoom controls in its toolbar (`controls/1` with `for`)"

  def canvas(assigns) do
    results = results(assigns.run)

    assigns =
      assign(assigns,
        collab: on_canvas(assigns.collab, assigns.doc),
        id: canvas_id(assigns.dom_prefix, assigns.layout, assigns.scope),
        spy?: to_string(assigns.doc["type"]) == "spy",
        results: results,
        on_request: assertions(assigns.doc, :request),
        on_response: assertions(assigns.doc, :response),
        execution: shown_execution(assigns.run),
        verdict: verdict(assigns.run)
      )

    ~H"""
    <div
      id={@id}
      phx-hook="FlowCanvas"
      phx-target={@myself}
      data-flow-selected={@selected}
      data-orientation={@layout}
      data-url-orientation={@layout}
      data-flow-refit
      class="alternera-flow alternera-card mt-3"
    >
      <%!-- The browser's alone (`FlowCanvas`). With `outer_controls` the
         page draws them in its toolbar (`controls/1`), and the card's
         own row shows only in fullscreen, where the toolbar is not. --%>
      <.controls
        id={@id <> "-controls"}
        fullscreen_only={@outer_controls}
        class="justify-end border-b border-gray-200 px-3 py-2 dark:border-gray-700"
      />

      <div class="alternera-flow-body">
        <div
          data-flow-viewport
          tabindex="0"
          class="alternera-flow-viewport"
          aria-label="The test's flow"
        >
          <div data-flow-world class="alternera-flow-world">
            <.sheet
              id={@id}
              doc={@doc}
              spy?={@spy?}
              execution={@execution}
              selected={@selected}
              changed={@changed}
              run_label={@run_label}
              collab={@collab}
            />

            <div class="alternera-flow-seq">
              <button
                type="button"
                id={@id <> "-node-request"}
                data-flow-node="request"
                data-selected={selected(@selected, "request")}
                data-diff={diff(@changed, "request")}
                class={["alternera-flow-terminal", EditingPresence.node_accent(@collab, "request")]}
                title="The request the test was made from"
              >
                <EditingPresence.node_badges
                  id={@id <> "-node-request-editing"}
                  node="request"
                  collab={@collab}
                />
                <FlowHistoryPanel.diff_badge :if={diff(@changed, "request")} mark={:changed} />
                Request
                <span :if={method(@doc)} class="alternera-pill alternera-pill-gray font-mono">{method(
                  @doc
                )}</span>
              </button>
              <span class="alternera-flow-arrow"></span>

              <.box
                id={@id}
                node="match"
                name="Match"
                selected={@selected}
                changed={@changed}
                collab={@collab}
              >
                <:note>{count(conditions(@doc), "condition")}</:note>
                <span :if={present(@doc["host_pattern"])} class="block font-mono">
                  {@doc["host_pattern"]}
                </span>
                <span class="block">{conditions_text(@doc)}</span>
              </.box>
              <span class="alternera-flow-arrow"></span>

              <.box
                id={@id}
                node="request_assertions"
                name="Assertions"
                selected={@selected}
                changed={@changed}
              >
                <:note>on the request</:note>
                <.tally assertions={@on_request} results={@results} />
              </.box>
              <span class="alternera-flow-arrow"></span>

              <%= if @spy? do %>
                <.box
                  id={@id}
                  node="upstream"
                  name="Whoever answers"
                  selected={@selected}
                  class="border-dashed bg-transparent dark:bg-transparent"
                >
                  <span class="block">Upstream, a pipeline or a mock. The spy only watches.</span>
                </.box>
                <span class="alternera-flow-arrow"></span>

                <.box
                  id={@id}
                  node="response_assertions"
                  name="Assertions"
                  selected={@selected}
                  changed={@changed}
                  collab={@collab}
                >
                  <:note>on the answer</:note>
                  <.tally assertions={@on_response} results={@results} />
                </.box>
              <% else %>
                <.box
                  id={@id}
                  node="answer"
                  name="Mock answer"
                  selected={@selected}
                  changed={@changed}
                  collab={@collab}
                >
                  <:note>{@doc["status_code"]} {content_type(@doc)}</:note>
                  <span class="block">{answer_text(@doc)}</span>
                  <span class="block">No upstream call</span>
                </.box>
              <% end %>
              <span class="alternera-flow-arrow"></span>

              <button
                type="button"
                id={@id <> "-node-response"}
                data-flow-node="response"
                data-selected={selected(@selected, "response")}
                class="alternera-flow-terminal"
                title="How the test ends"
              >
                Response <.run_pill execution={@execution} verdict={@verdict} />
              </button>
            </div>
          </div>
        </div>

        <FlowComponents.resize_handle edge="details" />
        <.details
          :if={@selected && not @editing}
          id={@id <> "-panel"}
          doc={@doc}
          run={@run}
          selected={@selected}
          run_label={@run_label}
          user={@user}
          close={true}
          myself={@myself}
        />
        <FlowComponents.resize_handle :if={@editing} edge="form" />
      </div>
    </div>
    """
  end

  attr :doc, :map, required: true
  attr :run, :any, required: true
  attr :changed, :list, default: []
  attr :run_label, :any, default: "Last run"
  attr :outcomes_only, :boolean, default: false, doc: "without the test's own column"
  attr :user, :any, required: true
  attr :id, :string, required: true

  @doc """
  The test's panels side by side, in the Parallel form's columns: the test,
  and a mock's answer before its request assertions, a spy's the other way
  round. Read only, for Executions and History.
  """
  def columns(assigns) do
    assigns =
      assign(assigns,
        columns: columns_of(assigns.doc, assigns.outcomes_only),
        results: results(assigns.run),
        observed: observed(assigns.run),
        on_request: assertions(assigns.doc, :request),
        on_response: assertions(assigns.doc, :response),
        execution: shown_execution(assigns.run)
      )

    ~H"""
    <div id={@id} class="alternera-test-columns">
      <div :for={column <- @columns} class="min-w-0 space-y-3">
        <section
          :for={node <- column}
          id={@id <> "-" <> node}
          data-diff={diff(@changed, node)}
          class="alternera-card p-4"
        >
          <div class="mb-2 flex flex-wrap items-center justify-between gap-2">
            <h3 class="text-sm font-semibold text-gray-900 dark:text-white">{title(node)}</h3>
            <FlowHistoryPanel.diff_badge :if={diff(@changed, node)} mark={:changed} />
          </div>
          <div class="space-y-4 text-sm">
            <.panel
              id={@id <> "-" <> node}
              selected={node}
              doc={@doc}
              results={@results}
              observed={@observed}
              on_request={@on_request}
              on_response={@on_response}
              execution={@execution}
              run_label={@run_label}
              user={@user}
            />
          </div>
        </section>
      </div>
    </div>
    """
  end

  defp columns_of(doc, true), do: doc |> columns_of(false) |> tl()

  defp columns_of(doc, false) do
    if to_string(doc["type"]) == "spy",
      do: [
        ~w(test match request),
        ~w(request_assertions),
        ~w(upstream response_assertions response)
      ],
      else: [~w(test match request), ~w(answer response), ~w(request_assertions)]
  end

  @doc """
  The sidebar of the Text layout: its assertions' results, then the test's
  output (a mock's answer, and how the run ended), on what the text holds now.
  """
  attr :doc, :map, required: true
  attr :run, :any, required: true
  attr :run_label, :any, default: "Last run"
  attr :user, :any, required: true
  attr :dom_prefix, :string, required: true

  def sidebar(assigns) do
    assigns =
      assign(assigns,
        id: assigns.dom_prefix <> "test-text-sidebar",
        spy?: to_string(assigns.doc["type"]) == "spy",
        results: results(assigns.run),
        observed: observed(assigns.run),
        on_request: assertions(assigns.doc, :request),
        on_response: assertions(assigns.doc, :response),
        execution: shown_execution(assigns.run),
        verdict: verdict(assigns.run)
      )

    ~H"""
    <div id={@id} class="alternera-card min-w-0 space-y-4 p-4 text-sm">
      <section id={@id <> "-assertions"} class="space-y-2">
        <div class="flex items-center justify-between gap-2">
          <h2 class="text-sm font-semibold text-gray-900 dark:text-white">Assertions</h2>
          <.run_pill execution={@execution} verdict={@verdict} />
        </div>
        <p
          :if={@on_request == [] and @on_response == []}
          class="text-sm text-gray-500 dark:text-gray-400"
        >
          No assertions.
        </p>
        <div :if={@on_request != []}>
          <h3 class="alternera-flow-details-heading">On the request</h3>
          <.assertion_rows
            id={@id <> "-request"}
            run={@execution && @execution.id}
            assertions={@on_request}
            results={@results}
            observed={@observed}
          />
        </div>
        <div :if={@on_response != []}>
          <h3 class="alternera-flow-details-heading">On the answer</h3>
          <.assertion_rows
            id={@id <> "-answer-assertions"}
            run={@execution && @execution.id}
            assertions={@on_response}
            results={@results}
            observed={@observed}
          />
        </div>
      </section>
      <section id={@id <> "-output"} class="space-y-3">
        <h2 class="text-sm font-semibold text-gray-900 dark:text-white">Output</h2>
        <.panel
          :if={not @spy?}
          id={@id <> "-answer"}
          selected="answer"
          doc={@doc}
          results={@results}
          on_request={@on_request}
          on_response={@on_response}
          execution={@execution}
          run_label={@run_label}
          user={@user}
        />
        <.panel
          id={@id <> "-response"}
          selected="response"
          doc={@doc}
          results={@results}
          on_request={@on_request}
          on_response={@on_response}
          execution={@execution}
          run_label={@run_label}
          user={@user}
        />
      </section>
    </div>
    """
  end

  attr :id, :string, required: true
  attr :doc, :map, required: true
  attr :run, :any, required: true
  attr :selected, :string, required: true
  attr :run_label, :any, required: true
  attr :user, :any, required: true
  attr :close, :boolean, required: true
  attr :myself, :any, required: true
  attr :class, :any, default: nil

  defp details(assigns) do
    assigns =
      assign(assigns,
        results: results(assigns.run),
        observed: observed(assigns.run),
        on_request: assertions(assigns.doc, :request),
        on_response: assertions(assigns.doc, :response),
        execution: shown_execution(assigns.run)
      )

    ~H"""
    <aside id={@id} class={["alternera-flow-details", @class]} aria-label="The node picked">
      <div class="flex items-start justify-between gap-2 border-b border-gray-200 px-4 py-3 dark:border-gray-700">
        <div class="min-w-0">
          <h2 class="text-sm font-semibold text-gray-900 dark:text-white">{title(@selected)}</h2>
          <p class="text-xs text-gray-500 dark:text-gray-400">
            {subtitle(@selected)}
          </p>
        </div>
        <button
          :if={@close}
          type="button"
          id={@id <> "-close"}
          phx-click="test_flow_close"
          phx-target={@myself}
          class="alternera-icon-btn shrink-0"
          title="Close"
          aria-label="Close"
        >
          <.icon name="hero-x-mark" class="w-4 h-4" />
        </button>
      </div>
      <%!-- `pb-20`: the frame's Close and Save float over this corner. --%>
      <div class="min-h-0 flex-1 space-y-4 overflow-y-auto px-4 pb-20 pt-3 text-sm">
        <.panel
          id={@id}
          selected={@selected}
          doc={@doc}
          results={@results}
          observed={@observed}
          on_request={@on_request}
          on_response={@on_response}
          execution={@execution}
          run_label={@run_label}
          user={@user}
        />
      </div>
    </aside>
    """
  end

  attr :id, :string, required: true
  attr :doc, :map, required: true
  attr :spy?, :boolean, required: true
  attr :execution, :any, required: true
  attr :selected, :string, default: nil
  attr :changed, :list, required: true
  attr :run_label, :any, required: true
  attr :collab, :map, default: nil

  defp sheet(assigns) do
    ~H"""
    <%!-- What the test is, over its flow: as a pipeline's Settings card says it. --%>
    <button
      type="button"
      id={@id <> "-node-test"}
      data-flow-node="test"
      data-selected={selected(@selected, "test")}
      data-diff={diff(@changed, "test")}
      class={["alternera-flow-sheet", EditingPresence.node_accent(@collab, "test")]}
      title="The test's own settings"
    >
      <EditingPresence.node_badges id={@id <> "-node-test-editing"} node="test" collab={@collab} />
      <span class="alternera-flow-sheet-band">
        <span class="alternera-flow-sheet-kind">{if @spy?, do: "Spy", else: "Mock"}</span>
        <span class="alternera-flow-sheet-name">{@doc["name"]}</span>
      </span>
      <span class="alternera-flow-sheet-body">
        <span class="flex flex-wrap items-center gap-x-3 gap-y-1">
          <span class={[
            "alternera-pill",
            if(@doc["enabled"], do: "alternera-pill-sky", else: "alternera-pill-gray")
          ]}>
            {if @doc["enabled"], do: "Enabled", else: "Disabled"}
          </span>
          <span><span class="alternera-flow-sheet-label">Priority</span> {@doc["priority"]}</span>
          <span :if={@run_label} id={@id <> "-last-run"}>
            <span class="alternera-flow-sheet-label">{@run_label}</span> {run_word(@execution)}
          </span>
          <FlowHistoryPanel.diff_badge :if={diff(@changed, "test")} mark={:changed} />
        </span>
      </span>
    </button>
    """
  end

  attr :id, :string, required: true
  attr :node, :string, required: true
  attr :name, :string, required: true
  attr :selected, :string, default: nil
  attr :class, :any, default: nil
  attr :changed, :list, default: []
  attr :collab, :map, default: nil
  slot :note
  slot :inner_block, required: true

  defp box(assigns) do
    ~H"""
    <button
      type="button"
      id={@id <> "-node-" <> @node}
      data-flow-node={@node}
      data-selected={selected(@selected, @node)}
      data-diff={diff(@changed, @node)}
      class={["alternera-flow-node", @class, EditingPresence.node_accent(@collab, @node)]}
    >
      <EditingPresence.node_badges
        id={@id <> "-node-" <> @node <> "-editing"}
        node={@node}
        collab={@collab}
      />
      <FlowHistoryPanel.diff_badge
        :if={diff(@changed, @node)}
        mark={:changed}
        class="self-start"
      />
      <span class="alternera-flow-node-name">{@name}</span>
      <span :if={@note != []} class="alternera-flow-node-id">{render_slot(@note)}</span>
      <span class="alternera-flow-node-summary">{render_slot(@inner_block)}</span>
    </button>
    """
  end

  attr :assertions, :list, required: true
  attr :results, :map, required: true

  defp tally(assigns) do
    assigns = assign(assigns, tally: tally_of(assigns.assertions, assigns.results))

    ~H"""
    <span :if={@assertions == []} class="block italic">No assertions</span>
    <span :if={@tally} class={["alternera-pill", TestsPanel.outcome_pill(@tally.outcome)]}>
      {@tally.text}
    </span>
    <span :if={@assertions != [] and is_nil(@tally)} class="block">
      {count(@assertions, "assertion")}
    </span>
    """
  end

  defp tally_of(assertions, results) do
    outcomes = for %{"id" => id} <- assertions, is_map_key(results, id), do: results[id]
    failed = Enum.count(outcomes, &(&1 == false))

    cond do
      outcomes == [] -> nil
      failed > 0 -> %{outcome: :failed, text: "#{failed} failed of #{length(outcomes)}"}
      true -> %{outcome: :passed, text: "#{length(outcomes)} passed"}
    end
  end

  attr :execution, :any, required: true
  attr :verdict, :atom, default: nil

  defp run_pill(%{verdict: verdict} = assigns) when not is_nil(verdict) do
    ~H"""
    <span class={["alternera-pill", TestsPanel.outcome_pill(@verdict)]}>
      {if @verdict == :passed, do: "Passed", else: "Failed"}
    </span>
    """
  end

  defp run_pill(assigns) do
    ~H"""
    <span
      :if={@execution}
      class={["alternera-pill", TestsPanel.outcome_pill(run_outcome(@execution))]}
    >
      {run_word(@execution)}
    </span>
    """
  end

  # The working copy's assertions on the previewed exchange, when it has any:
  # they say more of this draft than its last run does.
  defp verdict(%{live: live}) when map_size(live) > 0,
    do: if(Enum.all?(Map.values(live)), do: :passed, else: :failed)

  defp verdict(_run), do: nil

  attr :id, :string, required: true
  attr :selected, :string, required: true
  attr :doc, :map, required: true
  attr :results, :map, required: true
  attr :observed, :map, default: %{}
  attr :on_request, :list, required: true
  attr :on_response, :list, required: true
  attr :execution, :any, required: true
  attr :run_label, :any, default: "Last run"
  attr :user, :any, required: true

  defp panel(%{selected: "test"} = assigns) do
    ~H"""
    <.alternera_detail_list layout="rows">
      <:item label="Name">{@doc["name"]}</:item>
      <:item :if={present(@doc["description"])} label="Description">{@doc["description"]}</:item>
      <:item label="State">
        <span class={[
          "alternera-pill",
          if(@doc["enabled"], do: "alternera-pill-sky", else: "alternera-pill-gray")
        ]}>
          {if @doc["enabled"], do: "Enabled", else: "Disabled"}
        </span>
      </:item>
      <:item label="Priority">{@doc["priority"]}</:item>
    </.alternera_detail_list>
    <.pair_rows title="Labels" rows={labels(@doc)} />
    """
  end

  defp panel(%{selected: "request"} = assigns) do
    ~H"""
    <.pair_rows title="Headers" rows={pairs(@doc["request_headers"])} />
    <.pair_rows title="Query" rows={pairs(@doc["query_params"])} />
    <.body id={@id <> "-request-body"} title="Body" body={@doc["request_text_body"]} />
    <p
      :if={
        pairs(@doc["request_headers"]) == [] and pairs(@doc["query_params"]) == [] and
          is_nil(present(@doc["request_text_body"]))
      }
      class="text-sm text-gray-500 dark:text-gray-400"
    >
      This test holds no stored request.
    </p>
    """
  end

  defp panel(%{selected: "match"} = assigns) do
    ~H"""
    <.alternera_detail_list layout="rows">
      <:item label="Host">
        <span class="font-mono">{present(@doc["host_pattern"]) || "Any"}</span>
      </:item>
    </.alternera_detail_list>
    <section>
      <h3 class="alternera-flow-details-heading">Conditions</h3>
      <p :if={all_conditions(@doc) == []} class="text-xs text-gray-500 dark:text-gray-400">
        None: every request to the host matches.
      </p>
      <ul class="space-y-1">
        <li
          :for={condition <- all_conditions(@doc)}
          class="rounded bg-gray-50 px-2 py-1 font-mono text-xs text-gray-800 break-words dark:bg-gray-900/60 dark:text-gray-200"
        >
          {condition["type"]} {condition_row(condition)}
        </li>
      </ul>
    </section>
    """
  end

  defp panel(%{selected: "request_assertions"} = assigns) do
    ~H"""
    <.assertion_rows
      id={@id}
      run={@execution && @execution.id}
      assertions={@on_request}
      results={@results}
      observed={@observed}
    />
    """
  end

  defp panel(%{selected: "response_assertions"} = assigns) do
    ~H"""
    <.assertion_rows
      id={@id}
      run={@execution && @execution.id}
      assertions={@on_response}
      results={@results}
      observed={@observed}
    />
    """
  end

  defp panel(%{selected: "answer"} = assigns) do
    ~H"""
    <section>
      <h3 class="alternera-flow-details-heading">Mock</h3>
      <div class="alternera-card space-y-2 p-3">
        <h4 class="text-sm font-semibold text-gray-900 dark:text-gray-100">Mock answer</h4>
        <div class="flex flex-wrap items-center gap-4">
          <label class="flex items-center gap-2 text-xs font-medium text-gray-700 dark:text-gray-200">
            Status
            <input type="text" value={@doc["status_code"]} disabled class="alternera-input-sm w-24" />
          </label>
          <label class="flex items-center gap-2 text-xs font-medium text-gray-700 dark:text-gray-200">
            Delay
            <input
              type="text"
              value={"#{@doc["response_delay_ms"] || 0} ms"}
              disabled
              class="alternera-input-sm w-24"
            />
          </label>
          <label class="flex items-center gap-2 text-xs font-medium text-gray-700 dark:text-gray-200">
            Concurrency
            <input
              type="text"
              value={@doc["concurrency_limit"] || "No limit"}
              disabled
              class="alternera-input-sm w-24"
            />
          </label>
        </div>
        <.pair_rows title="Headers" rows={headers(@doc)} />
        <.body id={@id <> "-answer-body"} title="Body" body={@doc["response_text_body"]} />
        <.body id={@id <> "-answer-script"} title="Script" body={@doc["response_script"]} />
      </div>
    </section>
    """
  end

  defp panel(%{selected: "upstream"} = assigns) do
    ~H"""
    <p class="text-sm text-gray-700 dark:text-gray-200">
      A spy never answers, and never changes what happens to the request it
      matches. It checks the answer the client gets, whoever gave it.
    </p>
    """
  end

  # A version holds no run: its Response is what the version says of it.
  defp panel(%{selected: "response", run_label: nil} = assigns) do
    selected =
      if to_string(assigns.doc["type"]) == "spy", do: "response_assertions", else: "answer"

    panel(assign(assigns, :selected, selected))
  end

  defp panel(%{selected: "response"} = assigns) do
    ~H"""
    <p :if={is_nil(@execution)} class="text-sm text-gray-500 dark:text-gray-400">
      This test has not run yet.
    </p>
    <.alternera_detail_list :if={@execution} layout="rows">
      <:item label={@run_label}><.run_pill execution={@execution} /></:item>
      <:item label="When">{Tabs.at(@execution.inserted_at, @user)}</:item>
      <:item :if={@execution.failure_reason} label="Why">{@execution.failure_reason}</:item>
    </.alternera_detail_list>
    """
  end

  defp panel(assigns) do
    ~H"""
    """
  end

  attr :id, :string, required: true
  attr :run, :any, default: nil, doc: "the run's id: a row opens by its outcome, once per run"
  attr :assertions, :list, required: true
  attr :results, :map, required: true
  attr :observed, :map, default: %{}

  defp assertion_rows(assigns) do
    ~H"""
    <p :if={@assertions == []} class="text-sm text-gray-500 dark:text-gray-400">No assertions.</p>
    <.fold_row
      :for={{assertion, index} <- Enum.with_index(@assertions)}
      id={"#{@id}-#{@run}-assertion-#{index}"}
      open={@results[assertion["id"]] == false}
      label={humanize(assertion["type"])}
      detail={AssertionBuilder.row_summary(assertion)}
    >
      <:trailing>
        <span :if={assertion["enabled"] == false} class="alternera-pill alternera-pill-gray">Off</span>
        <span
          :if={assertion["enabled"] != false and is_map_key(@results, assertion["id"])}
          class={[
            "alternera-pill",
            TestsPanel.outcome_pill(if(@results[assertion["id"]], do: :passed, else: :failed))
          ]}
        >
          {if @results[assertion["id"]], do: "Passed", else: "Failed"}
        </span>
      </:trailing>
      <div class="space-y-2">
        <input
          type="text"
          value={operator(assertion["operator"])}
          disabled
          aria-label="Check"
          class="alternera-input-sm w-full"
        />
        <% seen = @observed[assertion["id"]] || %{} %>
        <% lines = diff_lines(seen, @results[assertion["id"]]) %>
        <AssertionDiff.assertion_diff
          :if={lines not in [nil, []]}
          id={"#{@id}-assertion-#{index}-diff"}
          lines={lines}
        />
        <p :if={lines == []} class="text-xs text-gray-600 dark:text-gray-300">
          {identical_note(seen)}
        </p>
        <textarea
          :if={is_nil(lines) and present(assertion["value"])}
          disabled
          rows="4"
          aria-label="Value"
          class="alternera-input-sm w-full font-mono"
        >{plain(assertion["value"])}</textarea>
        <p
          :if={is_nil(lines) and seen[:actual]}
          id={"#{@id}-assertion-#{index}-recorded"}
          class="break-words text-xs text-gray-600 dark:text-gray-300"
        >
          Recorded: <span class="font-mono">{recorded(seen[:actual])}</span>
        </p>
        <p
          :if={@results[assertion["id"]] == false and seen[:reason]}
          id={"#{@id}-assertion-#{index}-reason"}
          class="break-words text-xs text-gray-600 dark:text-gray-300"
        >
          Reason: {AssertionHelpers.reason_text(seen[:reason])}
        </p>
      </div>
    </.fold_row>
    """
  end

  attr :title, :string, required: true
  attr :rows, :list, required: true

  defp pair_rows(assigns) do
    ~H"""
    <section :if={@rows != []}>
      <h3 class="alternera-flow-details-heading">{@title}</h3>
      <div class="space-y-1.5">
        <div :for={{name, value} <- @rows} class="flex items-center gap-2">
          <input
            type="text"
            value={to_string(name)}
            disabled
            aria-label={"#{@title} name"}
            class="alternera-input-sm w-1/3 min-w-0 font-mono"
          />
          <input
            type="text"
            value={plain(value)}
            disabled
            aria-label={"#{@title} value"}
            class="alternera-input-sm min-w-0 flex-1 font-mono"
          />
        </div>
      </div>
    </section>
    """
  end

  attr :id, :string, required: true
  attr :title, :string, required: true
  attr :body, :any, required: true

  defp body(assigns) do
    ~H"""
    <section :if={present(@body)}>
      <div class="flex items-center justify-between gap-2">
        <h3 class="alternera-flow-details-heading">{@title}</h3>
        <EditorFind.editor_find
          id={@id <> "-find"}
          target_id={@id}
          mode="textarea"
          placeholder={"Find in " <> String.downcase(@title)}
          input_class="w-36"
        />
      </div>
      <div class="relative">
        <textarea
          id={@id}
          disabled
          rows="5"
          aria-label={@title}
          class="alternera-input-sm w-full font-mono"
        >{shown(@body)}</textarea>
        <EditorFind.find_mirror for={@id} />
      </div>
    </section>
    """
  end

  defp shown(body), do: String.slice(to_string(body), 0, @body_shown)

  # The hook marks a pick on a patch; as it mounts, the render does.
  defp selected(selected, node), do: selected == node && ""

  defp diff(changed, node), do: if(node in changed, do: :changed)

  defp title("test"), do: "Test"
  defp title("request"), do: "Request"
  defp title("match"), do: "Match"
  defp title("request_assertions"), do: "Assertions on the request"
  defp title("response_assertions"), do: "Assertions on the answer"
  defp title("answer"), do: "Mock answer"
  defp title("upstream"), do: "Whoever answers"
  defp title("response"), do: "Response"
  defp title(_other), do: ""

  defp subtitle("test"), do: "The test's own settings."
  defp subtitle("request"), do: "The request the test was made from."
  defp subtitle("match"), do: "A request this test takes holds all of these."
  defp subtitle("request_assertions"), do: "Checked on what the client sent."
  defp subtitle("response_assertions"), do: "Checked on what the client gets, whoever gave it."
  defp subtitle("answer"), do: "What the client gets back."
  defp subtitle("upstream"), do: "The spy does not take part."
  defp subtitle("response"), do: "How the run ended."
  defp subtitle(_other), do: ""

  defp results(%{} = run), do: Map.merge(run_results(run), Map.get(run, :live, %{}))
  defp results(_none), do: %{}

  defp run_results(%{execution: %{} = execution}) do
    for item <- ReviewAssertions.result_list(execution),
        id = item["assertion_id"] || item[:assertion_id],
        into: %{},
        do: {id, (item["passed"] || item[:passed]) == true}
  end

  defp run_results(_none), do: %{}

  # The run's execution as it is drawn: its failure reason masked. Its
  # results are masked in `observed/1`.
  defp shown_execution(%{execution: %{} = execution, mask: mask}),
    do: %{execution | failure_reason: TestDisplayMasking.failure_reason(execution, mask)}

  defp shown_execution(_none), do: nil

  # What a run saw, by assertion, masked as the execution's details are.
  defp observed(%{execution: %{} = execution, mask: mask}) do
    masked = TestDisplayMasking.assertion_results(execution, mask)

    for item <- ReviewAssertions.result_list(masked),
        id = item["assertion_id"] || item[:assertion_id],
        into: %{} do
      {id,
       %{
         expected: item["expected"] || item[:expected],
         actual: item["actual"] || item[:actual],
         reason: item["reason"] || item[:reason],
         redacted: TestExecutionComponents.redacted_values(execution, item)
       }}
    end
  end

  defp observed(_none), do: %{}

  # A failure's diff, as the execution's details draw it; nil without one.
  defp diff_lines(%{expected: expected, actual: actual}, false)
       when not is_nil(expected) and not is_nil(actual),
       do: DiffHelper.compute_diff(text(expected), text(actual))

  defp diff_lines(_seen, _passed), do: nil

  # Two values that are drawn alike.
  defp identical_note(%{redacted: %{expected: expected, actual: actual}})
       when expected or actual,
       do: "The compared values were redacted before they were stored."

  defp identical_note(%{redacted: %{masked: true}}),
    do: "The compared values look the same once they are masked for you."

  defp identical_note(_seen),
    do: "Content is identical: it failed on whitespace or formatting alone."

  defp recorded(actual), do: actual |> text() |> String.slice(0, @value_shown)

  defp text(value) when is_binary(value), do: value
  defp text(value), do: Jason.encode!(value)

  defp operator(nil), do: nil

  defp operator(operator),
    do: operator |> to_string() |> String.replace("_", " ") |> String.capitalize()

  defp run_outcome(%{execution_result: :success}), do: :passed
  defp run_outcome(_execution), do: :failed

  defp run_word(nil), do: "None yet"
  defp run_word(%{execution_result: :success}), do: "Passed"
  defp run_word(_execution), do: "Failed"

  # What matches now; a condition turned off shows in the panel alone.
  defp conditions(doc), do: Enum.reject(all_conditions(doc), &(&1["enabled"] == false))

  defp all_conditions(doc), do: List.wrap(doc["conditions"]) |> Enum.filter(&is_map/1)

  defp method(doc) do
    Enum.find_value(conditions(doc), fn
      %{"type" => "method", "operator" => "equals", "value" => value} -> present(value)
      _other -> nil
    end)
  end

  defp conditions_text(doc) do
    case conditions(doc) do
      [] -> "Any request"
      conditions -> Enum.map_join(conditions, " and ", &condition_text/1)
    end
  end

  defp condition_row(%{"enabled" => false} = condition),
    do: condition_value(condition) <> " (off)"

  defp condition_row(condition), do: condition_value(condition)

  defp condition_text(condition),
    do: "#{condition["type"]} #{condition_value(condition)}"

  defp condition_value(condition) do
    [
      condition["field"] || condition["key"] || condition["name"],
      condition["operator"],
      plain(condition["value"] || condition["pattern"])
    ]
    |> Enum.filter(&present/1)
    |> Enum.join(" ")
  end

  # A value that is not a scalar (a condition's list of methods) reads as data.
  defp plain(value) when is_map(value) or is_list(value), do: inspect(value)
  defp plain(value), do: value

  defp humanize(nil), do: nil
  defp humanize(type), do: type |> to_string() |> String.replace("_", " ") |> String.capitalize()

  defp content_type(doc) do
    Enum.find_value(headers(doc), fn {name, value} ->
      if String.downcase(to_string(name)) == "content-type", do: value
    end)
  end

  defp headers(doc) do
    for %{"name" => name, "value" => value} = row <- List.wrap(doc["response_headers"]),
        row["enabled"] != false,
        do: {name, value}
  end

  defp answer_text(doc) do
    body =
      case doc["response_text_body"] do
        text when is_binary(text) and text != "" ->
          "Body " <> FormatHelpers.format_bytes(byte_size(text))

        _none ->
          "No body"
      end

    delay =
      if (doc["response_delay_ms"] || 0) > 0,
        do: "#{doc["response_delay_ms"]} ms delay",
        else: "no delay"

    limit = if doc["concurrency_limit"], do: " · limit #{doc["concurrency_limit"]}"
    script = if present(doc["response_script"]), do: " · script"

    "#{body} · #{delay}#{limit}#{script}"
  end

  defp labels(doc), do: pairs(doc["labels"])

  defp pairs(%{} = map), do: Enum.sort(map)
  defp pairs(_none), do: []

  defp count(list, word) do
    case length(list) do
      1 -> "1 #{word}"
      n -> "#{n} #{word}s"
    end
  end

  defp present(value) when value in [nil, ""], do: nil
  defp present(value) when is_binary(value), do: if(String.trim(value) != "", do: value)
  defp present(value), do: value
end
