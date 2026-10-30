defmodule AlterneraProxyWeb.TestsLive.Editor.Tabs do
  @moduledoc """
  The test editor's tabs. Configuration is the test itself, in the Parallel
  or Text layout (`TestsLive.Editor.TextMode`); Executions lists its last
  runs (`TestExecutionView.recent/4`), read as the tab opens and on Refresh;
  History is its saved versions (`Editor.History`, behind the
  `:version_history` gate).

  A new test has run nothing and has no versions, so the other two are
  disabled. The tab is the editor's own and not in the address: the next test
  opened starts at Configuration. The form stays drawn under every tab,
  because the modal's Save submits it; the draft is in the editing session,
  so leaving Configuration loses nothing.
  """

  use AlterneraProxyWeb, :html

  require Logger

  alias AlterneraProxy.Licensing
  alias AlterneraProxyWeb.Components.TestExecutionComponents
  alias AlterneraProxyWeb.ProxyMonitor.Shared.FormatHelpers

  @executions_shown 50

  @doc "How many executions the Executions tab shows."
  def executions_shown, do: @executions_shown

  @doc "The tab a click names; anything else is Configuration."
  def tab("executions"), do: :executions
  def tab("history"), do: :history
  def tab(_other), do: :configuration

  @doc "Whether the test has a History tab."
  def history?(_test), do: Licensing.feature_enabled?(:version_history)

  @doc "Whether the form's fields are drawn: Configuration, in Parallel."
  def fields?(%{editor_tab: :configuration, editor_layout: layout}), do: layout != :text
  def fields?(_assigns), do: false

  @doc "Whether the test is saved."
  def saved?(test), do: not is_nil(Map.get(test, :id))

  attr :active, :atom, required: true
  attr :saved, :boolean, required: true, doc: "the test is saved, so it can have run"
  attr :history, :boolean, required: true
  attr :myself, :any, required: true
  attr :dom_prefix, :string, required: true
  slot :inner_block, doc: "the controls at the row's right end"

  @doc "The toolbar, as the pipeline flow's: the tabs, the layout at its right end."
  def bar(assigns) do
    ~H"""
    <div class="ap-card mb-4 flex flex-wrap items-center gap-2 px-3 py-2">
      <div id={@dom_prefix <> "test-mode"} class="ap-segmented" role="radiogroup" aria-label="Show">
        <button
          :for={{tab, label, title} <- tabs(@saved, @history)}
          type="button"
          id={@dom_prefix <> "test-tab-#{tab}"}
          role="radio"
          aria-checked={to_string(@active == tab)}
          phx-click="test_tab"
          phx-value-tab={tab}
          phx-target={@myself}
          disabled={tab != :configuration and not @saved}
          title={title}
          class="ap-segment px-3"
        >
          {label}
        </button>
      </div>
      <div class="ml-auto">{render_slot(@inner_block)}</div>
    </div>
    """
  end

  defp tabs(saved, history) do
    [
      {:configuration, "Configuration", "The test itself"},
      {:executions, "Executions",
       if(saved, do: "This test's last runs", else: "A new test has not run")},
      history &&
        {:history, "History", if(saved, do: "This test's versions", else: "A new test has none")}
    ]
    |> Enum.filter(& &1)
  end

  attr :executions, :any, required: true, doc: "the list, `:error`, or nil before it is read"
  attr :user, :any, required: true
  attr :myself, :any, required: true
  attr :dom_prefix, :string, required: true

  @doc "The Executions tab: the test's last runs, each opening its details."
  def executions(assigns) do
    ~H"""
    <div id={@dom_prefix <> "test-executions"}>
      <div class="mb-3 flex items-center justify-between gap-3">
        <p class="text-sm text-gray-600 dark:text-gray-300">
          The last {executions_shown()} runs of this test, newest first.
        </p>
        <.refresh_button
          id={@dom_prefix <> "test-executions-refresh"}
          phx-click="test_executions_refresh"
          phx-target={@myself}
        />
      </div>
      <.callout :if={@executions == :error} kind={:error}>
        The executions could not be read.
      </.callout>
      <p :if={@executions == []} class="text-sm text-gray-600 dark:text-gray-300">
        This test has not run yet.
      </p>
      <table
        :if={is_list(@executions) and @executions != []}
        class="ap-table ap-table-compact text-sm"
      >
        <thead>
          <tr>
            <th>Result</th>
            <th>When</th>
            <th>Triggered by</th>
            <th class="text-right">Duration</th>
          </tr>
        </thead>
        <tbody>
          <%!-- The row takes the click; the button is its keyboard stop. --%>
          <tr
            :for={execution <- @executions}
            id={@dom_prefix <> "test-execution-#{execution.id}"}
            phx-click="test_execution_open"
            phx-value-id={execution.id}
            phx-target={@myself}
            class="cursor-pointer hover:bg-gray-50 dark:hover:bg-gray-700/50"
          >
            <td>
              <button type="button" title="Open this execution's details">
                <.alternera_badge color={result_colour(execution.execution_result)}>
                  {result_label(execution.execution_result)}
                </.alternera_badge>
              </button>
            </td>
            <td class="font-mono">{at(execution.inserted_at, @user)}</td>
            <td>{trigger(execution)}</td>
            <td class="text-right font-mono">
              {FormatHelpers.format_duration_us(TestExecutionComponents.total_duration_us(execution))}
            </td>
          </tr>
        </tbody>
      </table>
    </div>
    """
  end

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

  defp at(at, user) do
    timezone = (user && Map.get(user, :timezone)) || "Etc/UTC"

    case DateTime.shift_zone(at, timezone) do
      {:ok, local} ->
        Calendar.strftime(local, "%Y-%m-%d %H:%M:%S")

      {:error, reason} ->
        Logger.warning(
          "Test editor: timezone #{inspect(timezone)} not usable: #{inspect(reason)}"
        )

        Calendar.strftime(at, "%Y-%m-%d %H:%M:%S UTC")
    end
  end
end
