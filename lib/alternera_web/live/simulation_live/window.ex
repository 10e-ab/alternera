defmodule AlterneraWeb.SimulationLive.Window do
  @moduledoc """
  The parts of a simulation's page (`AlterneraWeb.SimulationLive`) that
  belong to its recorded window: the window itself and how it is played, the
  rows that say which of its requests are sent, what the rows and rules mean
  for each call (`Simulator.Outline`), and what of it cannot be sent.

  A call is shown as its method and host, never its path: a path may hold a
  secret.
  """

  use AlterneraWeb, :html

  import AlterneraWeb.SimulationLive.Components,
    only: [
      caption: 1,
      conditions_text: 2,
      field_error: 1,
      hint: 1,
      host: 1,
      match_cell: 1,
      number_input: 1,
      prepare?: 2,
      prepared_by: 1,
      rule_editor: 1
    ]

  alias Alternera.Testing.Simulator.Recording
  alias AlterneraWeb.ProxyMonitor.Shared.FormatHelpers
  alias AlterneraWeb.SimulationLive.Form
  alias AlterneraWeb.Tests.SimulationParts

  # The most the list of calls shows: the outline is the most frequent first.
  @listed_requests 50
  @listed_calls 20

  # Why a recorded request cannot be sent as it is, said of several and of one.
  @reasons [
    {"redacted",
     "have redacted values. A row's pipeline can write a test value where the redacted one was; such a request is sent only by a row with a pipeline.",
     "has redacted values. A row's pipeline can write a test value where the redacted one was; such a request is sent only by a row with a pipeline."},
    {"cut", "have a body that was only recorded in part, and are left out.",
     "has a body that was only recorded in part, and is left out."},
    {"lost", "have a body that was not recorded, and are left out.",
     "has a body that was not recorded, and is left out."},
    {"websocket", "opened a WebSocket, and are left out.", "opened a WebSocket, and is left out."}
  ]

  # -- the window ------------------------------------------------------------

  attr :simulation, :any,
    required: true,
    doc: "the saved simulation, or nil before the first save"

  attr :form, :map, required: true
  attr :errors, :map, required: true
  attr :typed, :map, required: true, doc: "`from` and `to` as typed, in `timezone`"
  attr :choosing?, :boolean, required: true, doc: "whether another window is being chosen"
  attr :problems, :any, default: nil, doc: "why the last copy did not start"
  attr :timezone, :string, required: true

  def window(assigns) do
    simulation = assigns.simulation

    assigns =
      assign(assigns,
        state: state(simulation, assigns.choosing?),
        recording: (simulation && simulation.recording) || %{},
        window_s: simulation && Recording.window_us(simulation) / 1_000_000
      )

    ~H"""
    <div id="simulation-window">
      <.alternera_section
        title="Recorded window"
        description="A simulation can play recorded traffic: the requests clients made in a window of time, as far apart as they came. It keeps a copy of its own, so it can run after the recordings are deleted."
      >
        <%= case @state do %>
          <% :unsaved -> %>
            <p id="simulation-window-unsaved" class="text-sm">
              Save the simulation first. Then a window of recorded traffic can be copied into it.
            </p>
          <% :copying -> %>
            <p id="simulation-window-copying" role="status" class="text-sm">
              Copying {dates(@simulation, @timezone)}{copied(@recording)}. The page follows the copy
              by itself.
            </p>
          <% :ready -> %>
            <div class="flex flex-wrap items-start justify-between gap-3">
              <div>
                <div id="simulation-window-dates" class="font-semibold text-gray-900 dark:text-white">
                  {dates(@simulation, @timezone)}
                </div>
                <p id="simulation-window-counts" class="mt-1 text-sm text-gray-700 dark:text-gray-200">
                  {SimulationParts.counted(@recording["requests"] || 0, "request")} from clients,
                  which led to {SimulationParts.counted(@recording["calls"] || 0, "call")}
                </p>
              </div>
              <div class="flex flex-wrap gap-2">
                <.alternera_button
                  id="simulation-window-choose"
                  variant="secondary"
                  size="sm"
                  phx-click="choose_window"
                >
                  Choose another window
                </.alternera_button>
                <.alternera_button
                  id="simulation-window-remove"
                  variant="danger-outline"
                  size="sm"
                  phx-click="remove_window"
                  data-confirm="Remove the window? The simulation's copy of the recorded traffic is deleted."
                >
                  Remove the window
                </.alternera_button>
              </div>
            </div>
          <% _choose -> %>
            <.callout
              :if={@recording["status"] == "failed"}
              kind={:error}
              id="simulation-window-failed"
              class="mb-4"
            >
              <:title>The window was not copied</:title>
              {@recording["error"] || "The error log says why."}
            </.callout>
            <.callout
              :if={@problems}
              kind={:error}
              id="simulation-window-problems"
              role="alert"
              class="mb-4"
            >
              <:title>Not copied</:title>
              <p :for={message <- @problems}>{message}</p>
            </.callout>
            <div class="flex flex-wrap items-end gap-x-4 gap-y-3">
              <div>
                <.caption for="simulation-window-from">From</.caption>
                <input
                  type="datetime-local"
                  id="simulation-window-from"
                  name="window[from]"
                  value={@typed.from}
                  aria-describedby="simulation-window-help"
                  class="alternera-input-sm"
                />
              </div>
              <div>
                <.caption for="simulation-window-to">To</.caption>
                <input
                  type="datetime-local"
                  id="simulation-window-to"
                  name="window[to]"
                  value={@typed.to}
                  aria-describedby="simulation-window-help"
                  class="alternera-input-sm"
                />
              </div>
              <.alternera_button
                id="simulation-window-copy"
                variant="secondary"
                size="sm"
                phx-click="copy_window"
                phx-disable-with="Copying…"
              >
                Copy the window
              </.alternera_button>
              <.alternera_button
                :if={@state == :choosing}
                id="simulation-window-cancel"
                variant="secondary"
                size="sm"
                phx-click="cancel_window"
              >
                Cancel
              </.alternera_button>
            </div>
            <.hint id="simulation-window-help">
              Times are in {zone(@timezone)}. A window has ended and is 24 hours at most. {if @state ==
                                                                                                :choosing,
                                                                                              do:
                                                                                                "Copying another window replaces the one it has."}
            </.hint>
        <% end %>

        <div
          :if={@state in [:ready, :choosing]}
          id="simulation-playback"
          class="mt-5 grid gap-x-6 gap-y-4 sm:grid-cols-3"
        >
          <% played = Form.played(@form, @window_s) %>
          <div>
            <.caption for="simulation-speed">Playback speed</.caption>
            <div class="flex items-center gap-2 text-sm">
              <span aria-hidden="true">×</span>
              <.number_input
                id="simulation-speed"
                name="simulation[speed]"
                value={@form.speed}
                error={@errors[:speed]}
                described_by="simulation-speed-help"
              />
            </div>
            <.field_error id="simulation-speed-error" text={@errors[:speed]} />
            <.hint :if={played} id="simulation-speed-help">
              One pass takes {SimulationParts.duration(elem(played, 0))}
            </.hint>
          </div>
          <div>
            <.caption for="simulation-repeat">Repeat</.caption>
            <div class="flex items-center gap-2 text-sm">
              <.number_input
                id="simulation-repeat"
                name="simulation[repeat]"
                value={@form.repeat}
                error={@errors[:repeat]}
                described_by="simulation-repeat-help"
              /> times
            </div>
            <.field_error id="simulation-repeat-error" text={@errors[:repeat]} />
            <.hint :if={played} id="simulation-repeat-help">{run_length(played, @form)}</.hint>
          </div>
        </div>

        <.settings_fold
          :if={@simulation}
          id="simulation-matching"
          label="Matching calls"
          summary={matching_summary(@form)}
          open={@errors[:sequence_header] != nil or @errors[:correlation_headers] != nil}
          class="mt-5"
        >
          <div class="grid gap-x-6 gap-y-4 sm:grid-cols-2">
            <div>
              <.caption for="simulation-sequence-header">Sequence header</.caption>
              <input
                type="text"
                id="simulation-sequence-header"
                name="simulation[sequence_header]"
                value={@form.sequence_header}
                maxlength="100"
                autocomplete="off"
                phx-debounce="300"
                aria-invalid={to_string(is_map_key(@errors, :sequence_header))}
                aria-describedby="simulation-sequence-header-help"
                class={[
                  "alternera-input-sm w-full font-mono",
                  @errors[:sequence_header] && "alternera-input-error"
                ]}
              />
              <.field_error id="simulation-sequence-header-error" text={@errors[:sequence_header]} />
              <.hint id="simulation-sequence-header-help">
                The header in which another system numbers its calls
              </.hint>
            </div>
            <div>
              <.caption for="simulation-correlation-headers">Correlation headers</.caption>
              <input
                type="text"
                id="simulation-correlation-headers"
                name="simulation[correlation_headers]"
                value={@form.correlation_headers}
                autocomplete="off"
                phx-debounce="300"
                aria-invalid={to_string(is_map_key(@errors, :correlation_headers))}
                aria-describedby="simulation-correlation-headers-help"
                class={[
                  "alternera-input-sm w-full font-mono",
                  @errors[:correlation_headers] && "alternera-input-error"
                ]}
              />
              <.field_error
                id="simulation-correlation-headers-error"
                text={@errors[:correlation_headers]}
              />
              <.hint id="simulation-correlation-headers-help">
                With commas between them: headers that tie a request to the calls it led to when
                the trace does not
              </.hint>
            </div>
          </div>
          <p class="text-xs text-gray-600 dark:text-gray-300">
            Once saved, they take effect when the window is copied again.
          </p>
        </.settings_fold>
      </.alternera_section>
    </div>
    """
  end

  defp state(nil, _choosing?), do: :unsaved

  defp state(simulation, choosing?) do
    cond do
      Recording.copying?(simulation) -> :copying
      Recording.ready?(simulation) and choosing? -> :choosing
      Recording.ready?(simulation) -> :ready
      true -> :none
    end
  end

  defp copied(%{"copied" => count}) when is_integer(count),
    do: ": #{SimulationParts.counted(count, "exchange")} so far"

  defp copied(_recording), do: ""

  defp run_length({pass_s, run_s}, form) do
    passes = Form.passes(form)

    cond do
      passes == 1 ->
        "One pass"

      run_s < pass_s * passes ->
        "A run of #{SimulationParts.duration(run_s)}: it ends after a day"

      true ->
        "A run of #{SimulationParts.duration(run_s)}"
    end
  end

  defp matching_summary(form) do
    case {String.trim(form.sequence_header), Form.header_names(form.correlation_headers)} do
      {"", []} -> "By the trace, and a call's place among the calls like it"
      {header, []} -> header
      {"", headers} -> Enum.join(headers, ", ")
      {header, headers} -> Enum.join([header | headers], ", ")
    end
  end

  @doc "A simulation's window in words, in `timezone`: `22 Dec, 09:00 to 10:00`."
  @spec dates(map(), String.t()) :: String.t()
  def dates(%{recorded_from: %DateTime{} = from, recorded_to: %DateTime{} = to}, timezone) do
    {from_day, from_time} = local(from, timezone)
    {to_day, to_time} = local(to, timezone)

    if from_day == to_day,
      do: "#{from_day}, #{from_time} to #{to_time}",
      else: "#{from_day}, #{from_time} to #{to_day}, #{to_time}"
  end

  def dates(_no_window, _timezone), do: "the window"

  # The day without its year where the year is this one.
  defp local(at, timezone) do
    [date, time] = at |> FormatHelpers.format_timestamp(timezone) |> String.split(" ")
    date = Date.from_iso8601!(date)
    this_year = String.slice(FormatHelpers.format_timestamp(DateTime.utc_now(), timezone), 0, 4)

    day =
      if Integer.to_string(date.year) == this_year,
        do: Calendar.strftime(date, "%-d %b"),
        else: Calendar.strftime(date, "%-d %b %Y")

    {day, clock(time)}
  end

  # Without the seconds where there are none.
  defp clock(time) do
    if String.ends_with?(time, ":00"), do: String.slice(time, 0, 5), else: time
  end

  defp zone("UTC"), do: "UTC"
  defp zone(timezone), do: "#{timezone} time"

  # -- which recorded requests are sent --------------------------------------

  attr :form, :map, required: true
  attr :errors, :map, required: true
  attr :prepare, :map, required: true
  attr :clients, :list, required: true
  attr :open, :string, default: nil, doc: "the key of the row being edited"
  attr :outline, :any, required: true, doc: "`Simulator.Outline`'s, or nil"
  attr :ready?, :boolean, required: true, doc: "whether the window's copy is ready"
  attr :seconds, :integer, default: nil, doc: "how long a run that plays the window sends"

  def recorded_rows(assigns) do
    by_row = sums(assigns.outline)
    rest = Map.get(by_row, "rest", %{recorded: 0, to_send: 0, left_out: 0})
    one_pass = by_row |> Map.values() |> Enum.map(& &1.to_send) |> Enum.sum()
    passes = Form.passes(assigns.form)

    assigns =
      assign(assigns,
        by_row: by_row,
        rest: rest,
        total: passes && one_pass * passes,
        last: length(assigns.form.recorded),
        prepare?:
          prepare?(assigns.prepare, [
            %{pipeline_id: assigns.form.rest_pipeline_id} | assigns.form.recorded
          ])
      )

    ~H"""
    <div id="simulation-recorded">
      <.callout
        :if={!@ready?}
        kind={:warning}
        size={:sm}
        id="simulation-recorded-no-window"
        class="mb-3"
      >
        The simulation has no recorded window that is ready, so these rows send nothing.
      </.callout>
      <div class="overflow-x-auto">
        <table id="simulation-recorded-table" class="alternera-table w-full min-w-[56rem]">
          <thead>
            <tr>
              <th scope="col">Requests to</th>
              <th :if={@prepare?} scope="col" class="w-56">Prepared by</th>
              <th scope="col" class="w-28 !text-right">Recorded</th>
              <th scope="col" class="w-36">Volume</th>
              <th scope="col" class="w-36 !text-right">To send</th>
            </tr>
          </thead>
          <tbody>
            <%= for {row, number} <- Enum.with_index(@form.recorded, 1) do %>
              <% id = "simulation-recorded-#{row.key}" %>
              <% label = "row #{number}, #{host(row)}" %>
              <% sums =
                if @outline, do: Map.get(@by_row, row.id, %{recorded: 0, to_send: 0, left_out: 0}) %>
              <tr id={id} class="align-top">
                <td>
                  <.match_cell
                    id={id}
                    row={row}
                    label={label}
                    first?={number == 1}
                    last?={number == @last}
                    open?={@open == row.key}
                    errors={@errors}
                    clients={@clients}
                  />
                </td>
                <td :if={@prepare?}>
                  <.prepared_by
                    id={"#{id}-pipeline"}
                    name={"recorded[#{row.key}][pipeline_id]"}
                    value={row.pipeline_id}
                    prepare={@prepare}
                    label={"Prepared by, #{label}"}
                  />
                  <.hint :if={row.pipeline_id == ""}>Sent as recorded</.hint>
                </td>
                <td id={"#{id}-recorded"} class="text-right tabular-nums">
                  {SimulationParts.number(sums && sums.recorded)}
                </td>
                <td>
                  <div class="flex items-center gap-2">
                    <span aria-hidden="true">×</span>
                    <.number_input
                      id={"#{id}-volume"}
                      name={"recorded[#{row.key}][volume]"}
                      value={row.volume}
                      error={@errors[{row.key, :volume}]}
                      aria-label={"Volume of #{label}"}
                    />
                  </div>
                  <.field_error id={"#{id}-volume-error"} text={@errors[{row.key, :volume}]} />
                </td>
                <.to_send id={"#{id}-total"} sums={sums} volume={row.volume} />
              </tr>
              <.rule_editor
                :if={@open == row.key}
                rule={row}
                number={number}
                clients={@clients}
                group="recorded"
                colspan={if @prepare?, do: 5, else: 4}
                label="Requests to"
                what="row"
                any_note="Matches every recorded request no row above it matched."
              />
            <% end %>
            <tr id="simulation-recorded-rest" class="align-top">
              <td>
                <div class="font-semibold text-gray-900 dark:text-white">Everything else</div>
                <.hint>The recorded requests no row above matches</.hint>
              </td>
              <td :if={@prepare?}>
                <.prepared_by
                  id="simulation-rest-pipeline"
                  name="rest[pipeline_id]"
                  value={@form.rest_pipeline_id}
                  prepare={@prepare}
                  label="Prepared by, everything else"
                />
                <.hint :if={@form.rest_pipeline_id == ""}>Sent as recorded</.hint>
              </td>
              <td id="simulation-recorded-rest-recorded" class="text-right tabular-nums">
                {SimulationParts.number(@outline && @rest.recorded)}
              </td>
              <td>
                <div class="flex items-center gap-2">
                  <span aria-hidden="true">×</span>
                  <.number_input
                    id="simulation-rest-volume"
                    name="rest[volume]"
                    value={@form.rest_volume}
                    error={@errors[:rest_volume]}
                    aria-label="Volume of everything else"
                  />
                </div>
                <.field_error id="simulation-rest-volume-error" text={@errors[:rest_volume]} />
              </td>
              <.to_send
                id="simulation-recorded-rest-total"
                sums={@outline && @rest}
                volume={@form.rest_volume}
              />
            </tr>
          </tbody>
        </table>
      </div>
      <div class="mt-4 flex flex-wrap items-center justify-between gap-3">
        <p id="simulation-recorded-total" class="text-sm text-gray-700 dark:text-gray-200">
          <%= cond do %>
            <% @outline == nil or @total == nil -> %>
            <% @total == 0 -> %>
              Nothing of the window is sent.
            <% @seconds == nil -> %>
              <strong>{SimulationParts.counted(@total, "request")}</strong>.
            <% true -> %>
              <strong>{SimulationParts.counted(@total, "request")}</strong>
              in {SimulationParts.duration(@seconds)}, about {SimulationParts.rate(@total / @seconds)}.
          <% end %>
        </p>
        <.alternera_button
          id="simulation-add-recorded"
          variant="secondary"
          size="sm"
          phx-click="add_recorded"
        >
          Add rule
        </.alternera_button>
      </div>
    </div>
    """
  end

  attr :id, :string, required: true
  attr :sums, :any, required: true
  attr :volume, :string, required: true

  defp to_send(assigns) do
    assigns =
      assign(assigns, :none?, match?({:ok, volume} when volume == 0, Form.number(assigns.volume)))

    ~H"""
    <td id={@id} class="text-right tabular-nums">
      <div class="font-semibold text-gray-900 dark:text-white">
        {SimulationParts.number(@sums && @sums.to_send)}
      </div>
      <.hint :if={@none?}>Volume ×0: its requests are not sent</.hint>
      <.hint :if={!@none? and @sums != nil and @sums.left_out > 0}>
        {SimulationParts.number(@sums.left_out)} left out
      </.hint>
    </td>
    """
  end

  # What each send row takes of the window, by the row's id.
  defp sums(nil), do: %{}

  defp sums(outline) do
    outline.sent
    |> Enum.group_by(& &1.row)
    |> Map.new(fn {row, entries} ->
      {row,
       %{
         recorded: entries |> Enum.map(& &1.recorded) |> Enum.sum(),
         to_send: entries |> Enum.map(& &1.to_send) |> Enum.sum(),
         left_out: entries |> Enum.map(& &1.left_out) |> Enum.sum()
       }}
    end)
  end

  # -- what the rules mean for each call -------------------------------------

  attr :outline, :any,
    required: true,
    doc: "`Simulator.Outline`'s, or nil while the first is made"

  attr :form, :map, required: true
  attr :clients, :list, required: true
  attr :waits?, :boolean, default: false, doc: "whether a field keeps the list from following"

  attr :state, :atom,
    default: nil,
    values: [nil, :building, :failed],
    doc: "`:building` while the list of the last change is made, `:failed` when it was not"

  # The first outline of a window is still being made: the section, and a
  # line where the list comes.
  def outline(%{outline: nil} = assigns) do
    ~H"""
    <div id="simulation-outline">
      <.alternera_section title={outline_title()} description={outline_description()}>
        <p
          id="simulation-outline-building"
          role="status"
          class="inline-flex items-center text-sm text-gray-600 dark:text-gray-300"
        >
          <.icon name="hero-arrow-path" class="mr-1 h-3.5 w-3.5 animate-spin" /> Working out the list…
        </p>
      </.alternera_section>
    </div>
    """
  end

  def outline(assigns) do
    assigns =
      assign(assigns,
        rows: Map.new(assigns.form.recorded, &{&1.id, &1}),
        rules: Map.new(assigns.form.rules, &{&1.id, &1}),
        shown: Enum.take(assigns.outline.sent, @listed_requests),
        listed_calls: @listed_calls
      )

    ~H"""
    <div id="simulation-outline">
      <.alternera_section title={outline_title()} description={outline_description()}>
        <p :if={@outline.sent == []} id="simulation-outline-empty" class="text-sm">
          The window holds no request a client made.
        </p>
        <div :if={@outline.sent != []} class="overflow-x-auto">
          <table id="simulation-outline-table" class="alternera-table w-full min-w-[56rem]">
            <thead>
              <tr>
                <th scope="col" class="w-2/5">Call</th>
                <th scope="col" class="w-28 !text-right">Recorded</th>
                <th scope="col">Rule that matched</th>
                <th scope="col">Answered by</th>
              </tr>
            </thead>
            <tbody>
              <%= for {entry, index} <- Enum.with_index(@shown) do %>
                <tr id={"simulation-outline-#{index}"} class="align-top">
                  <td class="break-all font-mono text-xs font-semibold leading-5 text-gray-900 dark:text-white">
                    {entry.method} {entry.host}
                  </td>
                  <td class="text-right tabular-nums">{SimulationParts.number(entry.recorded)}</td>
                  <td>{row_name(@rows[entry.row], @clients)}</td>
                  <td>
                    <span class="text-gray-900 dark:text-white">{sent_words(entry)}</span>
                    <.hint :if={entry.left_out > 0 and entry.volume > 0}>
                      {SimulationParts.number(entry.left_out)} cannot be sent as they are
                    </.hint>
                    <% answers = if entry.volume == 0, do: [], else: Map.get(entry, :answers, []) %>
                    <div
                      :for={{answer, at} <- Enum.with_index(answers)}
                      id={"simulation-outline-#{index}-answer-#{at}"}
                      class="mt-1 flex flex-wrap items-center gap-2"
                    >
                      <.alternera_badge color={answer_colour(answer.answer)}>
                        {answer_words(answer.answer)}
                      </.alternera_badge>
                      <.alternera_badge
                        :if={answer.answer == "recorded" and answer.unanswerable > 0}
                        color="orange"
                      >
                        {no_answer(answer.unanswerable)}
                      </.alternera_badge>
                      <span class="text-xs text-gray-600 dark:text-gray-300">
                        {row_name(@rules[answer.rule], @clients)}
                      </span>
                      <span
                        :if={length(answers) > 1}
                        class="text-xs tabular-nums text-gray-600 dark:text-gray-300"
                      >
                        {SimulationParts.number(answer.count)}
                      </span>
                    </div>
                  </td>
                </tr>
                <tr
                  :for={{call, at} <- Enum.with_index(Enum.take(entry.calls, @listed_calls))}
                  id={"simulation-outline-#{index}-call-#{at}"}
                  class="bg-gray-50 align-top dark:bg-gray-900/40"
                >
                  <td class="break-all pl-7 font-mono text-xs leading-5 text-gray-700 dark:text-gray-200">
                    ↳ {call.method} {call.host}
                  </td>
                  <td class="text-right tabular-nums">{SimulationParts.number(call.count)}</td>
                  <td>{row_name(@rules[call.rule], @clients)}</td>
                  <td>
                    <div class="flex flex-wrap items-center gap-2">
                      <.alternera_badge color={answer_colour(call.answer)}>
                        {answer_words(call.answer)}
                      </.alternera_badge>
                      <.alternera_badge
                        :if={call.answer == "recorded" and call.unanswerable > 0}
                        color="orange"
                      >
                        {no_answer(call.unanswerable)}
                      </.alternera_badge>
                    </div>
                  </td>
                </tr>
                <tr
                  :if={length(entry.calls) > @listed_calls}
                  id={"simulation-outline-#{index}-more"}
                  class="bg-gray-50 dark:bg-gray-900/40"
                >
                  <td colspan="4" class="pl-7 text-xs text-gray-600 dark:text-gray-300">
                    And {SimulationParts.counted(length(entry.calls) - @listed_calls, "other call")} to other hosts.
                  </td>
                </tr>
              <% end %>
            </tbody>
          </table>
        </div>
        <div
          id="simulation-outline-notes"
          class="mt-3 space-y-1 text-xs text-gray-600 empty:hidden dark:text-gray-300"
        >
          <p
            :if={@outline.partial? or length(@outline.sent) > length(@shown)}
            id="simulation-outline-partial"
          >
            Only the most frequent calls are listed.
          </p>
          <p :if={@outline.approximate?} id="simulation-outline-approximate">
            Conditions on headers are not applied in this list.
          </p>
          <p :if={@waits?} id="simulation-outline-waits">
            The list follows the rows and rules again once every field has a value it can use.
          </p>
          <p
            :if={@state == :building}
            id="simulation-outline-building"
            role="status"
            class="inline-flex items-center"
          >
            <.icon name="hero-arrow-path" class="mr-1 h-3 w-3 animate-spin" />
            Working out the list for the last change…
          </p>
          <p :if={@state == :failed} id="simulation-outline-failed">
            The list could not be worked out for the last change. It shows the rows and rules as they were before.
          </p>
        </div>
      </.alternera_section>
    </div>
    """
  end

  defp outline_title, do: "What the rules mean for each call"

  defp outline_description,
    do:
      "Every call in the recorded window: the requests sent, and under each the calls it leads to."

  # A send row or an answer rule by what it matches; the rest has neither.
  defp row_name(nil, _clients), do: "Everything else"

  defp row_name(row, clients) do
    case Form.conditions(row) do
      [] -> host(row)
      conditions -> "#{host(row)}, #{conditions_text(conditions, clients)}"
    end
  end

  defp sent_words(%{volume: volume}) when volume == 0, do: "Not sent"
  defp sent_words(%{volume: volume}), do: "Sent ×#{SimulationParts.plain(volume)}"

  defp answer_words("mock"), do: "Mock"
  defp answer_words("real"), do: "Real system"
  defp answer_words("recorded"), do: "Recorded answers"
  defp answer_words(_none), do: "Nothing answers"

  defp answer_colour("mock"), do: "sky"
  defp answer_colour("real"), do: "orange"
  defp answer_colour("recorded"), do: "indigo"
  defp answer_colour(_none), do: "gray"

  defp no_answer(1), do: "1 has no recorded answer"
  defp no_answer(count), do: "#{SimulationParts.number(count)} have no recorded answer"

  # -- what cannot be sent ---------------------------------------------------

  attr :recording, :map, required: true
  attr :outline, :any, required: true

  def problems(assigns) do
    problems = assigns.recording["problems"] || %{}

    known =
      for {reason, several, one} <- @reasons, count = problems[reason], count > 0 do
        {count, if(count == 1, do: one, else: several)}
      end

    other =
      for {reason, count} <- Enum.sort(problems),
          not List.keymember?(@reasons, reason, 0),
          count > 0,
          do: {count, "cannot be sent: #{String.replace(reason, "_", " ")}."}

    assigns =
      assign(assigns,
        lines: known ++ other,
        total: problems |> Map.values() |> Enum.sum(),
        redacted: (assigns.outline && assigns.outline.redacted) || []
      )

    ~H"""
    <.callout :if={@lines != []} kind={:warning} id="simulation-window-unsendable">
      <:title>
        {if @total == 1,
          do: "1 recorded request cannot be sent as it is",
          else: "#{SimulationParts.number(@total)} recorded requests cannot be sent as they are"}
      </:title>
      <ul class="space-y-1">
        <li :for={{count, words} <- @lines}>
          <strong class="tabular-nums">{SimulationParts.number(count)}</strong> {words}
        </li>
      </ul>
      <table
        :if={@redacted != []}
        id="simulation-redacted-fields"
        class="alternera-table alternera-table-compact mt-3 w-full max-w-md"
      >
        <thead>
          <tr>
            <th scope="col">Redacted field</th>
            <th scope="col" class="!text-right">Requests</th>
          </tr>
        </thead>
        <tbody>
          <tr :for={field <- @redacted}>
            <td class="break-all font-mono text-xs">{field.field}</td>
            <td class="text-right tabular-nums">{SimulationParts.number(field.count)}</td>
          </tr>
        </tbody>
      </table>
    </.callout>
    """
  end
end
