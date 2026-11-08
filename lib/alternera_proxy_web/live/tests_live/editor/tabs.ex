defmodule AlterneraProxyWeb.TestsLive.Editor.Tabs do
  @moduledoc """
  The test editor's tabs, in a toolbar drawn like the pipeline flow's.
  Configuration is the test itself, in the Parallel or Text layout
  (`TestsLive.Editor.TextMode`); Executions lists its runs in a time range,
  20 a page; History is its saved versions (`Editor.History`, behind the
  `:version_history` gate).

  The range is the app's control with the pipeline's Executions behaviour,
  Today by default (`PipelinesLive.FlowExecutions`, whose window functions
  this calls on a map holding `executions_window`). It lives in the
  address as the app's shared range parameters (`time_range`, `time_at`,
  `date_from`, `date_to`): `from_address/2` reads them and a change writes
  them back, so the tests page's Executions tab reads the same range. A read stops
  after 5 seconds and says so. `test_id` is indexed, so unlike a pipeline's
  list this one needs no scan cap.

  The tab is in the address as `?test_tab=`, written and read by the
  `LayoutAddress` hook on the buttons, and carried by `LiveLinkUrls`, so the
  next test opens on it. A new test has run nothing and has no versions, so
  Executions and History are disabled, and ignored from an address.
  Activity is the editing session's log (`EditingPanels.activity/1`), there
  while a session is. The form stays
  drawn under every tab, because the modal's Save submits it; the draft is
  in the editing session, so leaving Configuration loses nothing.
  """

  use AlterneraProxyWeb, :html

  require Logger

  alias AlterneraProxy.Licensing
  alias AlterneraProxy.Testing.TestText
  alias AlterneraProxyWeb.Components.TestExecutionComponents
  alias AlterneraProxyWeb.Filters.RangeSelect
  alias AlterneraProxyWeb.Live.Shared.TestExecutionView
  alias AlterneraProxyWeb.PipelinesLive.FlowExecutions
  alias AlterneraProxyWeb.PipelinesLive.FlowExecutionsPanel
  alias AlterneraProxyWeb.PipelinesLive.LastMatch
  alias AlterneraProxyWeb.ProxyMonitor.Shared.FormatHelpers
  alias AlterneraProxyWeb.TestsLive.Editor.FlowMode

  @per_page 20
  @address_event "test-time-address"
  @time_params ~w(time_range time_at date_from date_to)
  @read_ms 5_000

  @doc "The tab a click names; anything else is Configuration."
  def tab("executions"), do: :executions
  def tab("history"), do: :history
  def tab("activity"), do: :activity
  def tab(_other), do: :configuration

  @doc """
  Reads the page of the socket's `executions_window` into `editor_executions`
  (`rows`, `has_next?`, `error`). A page past the end, since the list only
  shrinks under one, goes back a page at a time.
  """
  @spec load_executions(Phoenix.LiveView.Socket.t()) :: Phoenix.LiveView.Socket.t()
  def load_executions(socket) do
    %{test: test, current_user: user, tenant_id: tenant_id} = socket.assigns
    window = socket.assigns.executions_window

    read =
      TestExecutionView.in_window(
        Map.get(test, :id),
        user,
        tenant_id,
        FlowExecutions.bounds(window, user),
        offset: (window.page - 1) * @per_page,
        limit: @per_page + 1,
        timeout: @read_ms
      )

    case read do
      {:ok, []} when window.page > 1 ->
        socket
        |> assign(:executions_window, %{window | page: window.page - 1})
        |> load_executions()

      {:ok, rows} ->
        assign(socket, :editor_executions, %{
          rows: Enum.take(rows, @per_page),
          has_next?: length(rows) > @per_page,
          error: nil
        })

      {:error, error} ->
        Logger.error(
          "Failed to read the executions of test #{Map.get(test, :id)}: #{inspect(error)}"
        )

        assign(socket, :editor_executions, %{
          rows: [],
          has_next?: false,
          error: read_failed(error)
        })
    end
  end

  defp read_failed(%Ash.Error.Invalid{errors: errors}) do
    if Enum.any?(errors, &match?(%Ash.Error.Invalid.Timeout{}, &1)),
      do: "The executions took too long to read. Try a shorter time range.",
      else: "The executions could not be read."
  end

  defp read_failed(_error), do: "The executions could not be read."

  @doc "A change to the window, through `FlowExecutions`, and the list read again."
  @spec change_window(Phoenix.LiveView.Socket.t(), (map() -> map())) ::
          Phoenix.LiveView.Socket.t()
  def change_window(socket, change) do
    window = socket.assigns.executions_window
    %{executions_window: changed} = change.(%{executions_window: window})
    socket = socket |> assign(:executions_window, changed) |> write_address(changed)

    # A custom range reads nothing until its dates are in.
    if changed.range == :custom and (changed.date_from == "" or changed.errors != %{}),
      do: socket,
      else: load_executions(socket)
  end

  @doc """
  The time range the address names (`TimeAddress`), the app's shared
  parameters: the list read again unless it is the one shown.
  """
  @spec from_address(Phoenix.LiveView.Socket.t(), map()) :: Phoenix.LiveView.Socket.t()
  def from_address(socket, params) do
    window = FlowExecutions.window_from_params(params, socket.assigns.current_user)
    shown = socket.assigns.executions_window

    if time_params(window) == time_params(shown),
      do: socket,
      else: socket |> assign(:executions_window, window) |> load_executions()
  end

  defp write_address(socket, window),
    do: Phoenix.LiveView.push_event(socket, @address_event, time_params(window))

  defp time_params(window),
    do: window |> FlowExecutions.url_params() |> Map.take(@time_params)

  @doc "Whether the test has a History tab."
  def history?(_test), do: Licensing.feature_enabled?(:version_history)

  @doc "Whether the form's fields are drawn: Configuration, in Parallel."
  def fields?(%{editor_tab: :configuration, editor_layout: :text}), do: false

  def fields?(%{editor_tab: :configuration} = assigns),
    do: not FlowMode.reading?(assigns)

  def fields?(_assigns), do: false

  @doc "Whether the test is saved."
  def saved?(test), do: not is_nil(Map.get(test, :id))

  attr :active, :atom, required: true
  attr :for, :any, default: nil, doc: "the test's id, for the `LayoutAddress` hook"
  attr :read_address, :boolean, default: true, doc: "false: the tab was asked for by a run"
  attr :saved, :boolean, required: true, doc: "the test is saved, so it can have run"
  attr :history, :boolean, required: true
  attr :activity, :boolean, default: false, doc: "the editing session's log has a tab"
  attr :myself, :any, required: true
  attr :dom_prefix, :string, required: true
  attr :class, :any, default: "mb-4", doc: "the bar's margins"
  slot :inner_block, doc: "the controls at the row's right end"

  @doc "The toolbar, as the pipeline flow's: the tabs, the layout at its right end."
  def bar(assigns) do
    ~H"""
    <div class={["alternera-card flex flex-wrap items-center gap-2 px-3 py-2", @class]}>
      <div
        id={@dom_prefix <> "test-mode"}
        phx-hook="LayoutAddress"
        phx-target={@myself}
        data-param="test_tab"
        data-for={@for}
        data-read={to_string(@read_address)}
        data-event="test_tab"
        class="alternera-segmented"
        role="radiogroup"
        aria-label="Show"
      >
        <button
          :for={{tab, label, title} <- tabs(@saved, @history, @activity)}
          type="button"
          id={@dom_prefix <> "test-tab-#{tab}"}
          role="radio"
          aria-checked={to_string(@active == tab)}
          data-layout={tab}
          phx-click="test_tab"
          phx-value-layout={tab}
          phx-target={@myself}
          disabled={tab in [:executions, :history] and not @saved}
          title={title}
          class="alternera-segment px-3"
        >
          {label}
        </button>
      </div>
      <div class="ml-auto flex flex-wrap items-center gap-2">{render_slot(@inner_block)}</div>
    </div>
    """
  end

  defp tabs(saved, history, activity) do
    [
      {:configuration, "Configuration", "The test itself"},
      {:executions, "Executions",
       if(saved, do: "This test's last runs", else: "A new test has not run")},
      history &&
        {:history, "History", if(saved, do: "This test's versions", else: "A new test has none")},
      activity && {:activity, "Activity", "What was changed in this draft, by whom"}
    ]
    |> Enum.filter(& &1)
  end

  @doc "The run a mock's or spy's Executions tab draws: the one picked, else the newest."
  @spec picked(map() | nil, String.t() | nil, map() | nil) :: map() | nil
  def picked(executions, id, shown \\ nil)

  def picked(_executions, id, %{id: id} = shown) when not is_nil(id), do: shown

  def picked(%{rows: rows}, id, shown) do
    row = Enum.find(rows, List.first(rows), &(&1.id == id))
    if row && shown && row.id == shown.id, do: shown, else: row
  end

  def picked(_none, _id, _shown), do: nil

  attr :executions, :any, required: true, doc: "`load_executions/1`'s, or nil before it"
  attr :window, :map, required: true
  attr :for, :any, default: nil, doc: "the test's id, for the `TimeAddress` hook"
  attr :picked, :any, default: nil, doc: "the run drawn; nil where a click opens its details"
  attr :doc, :map, default: nil, doc: "the test as the layouts draw it; nil for a probe"
  attr :selected, :string, default: nil
  attr :layout, :atom, default: :parallel
  attr :mask, :any, default: nil, doc: "the masking scope a run's recorded values go through"
  attr :user, :any, required: true
  attr :myself, :any, required: true
  attr :dom_prefix, :string, required: true

  @doc """
  The Executions tab: the test's runs in the range. A probe's open their
  details. A mock's or spy's are picked, and the test is drawn beside the
  list in the layout picked, with that run's outcomes; Parallel leaves out
  the test's own column, which a run says nothing about.
  """
  def executions(assigns) do
    assigns =
      assign(assigns,
        id: assigns.dom_prefix <> "test-executions",
        run: assigns.picked && %{execution: assigns.picked, mask: assigns.mask},
        canvas?: assigns.doc != nil and FlowMode.layout?(assigns.layout),
        beside?: assigns.doc != nil
      )

    ~H"""
    <div
      id={@id}
      phx-hook="TimeAddress"
      phx-target={@myself}
      data-event="test_executions_address"
      data-for={@for}
      data-write={address_event()}
      class={@beside? && "alternera-test-run-canvas"}
    >
      <div class="min-w-0">
        <div class="mb-3 flex flex-wrap items-start justify-between gap-3">
          <%!-- Each field has its own change event; the form is what they
             post through. --%>
          <form
            id={@id <> "-filter"}
            class="flex flex-wrap items-start gap-2"
            phx-submit="test_executions_refresh"
            phx-target={@myself}
          >
            <RangeSelect.range_select
              id={@id <> "-range"}
              name="time_range"
              range={@window.range}
              anchor={@window.anchor}
              date_from={@window.date_from}
              date_to={@window.date_to}
              timezone={FlowExecutions.timezone(@user)}
              default={FlowExecutions.default_range()}
              compact
              step_event="test_executions_step"
              step_target={@myself}
              phx-change="test_executions_range"
              phx-target={@myself}
            />
            <%= if @window.range == :custom do %>
              <FlowExecutionsPanel.date_field
                id={@id <> "-date-from"}
                name="date_from"
                label="From"
                value={@window.date_from}
                error={@window.errors[:date_from]}
                event="test_executions_dates"
                target={@myself}
              />
              <FlowExecutionsPanel.date_field
                id={@id <> "-date-to"}
                name="date_to"
                label="To"
                value={@window.date_to}
                error={@window.errors[:date_to]}
                event="test_executions_dates"
                target={@myself}
              />
            <% end %>
          </form>
          <.refresh_button
            id={@id <> "-reload"}
            phx-click="test_executions_refresh"
            phx-target={@myself}
          />
        </div>
        <.callout :if={@executions && @executions.error} kind={:error}>
          {@executions.error}
        </.callout>
        <p
          :if={@executions && is_nil(@executions.error) && @executions.rows == []}
          id={@id <> "-empty"}
          class="text-sm text-gray-600 dark:text-gray-300"
        >
          No executions in this time range.
        </p>
        <table
          :if={@executions && @executions.rows != []}
          class="alternera-table alternera-table-compact text-sm"
        >
          <thead>
            <tr>
              <th>Result</th>
              <th>When</th>
              <th :if={not @beside?}>Triggered by</th>
              <th class="text-right">Duration</th>
              <th :if={@doc}><span class="sr-only">Details</span></th>
            </tr>
          </thead>
          <tbody>
            <%!-- The row takes the click; the button is its keyboard stop. --%>
            <tr
              :for={execution <- @executions.rows}
              id={@dom_prefix <> "test-execution-#{execution.id}"}
              phx-click={if(@doc, do: "test_execution_pick", else: "test_execution_open")}
              phx-value-id={execution.id}
              phx-target={@myself}
              aria-current={@picked && @picked.id == execution.id && "true"}
              class="cursor-pointer hover:bg-gray-50 aria-[current]:bg-blue-50 dark:hover:bg-gray-700/50 dark:aria-[current]:bg-gray-700"
            >
              <td>
                <button
                  type="button"
                  title={if(@doc, do: "Draw this run", else: "Open this execution's details")}
                >
                  <.alternera_badge color={result_colour(execution.execution_result)}>
                    {result_label(execution.execution_result)}
                  </.alternera_badge>
                </button>
              </td>
              <td class="font-mono">{at(execution.inserted_at, @user)}</td>
              <td :if={not @beside?}>{trigger(execution)}</td>
              <%!-- The Executions tab's lines: a refused request is a
                   success, so its line is what tells the two apart. --%>
              <td class="text-right font-mono">
                <div>
                  {FormatHelpers.format_duration_us(
                    TestExecutionComponents.total_duration_us(execution)
                  )}
                </div>
                <div
                  :if={TestExecutionComponents.response_delay_us(execution)}
                  class="text-xs text-amber-600 dark:text-amber-400"
                  title="Configured mock response delay — deliberate waiting, not included in the total"
                >
                  + {FormatHelpers.format_duration_us(
                    TestExecutionComponents.response_delay_us(execution)
                  )} delay
                </div>
                <div
                  :if={TestExecutionComponents.queue_wait_us(execution)}
                  class="text-xs text-amber-600 dark:text-amber-400"
                  title="Waiting for the mock's concurrency limit, not included in the total"
                >
                  + {FormatHelpers.format_duration_us(
                    TestExecutionComponents.queue_wait_us(execution)
                  )} queued
                </div>
                <div
                  :if={TestExecutionComponents.over_limit_text(execution)}
                  class="text-xs font-sans text-orange-700 dark:text-orange-400"
                  title="The mock's concurrency limit answered this request with its over-limit status"
                >
                  {TestExecutionComponents.over_limit_text(execution)}
                </div>
              </td>
              <td :if={@doc} class="w-8">
                <button
                  type="button"
                  id={@dom_prefix <> "test-execution-open-#{execution.id}"}
                  phx-click="test_execution_open"
                  phx-value-id={execution.id}
                  phx-target={@myself}
                  class="alternera-icon-btn"
                  title="Open this execution's details"
                  aria-label="Open this execution's details"
                >
                  <.icon name="hero-arrow-top-right-on-square" class="w-4 h-4" />
                </button>
              </td>
            </tr>
          </tbody>
        </table>
        <.alternera_pagination
          :if={@executions}
          id={@id <> "-pager"}
          current_page={@window.page}
          has_next_page={@executions.has_next?}
          per_page={per_page()}
          page_event="test_executions_page"
          target={@myself}
        />
      </div>
      <%= if @doc do %>
        <div class="min-w-0 flex-1">
          <%= cond do %>
            <% @canvas? -> %>
              <FlowMode.canvas
                scope="executions-"
                doc={@doc}
                layout={@layout}
                run={@run}
                selected={@selected}
                run_label="This run"
                user={@user}
                myself={@myself}
                dom_prefix={@dom_prefix}
              />
            <% @layout == :text -> %>
              <div class="alternera-test-text-side mt-3">
                <.code_block id={@id <> "-text"} phx-no-format>{TestText.render(@doc)}</.code_block>
                <FlowMode.sidebar
                  doc={@doc}
                  run={@run}
                  run_label="This run"
                  user={@user}
                  dom_prefix={@dom_prefix}
                />
              </div>
            <% true -> %>
              <FlowMode.columns
                id={@id <> "-columns"}
                doc={@doc}
                run={@run}
                run_label="This run"
                outcomes_only
                user={@user}
              />
          <% end %>
        </div>
      <% end %>
    </div>
    """
  end

  defp per_page, do: @per_page

  defp address_event, do: @address_event

  # Sky and orange, told apart under red-green colour blindness, and the
  # word says it too.
  defp result_colour(:success), do: "sky"
  defp result_colour(:failure), do: "orange"
  defp result_colour(:error), do: "red"
  defp result_colour(_other), do: "gray"

  defp result_label(:success), do: "Passed"
  defp result_label(:failure), do: "Failed"
  defp result_label(:error), do: "Error"
  defp result_label(:timeout), do: "Timed out"
  defp result_label(other), do: to_string(other)

  # A mock or a spy runs on the traffic it matches; `triggered_by` says how a
  # probe was started, and stays at its default for the other two.
  defp trigger(%{execution_type: :probe, triggered_by: by}), do: by || :manual
  defp trigger(_execution), do: "Traffic"

  @doc "When something happened, in the user's time zone, which it names."
  def at(at, user), do: LastMatch.absolute_time(at, user)
end
