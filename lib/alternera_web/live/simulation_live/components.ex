defmodule AlterneraWeb.SimulationLive.Components do
  @moduledoc """
  The parts of a simulation's page (`AlterneraWeb.SimulationLive`): its
  settings, what they would lead to, what is sent, what answers, the steps
  that reach outside, its runs, and the two dialogs that pick a saved request
  and mocks. What belongs to a recorded window is `SimulationLive.Window`'s,
  which draws with the small parts at the end of this module.
  """

  use AlterneraWeb, :html

  import AlterneraWeb.SimulationLive.RecordedDialogs, only: [recorded_requests: 1]

  alias Alternera.Intakes.Submissions
  alias Alternera.Matching.Conditions
  alias Alternera.Testing.Simulator.Limits
  alias AlterneraWeb.Components.ConditionEditor
  alias AlterneraWeb.Components.HostPatternField
  alias AlterneraWeb.Components.ReplayPrepared
  alias AlterneraWeb.ProxyMonitor.Shared.FormatHelpers
  alias AlterneraWeb.SimulationLive.Form
  alias AlterneraWeb.SystemsLive.Components, as: SystemsComponents
  alias AlterneraWeb.Tests.SimulationParts

  # The most a dialog lists at once; Search finds the others.
  @listed 100

  # -- the settings ----------------------------------------------------------

  attr :form, :map, required: true
  attr :errors, :map, required: true
  attr :environments, :list, required: true, doc: "`{id, name}`, Saved first with the id \"\""
  attr :plays?, :boolean, default: false, doc: "whether a run would play a recorded window"
  attr :load_nodes, :list, default: [], doc: "the names of the cluster's load nodes"

  def settings(assigns) do
    ~H"""
    <div id="simulation-settings" class="alternera-card space-y-4 p-4 sm:p-6">
      <div class="max-w-xl">
        <.caption for="simulation-name">Name</.caption>
        <input
          type="text"
          id="simulation-name"
          name="simulation[name]"
          value={@form.name}
          maxlength="200"
          autocomplete="off"
          phx-debounce="300"
          aria-required="true"
          aria-invalid={to_string(is_map_key(@errors, :name))}
          aria-describedby={@errors[:name] && "simulation-name-error"}
          class={["alternera-input w-full", @errors[:name] && "alternera-input-error"]}
        />
        <.field_error id="simulation-name-error" text={@errors[:name]} />
      </div>
      <div class="grid gap-x-6 gap-y-4 sm:grid-cols-3">
        <div>
          <.caption for="simulation-minutes">Runs for</.caption>
          <div class="flex items-center gap-2 text-sm">
            <.number_input
              id="simulation-minutes"
              name="simulation[minutes]"
              value={@form.minutes}
              error={@errors[:minutes]}
              described_by="simulation-minutes-help"
            /> minutes
          </div>
          <.field_error id="simulation-minutes-error" text={@errors[:minutes]} />
          <.hint id="simulation-minutes-help">
            {if @plays?,
              do: "Not used: a run lasts as long as its recorded window is played",
              else: "24 hours at most"}
          </.hint>
        </div>
        <div>
          <.caption for="simulation-environment">Environment</.caption>
          <select
            id="simulation-environment"
            name="simulation[environment_id]"
            aria-describedby="simulation-environment-help"
            class="alternera-input-sm w-full max-w-xs"
          >
            <option
              :for={{id, name} <- @environments}
              value={id}
              selected={id == @form.environment_id}
            >
              {name}
            </option>
          </select>
          <.hint id="simulation-environment-help">Live is never offered</.hint>
        </div>
        <div>
          <.caption for="simulation-stop">Stops by itself when</.caption>
          <div class="flex items-center gap-2 text-sm">
            <.number_input
              id="simulation-stop"
              name="simulation[stop]"
              value={@form.stop}
              error={@errors[:stop]}
              described_by="simulation-stop-help"
            /> % fail
          </div>
          <.field_error id="simulation-stop-error" text={@errors[:stop]} />
          <.hint id="simulation-stop-help">
            {stop_help(@form, @plays?)}
          </.hint>
        </div>
      </div>
      <.sent_from nodes={@load_nodes} />
    </div>
    """
  end

  # The rule needs twenty requests, which a small run never sends.
  defp stop_help(form, plays?) do
    seconds = Form.seconds(form)

    if not plays? and form.sends != [] and seconds != nil and
         Form.total_to_send(form, seconds) < 20,
       do: "Not used: it needs 20 requests, and this run sends fewer",
       else: "Counted over the last ten seconds, or the last 20 requests in a slower run"
  end

  attr :nodes, :list, required: true

  # Where a run's requests leave from: a fact of the cluster, not a field.
  defp sent_from(assigns) do
    ~H"""
    <div id="simulation-sent-from">
      <div class="mb-1 text-sm font-semibold text-gray-900 dark:text-white">Sent from</div>
      <%= if @nodes == [] do %>
        <p class="text-sm text-gray-700 dark:text-gray-200">Sent from this proxy node.</p>
        <.hint id="simulation-sent-from-help">
          Start load nodes to send from other machines.
        </.hint>
      <% else %>
        <div class="flex flex-wrap items-center gap-2 text-sm text-gray-700 dark:text-gray-200">
          <span id="simulation-sent-from-count">
            Sent from {SimulationParts.counted(length(@nodes), "load node")}
          </span>
          <.alternera_badge
            :for={{node, index} <- Enum.with_index(@nodes)}
            id={"simulation-sent-from-node-#{index}"}
            color="gray"
          >
            {node}
          </.alternera_badge>
        </div>
        <.hint id="simulation-sent-from-help">
          Each sends one share of the requests. This proxy node sends none.
        </.hint>
      <% end %>
    </div>
    """
  end

  # -- what it would lead to -------------------------------------------------

  attr :form, :map, required: true
  attr :requests, :map, required: true
  attr :hosts, :list, required: true

  attr :may_record?, :boolean,
    default: false,
    doc: "whether mocks may be made of recorded answers here"

  @doc "What would fail with the form as it is, said before it is run."
  def warnings(assigns) do
    assigns =
      assign(assigns,
        uncovered: Form.uncovered(assigns.form, assigns.requests),
        not_allowed:
          for(
            rule <- assigns.form.rules,
            rule.answer == "real",
            Form.reach(rule, assigns.hosts) == :not_allowed,
            do: rule
          ),
        per_second: Form.total_per_second(assigns.form),
        max: Limits.max_per_second()
      )

    ~H"""
    <div id="simulation-warnings" class="space-y-3 empty:hidden" role="status">
      <.callout :if={@per_second > @max} kind={:warning} id="simulation-too-fast">
        <:title>More than one run may send</:title>
        This would send {SimulationParts.rate(@per_second)}. One run may send {SimulationParts.number(
          @max
        )} a second, so it does not start.
      </.callout>
      <.callout
        :for={{place, index} <- Enum.with_index(@uncovered)}
        kind={:warning}
        id={"simulation-uncovered-#{index}"}
      >
        <:title>
          No rule covers {[place.method, place.host] |> Enum.filter(& &1) |> Enum.join(" ")}
        </:title>
        {falls_under(place.count, @form)}
        <.answer_it
          index={index}
          place={place}
          sent={Enum.map(Form.sent_to(@form, @requests, place), &@requests[&1])}
          may_record?={@may_record?}
        />
      </.callout>
      <.callout :for={rule <- @not_allowed} kind={:warning} id={"simulation-not-allowed-#{rule.key}"}>
        <:title>{rule.host} is not an allowed host</:title>
        Until a tenant admin allows it, every call to it fails.
      </.callout>
    </div>
    """
  end

  attr :index, :integer, required: true
  attr :place, :map, required: true
  attr :sent, :list, required: true, doc: "the saved requests that go there"
  attr :may_record?, :boolean, required: true

  defp answer_it(assigns) do
    assigns = assign(assigns, :recorded, Enum.count(assigns.sent, & &1.recorded?))

    ~H"""
    <span
      :if={@may_record? and @recorded == 0 and Enum.any?(@sent, & &1.from_recording?)}
      id={"simulation-uncovered-#{@index}-gone"}
    >
      {if length(@sent) == 1, do: "Its recorded answer is", else: "Their recorded answers are"} no longer stored.
    </span>
    <div class="mt-3 flex flex-wrap gap-2">
      <.alternera_button
        :if={@may_record? and @recorded > 0}
        id={"simulation-uncovered-#{@index}-answer"}
        type="button"
        variant="secondary"
        size="sm"
        phx-click="open_answers"
        phx-value-host={@place.host}
        phx-value-method={@place.method}
      >
        {if @recorded == 1,
          do: "Answer with the recorded answer…",
          else: "Answer with the recorded answers…"}
      </.alternera_button>
      <.alternera_button
        id={"simulation-uncovered-#{@index}-rule"}
        type="button"
        variant="secondary"
        size="sm"
        phx-click="add_rule_for"
        phx-value-host={@place.host}
        phx-value-method={@place.method}
      >
        Add an empty rule
      </.alternera_button>
    </div>
    """
  end

  defp falls_under(count, form) do
    mocks? = form.rest == "mock" and form.rest_mock_ids != []

    case {count, mocks?} do
      {1, true} ->
        "1 of the requests goes there. It falls under Everything else, so the mocks there answer it, or it fails."

      {1, false} ->
        "1 of the requests goes there. It falls under Everything else, so it fails."

      {n, true} ->
        "#{n} of the requests go there. They fall under Everything else, so the mocks there answer them, or they fail."

      {n, false} ->
        "#{n} of the requests go there. They fall under Everything else, so they all fail."
    end
  end

  # -- what is sent ----------------------------------------------------------

  attr :form, :map, required: true
  attr :errors, :map, required: true
  attr :requests, :map, required: true, doc: "each saved request's name, method and host, by id"

  attr :prepare, :map,
    required: true,
    doc: "`offered?`, `may?`, the private `pipelines`, and `read?`: whether they were"

  attr :seconds, :integer,
    default: nil,
    doc: "how long a run sends when it plays a recorded window; nil: the form's own length"

  slot :recorded, doc: "the rows of a recorded window, drawn above the saved requests"

  def sent(assigns) do
    seconds = assigns.seconds || Form.seconds(assigns.form)
    per_second = Form.total_per_second(assigns.form)

    assigns =
      assign(assigns,
        seconds: seconds,
        per_second: per_second,
        total: seconds && Form.total_to_send(assigns.form, seconds),
        prepare?: prepare?(assigns.prepare, assigns.form.sends)
      )

    ~H"""
    <div id="simulation-sent">
      <.alternera_section
        title="What is sent"
        description={
          if @recorded == [],
            do:
              "Each saved request goes out at its own steady rate, times its Volume: change every Volume to try another load and keep the rates. Requests are sent at their planned times and never wait for earlier answers.",
            else:
              "The first row that matches a recorded request decides. A row's pipeline changes each of its requests just before it is sent, such as a new order number or today's date. Only requests that clients made are sent; the calls they led to happen again when the request runs."
        }
      >
        {render_slot(@recorded)}
        <div :if={@recorded != []} class="mb-3 mt-6 space-y-1">
          <h3
            id="simulation-saved-heading"
            class="text-sm font-semibold text-gray-900 dark:text-white"
          >
            Saved requests at a steady rate
          </h3>
          <p class="text-xs text-gray-600 dark:text-gray-300">
            Each saved request goes out at its own steady rate, times its Volume, beside what the
            recorded window sends.
          </p>
        </div>
        <p
          :if={@prepare? and !@prepare.may?}
          id="simulation-not-permitted"
          class="mb-3 text-sm text-gray-600 dark:text-gray-300"
        >
          {ReplayPrepared.not_permitted()}
        </p>
        <p :if={@form.sends == []} id="simulation-sent-empty" class="text-sm">
          {if @recorded == [],
            do: "Nothing is sent yet. Add a saved request, or one from recorded traffic.",
            else: "No saved request is sent."}
        </p>
        <div :if={@form.sends != []} class="overflow-x-auto">
          <table id="simulation-sent-table" class="alternera-table w-full min-w-[56rem]">
            <thead>
              <tr>
                <th scope="col">Saved request</th>
                <th :if={@prepare?} scope="col" class="w-56">Prepared by</th>
                <th scope="col" class="w-60">Rate</th>
                <th scope="col" class="w-36">Volume</th>
                <th scope="col" class="w-36 !text-right">To send</th>
              </tr>
            </thead>
            <tbody>
              <.sent_row
                :for={row <- @form.sends}
                row={row}
                saved={@requests[row.saved_request_id]}
                errors={@errors}
                prepare={@prepare}
                prepare?={@prepare?}
                seconds={@seconds}
              />
            </tbody>
          </table>
        </div>
        <div class="mt-4 flex flex-wrap items-center justify-between gap-3">
          <p id="simulation-total" class="text-sm text-gray-700 dark:text-gray-200">
            <%= cond do %>
              <% @form.sends == [] -> %>
              <% @per_second == 0 -> %>
                Nothing is sent.
              <% @seconds == nil -> %>
                About {SimulationParts.rate(@per_second)}.
              <% true -> %>
                <strong>{SimulationParts.counted(@total, "request")}</strong>
                in {SimulationParts.duration(@seconds)}, about {SimulationParts.rate(@per_second)}.
            <% end %>
          </p>
          <.alternera_button
            id="simulation-add-request"
            variant="secondary"
            size="sm"
            phx-click="open_requests"
          >
            Add saved request
          </.alternera_button>
        </div>
      </.alternera_section>
    </div>
    """
  end

  attr :row, :map, required: true
  attr :saved, :map, default: nil
  attr :errors, :map, required: true
  attr :prepare, :map, required: true
  attr :prepare?, :boolean, required: true
  attr :seconds, :integer, default: nil

  defp sent_row(assigns) do
    assigns =
      assign(assigns,
        id: "simulation-send-#{assigns.row.key}",
        name: if(assigns.saved, do: assigns.saved.name, else: "Deleted request"),
        effective: Form.effective(assigns.row),
        rate_error: assigns.errors[{assigns.row.key, :rate}],
        volume_error: assigns.errors[{assigns.row.key, :volume}]
      )

    ~H"""
    <tr id={@id} class="align-top">
      <td>
        <div class="break-words font-semibold text-gray-900 dark:text-white">{@name}</div>
        <div :if={@saved} id={"#{@id}-call"} class="break-all font-mono text-xs">
          {@saved.method} {@saved.host || "(its host could not be read)"}
        </div>
        <p
          :if={@saved && !Map.get(@saved, :sendable?, true)}
          id={"#{@id}-unsendable"}
          class="text-xs text-gray-600 dark:text-gray-300"
        >
          This node does not serve the door it was recorded at, so the simulation does not start here.
        </p>
        <p :if={!@saved} id={"#{@id}-gone"} class="text-xs text-gray-600 dark:text-gray-300">
          The saved request is gone. Remove it, or the simulation does not start.
        </p>
        <button
          type="button"
          id={"#{@id}-remove"}
          phx-click="remove_request"
          phx-value-key={@row.key}
          aria-label={"Remove #{@name}"}
          class="alternera-link-btn mt-1"
        >
          Remove
        </button>
      </td>
      <td :if={@prepare?}>
        <.prepared_by
          id={"#{@id}-pipeline"}
          name={"send[#{@row.key}][pipeline_id]"}
          value={@row.pipeline_id}
          prepare={@prepare}
          label={"Prepared by, #{@name}"}
        />
        <.hint :if={@row.pipeline_id == ""}>Sent as saved</.hint>
      </td>
      <td>
        <div class="flex items-center gap-2">
          <.number_input
            id={"#{@id}-rate"}
            name={"send[#{@row.key}][rate]"}
            value={@row.rate}
            error={@rate_error}
            aria-label={"Rate of #{@name}"}
          />
          <select
            id={"#{@id}-per"}
            name={"send[#{@row.key}][per]"}
            aria-label={"Rate unit of #{@name}"}
            class="alternera-input-sm"
          >
            <option :for={unit <- ~w(second minute hour)} value={unit} selected={unit == @row.per}>
              {per(unit)}
            </option>
          </select>
        </div>
        <.field_error id={"#{@id}-rate-error"} text={@rate_error} />
      </td>
      <td>
        <div class="flex items-center gap-2">
          <span aria-hidden="true">×</span>
          <.number_input
            id={"#{@id}-volume"}
            name={"send[#{@row.key}][volume]"}
            value={@row.volume}
            error={@volume_error}
            aria-label={"Volume of #{@name}"}
          />
        </div>
        <.field_error id={"#{@id}-volume-error"} text={@volume_error} />
      </td>
      <td id={"#{@id}-total"} class="text-right tabular-nums">
        <div class="font-semibold text-gray-900 dark:text-white">
          {to_send(@row, @effective, @seconds)}
        </div>
        <.hint :if={@effective}>
          {if @effective == 0,
            do: "Not sent",
            else: "#{SimulationParts.plain(@effective)} #{per(@row.per)}"}
        </.hint>
      </td>
    </tr>
    """
  end

  defp to_send(_row, effective, seconds) when effective == nil or seconds == nil, do: "–"

  defp to_send(row, _effective, seconds),
    do: SimulationParts.number(Form.to_send(row, seconds))

  defp per("second"), do: "a second"
  defp per("minute"), do: "a minute"
  defp per("hour"), do: "an hour"

  # -- what answers ----------------------------------------------------------

  attr :form, :map, required: true
  attr :errors, :map, required: true
  attr :mocks, :map, required: true, doc: "the tenant's mocks by id"
  attr :hosts, :list, required: true, doc: "the allowed hosts (`Simulator.Hosts`)"
  attr :prepare, :map, required: true
  attr :clients, :list, required: true
  attr :open, :string, default: nil, doc: "the key of the rule being edited"
  attr :window?, :boolean, default: false, doc: "whether the simulation has a recorded window"
  attr :tenant_query, :map, required: true

  def answers(assigns) do
    assigns =
      assign(assigns,
        prepare?: prepare?(assigns.prepare, assigns.form.rules),
        last: length(assigns.form.rules)
      )

    ~H"""
    <div id="simulation-answers">
      <.alternera_section
        title="What answers"
        description="The first rule that matches a call decides, for the requests above and for every call they lead to. A call nothing answers fails and is counted; it never reaches a real system."
      >
        <div class="overflow-x-auto">
          <table id="simulation-rules" class="alternera-table w-full min-w-[56rem]">
            <thead>
              <tr>
                <th scope="col" class="w-2/5">Calls to</th>
                <th scope="col" class="w-44">Answered by</th>
                <th scope="col">With</th>
              </tr>
            </thead>
            <tbody>
              <%= for {rule, number} <- Enum.with_index(@form.rules, 1) do %>
                <.rule_row
                  rule={rule}
                  tenant_query={@tenant_query}
                  number={number}
                  last?={number == @last}
                  open?={@open == rule.key}
                  errors={@errors}
                  mocks={@mocks}
                  hosts={@hosts}
                  prepare={@prepare}
                  prepare?={@prepare?}
                  clients={@clients}
                  window?={@window?}
                />
                <.rule_editor :if={@open == rule.key} rule={rule} number={number} clients={@clients} />
              <% end %>
              <tr id="simulation-rest" class="align-top">
                <td class="font-semibold text-gray-900 dark:text-white">Everything else</td>
                <td>
                  <select
                    id="simulation-rest-answer"
                    name="rest[answer]"
                    aria-label="Answered by, everything else"
                    class="alternera-input-sm w-full"
                  >
                    <option
                      :if={@window? or @form.rest == "recorded"}
                      value="recorded"
                      selected={@form.rest == "recorded"}
                    >
                      Recorded answers
                    </option>
                    <option value="mock" selected={@form.rest == "mock"}>Mock</option>
                    <option value="none" selected={@form.rest == "none"}>Nothing</option>
                  </select>
                </td>
                <td>
                  <.recorded_time
                    :if={@form.rest == "recorded"}
                    id="simulation-rest-factor"
                    name="rest[factor]"
                    value={@form.rest_factor}
                    error={@errors[{"rest", :factor}]}
                    label="everything else"
                    window?={@window?}
                  >
                    A call with no recorded answer fails and is counted.
                  </.recorded_time>
                  <.chosen_mocks
                    :if={@form.rest == "mock"}
                    key="rest"
                    label="everything else"
                    ids={@form.rest_mock_ids}
                    mocks={@mocks}
                    tenant_query={@tenant_query}
                    error={@errors[{"rest", :mocks}]}
                  />
                  <span :if={@form.rest == "none"}>The call fails and is counted.</span>
                </td>
              </tr>
            </tbody>
          </table>
        </div>
        <.alternera_button
          id="simulation-add-rule"
          variant="secondary"
          size="sm"
          class="mt-4"
          phx-click="add_rule"
        >
          Add rule
        </.alternera_button>
      </.alternera_section>
    </div>
    """
  end

  attr :rule, :map, required: true
  attr :tenant_query, :map, required: true
  attr :number, :integer, required: true
  attr :last?, :boolean, required: true
  attr :open?, :boolean, required: true
  attr :errors, :map, required: true
  attr :mocks, :map, required: true
  attr :hosts, :list, required: true
  attr :prepare, :map, required: true
  attr :prepare?, :boolean, required: true
  attr :clients, :list, required: true
  attr :window?, :boolean, required: true

  defp rule_row(assigns) do
    assigns =
      assign(assigns,
        id: "simulation-rule-#{assigns.rule.key}",
        label: "rule #{assigns.number}, #{host(assigns.rule)}"
      )

    ~H"""
    <tr id={@id} class="align-top">
      <td>
        <.match_cell
          id={@id}
          row={@rule}
          label={@label}
          first?={@number == 1}
          last?={@last?}
          open?={@open?}
          errors={@errors}
          clients={@clients}
        />
      </td>
      <td>
        <select
          id={"#{@id}-answer"}
          name={"rule[#{@rule.key}][answer]"}
          aria-label={"Answered by, #{@label}"}
          class="alternera-input-sm w-full"
        >
          <option value="mock" selected={@rule.answer == "mock"}>Mock</option>
          <option value="real" selected={@rule.answer == "real"}>Real system</option>
          <option
            :if={@window? or @rule.answer == "recorded"}
            value="recorded"
            selected={@rule.answer == "recorded"}
          >
            Recorded answers
          </option>
        </select>
      </td>
      <td>
        <.recorded_time
          :if={@rule.answer == "recorded"}
          id={"#{@id}-factor"}
          name={"rule[#{@rule.key}][factor]"}
          value={@rule.factor}
          error={@errors[{@rule.key, :factor}]}
          label={@label}
          window?={@window?}
        />
        <.chosen_mocks
          :if={@rule.answer == "mock"}
          key={@rule.key}
          label={@label}
          ids={@rule.mock_ids}
          mocks={@mocks}
          tenant_query={@tenant_query}
          error={@errors[{@rule.key, :mocks}]}
        />
        <div :if={@rule.answer == "real"} class="space-y-3">
          <.reach id={"#{@id}-reach"} reach={Form.reach(@rule, @hosts)} />
          <div :if={@prepare?} class="flex flex-wrap items-center gap-2 text-sm">
            <label for={"#{@id}-pipeline"}>Prepared by</label>
            <.prepared_by
              id={"#{@id}-pipeline"}
              name={"rule[#{@rule.key}][pipeline_id]"}
              value={@rule.pipeline_id}
              prepare={@prepare}
              label={"Prepared by, #{@label}"}
              class="w-56"
            />
          </div>
          <div>
            <input type="hidden" name={"rule[#{@rule.key}][allow_writes]"} value="false" />
            <label class="flex items-start gap-2 text-sm">
              <input
                type="checkbox"
                id={"#{@id}-writes"}
                name={"rule[#{@rule.key}][allow_writes]"}
                value="true"
                checked={@rule.allow_writes}
                aria-describedby={"#{@id}-writes-help"}
                class="alternera-check mt-0.5"
              /> Let requests that change something through
            </label>
            <.hint id={"#{@id}-writes-help"} class="ml-6">
              Any method but GET, HEAD, OPTIONS and TRACE. Otherwise they fail and are counted.
            </.hint>
          </div>
        </div>
      </td>
    </tr>
    """
  end

  attr :id, :string, required: true
  attr :name, :string, required: true
  attr :value, :string, required: true
  attr :error, :string, default: nil
  attr :label, :string, required: true
  attr :window?, :boolean, required: true
  slot :inner_block

  # How long a recorded answer takes: the recorded time, times a factor.
  defp recorded_time(assigns) do
    assigns =
      assign(
        assigns,
        :means,
        case Form.number(assigns.value) do
          {:ok, 1} -> "As recorded"
          {:ok, factor} when factor == 0 -> "Answers at once"
          _other -> nil
        end
      )

    ~H"""
    <div class="space-y-1">
      <div class="flex flex-wrap items-center gap-2 text-sm">
        <span aria-hidden="true">×</span>
        <.number_input
          id={@id}
          name={@name}
          value={@value}
          error={@error}
          aria-label={"Response time as a multiple of the recorded time, #{@label}"}
        />
        <span>the recorded time</span>
        <span :if={@means} id={"#{@id}-means"} class="text-xs text-gray-600 dark:text-gray-300">
          {@means}
        </span>
      </div>
      <.field_error id={"#{@id}-error"} text={@error} />
      <.hint :if={@inner_block != []}>{render_slot(@inner_block)}</.hint>
      <.callout :if={!@window?} kind={:warning} size={:sm} id={"#{@id}-no-window"}>
        The simulation has no recorded window, so nothing answers these calls: each fails and is
        counted.
      </.callout>
    </div>
    """
  end

  attr :id, :string, required: true
  attr :row, :map, required: true, doc: "an answer rule or a row of recorded requests"
  attr :label, :string, required: true
  attr :first?, :boolean, required: true
  attr :last?, :boolean, required: true
  attr :open?, :boolean, required: true
  attr :errors, :map, required: true
  attr :clients, :list, required: true

  @doc "What a rule or a row of recorded requests matches, with its arrows, Edit and Remove."
  def match_cell(assigns) do
    assigns = assign(assigns, rule: assigns.row, host: host(assigns.row))

    ~H"""
    <div class="flex items-start gap-2">
      <div class="flex flex-none flex-col">
        <button
          type="button"
          id={"#{@id}-up"}
          phx-click="move_rule"
          phx-value-key={@rule.key}
          phx-value-way="up"
          disabled={@first?}
          aria-label={"Move #{@label}, up"}
          class="alternera-icon-btn p-0.5"
        >
          <.icon name="hero-chevron-up" class="h-4 w-4" />
        </button>
        <button
          type="button"
          id={"#{@id}-down"}
          phx-click="move_rule"
          phx-value-key={@rule.key}
          phx-value-way="down"
          disabled={@last?}
          aria-label={"Move #{@label}, down"}
          class="alternera-icon-btn p-0.5"
        >
          <.icon name="hero-chevron-down" class="h-4 w-4" />
        </button>
      </div>
      <div class="min-w-0">
        <div
          id={"#{@id}-host"}
          class="break-all font-mono text-xs font-semibold leading-5 text-gray-900 dark:text-white"
        >
          {@host}
        </div>
        <div id={"#{@id}-conditions"} class="break-words text-xs text-gray-600 dark:text-gray-300">
          {conditions_text(Form.conditions(@rule), @clients)}
        </div>
        <.field_error id={"#{@id}-host-error"} text={@errors[{@rule.key, :host}]} />
        <.field_error
          id={"#{@id}-conditions-error"}
          text={@errors[{@rule.key, :conditions}]}
        />
        <div class="mt-1 flex gap-3">
          <button
            type="button"
            id={"#{@id}-edit"}
            phx-click="edit_rule"
            phx-value-key={@rule.key}
            aria-expanded={to_string(@open?)}
            aria-label={"#{if @open?, do: "Done with", else: "Edit"} #{@label}"}
            class="alternera-link-btn"
          >
            {if @open?, do: "Done", else: "Edit"}
          </button>
          <button
            type="button"
            id={"#{@id}-remove"}
            phx-click="remove_rule"
            phx-value-key={@rule.key}
            aria-label={"Remove #{@label}"}
            class="alternera-link-btn"
          >
            Remove
          </button>
        </div>
      </div>
    </div>
    """
  end

  attr :rule, :map, required: true, doc: "an answer rule or a row of recorded requests"
  attr :number, :integer, required: true
  attr :clients, :list, required: true
  attr :group, :string, default: "rule", doc: "what its fields are posted under"
  attr :colspan, :integer, default: 3
  attr :label, :string, default: "Calls to"
  attr :what, :string, default: "rule"

  attr :any_note, :string, default: "Matches every call no rule above it matched."

  @doc """
  The editor of what a rule or a row of recorded requests matches. A row of
  its own: a condition's fields need the table's whole width.
  """
  def rule_editor(assigns) do
    assigns = assign(assigns, :id, "simulation-#{assigns.group}-#{assigns.rule.key}-editor")

    ~H"""
    <tr id={@id}>
      <td colspan={@colspan}>
        <div class="max-w-3xl space-y-3 py-2">
          <HostPatternField.field
            id_prefix={"#{@id}-host"}
            input_id={"#{@id}-host-input"}
            name={"#{@group}[#{@rule.key}][host]"}
            value={@rule.host}
            any_host={@rule.any_host}
            any_value=""
            target={nil}
            label={@label}
            group_label={"Which hosts #{@what} #{@number} matches"}
            required={false}
            any_note={@any_note}
            debounce="300"
          />
          <ConditionEditor.rows
            id_prefix={"#{@id}-condition-"}
            conditions={@rule.conditions}
            target={nil}
            client_options={@clients}
            text_event="keyup"
            numbered_labels
          />
          <ConditionEditor.picker
            id={"#{@id}-add-condition"}
            types={Form.condition_types()}
            target={nil}
            hook="ResetPicker"
            aria_label={"Add a condition to #{@what} #{@number}"}
          />
          <.hint>
            Conditions on the body are not offered: the {@what} is chosen before the body is read.
          </.hint>
        </div>
      </td>
    </tr>
    """
  end

  @doc "The host a rule or a row of recorded requests matches, as it is shown."
  @spec host(map()) :: String.t()
  def host(%{any_host: true}), do: HostPatternField.display(nil)

  # Being typed: "any host" would say what was not chosen.
  def host(%{host: host}),
    do: if(String.trim(host || "") == "", do: "no host yet", else: HostPatternField.display(host))

  attr :id, :string, required: true
  attr :reach, :any, required: true

  defp reach(assigns) do
    {colour, words, note} =
      case assigns.reach do
        {:allowed, nil} ->
          {"sky", "Allowed host", "No highest rate"}

        {:allowed, max} ->
          {"sky", "Allowed host",
           "At most #{SimulationParts.number(max)} a second, for all runs together"}

        :some ->
          {"gray", "Only allowed hosts", "A call to any other host fails"}

        :not_allowed ->
          {"orange", "Not allowed",
           "A tenant admin can allow the host under Simulator in the tenant settings"}

        nil ->
          {nil, nil, nil}
      end

    assigns = assign(assigns, colour: colour, words: words, note: note)

    ~H"""
    <div :if={@words} id={@id} class="flex flex-wrap items-center gap-2">
      <.alternera_badge color={@colour}>{@words}</.alternera_badge>
      <span class="text-xs text-gray-600 dark:text-gray-300">{@note}</span>
    </div>
    """
  end

  attr :key, :string, required: true
  attr :label, :string, required: true
  attr :ids, :list, required: true
  attr :mocks, :map, required: true
  attr :tenant_query, :map, required: true
  attr :error, :string, default: nil

  defp chosen_mocks(assigns) do
    ~H"""
    <div id={"simulation-mocks-#{@key}"} class="space-y-2">
      <div :for={id <- @ids} class="flex flex-wrap items-center gap-2" data-mock-id={id}>
        <%= case @mocks[id] do %>
          <% nil -> %>
            <span class="font-semibold text-gray-900 dark:text-white">Deleted mock</span>
            <.alternera_badge color="orange">Gone</.alternera_badge>
            <span class="text-xs text-gray-600 dark:text-gray-300">Choose again</span>
          <% mock -> %>
            <span class="break-words font-semibold text-gray-900 dark:text-white">{mock.name}</span>
            <.on_off enabled={mock.enabled} />
            <.silent mock={mock} tenant_query={@tenant_query} />
        <% end %>
      </div>
      <.alternera_button
        id={"simulation-choose-mocks-#{@key}"}
        variant="secondary"
        size="sm"
        phx-click="open_mocks"
        phx-value-key={@key}
        aria-label={"Choose mocks, #{@label}"}
      >
        Choose mocks
      </.alternera_button>
      <.field_error id={"simulation-mocks-#{@key}-error"} text={@error} />
    </div>
    """
  end

  attr :mock, :map, required: true
  attr :tenant_query, :map, required: true

  # A run with such a mock does not start (`Simulator.Plan`).
  defp silent(assigns) do
    ~H"""
    <span :if={Map.get(@mock, :silent?, false)} class="inline-flex flex-wrap items-center gap-2">
      <.alternera_badge color="orange">No conditions</.alternera_badge>
      <.link
        href={SystemsComponents.href(@tenant_query, "/tests/#{@mock.id}/edit")}
        target="_blank"
        class="text-xs text-blue-600 hover:underline dark:text-blue-400"
      >
        It answers nothing until it has one
      </.link>
    </span>
    """
  end

  attr :enabled, :boolean, required: true

  defp on_off(assigns) do
    ~H"""
    <.alternera_badge color={if @enabled, do: "sky", else: "gray"}>
      {if @enabled, do: "On", else: "Off"}
    </.alternera_badge>
    <span class="text-xs text-gray-600 dark:text-gray-300">
      {if @enabled, do: "Answers ordinary traffic too", else: "Answers only simulations"}
    </span>
    """
  end

  @doc """
  A rule's conditions in one line, in the condition editor's words.
  `clients` are its `{name, id}` options, to name a client by.
  """
  @spec conditions_text([map()], [{String.t(), String.t()}]) :: String.t()
  def conditions_text(conditions, clients \\ [])
  def conditions_text([], _clients), do: "Every method and path"

  def conditions_text(conditions, clients),
    do: Enum.map_join(conditions, " and ", &condition_text(&1, clients))

  defp condition_text(%{"type" => type} = condition, clients) do
    operator = condition["operator"] || condition["comparison"]

    [
      if(Conditions.negated?(condition), do: "not"),
      ConditionEditor.type_label(type),
      condition_name(type, condition),
      operator_words(type, operator),
      if(operator != "exists", do: condition_value(type, condition, clients))
    ]
    |> Enum.reject(&(&1 in [nil, ""]))
    |> Enum.join(" ")
  end

  defp condition_name(type, condition) when type in ["header", "headers"],
    do: Conditions.field_name(condition, :header)

  defp condition_name("query", condition), do: Conditions.field_name(condition, :query)
  defp condition_name(_type, _condition), do: nil

  defp condition_value("client", %{"value" => id}, clients) do
    Enum.find_value(clients, id, fn {name, client_id} -> if client_id == id, do: name end)
  end

  defp condition_value(type, condition, _clients) when type in ["header", "headers", "query"],
    do: condition["value"]

  defp condition_value(_type, condition, _clients) do
    case condition["value"] || condition["pattern"] do
      values when is_list(values) -> Enum.join(values, " or ")
      value -> value && to_string(value)
    end
  end

  # "Contains (…)" as "contains".
  defp operator_words(_type, nil), do: nil

  defp operator_words(type, operator) do
    operator = Conditions.canonical_operator(type, operator)

    case List.keyfind(ConditionEditor.operators(type), operator, 1) do
      {label, _operator} -> label |> String.replace(~r/ \(.*\)$/, "") |> String.downcase()
      nil -> String.replace(to_string(operator), "_", " ")
    end
  end

  # -- the steps that reach outside ------------------------------------------

  attr :steps, :any, required: true, doc: "`OutsideSteps.list/2`'s, or `:unread`"
  attr :ticked, :list, required: true
  attr :tenant_query, :map, required: true

  def outside_steps(assigns) do
    ~H"""
    <div :if={@steps == :unread or @steps != [] or @ticked != []} id="simulation-steps">
      <.alternera_section
        title="Steps that reach outside in another way"
        description="No answer rule sees these. A step left unticked fails in the simulation."
      >
        <.callout :if={@steps == :unread} kind={:warning} size={:sm} id="simulation-steps-unread">
          The steps could not be read. What was ticked before is kept.
        </.callout>
        <p :if={@steps == []} id="simulation-steps-gone" class="text-sm">
          The steps that were ticked here are gone. The next save takes them out.
        </p>
        <div :if={@steps not in [:unread, []]} class="overflow-x-auto">
          <input type="hidden" name="steps[]" value="" />
          <table id="simulation-steps-table" class="alternera-table w-full min-w-[44rem]">
            <thead>
              <tr>
                <th scope="col" class="w-28">Let it run</th>
                <th scope="col">Step</th>
                <th scope="col">Kind</th>
                <th scope="col">Pipeline</th>
              </tr>
            </thead>
            <tbody>
              <tr :for={step <- @steps}>
                <td>
                  <input
                    type="checkbox"
                    id={"simulation-step-#{String.replace(step.key, "/", "-")}"}
                    name="steps[]"
                    value={step.key}
                    checked={step.key in @ticked}
                    aria-label={"Let #{step.name} in #{step.pipeline} run"}
                    class="alternera-check"
                  />
                </td>
                <td class="font-semibold text-gray-900 dark:text-white">{step.name}</td>
                <td>{step.kind}</td>
                <td>
                  <.link
                    navigate={
                      SystemsComponents.href(@tenant_query, "/pipelines/#{step.pipeline_id}/flow")
                    }
                    class="text-blue-600 hover:underline dark:text-blue-400"
                  >
                    {step.pipeline}
                  </.link>
                </td>
              </tr>
            </tbody>
          </table>
        </div>
      </.alternera_section>
    </div>
    """
  end

  # -- the runs --------------------------------------------------------------

  attr :runs, :map, required: true, doc: "`rows`, `page` from 0, `more?` and `error`"
  attr :simulation_id, :string, required: true
  attr :timezone, :string, required: true
  attr :tenant_query, :map, required: true

  def runs(assigns) do
    ~H"""
    <div id="simulation-runs">
      <.alternera_section title="Runs">
        <.callout :if={@runs.error} kind={:error} size={:sm} id="simulation-runs-error">
          {@runs.error}
        </.callout>
        <p :if={@runs.rows == [] and !@runs.error} id="simulation-runs-empty" class="text-sm">
          It has not been run yet.
        </p>
        <div :if={@runs.rows != []} class="overflow-x-auto">
          <table id="simulation-runs-table" class="alternera-table w-full min-w-[44rem]">
            <thead>
              <tr>
                <th scope="col">Started</th>
                <th scope="col">By</th>
                <th scope="col">Result</th>
                <th scope="col" class="!text-right">Sent</th>
                <th scope="col" class="!text-right">Failed</th>
                <th scope="col" class="w-24"><span class="sr-only">Open</span></th>
              </tr>
            </thead>
            <tbody>
              <tr :for={run <- @runs.rows} id={"simulation-run-#{run.id}"}>
                <td class="whitespace-nowrap">{started(run, @timezone)}</td>
                <td>{Submissions.user_name(run.started_by)}</td>
                <td>
                  <SimulationParts.run_pill status={run.status} stop_reason={run.stop_reason} />
                  <SimulationParts.outcome_pill status={run.status} totals={run.totals} />
                </td>
                <td class="text-right tabular-nums">{SimulationParts.number(run.totals["sent"])}</td>
                <td class="text-right tabular-nums">
                  {SimulationParts.number(run.totals["failed"])}
                </td>
                <td class="text-right">
                  <.link
                    id={"simulation-run-#{run.id}-open"}
                    navigate={SimulationParts.run_path(@simulation_id, run.id, @tenant_query)}
                    aria-label={"#{open_words(run)} the run started #{started(run, @timezone)}"}
                    class="alternera-btn alternera-btn-secondary alternera-btn-sm"
                  >
                    {open_words(run)}
                  </.link>
                </td>
              </tr>
            </tbody>
          </table>
        </div>
        <div :if={@runs.page > 0 or @runs.more?} class="mt-4 flex justify-end gap-2">
          <.alternera_button
            id="simulation-runs-newer"
            variant="secondary"
            size="sm"
            phx-click="runs_page"
            phx-value-way="newer"
            disabled={@runs.page == 0}
          >
            Newer
          </.alternera_button>
          <.alternera_button
            id="simulation-runs-older"
            variant="secondary"
            size="sm"
            phx-click="runs_page"
            phx-value-way="older"
            disabled={!@runs.more?}
          >
            Older
          </.alternera_button>
        </div>
      </.alternera_section>
    </div>
    """
  end

  defp started(run, timezone), do: FormatHelpers.format_timestamp(run.started_at, timezone)

  defp open_words(%{status: :running}), do: "Watch"
  defp open_words(_run), do: "Open"

  # -- the dialogs -----------------------------------------------------------

  attr :dialog, :map,
    required: true,
    doc:
      "`find`, the tenant's saved requests, `all`, the `tab`, and `recorded`: nil where none may be saved"

  attr :timezone, :string, required: true
  attr :tenant_query, :map, required: true

  def request_dialog(assigns) do
    found = found(assigns.dialog.all, assigns.dialog.find)
    assigns = assign(assigns, shown: Enum.take(found, @listed), count: length(found))

    ~H"""
    <.alternera_modal
      id="simulation-requests-dialog"
      show
      title="Add saved request"
      size="xl"
      on_cancel="close_dialog"
    >
      <:body>
        <.alternera_tabs
          :if={@dialog.recorded}
          id="simulation-requests-tabs"
          active={@dialog.tab}
          on_change="requests_tab"
          class="mb-4"
        >
          <:tab id="saved" label="Saved requests" />
          <:tab id="recorded" label="From recorded traffic" />
        </.alternera_tabs>
        <.recorded_requests
          :if={@dialog.tab == "recorded"}
          recorded={@dialog.recorded}
          timezone={@timezone}
        />
        <.saved_requests
          :if={@dialog.tab == "saved"}
          dialog={@dialog}
          shown={@shown}
          count={@count}
          tenant_query={@tenant_query}
        />
      </:body>
      <:actions>
        <.alternera_button variant="secondary" phx-click="close_dialog">Cancel</.alternera_button>
      </:actions>
    </.alternera_modal>
    """
  end

  attr :dialog, :map, required: true
  attr :shown, :list, required: true
  attr :count, :integer, required: true
  attr :tenant_query, :map, required: true

  defp saved_requests(assigns) do
    ~H"""
    <.dialog_search
      :if={@dialog.all != []}
      id="simulation-requests-find"
      label="Search saved requests by name"
      find={@dialog.find}
    />
    <p
      :if={@dialog.all == [] and @dialog.recorded != nil}
      id="simulation-requests-none"
      class="text-sm"
    >
      There are no saved requests yet. <button
        type="button"
        id="simulation-requests-pick"
        phx-click="requests_tab"
        phx-value-tab="recorded"
        class="text-blue-600 hover:underline dark:text-blue-400"
      >Pick one from recorded traffic</button>.
    </p>
    <p
      :if={@dialog.all == [] and @dialog.recorded == nil}
      id="simulation-requests-none"
      class="text-sm"
    >
      There are no saved requests. Open a recorded request <.link
        href={SystemsComponents.href(@tenant_query, "/monitor?monitor_tab=http")}
        target="_blank"
        class="text-blue-600 hover:underline dark:text-blue-400"
      >in the monitor</.link>, choose Replay, then Save request.
    </p>
    <ul
      :if={@shown != []}
      id="simulation-requests-list"
      class="divide-y divide-gray-200 dark:divide-gray-700"
    >
      <li :for={saved <- @shown} class="flex items-center justify-between gap-3 py-2 text-sm">
        <span class="min-w-0 break-words">
          <span class="font-mono text-xs">{saved.method}</span> {saved.name}
          <.hint :if={!Map.get(saved, :sendable?, true)}>
            Cannot be sent from this node, which does not serve the door it was recorded at
          </.hint>
        </span>
        <.alternera_button
          id={"simulation-requests-add-#{saved.id}"}
          variant="secondary"
          size="sm"
          phx-click="add_request"
          phx-value-id={saved.id}
          aria-label={"Add #{saved.name}"}
        >
          Add
        </.alternera_button>
      </li>
    </ul>
    <.listed total={length(@dialog.all)} count={@count} />
    """
  end

  attr :dialog, :map,
    required: true,
    doc: "`find`, the tenant's mocks, `all`, and the `chosen` ids"

  attr :tenant_query, :map, required: true

  def mock_dialog(assigns) do
    found = found(assigns.dialog.all, assigns.dialog.find)
    assigns = assign(assigns, shown: Enum.take(found, @listed), count: length(found))

    ~H"""
    <.alternera_modal
      id="simulation-mocks-dialog"
      show
      title="Choose mocks"
      size="xl"
      on_cancel="close_dialog"
    >
      <:body>
        <.dialog_search
          :if={@dialog.all != []}
          id="simulation-mocks-find"
          label="Search mocks by name"
          find={@dialog.find}
        />
        <p :if={@dialog.all == []} id="simulation-mocks-none" class="text-sm">
          There are no mocks. Make one on the Tests page first.
        </p>
        <ul
          :if={@shown != []}
          id="simulation-mocks-list"
          class="divide-y divide-gray-200 dark:divide-gray-700"
        >
          <li :for={mock <- @shown} class="flex flex-wrap items-center gap-2 py-2 text-sm">
            <label class="flex min-w-0 items-center gap-2">
              <input
                type="checkbox"
                id={"simulation-mock-#{mock.id}"}
                checked={mock.id in @dialog.chosen}
                phx-click="toggle_mock"
                phx-value-id={mock.id}
                class="alternera-check"
              />
              <span class="min-w-0 break-words font-medium">{mock.name}</span>
            </label>
            <.on_off enabled={mock.enabled} />
            <.silent mock={mock} tenant_query={@tenant_query} />
          </li>
        </ul>
        <.listed total={length(@dialog.all)} count={@count} />
      </:body>
      <:actions>
        <.alternera_button variant="secondary" phx-click="close_dialog">Cancel</.alternera_button>
        <.alternera_button id="simulation-mocks-use" phx-click="use_mocks">
          Use {SimulationParts.counted(length(@dialog.chosen), "mock")}
        </.alternera_button>
      </:actions>
    </.alternera_modal>
    """
  end

  attr :id, :string, required: true
  attr :label, :string, required: true
  attr :find, :string, required: true

  defp dialog_search(assigns) do
    ~H"""
    <form id={"#{@id}-form"} phx-change="find" phx-submit="find" class="mb-3">
      <input
        type="search"
        id={@id}
        name="find"
        value={@find}
        aria-label={@label}
        placeholder="Search by name"
        autocomplete="off"
        phx-debounce="150"
        class="alternera-input w-full"
      />
    </form>
    """
  end

  attr :total, :integer, required: true
  attr :count, :integer, required: true

  defp listed(assigns) do
    assigns = assign(assigns, :listed, @listed)

    ~H"""
    <p :if={@total > 0 and @count == 0} class="text-sm">None has that name.</p>
    <.hint :if={@count > @listed}>
      The first {@listed} of {SimulationParts.number(@count)}. Search to find the others.
    </.hint>
    """
  end

  defp found(all, find) do
    case find |> String.trim() |> String.downcase() do
      "" -> all
      find -> Enum.filter(all, &String.contains?(String.downcase(&1.name), find))
    end
  end

  # -- shared ----------------------------------------------------------------

  @doc """
  Whether the pipeline that prepares is shown for `rows`. One chosen before
  Pipelines was turned off can still be taken out.
  """
  @spec prepare?(map(), [map()]) :: boolean()
  def prepare?(prepare, rows), do: prepare.offered? or Enum.any?(rows, &(&1.pipeline_id != ""))

  attr :id, :string, required: true
  attr :name, :string, required: true
  attr :value, :string, required: true
  attr :prepare, :map, required: true
  attr :label, :string, required: true
  attr :class, :string, default: "w-full"

  @doc "The select of the private pipeline that prepares a request or a call."
  def prepared_by(assigns) do
    %{prepare: prepare, value: value} = assigns

    assigns =
      assign(assigns,
        choose?: prepare.offered? and prepare.may?,
        gone?: value != "" and not Enum.any?(prepare.pipelines, &(&1.id == value)),
        gone: if(prepare.read?, do: "Deleted pipeline", else: "Pipeline that could not be read")
      )

    ~H"""
    <select
      id={@id}
      name={@name}
      aria-label={@label}
      disabled={!@choose? and @value == ""}
      class={["alternera-input-sm", @class]}
    >
      <option value="" selected={@value == ""}>No pipeline</option>
      <option :if={@gone?} value={@value} selected>{@gone}</option>
      <option
        :for={pipeline <- @prepare.pipelines}
        value={pipeline.id}
        selected={pipeline.id == @value}
        disabled={!@choose? and pipeline.id != @value}
      >
        {pipeline.name}{if !pipeline.enabled, do: " (off)"}
      </option>
    </select>
    <%!-- In a tab of its own: this page may have changes that are not saved. --%>
    <.link
      :if={@value != "" and !@gone?}
      id={"#{@id}-open"}
      href={
        SystemsComponents.href(
          Map.get(@prepare, :tenant_query, %{}),
          "/pipelines/#{@value}/flow"
        )
      }
      target="_blank"
      class="mt-1 inline-block text-xs text-blue-600 hover:underline dark:text-blue-400"
    >
      Open the pipeline
    </.link>
    """
  end

  attr :id, :string, required: true
  attr :name, :string, required: true
  attr :value, :string, required: true
  attr :error, :string, default: nil
  attr :described_by, :string, default: nil
  attr :rest, :global

  @doc "A number as it is typed (`Form.number/1`)."
  def number_input(assigns) do
    ~H"""
    <input
      type="text"
      inputmode="decimal"
      id={@id}
      name={@name}
      value={@value}
      autocomplete="off"
      phx-debounce="300"
      aria-invalid={to_string(@error != nil)}
      aria-describedby={if @error, do: "#{@id}-error", else: @described_by}
      class={["alternera-input-sm w-20 tabular-nums", @error && "alternera-input-error"]}
      {@rest}
    />
    """
  end

  attr :for, :string, required: true
  slot :inner_block, required: true

  @doc "A field's caption, above it."
  def caption(assigns) do
    ~H"""
    <label for={@for} class="mb-1 block text-sm font-semibold text-gray-900 dark:text-white">
      {render_slot(@inner_block)}
    </label>
    """
  end

  attr :id, :string, default: nil
  attr :class, :string, default: nil
  slot :inner_block, required: true

  @doc "A line of small print under a field."
  def hint(assigns) do
    ~H"""
    <p id={@id} class={["mt-1 text-xs text-gray-600 dark:text-gray-300", @class]}>
      {render_slot(@inner_block)}
    </p>
    """
  end

  attr :id, :string, required: true
  attr :text, :string, default: nil

  @doc "What is wrong with a field, under it; nothing for nil."
  def field_error(assigns) do
    ~H"""
    <p :if={@text} id={@id} class="mt-1 text-xs text-red-600 dark:text-red-400">{@text}</p>
    """
  end
end
