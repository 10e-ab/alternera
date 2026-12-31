defmodule AlterneraWeb.SimulationRunLive.Tables do
  @moduledoc "The tables of a run's page: what was sent, what answered, and from which nodes."

  use AlterneraWeb, :html

  import AlterneraWeb.Tests.SimulationParts, only: [ms: 1, number: 1, status_colour: 1]

  alias AlterneraWeb.SystemsLive.Components, as: SystemsComponents

  attr :rows, :list, required: true, doc: "`Result.filter_sent/3`"
  attr :open, :any, required: true, doc: "the ids of the rows that are open"
  attr :monitor, :any, required: true, doc: "a row's filters to the monitor's address"
  attr :window?, :boolean, default: false, doc: "whether the run played a recorded window"
  attr :tenant_query, :map, default: %{}

  def sent(assigns) do
    ~H"""
    <section id="run-sent" class="alternera-card relative overflow-x-auto">
      <div class="space-y-1 p-4 pb-3">
        <h2 class="text-sm font-semibold text-gray-900 dark:text-white">What was sent</h2>
        <p class="text-xs text-gray-600 dark:text-gray-300">
          Open a row for the calls its requests led to. Requests opens the monitor on the run’s
          requests with the row’s method and host, so another row’s can be among them.
        </p>
      </div>
      <table id="run-sent-table" class="alternera-table w-full min-w-[960px]">
        <thead>
          <tr>
            <th scope="col" class="w-2/5">Request</th>
            <th scope="col" class="text-right">Planned</th>
            <th scope="col" class="text-right">Sent</th>
            <th scope="col" class="text-right">Failed</th>
            <th scope="col" class="text-right">
              {if @window?, do: "Median, recorded to now", else: "Median"}
            </th>
            <th scope="col" class="text-right">
              {if @window?, do: "Slowest 5%, recorded to now", else: "Slowest 5%"}
            </th>
            <th scope="col"><span class="sr-only">Open</span></th>
          </tr>
        </thead>
        <tbody>
          <%= for row <- @rows do %>
            <% open? = row.led_to != [] and MapSet.member?(@open, row.id) %>
            <tr id={row.dom_id} class="align-top">
              <td>
                <div class="flex items-start gap-2">
                  <button
                    :if={row.led_to != []}
                    type="button"
                    id={"#{row.dom_id}-toggle"}
                    class="alternera-icon-btn -ml-1"
                    phx-click="toggle"
                    phx-value-row={row.id}
                    aria-expanded={to_string(open?)}
                    aria-label={"Calls #{row.name} led to"}
                  >
                    <.disclosure_chevron open={open?} size={:sm} />
                  </button>
                  <span :if={row.led_to == []} class="w-[18px] shrink-0" aria-hidden="true"></span>
                  <div class="min-w-0">
                    <%!-- The name opens the row too; the chevron is the one read out. --%>
                    <div
                      class={[
                        "break-words font-semibold text-gray-900 dark:text-white",
                        row.led_to != [] && "cursor-pointer"
                      ]}
                      phx-click={row.led_to != [] && "toggle"}
                      phx-value-row={row.id}
                    >
                      {row.name}
                    </div>
                    <.target text={row.target} />
                    <div
                      :if={row.prepared_by}
                      id={"#{row.dom_id}-prepared-by"}
                      class="break-words text-xs leading-5 text-gray-600 dark:text-gray-300"
                    >
                      Prepared by
                      <.link
                        navigate={
                          SystemsComponents.href(
                            @tenant_query,
                            "/pipelines/#{row.prepared_by.id}/flow"
                          )
                        }
                        class="text-blue-600 hover:underline dark:text-blue-400"
                      >
                        {row.prepared_by.name}
                      </.link>
                    </div>
                    <.notes notes={row.notes} />
                  </div>
                </div>
              </td>
              <.count value={row.planned} />
              <.count value={row.sent} />
              <.count value={row.failed} />
              <.time value={row.p50_ms} recorded={@window? && {row.recorded_p50_ms}} />
              <.time value={row.p95_ms} recorded={@window? && {row.recorded_p95_ms}} />
              <td class="whitespace-nowrap text-right">
                <.link
                  :if={row.failing}
                  id={"#{row.dom_id}-failures"}
                  navigate={@monitor.(row.failing)}
                  class="alternera-btn alternera-btn-secondary alternera-btn-sm"
                  title="Show the ones answered 400 or higher in the monitor"
                  aria-label={"Failures of #{row.name}: show the ones answered 400 or higher in the monitor"}
                >
                  Failures
                </.link>
                <.link
                  :if={row.sent > 0}
                  id={"#{row.dom_id}-requests"}
                  navigate={@monitor.(row.narrow)}
                  class="alternera-btn alternera-btn-secondary alternera-btn-sm"
                  aria-label={row.opens}
                  title={row.opens}
                >
                  Requests
                </.link>
              </td>
            </tr>
            <tr
              :for={{call, index} <- Enum.with_index(if(open?, do: row.led_to, else: []))}
              id={"#{row.dom_id}-call-#{index}"}
              class="bg-gray-50 align-top dark:bg-gray-900/40"
            >
              <td>
                <div class="pl-7">
                  <.target text={"↳ #{call.target}"} />
                  <.notes notes={[call.by | call.notes]} />
                </div>
              </td>
              <td></td>
              <.count value={call.calls} />
              <.count value={call.failed} />
              <.time value={call.p50_ms} recorded={@window? && {call.recorded_p50_ms}} />
              <.time value={call.p95_ms} recorded={@window? && {call.recorded_p95_ms}} />
              <td></td>
            </tr>
          <% end %>
        </tbody>
      </table>
      <p
        :if={@rows == []}
        id="run-sent-none"
        class="border-t border-gray-200 px-4 py-3 text-sm text-gray-600 dark:border-gray-700 dark:text-gray-300"
      >
        Nothing that was sent matches the filter.
      </p>
    </section>
    """
  end

  attr :rows, :list, required: true, doc: "`Result.links/1`: nothing is drawn for `[]`"

  def links(assigns) do
    ~H"""
    <section :if={@rows != []} id="run-links" class="alternera-card relative overflow-x-auto">
      <div class="space-y-1 p-4 pb-3">
        <h2 class="text-sm font-semibold text-gray-900 dark:text-white">
          Values passed between requests
        </h2>
        <p class="text-xs text-gray-600 dark:text-gray-300">
          What scripts remembered from an answer, and what later requests recalled. Not found: no
          request had made the value, so the request went out with the recorded value.
        </p>
      </div>
      <table id="run-links-table" class="alternera-table w-full min-w-[720px]">
        <thead>
          <tr>
            <th scope="col">Name</th>
            <th scope="col" class="text-right">Remembered</th>
            <th scope="col" class="text-right">Recalled</th>
            <th scope="col" class="text-right">Not found</th>
            <th scope="col" class="text-right">Skipped</th>
            <th scope="col" class="text-right">Waited</th>
            <th scope="col" class="w-1/3">Note</th>
          </tr>
        </thead>
        <tbody>
          <tr :for={row <- @rows} id={row.dom_id} class="align-top">
            <td class="min-w-[10rem] break-words font-mono text-xs font-semibold">{row.name}</td>
            <.count value={row.remembered} />
            <.count value={row.recalled} />
            <.count value={row.fallback} />
            <.count value={row.skipped} />
            <.count value={row.waited} />
            <td><.notes notes={row.notes} /></td>
          </tr>
        </tbody>
      </table>
    </section>
    """
  end

  attr :rows, :list, required: true, doc: "`Result.filter_answers/3`"

  def answers(assigns) do
    ~H"""
    <section id="run-answers" class="alternera-card relative overflow-x-auto">
      <div class="space-y-1 p-4 pb-3">
        <h2 class="text-sm font-semibold text-gray-900 dark:text-white">What answered</h2>
        <p class="text-xs text-gray-600 dark:text-gray-300">
          Calls counts the requests that were sent and the calls they led to.
        </p>
      </div>
      <table id="run-answers-table" class="alternera-table w-full min-w-[960px]">
        <thead>
          <tr>
            <th scope="col" class="w-1/4">Rule</th>
            <th scope="col">Answered by</th>
            <th scope="col" class="text-right">Calls</th>
            <th scope="col" class="text-right">Failed</th>
            <th scope="col" class="text-right">Median</th>
            <th scope="col" class="text-right">Slowest 5%</th>
            <th scope="col" class="w-1/4">Note</th>
          </tr>
        </thead>
        <tbody>
          <tr :for={row <- @rows} id={row.dom_id} class="align-top">
            <td>
              <div class="break-all font-mono text-xs font-semibold leading-5 text-gray-900 dark:text-white">
                {row.rule}
              </div>
              <.notes notes={List.wrap(row.conditions)} />
            </td>
            <td>
              <.alternera_badge color={colour(row.by)}>{row.by}</.alternera_badge>
            </td>
            <.count value={row.calls} />
            <.count value={row.failed} />
            <.time value={row.p50_ms} />
            <.time value={row.p95_ms} />
            <td><.notes notes={row.notes} /></td>
          </tr>
        </tbody>
      </table>
      <p
        :if={@rows == []}
        id="run-answers-none"
        class="border-t border-gray-200 px-4 py-3 text-sm text-gray-600 dark:border-gray-700 dark:text-gray-300"
      >
        Nothing that answered matches the filter.
      </p>
    </section>
    """
  end

  attr :rows, :list, required: true, doc: "`Result.sent_from/1`: nothing is drawn for `[]`"

  def sent_from(assigns) do
    ~H"""
    <section
      :if={@rows != []}
      id="simulation-run-sent-from"
      class="alternera-card relative overflow-x-auto"
    >
      <div class="space-y-1 p-4 pb-3">
        <h2 class="text-sm font-semibold text-gray-900 dark:text-white">Sent from</h2>
        <p class="text-xs text-gray-600 dark:text-gray-300">
          Each load node sends one share of the run’s requests. The share of a node that is lost
          stops there.
        </p>
      </div>
      <table
        id="simulation-run-sent-from-table"
        class="alternera-table alternera-table-compact w-full"
      >
        <thead>
          <tr>
            <th scope="col">Node</th>
            <th scope="col" class="text-right">Sent</th>
            <th scope="col">State</th>
          </tr>
        </thead>
        <tbody>
          <tr :for={row <- @rows} id={row.dom_id}>
            <td class="break-all font-mono text-xs">{row.node}</td>
            <.count value={row.sent} />
            <td>
              <%= case row.state do %>
                <% {:lost, second} -> %>
                  <.alternera_badge id={"#{row.dom_id}-lost"} color={status_colour(:failing)}>
                    Lost at second {number(second)}
                  </.alternera_badge>
                <% :sending -> %>
                  Sending
                <% :done -> %>
                  Done
              <% end %>
            </td>
          </tr>
        </tbody>
      </table>
    </section>
    """
  end

  defp colour("Mock"), do: "sky"
  defp colour("Real system"), do: "orange"
  defp colour("Recorded answers"), do: "indigo"
  defp colour(_pipeline_or_nothing), do: "gray"

  attr :text, :string, required: true

  defp target(assigns) do
    ~H"""
    <div class="break-all font-mono text-xs leading-5 text-gray-700 dark:text-gray-200">{@text}</div>
    """
  end

  attr :notes, :list, required: true

  defp notes(assigns) do
    ~H"""
    <div :for={note <- @notes} class="break-words text-xs leading-5 text-gray-600 dark:text-gray-300">
      {note}
    </div>
    """
  end

  attr :value, :integer, required: true

  defp count(assigns) do
    ~H"""
    <td class="text-right tabular-nums">{number(@value)}</td>
    """
  end

  attr :value, :any, required: true
  attr :recorded, :any, default: false, doc: "`{ms}` as it was recorded, beside the time now"

  defp time(assigns) do
    ~H"""
    <td class="whitespace-nowrap text-right tabular-nums">
      <%= case @recorded do %>
        <% {recorded} when not is_nil(recorded) -> %>
          <span class="text-gray-600 dark:text-gray-300">{ms(recorded)}</span>
          <span aria-hidden="true">→</span><span class="sr-only">recorded, now</span> {ms(@value)}
          <%!-- A row with no recorded time, such as a saved request's, has its own alone. --%>
        <% _none -> %>
          {ms(@value)}
      <% end %>
    </td>
    """
  end
end
