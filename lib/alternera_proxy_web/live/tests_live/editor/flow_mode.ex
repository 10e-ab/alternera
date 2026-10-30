defmodule AlterneraProxyWeb.TestsLive.Editor.FlowMode do
  @moduledoc """
  The test editor's Horizontal and Vertical layouts: one mock or spy on a
  canvas, drawn like a pipeline's flow (`PipelinesLive.FlowComponents`) on
  the same `FlowCanvas` hook and `ap-flow` classes, which pan, zoom, fit and
  go fullscreen. A probe has no such path, and keeps Parallel and Text.

  The nodes follow a request through the test:

    * a mock: Request, Match, the request's Assertions, Mock answer, Response;
    * a spy: Request, Match, the request's Assertions, Whoever answers (a
      spy never does), the answer's Assertions, Response.

  The canvas shows until the footer's Edit, as a pipeline test's does: a
  click on a node opens what it holds in the panel beside it, and after Edit
  the form's column that holds the node stands in the panel's place
  (`column/1`, the `ap-test-flow-edit` wrapper), the other columns hidden and
  still in the form that Save submits. It draws the editor's working copy with the values the tenant masks masked, as Text
  does (`TextMode.display/2`), so an edit made there is on the canvas when
  the layout comes back. The outcomes are the test's last execution's, read
  once when the layout opens.

  The orientation is the layout, `?test_layout=horizontal` or `vertical`
  (`TextMode.layout_switch/1`), so the hook is handed it as
  `data-url-orientation` and the canvas's id names it: a change of
  orientation mounts the hook again, which fits the flow to it.

  The Text layout has the panel as its sidebar (`sidebar/1`), with the nodes
  to pick from, on what the text holds now.
  """

  use AlterneraProxyWeb, :html

  require Logger

  alias AlterneraProxy.Testing.Review.Assertions, as: ReviewAssertions
  alias AlterneraProxyWeb.Live.Shared.TestExecutionView
  alias AlterneraProxyWeb.PipelinesLive.TestsPanel
  alias AlterneraProxyWeb.ProxyMonitor.Shared.FormatHelpers
  alias AlterneraProxyWeb.TestsLive.Editor.Tabs
  alias AlterneraProxyWeb.TestsLive.Editor.TextMode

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

  def shown?(assigns), do: drawn?(assigns)

  @doc "Whether the canvas is being edited: Edit was pressed, the form holds the node."
  def editing?(assigns), do: drawn?(assigns) and assigns[:flow_editing] == true

  @doc "Whether the footer offers Edit, in Save's place: the canvas only shows."
  def viewing?(assigns), do: drawn?(assigns) and assigns[:flow_editing] != true

  @doc "The form's column that holds a node (`data-test-column`)."
  def column(node) when node in ["answer", "response_assertions"], do: "answer"
  def column("request_assertions"), do: "request"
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
    |> assign_new(:flow_selected, fn ->
      if doc["type"] |> to_string() == "spy", do: "response_assertions", else: "answer"
    end)
    |> assign_run()
  end

  defp assign_run(socket) do
    %{test: test, current_user: user, tenant_id: tenant_id} = socket.assigns
    id = Map.get(test, :id)

    case socket.assigns[:flow_run] do
      %{test_id: ^id} ->
        socket

      _other ->
        assign(socket, :flow_run, %{test_id: id, execution: last_run(id, user, tenant_id)})
    end
  end

  defp last_run(nil, _user, _tenant_id), do: nil

  defp last_run(id, user, tenant_id) do
    case TestExecutionView.recent(id, user, tenant_id, 1) do
      {:ok, [execution]} ->
        execution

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

  attr :doc, :map, required: true
  attr :layout, :atom, required: true
  attr :run, :any, required: true
  attr :selected, :string, default: nil
  attr :editing, :boolean, default: false, doc: "the form holds the node, beside the canvas"
  attr :user, :any, required: true
  attr :myself, :any, required: true
  attr :dom_prefix, :string, required: true

  def canvas(assigns) do
    results = results(assigns.run)

    assigns =
      assign(assigns,
        id: assigns.dom_prefix <> "test-flow-#{assigns.layout}",
        spy?: to_string(assigns.doc["type"]) == "spy",
        results: results,
        on_request: assertions(assigns.doc, :request),
        on_response: assertions(assigns.doc, :response),
        execution: assigns.run && assigns.run.execution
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
      class="ap-flow ap-card mt-3"
    >
      <%!-- The browser's alone (`FlowCanvas`). --%>
      <div
        id={@id <> "-controls"}
        phx-update="ignore"
        class="flex flex-wrap items-center justify-end gap-2 border-b border-gray-200 px-3 py-2 dark:border-gray-700"
      >
        <button
          type="button"
          data-flow-action="zoom-out"
          class="ap-icon-btn"
          title="Zoom out"
          aria-label="Zoom out"
        >
          <.icon name="hero-minus" class="w-4 h-4" />
        </button>
        <span data-flow-zoom-label class="w-12 text-center text-xs tabular-nums">100%</span>
        <button
          type="button"
          data-flow-action="zoom-in"
          class="ap-icon-btn"
          title="Zoom in"
          aria-label="Zoom in"
        >
          <.icon name="hero-plus" class="w-4 h-4" />
        </button>
        <button type="button" data-flow-action="fit" class="ap-btn ap-btn-secondary ap-btn-xs">
          <.icon name="hero-arrows-pointing-in" class="w-4 h-4 mr-1" /> Fit
        </button>
        <button type="button" data-flow-action="fullscreen" class="ap-btn ap-btn-secondary ap-btn-xs">
          <.icon name="hero-arrows-pointing-out" class="w-4 h-4 mr-1" />
          <span data-flow-fullscreen-label>Fullscreen</span>
        </button>
      </div>

      <div class="ap-flow-body">
        <div data-flow-viewport tabindex="0" class="ap-flow-viewport" aria-label="The test's flow">
          <div data-flow-world class="ap-flow-world">
            <.sheet id={@id} doc={@doc} spy?={@spy?} execution={@execution} selected={@selected} />

            <div class="ap-flow-seq">
              <button
                type="button"
                id={@id <> "-node-request"}
                data-flow-node="request"
                data-selected={selected(@selected, "request")}
                class="ap-flow-terminal"
                title="The request the test was made from"
              >
                Request
                <span :if={method(@doc)} class="ap-pill ap-pill-gray font-mono">{method(@doc)}</span>
              </button>
              <span class="ap-flow-arrow"></span>

              <.box id={@id} node="match" name="Match" selected={@selected}>
                <:note>{count(conditions(@doc), "condition")}</:note>
                <span :if={present(@doc["host_pattern"])} class="block font-mono">
                  {@doc["host_pattern"]}
                </span>
                <span class="block">{conditions_text(@doc)}</span>
              </.box>
              <span class="ap-flow-arrow"></span>

              <.box id={@id} node="request_assertions" name="Assertions" selected={@selected}>
                <:note>on the request</:note>
                <.tally assertions={@on_request} results={@results} />
              </.box>
              <span class="ap-flow-arrow"></span>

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
                <span class="ap-flow-arrow"></span>

                <.box id={@id} node="response_assertions" name="Assertions" selected={@selected}>
                  <:note>on the answer</:note>
                  <.tally assertions={@on_response} results={@results} />
                </.box>
              <% else %>
                <.box id={@id} node="answer" name="Mock answer" selected={@selected}>
                  <:note>{@doc["status_code"]} {content_type(@doc)}</:note>
                  <span class="block">{answer_text(@doc)}</span>
                  <span class="block">No upstream call</span>
                </.box>
              <% end %>
              <span class="ap-flow-arrow"></span>

              <button
                type="button"
                id={@id <> "-node-response"}
                data-flow-node="response"
                data-selected={selected(@selected, "response")}
                class="ap-flow-terminal"
                title="How the last run ended"
              >
                Response <.run_pill execution={@execution} />
              </button>
            </div>
          </div>
        </div>

        <.details
          :if={@selected && not @editing}
          id={@id <> "-panel"}
          doc={@doc}
          run={@run}
          selected={@selected}
          user={@user}
          close={true}
          myself={@myself}
        />
      </div>
    </div>
    """
  end

  @doc """
  The sidebar of the Text layout: the node picked's contents, as the canvas's
  panel shows them, on what the text holds now, with the nodes to pick from.
  """
  attr :doc, :map, required: true
  attr :run, :any, required: true
  attr :selected, :string, default: nil
  attr :user, :any, required: true
  attr :myself, :any, required: true
  attr :dom_prefix, :string, required: true

  def sidebar(assigns) do
    assigns =
      assign(assigns,
        id: assigns.dom_prefix <> "test-text-sidebar",
        nodes: nodes(assigns.doc)
      )

    ~H"""
    <div id={@id} class="ap-card min-w-0 overflow-hidden">
      <div
        class="ap-segmented m-3 flex-wrap"
        role="radiogroup"
        aria-label="What the sidebar shows"
      >
        <button
          :for={node <- @nodes}
          type="button"
          id={@id <> "-pick-" <> node}
          role="radio"
          aria-checked={to_string(@selected == node)}
          phx-click="select_node"
          phx-value-path={node}
          phx-target={@myself}
          class="ap-segment px-2"
        >
          {short(node)}
        </button>
      </div>
      <.details
        :if={@selected in @nodes}
        id={@id <> "-panel"}
        doc={@doc}
        run={@run}
        selected={@selected}
        user={@user}
        close={false}
        myself={@myself}
        class="sm:w-auto sm:border-l-0"
      />
    </div>
    """
  end

  defp nodes(doc) do
    if to_string(doc["type"]) == "spy",
      do: ~w(test request match request_assertions upstream response_assertions response),
      else: ~w(test request match request_assertions answer response)
  end

  attr :id, :string, required: true
  attr :doc, :map, required: true
  attr :run, :any, required: true
  attr :selected, :string, required: true
  attr :user, :any, required: true
  attr :close, :boolean, required: true
  attr :myself, :any, required: true
  attr :class, :any, default: nil

  defp details(assigns) do
    assigns =
      assign(assigns,
        results: results(assigns.run),
        on_request: assertions(assigns.doc, :request),
        on_response: assertions(assigns.doc, :response),
        execution: assigns.run && assigns.run.execution
      )

    ~H"""
    <aside
      id={@id}
      class={["ap-flow-details overflow-y-auto p-4", @class]}
      aria-label="The node picked"
    >
      <div class="mb-3 flex items-start justify-between gap-2">
        <div>
          <h3 class="text-sm font-semibold text-gray-900 dark:text-white">{title(@selected)}</h3>
          <p class="text-xs text-gray-500 dark:text-gray-400">{subtitle(@selected)}</p>
        </div>
        <button
          :if={@close}
          type="button"
          id={@id <> "-close"}
          phx-click="test_flow_close"
          phx-target={@myself}
          class="ap-icon-btn"
          title="Close"
          aria-label="Close"
        >
          <.icon name="hero-x-mark" class="w-4 h-4" />
        </button>
      </div>
      <.panel
        selected={@selected}
        doc={@doc}
        results={@results}
        on_request={@on_request}
        on_response={@on_response}
        execution={@execution}
        user={@user}
      />
    </aside>
    """
  end

  attr :id, :string, required: true
  attr :doc, :map, required: true
  attr :spy?, :boolean, required: true
  attr :execution, :any, required: true
  attr :selected, :string, default: nil

  defp sheet(assigns) do
    ~H"""
    <%!-- What the test is, over its flow: the Pipeline card's counterpart. --%>
    <button
      type="button"
      id={@id <> "-node-test"}
      data-flow-node="test"
      data-selected={selected(@selected, "test")}
      class="ap-flow-sheet"
      title="The test's own settings"
    >
      <span class="ap-flow-sheet-band">
        <span class="ap-flow-sheet-kind">{if @spy?, do: "Spy", else: "Mock"}</span>
        <span class="ap-flow-sheet-name">{@doc["name"]}</span>
      </span>
      <span class="ap-flow-sheet-body">
        <span class="flex flex-wrap items-center gap-x-3 gap-y-1">
          <span class={["ap-pill", if(@doc["enabled"], do: "ap-pill-sky", else: "ap-pill-gray")]}>
            {if @doc["enabled"], do: "Enabled", else: "Disabled"}
          </span>
          <span><span class="ap-flow-sheet-label">Priority</span> {@doc["priority"]}</span>
          <span id={@id <> "-last-run"}>
            <span class="ap-flow-sheet-label">Last run</span> {run_word(@execution)}
          </span>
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
  slot :note
  slot :inner_block, required: true

  defp box(assigns) do
    ~H"""
    <button
      type="button"
      id={@id <> "-node-" <> @node}
      data-flow-node={@node}
      data-selected={selected(@selected, @node)}
      class={["ap-flow-node", @class]}
    >
      <span class="ap-flow-node-name">{@name}</span>
      <span :if={@note != []} class="ap-flow-node-id">{render_slot(@note)}</span>
      <span class="ap-flow-node-summary">{render_slot(@inner_block)}</span>
    </button>
    """
  end

  attr :assertions, :list, required: true
  attr :results, :map, required: true

  defp tally(assigns) do
    assigns = assign(assigns, tally: tally_of(assigns.assertions, assigns.results))

    ~H"""
    <span :if={@assertions == []} class="block italic">No assertions</span>
    <span :if={@tally} class={["ap-pill", TestsPanel.outcome_pill(@tally.outcome)]}>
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

  defp run_pill(assigns) do
    ~H"""
    <span :if={@execution} class={["ap-pill", TestsPanel.outcome_pill(run_outcome(@execution))]}>
      {run_word(@execution)}
    </span>
    """
  end

  attr :selected, :string, required: true
  attr :doc, :map, required: true
  attr :results, :map, required: true
  attr :on_request, :list, required: true
  attr :on_response, :list, required: true
  attr :execution, :any, required: true
  attr :user, :any, required: true

  defp panel(%{selected: "test"} = assigns) do
    ~H"""
    <.alternera_detail_list layout="rows">
      <:item label="Name">{@doc["name"]}</:item>
      <:item :if={present(@doc["description"])} label="Description">{@doc["description"]}</:item>
      <:item label="Enabled">{if @doc["enabled"], do: "Yes", else: "No"}</:item>
      <:item label="Priority">{@doc["priority"]}</:item>
      <:item :for={{key, value} <- labels(@doc)} label={key}>{value}</:item>
    </.alternera_detail_list>
    """
  end

  defp panel(%{selected: "request"} = assigns) do
    ~H"""
    <.rows title="Headers" rows={pairs(@doc["request_headers"])} />
    <.rows title="Query" rows={pairs(@doc["query_params"])} />
    <.body title="Body" body={@doc["request_text_body"]} />
    <p
      :if={
        pairs(@doc["request_headers"]) == [] and pairs(@doc["query_params"]) == [] and
          not present(@doc["request_text_body"])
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
    <.rows
      title="Conditions"
      rows={Enum.map(all_conditions(@doc), &{&1["type"], condition_row(&1)})}
    />
    """
  end

  defp panel(%{selected: "request_assertions"} = assigns) do
    ~H"""
    <.assertion_rows assertions={@on_request} results={@results} />
    """
  end

  defp panel(%{selected: "response_assertions"} = assigns) do
    ~H"""
    <.assertion_rows assertions={@on_response} results={@results} />
    """
  end

  defp panel(%{selected: "answer"} = assigns) do
    ~H"""
    <.alternera_detail_list layout="rows">
      <:item label="Status"><span class="font-mono">{@doc["status_code"]}</span></:item>
      <:item label="Delay">{@doc["response_delay_ms"] || 0} ms</:item>
    </.alternera_detail_list>
    <.rows title="Headers" rows={headers(@doc)} />
    <.body title="Body" body={@doc["response_text_body"]} />
    <.body title="Script" body={@doc["response_script"]} />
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

  defp panel(%{selected: "response"} = assigns) do
    ~H"""
    <p :if={is_nil(@execution)} class="text-sm text-gray-500 dark:text-gray-400">
      This test has not run yet.
    </p>
    <.alternera_detail_list :if={@execution} layout="rows">
      <:item label="Last run"><.run_pill execution={@execution} /></:item>
      <:item label="When">{Tabs.at(@execution.inserted_at, @user)}</:item>
      <:item :if={@execution.failure_reason} label="Why">{@execution.failure_reason}</:item>
    </.alternera_detail_list>
    """
  end

  defp panel(assigns) do
    ~H"""
    """
  end

  attr :assertions, :list, required: true
  attr :results, :map, required: true

  defp assertion_rows(assigns) do
    ~H"""
    <p :if={@assertions == []} class="text-sm text-gray-500 dark:text-gray-400">No assertions.</p>
    <ul :if={@assertions != []} class="divide-y divide-gray-200 dark:divide-gray-700">
      <li
        :for={assertion <- @assertions}
        class="flex items-center justify-between gap-3 py-1.5 text-sm"
      >
        <span class="min-w-0 break-words text-gray-800 dark:text-gray-100">
          {assertion_text(assertion)}
        </span>
        <span
          :if={assertion["enabled"] == false}
          class="ap-pill ap-pill-gray"
        >
          Off
        </span>
        <span
          :if={assertion["enabled"] != false and is_map_key(@results, assertion["id"])}
          class={[
            "ap-pill",
            TestsPanel.outcome_pill(if(@results[assertion["id"]], do: :passed, else: :failed))
          ]}
        >
          {if @results[assertion["id"]], do: "Passed", else: "Failed"}
        </span>
      </li>
    </ul>
    """
  end

  attr :title, :string, required: true
  attr :rows, :list, required: true

  defp rows(assigns) do
    ~H"""
    <section :if={@rows != []} class="mt-3">
      <h4 class="mb-1 text-xs font-semibold uppercase tracking-wide text-gray-500 dark:text-gray-400">
        {@title}
      </h4>
      <.alternera_detail_list layout="rows" size="xs">
        <:item :for={{name, value} <- @rows} label={to_string(name)}>
          <span class="font-mono break-all">{value}</span>
        </:item>
      </.alternera_detail_list>
    </section>
    """
  end

  attr :title, :string, required: true
  attr :body, :any, required: true

  defp body(assigns) do
    ~H"""
    <section :if={present(@body)} class="mt-3">
      <h4 class="mb-1 text-xs font-semibold uppercase tracking-wide text-gray-500 dark:text-gray-400">
        {@title}
      </h4>
      <pre class="max-h-64 overflow-auto rounded border border-gray-200 p-2 text-xs whitespace-pre-wrap break-all dark:border-gray-700">{shown(@body)}</pre>
    </section>
    """
  end

  defp shown(body), do: String.slice(to_string(body), 0, @body_shown)

  # The hook marks a pick on a patch; as it mounts, the render does.
  defp selected(selected, node), do: selected == node && ""

  defp title("test"), do: "Test"
  defp title("request"), do: "Request"
  defp title("match"), do: "Match"
  defp title("request_assertions"), do: "Assertions on the request"
  defp title("response_assertions"), do: "Assertions on the answer"
  defp title("answer"), do: "Mock answer"
  defp title("upstream"), do: "Whoever answers"
  defp title("response"), do: "Response"
  defp title(_other), do: ""

  defp short("test"), do: "Test"
  defp short("request"), do: "Request"
  defp short("match"), do: "Match"
  defp short("request_assertions"), do: "On the request"
  defp short("response_assertions"), do: "On the answer"
  defp short("answer"), do: "Answer"
  defp short("upstream"), do: "Who answers"
  defp short("response"), do: "Response"

  defp subtitle("test"), do: "The test's own settings."
  defp subtitle("request"), do: "The request the test was made from."
  defp subtitle("match"), do: "A request this test takes holds all of these."
  defp subtitle("request_assertions"), do: "Checked on what the client sent."
  defp subtitle("response_assertions"), do: "Checked on what the client gets, whoever gave it."
  defp subtitle("answer"), do: "What the client gets back."
  defp subtitle("upstream"), do: "The spy does not take part."
  defp subtitle("response"), do: "How the last run ended."
  defp subtitle(_other), do: ""

  defp results(%{execution: %{} = execution}) do
    for item <- ReviewAssertions.result_list(execution),
        id = item["assertion_id"] || item[:assertion_id],
        into: %{},
        do: {id, (item["passed"] || item[:passed]) == true}
  end

  defp results(_none), do: %{}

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

  defp assertion_text(assertion) do
    [
      humanize(assertion["type"]),
      assertion["header_name"] || assertion["param_name"] || assertion["name"],
      assertion["operator"],
      assertion_value(assertion["value"])
    ]
    |> Enum.filter(&present/1)
    |> Enum.join(" ")
  end

  # A body assertion's value can be a whole body.
  defp assertion_value(value) when is_binary(value) and byte_size(value) > @value_shown,
    do: String.slice(value, 0, @value_shown) <> "…"

  defp assertion_value(value), do: plain(value)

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

    script = if present(doc["response_script"]), do: " · script"

    "#{body} · #{delay}#{script}"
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
