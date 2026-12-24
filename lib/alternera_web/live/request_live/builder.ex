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
  alias Alternera.Intakes.Versions
  alias Alternera.Work.Tasks
  alias AlterneraWeb.RequestLive.Show

  @sections [
    {"request", "The request"},
    {"systems", "Landscape"},
    {"technical", "Technical details"},
    # The key stays "files": saved reviews are stored under it.
    {"files", "Documents and examples"}
  ]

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

  @doc "The Review tab's sections, `{key, title}`."
  def sections, do: @sections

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

    who = person_name(request.requester, "someone")

    [
      {:ok, "Written by #{who}",
       if(request.submitted_at, do: "· submitted #{day(request.submitted_at)}", else: nil)}
    ] ++
      Enum.map(empty, &{:warn, "\"#{&1["label"]}\" is empty", nil})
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

  @doc """
  Where a checklist line that does not hold yet is settled, `{tab, dom_id}`
  (`tab` nil: the line's own card, on any tab): the first section not
  checked, the first one with a question waiting, the flows, the estimate,
  or a system's missing yes.
  """
  def check_target("sections", request) do
    case Enum.find(@sections, fn {key, _} ->
           not match?(%{"state" => "checked"}, review(request, key))
         end) do
      {key, _} -> {"review", "review-#{key}"}
      nil -> nil
    end
  end

  def check_target("questions", request) do
    case Enum.find(@sections, fn {key, _} ->
           match?(%{"state" => "asked"}, review(request, key))
         end) do
      {key, _} -> {"review", "review-#{key}"}
      nil -> nil
    end
  end

  def check_target("flows", _request), do: {"scope", "scope-flows"}
  def check_target("estimate", _request), do: {"scope", "estimate-agent"}
  def check_target("yes-" <> system_id, _request), do: {nil, "owner-#{system_id}"}
  def check_target(_id, _request), do: nil

  @doc "Whether every line of the checklist holds: Approve waits for it."
  def ready?(request, asks),
    do: Enum.all?(checklist(request, asks), fn {_id, ok, _text} -> ok end)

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
    Read it with get_request, its tasks with list_tasks and their results. Say plainly what now runs, how it answers what was asked \
    under "What should happen", and anything they should know (limits, maintenance windows, who to ask). \
    Write it in Markdown and put it into Hand over's message field with plan_request's handover argument; \
    do not post it or hand the request over. Then tell me in a line what you left out or could not find.
    """
    |> String.trim()
  end

  @doc """
  The message that asks the assistant to fill the Hand over checks of
  `lines` (those shown: on a rebuild, the new ones) through
  `plan_request`'s `checks`, quoting each line as the page matches it.
  """
  def checks_prompt(request, lines) do
    quoted = Enum.map_join(lines, "\n", &("- " <> &1))

    """
    Fill the Hand over checks of request #{request.id} (#{request.title}). \
    For each line below, find the tests of the pipelines linked to the request (get_request for the links, \
    list_pipeline_tests for their tests) that prove it, and set them with plan_request's checks: \
    {line, tests, note, verdict, holds}, the line exactly as quoted. The page shows Passes when every test \
    passes, and does not read the note: when the tests prove only part of a line, set holds false and a \
    verdict of a few words on what is not proven ("Partly: IFS's reason not shown"), and explain in the \
    note. Where no test proves a line, leave tests out and say in the note what does, or that nothing \
    does yet. Leave a line that already has a check as it is. \
    Then tell me which lines you set, which only in part, and which have no test.

    #{quoted}
    """
    |> String.trim()
  end

  @doc "The request's 'What should happen' answer, or its first prose answer."
  def what_should_happen(request) do
    case asked_field(request) do
      {_key, label, text} -> {label, text}
      nil -> nil
    end
  end

  # The answer 'What should happen' stands for: `{key, label, text}`.
  defp asked_field(request) do
    fields = prose_fields(request)
    field = Enum.find(fields, &(&1["key"] =~ "happen")) || List.first(fields)

    case field && Map.get(request.answers, field["key"]) do
      text when is_binary(text) and text != "" -> {field["key"], field["label"], text}
      _ -> nil
    end
  end

  @doc """
  On a rebuild (the request built before and not handed over again yet),
  the lines of 'What should happen' that are new since the last build,
  as a `MapSet`: a line whose text was there at `built_version` is
  unchanged. nil when every line counts: a first build, or a request
  handed over, whose page is the record of all of it. `saved` is the
  request's saved versions (`Versions.list/2`).
  """
  def lines_since_build(request, saved) do
    with true <- request.build_number > 0 and request.status != :built,
         built when is_integer(built) <- request.built_version,
         {key, _label, text} <- asked_field(request) do
      before =
        case Versions.between(saved, built, request.version) do
          %{^key => %{"from" => from}} when is_binary(from) -> markdown_lines(from)
          %{^key => _added} -> []
          _unchanged -> markdown_lines(text)
        end

      text |> markdown_lines() |> MapSet.new() |> MapSet.difference(MapSet.new(before))
    else
      _every_line -> nil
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
        {label, markdown_lines(text)}

      nil ->
        nil
    end
  end

  @doc """
  The things asked for in a Markdown answer, one per line: a list item
  without its bullet or number, a table's row (its cells joined, its
  header and rule left out), a paragraph's line. Headings, code blocks and
  the marks around words (`code`, **bold**) are not things asked for.
  """
  def markdown_lines(text) do
    {lines, _state} =
      text
      |> String.split(~r/\R/u)
      |> Enum.map(&String.trim/1)
      |> Enum.map_reduce(%{code: false}, &markdown_line/2)

    lines
    |> Enum.reject(&is_nil/1)
    |> drop_table_heads()
    |> Enum.map(&plain/1)
    |> Enum.reject(&(&1 == ""))
  end

  defp markdown_line("```" <> _rest, state), do: {nil, %{state | code: not state.code}}
  defp markdown_line(_line, %{code: true} = state), do: {nil, state}
  defp markdown_line("#" <> _heading, state), do: {nil, state}
  defp markdown_line("|" <> _row = line, state), do: {table_row(line), state}
  defp markdown_line(">" <> quoted, state), do: markdown_line(String.trim(quoted), state)

  defp markdown_line(line, state),
    do: {String.replace(line, ~r/^([-*•+]|\d+[.)])\s+/u, ""), state}

  # A table row as `{:row, cells}`, its rule (`|---|:--|`) as `:rule`.
  defp table_row(line) do
    cells =
      line
      |> String.trim()
      |> String.trim_leading("|")
      |> String.trim_trailing("|")
      |> String.split("|")
      |> Enum.map(&String.trim/1)

    if Enum.all?(cells, &Regex.match?(~r/^:?-+:?$/, &1)), do: :rule, else: {:row, cells}
  end

  # A row followed by a rule is the table's header: both go; every other
  # row becomes its cells, joined.
  defp drop_table_heads([{:row, _head}, :rule | rest]), do: drop_table_heads(rest)
  defp drop_table_heads([:rule | rest]), do: drop_table_heads(rest)

  defp drop_table_heads([{:row, cells} | rest]),
    do: [cells |> Enum.reject(&(&1 == "")) |> Enum.join(": ") | drop_table_heads(rest)]

  defp drop_table_heads([line | rest]), do: [line | drop_table_heads(rest)]
  defp drop_table_heads([]), do: []

  defp plain(line), do: line |> String.replace(~r/\*\*|__|`/u, "") |> String.trim()

  @doc """
  The Checked by cell of a line's check (`Intakes.Built`): the tests by
  name and the written note, or nil when nothing checks it.
  """
  def checked_by(check, by_id) do
    tests = tests_words(check["test_ids"] || [], by_id)
    by = if check["by"] == "assistant", do: " (set by the assistant)", else: ""

    case Enum.reject([tests, check["note"]], &is_nil/1) do
      [] -> nil
      parts -> Enum.join(parts, "; ") <> by
    end
  end

  # The tests of a check by name: "Test …", "Tests …, …", or nil.
  defp tests_words(ids, by_id) do
    names =
      Enum.map(ids, fn id ->
        case Map.get(by_id, id) do
          nil -> "a removed test"
          test -> "\"#{test.name}\""
        end
      end)

    case names do
      [] -> nil
      [one] -> "Test " <> one
      many -> "Tests " <> Enum.join(many, ", ")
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
      {:noted, nil} -> {"gray", "See the note"}
      {:not_checked, nil} -> {"gray", "Not checked"}
    end
  end

  @doc "A test's latest result in words, for the check modal's picker."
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
