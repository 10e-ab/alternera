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

  import AlterneraWeb.RequestLive.Components

  alias Alternera.Intakes.Estimate
  alias Alternera.Intakes.ScenarioChanges
  alias Alternera.Intakes.Submissions
  alias Alternera.Work.Tasks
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

  @sections [
    {"request", "The request"},
    {"systems", "Landscape"},
    {"features", "Features"},
    {"technical", "Technical details"},
    # The key stays "files": saved checks are stored under it.
    {"files", "Documents and examples"}
  ]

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

  @doc """
  The sections Check request asks the builder about, `{key, title}`: those the
  request says something in.

  None when the requester builds it themselves (`same_person?/2`): nobody
  checks their own words. Otherwise:

    * `"request"`: always;
    * `"systems"` (Landscape): for a request that names a spec, when its
      landscape differs from the spec's (a system, flow or data row it
      adds, changes or removes there: `SpecMarks.read/1`, the comparison
      behind Landscape's own summary line), and also when that
      comparison could not be read; without a spec, when it has any
      system, flow or data row;
    * `"features"`: when it changes any scenario;
    * `"technical"`: when any field of Technical details has an answer;
    * `"files"`: when it has any document.
  """
  @spec asked_sections(map(), context()) :: [{String.t(), String.t()}]
  def asked_sections(request, context) do
    if same_person?(request, context),
      do: [],
      else: Enum.filter(@sections, fn {key, _title} -> asked?(key, request, context) end)
  end

  @doc """
  Whether the one who asked for the request also builds it. Then nobody
  checks anybody's words: Check request has no sections, and what was
  built needs no confirmation.

  It is read from the request, so everyone who opens it sees the same:
  its builder is its requester; or, while it has no builder, the
  requester is the only one who moved it on (approved it, started it,
  built it); or, while nobody moved it on yet, the requester is someone
  who builds (`context.requester_builds`, `requester_builds?/4`). A draft
  is nobody's to build yet.
  """
  @spec same_person?(map(), context()) :: boolean()
  def same_person?(%{requester_id: requester} = request, context) when is_binary(requester) do
    case request.assignee_id do
      nil -> unassigned_same?(request, requester, context)
      assignee -> assignee == requester
    end
  end

  def same_person?(_request, _context), do: false

  @doc """
  Whether the request's requester is someone who builds: the reader's own
  answer (`can_build`) when the reader asked for it, else the requester's
  role among the tenant's `members` (`Submissions.members/1`): a tenant
  admin or a developer.
  """
  @spec requester_builds?(map(), map() | nil, boolean(), [map()]) :: boolean()
  def requester_builds?(%{requester_id: id}, %{id: id}, can_build, _members) when is_binary(id),
    do: can_build

  def requester_builds?(%{requester_id: id}, _user, _can_build, members),
    do: Enum.any?(members, &(&1.id == id and &1.role in [:tenant_admin, :developer]))

  defp unassigned_same?(%{status: :draft}, _requester, _context), do: false

  defp unassigned_same?(request, requester, context) do
    movers =
      for %{kind: :status, to_status: to, actor_id: actor} <- List.wrap(Map.get(request, :events)),
          to in [:approved, :in_progress, :built],
          is_binary(actor),
          do: actor

    case movers do
      [] ->
        Map.get(context, :requester_builds, false)

      movers ->
        Enum.all?(movers, &(&1 == requester))
    end
  end

  defp asked?("request", _request, _context), do: true

  defp asked?("systems", request, context) do
    case Map.get(context, :spec_marks) do
      %{spec: %{}, changes: %{} = changes} ->
        Enum.any?([:systems, :flows, :data_rows], &(Map.get(changes, &1, []) != []))

      %{spec: %{}} ->
        true

      _no_spec ->
        Enum.any?([request.systems, request.flows, request.data_rows], &(List.wrap(&1) != []))
    end
  end

  defp asked?("features", request, _context), do: List.wrap(request.scenario_changes) != []

  defp asked?("technical", request, _context),
    do: Enum.any?(tab_fields(request, "technical"), &(not empty_answer?(request, &1)))

  defp asked?("files", _request, context), do: documents(context) > 0

  defp empty_answer?(request, field),
    do: Map.get(request.answers || %{}, field["key"]) in [nil, "", []]

  defp documents(context), do: context |> Map.get(:counts, %{}) |> Map.get(:documents, 0)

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

  @doc "A section's check: `%{\"state\" => …}` or nil."
  def section_check(request, key), do: Map.get(request.section_checks || %{}, key)

  @doc "The pill of a section's check, `{colour, words}`."
  def check_pill(nil), do: {"gray", "Not checked"}
  def check_pill(%{"state" => "checked"}), do: {"sky", "Looks right"}
  def check_pill(%{"state" => "asked"}), do: {"amber", "Asked"}
  def check_pill(_check), do: {"gray", "Not checked"}

  @doc "How many of the sections `asked` (`asked_sections/2`) are checked."
  def checked_count(request, asked), do: Enum.count(asked, &checked?(request, elem(&1, 0)))

  defp checked?(request, key), do: match?(%{"state" => "checked"}, section_check(request, key))
  defp waiting?(request, key), do: match?(%{"state" => "asked"}, section_check(request, key))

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

  @doc """
  The checklist, `[{id, ok?, text}]`; `asked` is `asked_sections/2`. A
  question waiting on any section counts, asked about or not. With no
  section asked about (the requester builds it themselves) it has neither
  the sections line nor the questions line. The estimate is optional and
  has a line only when the requester asked for one before the build
  (`estimate_wanted`, and someone else builds it): that it is accepted as
  it stands.
  """
  def checklist(request, asks, asked) do
    check_lines(request, asked) ++
      [{"flows", request.flows != [], "Flows written down"}] ++
      estimate_lines(request, asked) ++
      for ask <- asks do
        {"yes-#{ask.system_id}", ask.yes != nil, "#{ask.decider} has said yes for #{ask.system}"}
      end
  end

  defp estimate_lines(%{estimate_wanted: true} = request, [_ | _]) do
    name = person_name(Map.get(request, :requester), "the requester")
    [{"estimate", Submissions.estimate_accepted(request) != nil, "Estimate accepted by #{name}"}]
  end

  defp estimate_lines(_request, _asked), do: []

  defp check_lines(_request, []), do: []

  defp check_lines(request, asked) do
    checked = checked_count(request, asked)
    of = length(asked)

    [
      {"sections", checked == of,
       cond do
         checked < of -> "#{checked} of #{of} sections checked"
         of == 1 -> "The section is checked"
         true -> "All sections checked"
       end},
      {"questions", waiting_section(request) == nil, "No question waiting for an answer"}
    ]
  end

  defp waiting_section(request), do: Enum.find(@sections, &waiting?(request, elem(&1, 0)))

  @doc """
  Where a checklist line that does not hold yet is settled, `{tab, dom_id}`
  (`tab` nil: the line's own card, on any tab): the first section asked
  about (`asked`) and not checked, the first one with a question waiting,
  the flows on Landscape, an estimate asked for and not given yet on
  Plan, or a system's missing yes.
  """
  def check_target("sections", request, asked) do
    case Enum.find(asked, &(not checked?(request, elem(&1, 0)))) do
      {key, _} -> {"check", "check-#{key}"}
      nil -> nil
    end
  end

  def check_target("questions", request, _asked) do
    case waiting_section(request) do
      {key, _} -> {"check", "check-#{key}"}
      nil -> nil
    end
  end

  def check_target("flows", _request, _asked), do: {"systems", "request-flows"}

  # An estimate the requester asked for: given on Plan; once given, it
  # waits for the requester, and the builder has nowhere to go.
  def check_target("estimate", request, _asked) do
    if Estimate.given?(request.estimate), do: nil, else: {"plan", "estimate-until"}
  end

  def check_target("yes-" <> system_id, _request, _asked), do: {nil, "owner-#{system_id}"}
  def check_target(_id, _request, _asked), do: nil

  @doc "Whether every line of the checklist holds: Approve waits for it."
  def ready?(request, asks, asked),
    do: Enum.all?(checklist(request, asks, asked), fn {_id, ok, _text} -> ok end)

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
