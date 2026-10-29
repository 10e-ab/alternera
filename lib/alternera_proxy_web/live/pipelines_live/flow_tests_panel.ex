defmodule AlterneraProxyWeb.PipelinesLive.FlowTestsPanel do
  @moduledoc """
  The flow's details in its Tests mode (`FlowTests`), while no step is
  picked: the pipeline's tests, each with the result of its run here and
  its latest stored one, and what the run picked found. Picking a test
  draws its run on the canvas; picking it again lets go. The pills are
  the editor's Tests panel's (`TestsPanel.outcome_pill/1`, sky for a
  pass and orange for a failure, the outcome always in words), and so is
  a failure's table (`TestsPanel.result_detail/1`), masked as there.
  """

  use AlterneraProxyWeb, :html

  import AlterneraProxyWeb.Components.HelpLink, only: [help_link: 1]

  alias AlterneraProxyWeb.PipelinesLive.FlowTests
  alias AlterneraProxyWeb.PipelinesLive.TestsPanel

  attr :id, :string, required: true, doc: "the flow's DOM id"
  attr :flow, :map, required: true
  attr :target, :any, default: nil

  def panel(assigns) do
    tests =
      assigns.flow.tests || %{list: [], results: %{}, saved: %{}, running?: false, error: nil}

    assigns =
      assign(assigns,
        tests: tests,
        picked: tests[:selected],
        against: if(assigns.flow.draft, do: "your draft", else: "the saved pipeline"),
        summary: summary(tests)
      )

    ~H"""
    <aside id={"#{@id}-details"} class="ap-flow-details" aria-label="Tests">
      <div class="flex items-start gap-2 border-b border-gray-200 px-4 py-3 dark:border-gray-700">
        <div class="min-w-0 flex-1">
          <h2 class="text-base font-semibold text-gray-900 dark:text-white">Tests</h2>
          <p id={"#{@id}-tests-summary"} class="text-xs text-gray-500 dark:text-gray-400">
            {@summary} · run against {@against}, nothing stored
          </p>
        </div>
        <button
          type="button"
          id={"#{@id}-tests-run"}
          phx-click="flow_tests_run"
          phx-target={@target}
          disabled={@tests.running? or @tests.list == []}
          class="ap-btn ap-btn-secondary ap-btn-xs shrink-0"
        >
          <.icon
            name="hero-arrow-path"
            class={["w-3.5 h-3.5 mr-1", @tests.running? && "animate-spin"]}
          />
          {if @tests.running?, do: "Running…", else: "Run again"}
        </button>
        <.help_link topic={:pipeline_flow} />
      </div>
      <div class="min-h-0 flex-1 space-y-3 overflow-y-auto px-4 py-3 text-sm">
        <.callout :if={@tests.error} kind={:error} size={:sm}>{@tests.error}</.callout>
        <p
          :if={@tests.list == []}
          id={"#{@id}-tests-none"}
          class="text-xs text-gray-500 dark:text-gray-400"
        >
          This pipeline has no tests. Make one from a recorded exchange, or in the editor's
          Tests panel.
        </p>
        <p
          :if={@tests.list != [] and is_nil(@picked)}
          class="text-xs text-gray-500 dark:text-gray-400"
        >
          Pick a test to see its run through the flow.
        </p>
        <ul id={"#{@id}-tests"} class="space-y-1.5">
          <li :for={test <- @tests.list} id={"#{@id}-test-#{test.id}"}>
            <button
              type="button"
              phx-click="flow_test_pick"
              phx-value-id={if @picked == test.id, do: "", else: test.id}
              phx-target={@target}
              aria-pressed={to_string(@picked == test.id)}
              class={[
                "w-full rounded-md border px-2.5 py-1.5 text-left",
                if(@picked == test.id,
                  do: "border-blue-500 ring-1 ring-blue-500 dark:border-blue-400 dark:ring-blue-400",
                  else:
                    "border-gray-200 hover:border-blue-400 dark:border-gray-700 dark:hover:border-blue-500"
                )
              ]}
            >
              <span class="flex items-center gap-2">
                <span class="min-w-0 flex-1 truncate text-xs font-semibold text-gray-900 dark:text-white">
                  {test.name}
                </span>
                <.result_pill
                  id={"#{@id}-test-#{test.id}-result"}
                  test={test}
                  result={@tests.results[test.id]}
                  running?={@tests.running?}
                />
              </span>
              <span class="mt-0.5 flex items-center gap-2 text-[11px] text-gray-600 dark:text-gray-300">
                <span class="min-w-0 flex-1 truncate font-mono">{request_line(test)}</span>
                <span :if={saved = @tests.saved[test.id]} class="shrink-0">
                  Saved: {TestsPanel.outcome_label(saved.outcome)}
                </span>
              </span>
            </button>
            <div :if={@picked == test.id and @tests.results[test.id]} class="px-1">
              <TestsPanel.result_detail
                dom_id={"#{@id}-test-#{test.id}"}
                result={@tests.results[test.id]}
                masked={@tests.masked?}
              />
            </div>
          </li>
        </ul>
      </div>
    </aside>
    """
  end

  attr :id, :string, required: true
  attr :test, :map, required: true
  attr :result, :map, default: nil
  attr :running?, :boolean, required: true

  defp result_pill(%{test: %{enabled: false}} = assigns) do
    ~H"""
    <span id={@id} class="ap-pill ap-pill-gray shrink-0">Test disabled</span>
    """
  end

  defp result_pill(%{result: nil} = assigns) do
    ~H"""
    <span id={@id} class="ap-pill ap-pill-gray shrink-0">
      {if @running?, do: "Running…", else: "Not run"}
    </span>
    """
  end

  defp result_pill(assigns) do
    ~H"""
    <span
      id={@id}
      data-outcome={@result.outcome}
      class={["ap-pill shrink-0", TestsPanel.outcome_pill(@result.outcome)]}
    >
      {TestsPanel.outcome_label(@result.outcome)}
    </span>
    """
  end

  # The test's request: its method and path.
  defp request_line(%{input: %{} = input}) do
    method = input["method"] || input[:method] || "GET"
    url = input["url"] || input[:url] || ""
    path = URI.parse(url).path || url
    "#{String.upcase(to_string(method))} #{path}"
  end

  defp request_line(_test), do: ""

  defp summary(%{list: []}), do: "No tests"

  defp summary(%{running?: true}), do: "Running"

  defp summary(%{results: results} = tests) when map_size(results) == 0,
    do: "#{length(tests.list)} #{if length(tests.list) == 1, do: "test", else: "tests"}"

  defp summary(tests) do
    failing = FlowTests.failing(%{tests: tests})
    passing = Enum.count(tests.results, fn {_id, r} -> r.outcome == :passed end)

    if failing > 0, do: "#{failing} failing, #{passing} passing", else: "#{passing} passing"
  end
end
