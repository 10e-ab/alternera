defmodule AlterneraWeb.RequestLive.Builder do
  @moduledoc """
  The builder's view of a request (plan 072 phase 5, `builder-page.html`):
  the facts beside each section of the Review tab, the Before you approve
  checklist, the estimate's choices and the hand-over draft prompt.

  A section's facts come from what Alternera already holds: the registry
  (is the system there, who owns it, does it need a yes), the answers and
  where they came from, the documents. Each fact is `{kind, text, sub}`, kind
  `:ok`, `:warn` or `:note`, drawn as a tick, an exclamation mark or an
  "i" so that the colour is never the only sign.
  """

  use Phoenix.Component

  import AlterneraWeb.RequestLive.Components

  alias Alternera.Intakes.Built
  alias Alternera.Work.Tasks
  alias AlterneraWeb.RequestLive.Show

  @sections [
    {"request", "The request"},
    {"systems", "Systems and data"},
    {"technical", "Technical details"},
    # The key stays "files": saved reviews are stored under it.
    {"files", "Documents and examples"}
  ]

  @agent_choices [
    {60, "1 hour"},
    {120, "2 hours"},
    {240, "4 hours"},
    {360, "6 hours"},
    {480, "8 hours"},
    {960, "2 days"}
  ]
  @people_choices [
    {60, "1 hour"},
    {120, "2 hours"},
    {180, "3 hours"},
    {300, "5 hours"},
    {480, "1 day"},
    {960, "2 days"}
  ]
  @until_choices ["3 working days", "5 working days", "2 weeks", "1 month", "3 months"]

  @doc "The Review tab's sections, `{key, title}`."
  def sections, do: @sections

  def agent_choices, do: @agent_choices
  def people_choices, do: @people_choices
  def until_choices, do: Enum.map(@until_choices, &{&1, &1})

  @doc "Whether `user` builds `request`: its builder, or a tenant admin."
  def builder?(%{status: :draft}, _user, _can_admin), do: false
  def builder?(request, user, can_admin), do: can_admin or request.assignee_id == user.id

  @doc "A section's review: `%{\"state\" => …}` or nil."
  def review(request, key), do: Map.get(request.review || %{}, key)

  @doc "The pill of a section's review, `{colour, words}`."
  def review_pill(nil), do: {"gray", "Not checked"}
  def review_pill(%{"state" => "checked"}), do: {"sky", "Looks right"}
  def review_pill(%{"state" => "asked"}), do: {"amber", "Asked"}
  def review_pill(_review), do: {"gray", "Not checked"}

  def checked_count(request),
    do:
      Enum.count(@sections, fn {key, _} ->
        match?(%{"state" => "checked"}, review(request, key))
      end)

  # ---- Facts ----------------------------------------------------------------

  @doc "The facts beside section `key`."
  def facts("request", request, _systems, _counts, _sources) do
    empty =
      Enum.filter(
        tab_fields(request, "request"),
        &(Map.get(request.answers, &1["key"]) in [nil, "", []])
      )

    drafted =
      Enum.filter(prose_fields(request), &(&1["key"] in (request.drafted_fields || [])))

    who = person_name(request.requester, "someone")

    [
      {:ok,
       "Written by #{who}" <> if(request.source_text, do: ", drafted from their text", else: ""),
       if(request.submitted_at, do: "· submitted #{day(request.submitted_at)}", else: nil)}
    ] ++
      Enum.map(empty, &{:warn, "\"#{&1["label"]}\" is empty", nil}) ++
      if(drafted != [],
        do: [
          {:warn, "#{count(drafted, "paragraph")} drafted by the assistant and not changed since",
           "· confirm or edit them where they are"}
        ],
        else: []
      )
  end

  def facts("systems", request, systems, _counts, _sources) do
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

  def facts("technical", request, _systems, _counts, sources) do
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

  def facts("files", _request, _systems, counts, _sources) do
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

  defp count(list, word, plural \\ nil)
  defp count(list, word, plural) when is_list(list), do: count(length(list), word, plural)
  defp count(1, word, _plural), do: "1 #{word}"
  defp count(n, word, plural), do: "#{n} #{plural || word <> "s"}"

  # ---- Before you approve -----------------------------------------------------

  @doc "The checklist, `[{id, ok?, text}]`."
  def checklist(request, asks) do
    checked = checked_count(request)

    asked =
      Enum.any?(@sections, fn {key, _} -> match?(%{"state" => "asked"}, review(request, key)) end)

    [
      {"sections", checked == length(@sections),
       if(checked == length(@sections),
         do: "All four sections checked",
         else: "#{checked} of 4 sections checked"
       )},
      {"questions", not asked, "No question waiting for an answer"},
      {"flows", request.flows != [], "Flows written down"},
      {"estimate", is_integer((request.estimate || %{})["agent"]), "Estimate set"}
    ] ++
      for ask <- asks do
        {"yes-#{ask.system_id}", ask.yes != nil, "#{ask.decider} has said yes for #{ask.system}"}
      end
  end

  @doc "Whether every line of the checklist holds: Approve waits for it."
  def ready?(request, asks),
    do: Enum.all?(checklist(request, asks), fn {_id, ok, _text} -> ok end)

  def estimate_label(nil, _choices), do: "Not set"

  def estimate_label(minutes, choices) when is_integer(minutes) do
    case List.keyfind(choices, minutes, 0) do
      {_, label} -> label
      nil -> Tasks.say_minutes(minutes)
    end
  end

  def estimate_label(text, _choices), do: to_string(text)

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
    Read it with get_intake, its tasks with list_tasks and their results. Say plainly what now runs, how it answers what was asked \
    under "What should happen", and anything they should know (limits, maintenance windows, who to ask). \
    Do not post it: give me the text to paste into Hand over.
    """
    |> String.trim()
  end

  @doc "The request's 'What should happen' answer, or its first prose answer."
  def what_should_happen(request) do
    fields = prose_fields(request)
    field = Enum.find(fields, &(&1["key"] =~ "happen")) || List.first(fields)

    case field && Map.get(request.answers, field["key"]) do
      text when is_binary(text) and text != "" -> {field["label"], text}
      _ -> nil
    end
  end

  @doc """
  The lines of 'What should happen' (`what_should_happen/1`), one per
  thing asked for: `{label, [line]}`, a list's bullets and numbers taken
  off, or nil when it says nothing.
  """
  def asked_lines(request) do
    case what_should_happen(request) do
      {label, text} ->
        lines =
          text
          |> String.split(~r/\R/u)
          |> Enum.map(&(&1 |> String.trim() |> String.replace(~r/^([-*•]|\d+[.)])\s+/u, "")))
          |> Enum.reject(&(&1 == ""))

        {label, lines}

      nil ->
        nil
    end
  end

  @doc """
  The Checked by cell of a line's check (`Intakes.Built`): the tests by
  name and the written note, or nil when nothing checks it.
  """
  def checked_by(check, by_id) do
    names =
      Enum.map(check["test_ids"] || [], fn id ->
        case Map.get(by_id, id) do
          nil -> "a removed test"
          test -> "\"#{test.name}\""
        end
      end)

    tests =
      case names do
        [] -> nil
        [one] -> "Test " <> one
        many -> "Tests " <> Enum.join(many, ", ")
      end

    case Enum.reject([tests, check["note"]], &is_nil/1) do
      [] -> nil
      parts -> Enum.join(parts, "; ")
    end
  end

  @doc """
  The Result pill of a line's check, `{colour, words}`: sky for a pass and
  orange for a failure (colour-blind safe, and always in words), gray
  otherwise; a written verdict is the words when no test failed.
  """
  def check_pill(check, by_id) do
    case Built.result(check, by_id) do
      {:passes, nil} -> {"sky", "Passes"}
      {:passes, verdict} -> {"sky", verdict}
      {:fails, nil} -> {"orange", "Fails"}
      {:fails, verdict} -> {"orange", verdict}
      {:not_run, nil} -> {"gray", "Not run yet"}
      {:not_checked, nil} -> {"gray", "Not checked"}
    end
  end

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
