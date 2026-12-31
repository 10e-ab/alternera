defmodule Alternera.Intakes.Markdown do
  @moduledoc """
  One intake as a Markdown document a person reads outside the product
  (spec 071, FR-019): title and facts, the questions and answers in the
  order of the version it was filled in against (sections as headings,
  hidden fields left out), the result links by name, and the history.

  Takes an intake loaded by `Submissions.get/3` (type, version, requester,
  assignee, events, links). Answers that name a record print the name kept
  with the answer; `removed` (from `Submissions.removed_references/3`) and
  links whose object is gone are marked "(removed)". No other format is
  offered.
  """

  require Logger

  alias Alternera.Intakes.Answers
  alias Alternera.Intakes.Estimate
  alias Alternera.Intakes.Flow
  alias Alternera.Intakes.FlowPath
  alias Alternera.Intakes.Form
  alias Alternera.Intakes.Links
  alias Alternera.Intakes.Owners
  alias Alternera.Intakes.SpecChange
  alias Alternera.Intakes.Submissions
  alias Alternera.Intakes.Versions
  alias Alternera.SystemActor

  @doc """
  The document, which is also the brief an agent reads (plan 072): a
  header of facts (with the spec the request changes, when it names
  one), the answers under the tab of the request's page they
  are on (`Form.tab/1`: The request, Landscape, Technical
  details), each tab's short answers as key and value and its long ones
  as Markdown, the `unanswered` list (the agent must ask, not guess), the
  systems with their role, the flows and the
  data that moves, the coming changes, the changes kept since the first
  submit, then the result and the history. `removed` and `links` default to none removed and the
  stored links; `system_names` maps a system id to its name (read when not
  given); `versions` is `Intakes.Versions.list/2`'s answer (read when not
  given).

  It is the request as it stands: every change is written at once, and
  what is coming is listed with its day.
  """
  @spec render(map(), keyword()) :: String.t()
  def render(intake, opts \\ []) do
    fields = intake.intake_type_version.fields
    removed = Keyword.get(opts, :removed, %{})
    links = Keyword.get_lazy(opts, :links, fn -> Submissions.resolve_links(intake) end)
    members = Keyword.get(opts, :members, %{})
    names = Keyword.get_lazy(opts, :system_names, fn -> system_names(intake) end)
    shown = Enum.filter(fields, &Form.visible?(&1, intake.answers))
    versions = Keyword.get_lazy(opts, :versions, fn -> versions(intake) end)

    [
      "# #{escape(intake.title)}\n",
      description(intake),
      facts(intake),
      answers(shown, intake.answers, removed),
      unanswered(intake, shown),
      systems(intake, names),
      flows(intake, names),
      data_rows(intake),
      coming(versions.coming, fields),
      changes_list(versions.saved, fields, intake),
      result(links),
      history(intake.events || [], fields, members)
    ]
    |> Enum.reject(&(&1 in [nil, ""]))
    |> Enum.join("\n")
  end

  defp versions(intake) do
    case Versions.list(intake, SystemActor.new()) do
      {:ok, versions} ->
        versions

      {:error, error} ->
        Logger.error(
          "Requests: failed to read the versions of #{intake.id} for its brief: #{inspect(error)}"
        )

        %{saved: [], coming: []}
    end
  end

  defp coming([], _fields), do: nil

  defp coming(coming, fields) do
    "## Coming changes\n\nNot in the answers above yet: each is written on its day.\n\n" <>
      Enum.map_join(coming, "", fn change ->
        what =
          Enum.map_join(change.changes, "; ", fn {key, %{"to" => to}} ->
            "#{escape(Versions.label(key, fields))} becomes #{escape(plain(to))}"
          end)

        why = if change.why, do: " (#{escape(change.why)})", else: ""
        "- From #{Date.to_iso8601(change.starts_on)}: #{what}#{why}\n"
      end)
  end

  # The history, newest first: when, who and what changed, the build
  # each version stamped marked on the change it was built as of.
  defp changes_list([], _fields, _intake), do: nil

  defp changes_list(saved, fields, intake) do
    "## Changes\n\n" <> Enum.map_join(saved, "", &change_line(&1, fields, intake))
  end

  defp change_line(version, fields, intake) do
    why = if version.why && version.number > 1, do: " (#{escape(version.why)})", else: ""

    built =
      if version.number == intake.built_version and (intake.build_number || 0) > 0,
        do: " Built as version #{intake.build_number}.",
        else: ""

    "- #{date(version.applied_at || version.inserted_at)}, " <>
      "#{escape(version.author_name || "someone")}: #{change_what(version, fields)}#{why}.#{built}\n"
  end

  defp change_what(version, fields) do
    case Map.keys(version.changes || %{}) do
      [] -> if version.number == 1, do: "submitted", else: "no change left"
      keys -> Enum.map_join(keys, ", ", &escape(Versions.label(&1, fields)))
    end
  end

  @doc "A value of a version's change as plain text."
  @spec plain(term()) :: String.t()
  def plain(nil), do: "nothing"
  def plain(value) when is_binary(value), do: value
  def plain(%{"name" => name}) when is_binary(name), do: name
  def plain(true), do: "Yes"
  def plain(false), do: "No"

  def plain(list) when is_list(list) do
    Enum.map_join(list, "; ", fn
      %{"what" => what} = row ->
        [what, row["from"] && row["to"] && "#{row["from"]} → #{row["to"]}", row["sensitivity"]]
        |> Enum.reject(&(&1 in [nil, ""]))
        |> Enum.join(", ")

      %{"name" => name} ->
        name

      %{"id" => id} ->
        id

      other ->
        plain(other)
    end)
  end

  def plain(value), do: to_string(value)

  defp system_names(%{systems: systems, tenant_id: tenant_id}) when systems not in [nil, []] do
    case Links.names(tenant_id, :system, Enum.map(systems, & &1["id"])) do
      {:ok, names} -> names
      {:error, _error} -> %{}
    end
  end

  defp system_names(_intake), do: %{}

  defp description(%{description: text}) when is_binary(text) and text != "",
    do: escape(text) <> "\n"

  defp description(_intake), do: nil

  # Each tab with an answer: its short answers as a list, then its long
  # ones each under its label.
  defp answers(shown, answers, removed) do
    Form.sections()
    |> Enum.map(fn {tab, name} ->
      on_tab =
        Enum.filter(
          shown,
          &(Form.tab(&1) == tab and Map.get(answers, &1["key"]) not in [nil, "", []])
        )

      {short, long} = Enum.split_with(on_tab, &(&1["type"] != "long_text"))

      rows =
        Enum.map_join(short, "", fn field ->
          "- #{field["key"]}: #{answer_text(field, answers[field["key"]], removed) |> String.trim()}\n"
        end)

      prose =
        Enum.map(long, fn field ->
          "### #{escape(field["label"])}\n\n" <>
            String.trim(to_string(answers[field["key"]])) <> "\n"
        end)

      body = [rows | prose] |> Enum.reject(&(&1 == "")) |> Enum.join("\n")
      if on_tab == [], do: nil, else: "## #{name}\n\n" <> body
    end)
    |> Enum.reject(&is_nil/1)
    |> Enum.join("\n")
  end

  # A request that is built or declined has nothing left to ask about.
  defp unanswered(%{status: status}, _shown) when status in [:built, :declined], do: nil

  defp unanswered(%{answers: answers}, shown) do
    rows =
      for field <- shown, Map.get(answers, field["key"]) in [nil, "", []] do
        required = if field["required"], do: " (required)", else: ""
        tab = Form.tab_name(Form.tab(field))
        "- #{field["key"]}: #{escape(field["label"])}#{required}, on #{tab}\n"
      end

    if rows == [],
      do: nil,
      else: "## Unanswered\n\nNot answered yet. Do not guess these: ask.\n\n" <> Enum.join(rows)
  end

  @role_words %{
    "sends" => "sends",
    "receives" => "receives",
    "sends_receives" => "sends and receives",
    "looked_up" => "is looked up",
    "between" => "is in between",
    "other" => "takes part"
  }

  defp systems(%{systems: [_ | _] = systems}, names) do
    "## Systems\n\n" <>
      Enum.map_join(systems, "", fn system ->
        name = Map.get(names, system["id"], Owners.removed_system())
        "- #{escape(name)}: #{Map.get(@role_words, system["role"], "takes part")}\n"
      end)
  end

  defp systems(_intake, _names), do: nil

  # Each flow with its path and whether it names its pipeline yet.
  defp flows(%{flows: [_ | _] = flows} = intake, names) do
    systems = Owners.flow_systems(intake, names)

    "## Flows\n\n" <>
      Enum.map_join(flows, "", fn flow ->
        starts = starts_when(flow["starts_when"])
        does = if flow["does"], do: " " <> escape(flow["does"]), else: ""
        state = if FlowPath.named?(flow), do: "pipeline named", else: "planned"
        path = escape(FlowPath.path_words(flow, systems))
        "- **#{escape(flow["name"])}** (#{path}; #{state}).#{starts}#{does}\n"
      end)
  end

  defp flows(_intake, _names), do: nil

  # Its own words after a label: "When An order is paid:" read badly.
  defp starts_when(text) do
    case text |> to_string() |> String.trim() |> String.trim_trailing(".") do
      "" -> ""
      text -> " Starts when: #{escape(text)}."
    end
  end

  defp data_rows(%{data_rows: [_ | _] = rows}) do
    "## Data that moves\n\n| What | From | To | Sensitivity | Note |\n|---|---|---|---|---|\n" <>
      Enum.map_join(rows, "", fn row ->
        cells = Enum.map(~w(what from to sensitivity note), &cell(row[&1]))
        "| " <> Enum.join(cells, " | ") <> " |\n"
      end)
  end

  defp data_rows(_intake), do: nil

  defp cell(nil), do: ""
  defp cell(text), do: text |> escape() |> String.replace("|", "\\|")

  @doc "A file name for the document: the title, made safe, `.md`."
  @spec filename(map()) :: String.t()
  def filename(intake) do
    base =
      intake.title
      |> String.downcase()
      |> String.replace(~r/[^a-z0-9]+/u, "-")
      |> String.trim("-")
      |> String.slice(0, 60)

    "request-" <> if(base == "", do: String.slice(intake.id, 0, 8), else: base) <> ".md"
  end

  defp facts(intake) do
    rows = [
      {"Type", "#{intake.intake_type.name} (version #{intake.intake_type_version.number})"},
      {"Status", Flow.label(intake.status, intake.build_number)},
      {"Version",
       cond do
         (intake.build_number || 0) == 0 ->
           "Not built yet"

         (intake.version || 0) > (intake.built_version || 0) ->
           "#{intake.build_number}, changed since it was built"

         true ->
           "#{intake.build_number}"
       end},
      {"Changes the spec", spec_fact(intake)},
      {"Requester", Submissions.user_name(intake.requester)},
      {"Assigned to",
       if(intake.assignee, do: Submissions.user_name(intake.assignee), else: "Nobody")},
      {"Started", date(intake.inserted_at)},
      {"Submitted", if(intake.submitted_at, do: date(intake.submitted_at), else: "Not yet")}
    ]

    rows
    |> Enum.reject(fn {_label, value} -> is_nil(value) end)
    |> Enum.map_join("", fn {label, value} -> "- **#{label}:** #{escape(value)}\n" end)
  end

  # The spec the request changes: its systems, flows and data started as
  # the spec's, and its changes to them are written to the spec when it
  # is built.
  defp spec_fact(intake) do
    case SpecChange.spec(intake) do
      nil ->
        nil

      %{name: name} ->
        "#{name} (the systems, flows and data below started as the spec's; " <>
          "the changes to them are written to the spec when the request is built)"
    end
  end

  defp answer_text(_field, nil, _removed), do: "_Not answered_\n"

  defp answer_text(%{"type" => "long_text"}, value, _removed), do: quote_block(value)

  defp answer_text(%{"key" => key} = field, value, removed) do
    text = escape(Answers.display(field, value))
    if Map.get(removed, key), do: text <> " (removed)\n", else: text <> "\n"
  end

  defp quote_block(text),
    do:
      text
      |> to_string()
      |> String.split("\n")
      |> Enum.map_join("\n", &("> " <> &1))
      |> Kernel.<>("\n")

  defp result([]), do: nil

  defp result(links) do
    "## Result\n\n" <>
      Enum.map_join(links, "", fn %{link: link, exists?: exists?, name: name} ->
        suffix = if exists?, do: "", else: " (removed)"
        "- #{Links.kind_label(link.kind)}: #{escape(name)}#{suffix}\n"
      end)
  end

  defp history([], _fields, _members), do: nil

  defp history(events, fields, members) do
    labels = Map.new(fields, &{&1["key"], &1["label"]})

    "## History\n\n" <>
      Enum.map_join(events, "", fn event ->
        who = if event.actor, do: Submissions.user_name(event.actor), else: "The system"

        "- #{date(event.inserted_at)}, #{escape(who)}: #{escape(describe(event, labels, members))}\n"
      end)
  end

  @doc "One history entry in words, shared with the intake's screen."
  @spec describe(map(), map(), map()) :: String.t()
  def describe(%{kind: :created}, _labels, _members), do: "started the request"

  def describe(%{kind: :status, details: %{"sent_back" => build}} = event, _labels, _members) do
    said = "said that version #{build} doesn't work, and sent it back to Build"
    if event.note in [nil, ""], do: said, else: said <> ": " <> event.note
  end

  def describe(%{kind: :status} = event, _labels, _members) do
    move = "moved it from #{Flow.label(event.from_status)} to #{Flow.label(event.to_status)}"
    if event.note in [nil, ""], do: move, else: move <> ": " <> event.note
  end

  def describe(%{kind: :answers_changed, details: details}, labels, _members) do
    names =
      details
      |> Map.keys()
      |> Enum.map_join(", ", fn
        "_title" -> "the title"
        key -> Map.get(labels, key, key)
      end)

    "changed " <> names
  end

  def describe(%{kind: :assigned, details: details}, _labels, members) do
    case details["assignee_id"] do
      nil -> "unassigned it"
      id -> "assigned it to " <> Map.get(members, id, "a former member")
    end
  end

  def describe(%{kind: :estimated, details: details}, _labels, _members),
    do: "estimated: " <> Estimate.said(details)

  def describe(%{kind: :estimate_changed, details: details}, _labels, _members),
    do: "changed the estimate: " <> Estimate.changed(details["from"], details["to"])

  def describe(%{kind: :estimate_accepted, details: details}, _labels, _members),
    do: "accepted the estimate: " <> Estimate.said(details)

  def describe(%{kind: :confirmed}, _labels, _members), do: "confirmed that it works as asked"

  def describe(%{kind: :imported}, _labels, _members), do: "imported it from a file"

  # An imported entry holds whatever its file had.
  def describe(%{kind: :tests_agreed, details: details}, _labels, _members) do
    of = details["in_place_of"]
    in_place = if is_binary(of), do: ", who builds it, in place of #{of},", else: ""

    case for(text <- List.wrap(details["scenarios"]), is_binary(text), do: ~s("#{text}")) do
      [] -> "agreed#{in_place} on what proves a scenario"
      texts -> "agreed#{in_place} on what proves " <> Enum.join(texts, ", ")
    end
  end

  def describe(%{kind: kind, details: details}, _labels, _members)
      when kind in [:linked, :unlinked] do
    verb = if kind == :linked, do: "linked", else: "unlinked"
    via = if details["via"] == "assistant", do: " (by the assistant)", else: ""

    "#{verb} #{Links.kind_label(details["kind"] || "") |> String.downcase()} #{details["name"]}#{via}"
  end

  defp date(%DateTime{} = at), do: Calendar.strftime(at, "%Y-%m-%d %H:%M UTC")
  defp date(_other), do: ""

  # Markdown's inline specials, so an answer cannot open a heading, a link
  # or emphasis of its own.
  defp escape(nil), do: ""

  defp escape(text) do
    text
    |> to_string()
    |> String.replace(~r/([\\`*_\[\]#<>|])/, "\\\\\\1")
  end
end
