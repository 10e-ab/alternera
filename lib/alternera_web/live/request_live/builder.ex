defmodule AlterneraWeb.RequestLive.Builder do
  @moduledoc """
  The builder's view of a request (plan 072 phase 5, `builder-page.html`):
  the facts beside each section of the Check request tab, the Before you approve
  checklist, the estimate's lengths and choices (its place on the page is
  `RequestLive.EstimateCard`) and the prompts that ask the assistant
  for the hand-over message and the missing tests.

  Check request asks only about the sections the request says something in
  (`asked_sections/2`): the count in the menu, the cards, the checklist
  and where its lines lead all go by that list.

  A section's facts come from what Alternera already holds: the registry
  (is the system there, who owns it, does it need a yes), the answers and
  where they came from, the scenario changes, the documents. Each fact is
  `{kind, text, sub}`, kind `:ok`, `:warn` or `:note`, drawn as a tick, an
  exclamation mark or an "i" so that the colour is never the only sign.

  What the page holds beside the request is passed as one `t:context/0`.
  """

  use Phoenix.Component

  import AlterneraWeb.Components.Icon, only: [icon: 1]
  import AlterneraWeb.RequestLive.Components

  alias Alternera.Intakes.Checks
  alias Alternera.Intakes.Plan
  alias Alternera.Intakes.ScenarioChanges
  alias Alternera.Work.Tasks
  alias AlterneraWeb.Live.Components.TasksPanel
  alias AlterneraWeb.RequestLive.Show

  @typedoc """
  What the request's page holds beside the request: `systems` (the
  request's systems as `Components.request_systems/3` gives them),
  `counts` (`%{messages:, documents:}`), `sources` (the messages answers
  were taken from), `spec_marks` (`SpecMarks.read/1`: the spec the request
  names and what its landscape changes there), `scenario_view`
  (`ScenarioChanges.view/2`, nil when the page did not read it), and the
  reader: `user` and `can_build` (whether they are a tenant admin or a
  developer).
  """
  @type context :: %{
          optional(:systems) => [map()],
          optional(:counts) => %{messages: non_neg_integer(), documents: non_neg_integer()},
          optional(:sources) => map(),
          optional(:spec_marks) => map(),
          optional(:scenario_view) => map() | nil,
          optional(:requester_builds) => boolean()
        }

  @sections Checks.sections()

  # Why a section has no card on Check request, in the order the line says them.
  @left_out_order ["leaves empty", "leaves as the spec has it", "does not change"]

  # What the estimate's fields offer as their text is typed; any length
  # `parse_estimate/1` reads is taken.
  @agent_choices ["1 hour", "4 hours", "1 day", "1 week", "2 weeks", "1 month"]
  @people_choices ["1 hour", "3 hours", "1 day", "2 days", "1 week"]
  @until_choices ["3 working days", "5 working days", "2 weeks", "1 month", "3 months"]

  # A working day, week and month in minutes: an estimate counts working
  # time, so a day is 8 hours, a week 5 days and a month 20 days.
  @day 8 * 60
  @lengths [
    {~r/^(?:d|days?)$/, @day},
    {~r/^(?:w|wks?|weeks?)$/, 5 * @day},
    {~r/^(?:mo|mos|months?)$/, 20 * @day}
  ]

  @doc """
  Every section Check request can ask about, `{key, title}`, in the page's order.
  Which of them a request is asked about is `asked_sections/2`.
  """
  def sections, do: @sections

  @doc "`Intakes.Checks.asked_sections/2`."
  @spec asked_sections(map(), context()) :: [{String.t(), String.t()}]
  defdelegate asked_sections(request, context), to: Checks

  @doc "`Intakes.Checks.same_person?/2`."
  @spec same_person?(map(), context()) :: boolean()
  defdelegate same_person?(request, context), to: Checks

  @doc "`Intakes.Checks.requester_builds?/4`."
  @spec requester_builds?(map(), map() | nil, boolean(), [map()]) :: boolean()
  defdelegate requester_builds?(request, user, can_build, members), to: Checks

  defp empty_answer?(request, field), do: Checks.empty_answer?(request, field)

  @doc """
  The cards of the Check request tab: the sections asked about, and any other
  section with a question still waiting for an answer, which keeps its
  card so that the question can be settled there. The second kind counts
  among the questions waiting, not among the sections to check. None
  when no section is asked about.
  """
  @spec check_cards(map(), [{String.t(), String.t()}]) :: [{String.t(), String.t()}]
  def check_cards(_request, []), do: []

  def check_cards(request, asked),
    do: Enum.filter(@sections, &(&1 in asked or waiting?(request, elem(&1, 0))))

  @doc """
  The line under the Check request cards: the sections with no card and why, or
  nil when every section has one and when none is asked about.
  """
  @spec left_out_note(map(), [{String.t(), String.t()}], context()) :: String.t() | nil
  def left_out_note(_request, [], _context), do: nil

  def left_out_note(request, asked, context) do
    cards = check_cards(request, asked)

    @sections
    |> Enum.reject(&(&1 in cards))
    |> Enum.group_by(fn {key, _} -> left_out_why(key, context) end, fn {_, title} -> title end)
    |> Enum.sort_by(fn {why, _titles} -> Enum.find_index(@left_out_order, &(&1 == why)) end)
    |> Enum.with_index()
    |> Enum.map(fn
      {{why, titles}, 0} -> "#{and_list(titles)}, which this request #{why}"
      {{why, titles}, _later} -> "#{and_list(titles)}, which it #{why}"
    end)
    |> case do
      [] -> nil
      parts -> "Not asked about: " <> Enum.join(parts, "; ") <> "."
    end
  end

  defp left_out_why("systems", %{spec_marks: %{spec: %{}}}), do: "leaves as the spec has it"
  defp left_out_why("features", _context), do: "does not change"
  defp left_out_why(_key, _context), do: "leaves empty"

  defp and_list([one]), do: one

  defp and_list(titles),
    do: Enum.join(Enum.drop(titles, -1), ", ") <> " and " <> List.last(titles)

  def agent_choices, do: @agent_choices
  def people_choices, do: @people_choices
  def until_choices, do: @until_choices

  @doc """
  Minutes of working time from an estimate as someone wrote it: `"1 week"`,
  `"2 months"`, `"3 working days"`, `"1.5 d"`, and whatever
  `Tasks.parse_minutes/1` reads (`"4 h"`, `"1 h 30"`, `"45 min"`). A day
  is 8 hours, a week 5 days, a month 20 days. `:error` for nothing written
  and for text it cannot read.
  """
  @spec parse_estimate(String.t() | nil) :: {:ok, pos_integer()} | :error
  def parse_estimate(text) when is_binary(text) do
    text = text |> String.downcase() |> String.replace(",", ".") |> String.trim()

    with [_all, number, unit] <-
           Regex.run(~r/^(\d+(?:\.\d+)?)\s*(?:working\s+)?([a-z]+)$/, text),
         {_re, per} <- Enum.find(@lengths, fn {re, _per} -> Regex.match?(re, unit) end) do
      {value, ""} = Float.parse(number)
      positive(round(value * per))
    else
      _ ->
        case Tasks.parse_minutes(text) do
          {:ok, minutes} when is_integer(minutes) -> positive(minutes)
          _ -> :error
        end
    end
  end

  def parse_estimate(_text), do: :error

  defp positive(minutes) when minutes > 0, do: {:ok, minutes}
  defp positive(_minutes), do: :error

  @doc """
  Whether `user` builds `request`: its builder, or with `can_build` (a
  tenant admin or a developer, `SystemsLive.Components.can_build?/3`) anyone's.
  """
  def builder?(%{status: :draft}, _user, _can_build), do: false
  def builder?(request, user, can_build), do: can_build or request.assignee_id == user.id

  @doc "`Intakes.Checks.section_check/2`."
  defdelegate section_check(request, key), to: Checks

  @doc "The pill of a section's check, `{colour, words}`."
  def check_pill(nil), do: {"gray", "Not checked"}
  def check_pill(%{"state" => "checked"}), do: {"sky", "Looks right"}
  def check_pill(%{"state" => "asked"}), do: {"amber", "Asked"}
  def check_pill(_check), do: {"gray", "Not checked"}

  @doc "`Intakes.Checks.checked_count/2`."
  defdelegate checked_count(request, asked), to: Checks

  defp waiting?(request, key), do: Checks.waiting?(request, key)

  # ---- Facts ----------------------------------------------------------------

  @doc "The facts beside section `key`, from the request and the page's `t:context/0`."
  @spec facts(String.t(), map(), context()) :: [
          {:ok | :warn | :note, String.t(), String.t() | nil}
        ]
  def facts("request", request, _context) do
    empty = Enum.filter(tab_fields(request, "request"), &empty_answer?(request, &1))

    who = person_name(request.requester, "someone")

    [
      {:ok, "Written by #{who}",
       if(request.submitted_at, do: "· submitted #{day(request.submitted_at)}", else: nil)}
    ] ++
      Enum.map(empty, &{:warn, "\"#{&1["label"]}\" is empty", nil})
  end

  def facts("systems", request, context) do
    systems = Map.get(context, :systems, [])

    named =
      Enum.flat_map(systems, fn
        %{system: nil, name: name} ->
          [{:warn, "#{name} is no longer in the registry", nil}]

        %{system: system, owner: owner, name: name} ->
          endpoints = length(system.endpoints || [])

          sub =
            if endpoints > 0,
              do: "· reached at #{count(endpoints, "address", "addresses")}",
              else: "· no address known yet"

          [{:ok, "#{name} is in the registry", sub}] ++
            case owner do
              nil ->
                [{:warn, "#{name}: nobody is named as its owner", "· set one on its People tab"}]

              owner when system.requires_yes ->
                [{:note, "Nothing is built against #{name} without #{owner.name}'s yes", nil}]

              owner ->
                [{:ok, "#{owner.name} decides about #{name}", nil}]
            end
      end)

    if(systems == [], do: [{:warn, "No systems are named", nil}], else: named) ++
      if(request.data_rows == [], do: [{:warn, "No data is listed as moving", nil}], else: []) ++
      for field <- tab_fields(request, "systems"),
          Map.get(request.answers, field["key"]) in [nil, "", []],
          do: {:warn, "\"#{field["label"]}\" is not answered", nil}
  end

  def facts("features", request, context) do
    totals = scenario_totals(request, Map.get(context, :scenario_view))

    kinds =
      for {count, verb} <- [
            {totals.added, "added"},
            {totals.reworded, "reworded"},
            {totals.removed, "removed"}
          ],
          count > 0,
          do: {:ok, "#{count(count, "scenario")} #{verb}", nil}

    proof =
      case totals do
        %{provable: 0} ->
          []

        %{proven: nil} ->
          []

        %{proven: proven, provable: provable} when proven == provable ->
          [{:ok, "#{proven} of #{provable} proven", "· each has a test that passes"}]

        %{proven: proven, provable: provable} ->
          [{:warn, "#{proven} of #{provable} proven", "· see what is missing under Features"}]
      end

    kinds ++ proof
  end

  def facts("technical", request, context) do
    sources = Map.get(context, :sources, %{})
    fields = tab_fields(request, "technical")
    empty = Enum.filter(fields, &(Map.get(request.answers, &1["key"]) in [nil, "", []]))

    from =
      for field <- fields,
          line = Show.source_line(request, field["key"], sources),
          line != nil,
          do:
            {:note,
             "#{field["label"]}: #{String.downcase(String.first(line))}#{String.slice(line, 1..-1//1)}",
             nil}

    cond do
      fields == [] -> [{:note, "This request type asks no technical questions", nil}]
      empty == [] -> [{:ok, "Every technical question is answered", nil}]
      true -> Enum.map(empty, &{:warn, "\"#{&1["label"]}\" is not answered", nil})
    end ++ from
  end

  def facts("files", _request, context) do
    counts = Map.get(context, :counts, %{messages: 0, documents: 0})

    case counts.documents do
      0 ->
        [
          {:warn, "No documents",
           "· an example message or the API's description saves a question later"}
        ]

      n ->
        [{:ok, "#{count(n, "document")} on the request", "· read them under Documents"}]
    end ++
      case counts.messages do
        0 -> []
        n -> [{:note, "#{count(n, "message")} in the conversation", nil}]
      end
  end

  # How many scenarios the request adds, rewords and removes, and how
  # many of those that can be proven are: from the page's view of them
  # when it has one, else counted from the rows (`proven` then nil:
  # nothing is read for it).
  defp scenario_totals(_request, %{totals: totals}) do
    %{
      added: totals.added,
      reworded: totals.reworded,
      removed: totals.removed,
      proven: totals.proven,
      provable: totals.states |> Map.values() |> Enum.sum()
    }
  end

  defp scenario_totals(request, _no_view) do
    summary = ScenarioChanges.summary(request)

    %{
      added: length(summary.added),
      reworded: length(summary.reworded),
      removed: length(summary.removed),
      proven: nil,
      provable: nil
    }
  end

  defp count(list, word, plural \\ nil)
  defp count(list, word, plural) when is_list(list), do: count(length(list), word, plural)
  defp count(1, word, _plural), do: "1 #{word}"
  defp count(n, word, plural), do: "#{n} #{plural || word <> "s"}"

  # ---- Before you approve -----------------------------------------------------

  @doc "`Intakes.Checks.checklist/3`."
  defdelegate checklist(request, asks, asked), to: Checks

  @doc "`Intakes.Checks.check_target/3`."
  defdelegate check_target(id, request, asked), to: Checks

  @doc "`Intakes.Checks.ready?/3`."
  defdelegate ready?(request, asks, asked), to: Checks

  @doc """
  An estimate field's text as it was written (`"1 week"`), from the
  estimate map: the `<field>_text` kept with the minutes, else the minutes
  said (an estimate saved before the text was kept), else nil.
  """
  def estimate_text(estimate, field) do
    case {estimate["#{field}_text"], estimate[field]} do
      {text, _} when is_binary(text) -> text
      {nil, minutes} when is_integer(minutes) -> Tasks.say_minutes(minutes)
      {nil, text} when is_binary(text) -> text
      _ -> nil
    end
  end

  @doc ~s[What an estimate field counts as, "Counted as 40 h", or nil.]
  def counted_as(estimate, field) do
    case estimate[field] do
      minutes when is_integer(minutes) -> "Counted as #{Tasks.say_minutes(minutes)}"
      _ -> nil
    end
  end

  @doc "The estimate's footer: what finished requests against the same systems took."
  def suggestion_line([]),
    do:
      "No finished request against these systems has recorded time yet, so there is nothing to suggest from."

  def suggestion_line(done) do
    parts =
      Enum.map(done, fn %{title: title, agent: agent, people: people} ->
        "\"#{title}\" took #{Tasks.say_minutes(agent)} of agent time and #{Tasks.say_minutes(people)} of people's"
      end)

    "Suggested from finished requests against the same systems: " <> Enum.join(parts, "; ") <> "."
  end

  @doc "The message that asks the assistant for a hand-over draft."
  def handover_prompt(request) do
    """
    Draft the hand-over message for request #{request.id} (#{request.title}) to #{person_name(request.requester, "the requester")}. \
    Read it with get_request (its scenario_changes are what it changes in its spec), its tasks with list_tasks and their results. \
    Say plainly what now runs, how it answers what was asked, which changed scenarios are proven and which are not, \
    and anything they should know (limits, maintenance windows, who to ask). \
    Write it in Markdown and put it into the request's hand-over message with plan_request's handover argument; \
    do not post it or mark the request as built. Then tell me in a line what you left out or could not find.
    """
    |> String.trim()
  end

  @doc "The message that asks the assistant for what comes before the drafts."
  @spec plan_prompt(map()) :: String.t()
  def plan_prompt(request),
    do:
      "Prepare request #{request.id} (#{request.title}): analyze it, make the plan and create " <>
        "the tasks. Keep what is written there already. Then let me review them."

  @long_analysis 600

  @doc "Whether the analysis starts folded: it is long, and the plan is what the reader looks at now."
  @spec fold_analysis?(map(), map()) :: boolean()
  def fold_analysis?(request, flow),
    do:
      match?(%{active: %{id: "review"}}, flow) and
        String.length(Plan.analysis(request) || "") > @long_analysis

  attr :request, :map, required: true
  attr :tasks, :list, required: true
  attr :may, :boolean, required: true, doc: "whether the reader builds, and so reviews it"
  attr :main, :boolean, default: true, doc: "whether no other button is the one to press"

  @doc """
  Under the plan: its tasks, by name with who does them while the plan is to
  be reviewed, and who reviewed the two, or the button that says they look
  right.
  """
  def plan_review(assigns) do
    %{request: request, tasks: tasks} = assigns
    assigns = assign(assigns, state: Plan.state(request, tasks), seen: Plan.seen(request, tasks))

    ~H"""
    <div
      :if={
        @tasks != [] and @may and not match?({:reviewed, _}, @state) and
          @state != :none and @request.status in [:approved, :in_progress, :built]
      }
      id="request-plan-task-list"
      class="mt-4"
    >
      <h3>Its tasks</h3>
      <ul class="mt-2 space-y-1.5 text-sm text-gray-900 dark:text-gray-100">
        <li :for={task <- @tasks} class="flex flex-wrap items-baseline gap-x-2">
          <span class="min-w-0 break-words">
            {task.title}{if task.state == :done, do: " (done)"}
          </span>
          <span class="text-gray-600 dark:text-gray-300">{TasksPanel.who_name(task)}</span>
        </li>
      </ul>
    </div>
    <div
      :if={@state != :none and @request.status in [:approved, :in_progress, :built]}
      id="request-plan-review"
      class="mt-3 flex flex-wrap items-center gap-3 text-sm text-gray-600 dark:text-gray-300"
    >
      <button
        :if={@tasks != []}
        type="button"
        id="request-plan-tasks"
        class="alternera-link-btn"
        phx-click="tab"
        phx-value-tab="work"
      >
        {length(@tasks)} {if length(@tasks) == 1, do: "task", else: "tasks"}
      </button>
      <%= case @state do %>
        <% {:reviewed, check} -> %>
          <span class="flex items-center gap-1.5">
            <.icon name="hero-check" class="h-4 w-4 text-sky-600 dark:text-sky-400" />
            Reviewed by {check["by"]}, {reviewed_on(check)}
          </span>
        <% state -> %>
          <span :if={match?({:changed, _}, state)}>
            {if Plan.earlier_build?(@request, elem(state, 1)),
              do: "#{elem(state, 1)["by"]} reviewed it for an earlier version.",
              else: "Changed after #{elem(state, 1)["by"]} reviewed it."}
          </span>
          <span :if={state == :written and not @may}>Not reviewed yet.</span>
          <button
            :if={@may}
            type="button"
            id="request-plan-right"
            class={[
              "alternera-btn alternera-btn-sm",
              if(@main, do: "alternera-btn-primary", else: "alternera-btn-secondary")
            ]}
            phx-click="plan_right"
            phx-value-seen={@seen}
          >
            The plan looks right
          </button>
      <% end %>
    </div>
    """
  end

  defp reviewed_on(%{"at" => at}) do
    case DateTime.from_iso8601(at || "") do
      {:ok, at, _offset} -> day(at)
      _unread -> at
    end
  end

  @doc """
  The message that asks the assistant for the tests that are missing:
  `scenarios` are the changed scenarios that are not proven, each as the
  page says it (its sentence and its state).
  """
  def tests_prompt(request, scenarios) do
    listed = Enum.map_join(scenarios, "\n", &("- " <> &1))

    """
    Write the tests that are missing for the scenarios request #{request.id} (#{request.title}) changes in its spec. \
    Read the request with get_request: its scenario_changes are the scenarios, its links the pipelines built for it. \
    For each scenario below, write a pipeline test of a linked pipeline that proves it, run it, and name it on the \
    scenario with plan_request's scenarios ({id, tests}). A test that fails is a finding: say so, do not bend the test. \
    While the pipeline is not built yet, write the test in the request's draft from what the scenario says: it is \
    expected to fail until the pipeline does it. Do not change a test a person has agreed on (get_request's scenario_tests says who); \
    if it seems wrong, say why and let them decide. \
    Where no test can prove a scenario, say why in its note ({id, note}) and leave it without one. \
    Do not mark the request as built. Then tell me which scenarios are proven now and which are not, and why.

    #{listed}
    """
    |> String.trim()
  end

  @doc "A test's latest result in words, for a scenario's test picker."
  def test_outcome(:passed), do: "passes"
  def test_outcome(nil), do: "not run yet"
  def test_outcome(_failing), do: "fails"

  @doc "How the linked pipelines' tests last came out, in words (`Intakes.Built`)."
  def tests_outcome(%{count: 0}), do: "-"

  def tests_outcome(%{passed: passed, failing: failing, not_run: not_run}) do
    [
      passed > 0 && "#{passed} #{if passed == 1, do: "passes", else: "pass"}",
      failing > 0 && "#{failing} #{if failing == 1, do: "fails", else: "fail"}",
      not_run > 0 && "#{not_run} not run yet"
    ]
    |> Enum.filter(& &1)
    |> case do
      [] -> "no result yet"
      parts -> Enum.join(parts, ", ")
    end
  end

  @doc "The tests row's name: \"12 tests\"."
  def tests_count(%{count: count}), do: count(count, "test")

  # ---- Components ------------------------------------------------------------

  @doc "A list of facts."
  attr :id, :string, required: true
  attr :facts, :list, required: true

  def facts_list(assigns) do
    ~H"""
    <ul class="alternera-facts" id={@id}>
      <li :for={{kind, text, sub} <- @facts} data-kind={kind}>
        <span class="sr-only">{fact_word(kind)}:</span>
        <div>{text} <span :if={sub}>{sub}</span></div>
      </li>
    </ul>
    """
  end

  defp fact_word(:ok), do: "Known"
  defp fact_word(:warn), do: "Check"
  defp fact_word(:note), do: "Note"
end
