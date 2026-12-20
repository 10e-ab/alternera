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
  alias Alternera.Intakes.Flow
  alias Alternera.Intakes.Form
  alias Alternera.Intakes.Links
  alias Alternera.Intakes.Submissions
  alias Alternera.Intakes.Versions
  alias Alternera.SystemActor

  @doc """
  The document, which is also the brief an agent reads (plan 072): a
  header of facts, the short answers as key and value, the `unanswered`
  list (the agent must ask, not guess), the long answers and the
  description as Markdown, the systems with their role, the flows and the
  data that moves, the coming changes, the versions, then the result and
  the history. `removed` and `links` default to none removed and the
  stored links; `system_names` maps a system id to its name (read when not
  given); `versions` is `Intakes.Versions.list/2`'s answer (read when not
  given).

  It is the saved version: a draft change is never in it, so the assistant
  and whoever reads the brief read what was saved, and what is coming is
  listed with its day.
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
      short_answers(shown, intake.answers, removed),
      unanswered(shown, intake.answers),
      long_answers(shown, intake.answers),
      systems(intake, names),
      flows(intake),
      data_rows(intake),
      coming(versions.coming, fields),
      version_list(versions.saved),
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
    "## Coming changes\n\nNot in the answers above yet: each becomes the next version on its day.\n\n" <>
      Enum.map_join(coming, "", fn change ->
        what =
          Enum.map_join(change.changes, "; ", fn {key, %{"to" => to}} ->
            "#{escape(Versions.label(key, fields))} becomes #{escape(plain(to))}"
          end)

        "- From #{Date.to_iso8601(change.starts_on)}: #{what} (#{escape(change.why)})\n"
      end)
  end

  defp version_list([]), do: nil

  defp version_list(saved) do
    "## Versions\n\n" <>
      Enum.map_join(saved, "", fn version ->
        "- Version #{version.number}, #{date(version.applied_at || version.inserted_at)}, " <>
          "#{escape(version.author_name || "someone")}: #{escape(version.why)}\n"
      end)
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

  defp short_answers(shown, answers, removed) do
    rows =
      for field <- shown,
          field["type"] != "long_text",
          value = Map.get(answers, field["key"]),
          value not in [nil, "", []] do
        "- #{field["key"]}: #{answer_text(field, value, removed) |> String.trim()}\n"
      end

    if rows == [], do: nil, else: "## Answers\n\n" <> Enum.join(rows)
  end

  defp unanswered(shown, answers) do
    rows =
      for field <- shown, Map.get(answers, field["key"]) in [nil, "", []] do
        required = if field["required"], do: " (required)", else: ""
        "- #{field["key"]}: #{escape(field["label"])}#{required}\n"
      end

    if rows == [],
      do: nil,
      else: "## Unanswered\n\nNot answered yet. Do not guess these: ask.\n\n" <> Enum.join(rows)
  end

  defp long_answers(shown, answers) do
    shown
    |> Enum.filter(&(&1["type"] == "long_text" and Map.get(answers, &1["key"]) not in [nil, ""]))
    |> Enum.map_join("\n", fn field ->
      "## #{escape(field["label"])}\n\n" <> String.trim(to_string(answers[field["key"]])) <> "\n"
    end)
  end

  @role_words %{
    "sends" => "sends",
    "receives" => "receives",
    "looked_up" => "is looked up",
    "other" => "takes part"
  }

  defp systems(%{systems: [_ | _] = systems}, names) do
    "## Systems\n\n" <>
      Enum.map_join(systems, "", fn system ->
        name = Map.get(names, system["id"], "(removed)")
        "- #{escape(name)}: #{Map.get(@role_words, system["role"], "takes part")}\n"
      end)
  end

  defp systems(_intake, _names), do: nil

  defp flows(%{flows: [_ | _] = flows}) do
    "## Flows\n\n" <>
      Enum.map_join(flows, "", fn flow ->
        starts = if flow["starts_when"], do: "When #{escape(flow["starts_when"])}: ", else: ""
        does = if flow["does"], do: " " <> escape(flow["does"]), else: ""
        "- #{starts}**#{escape(flow["name"])}**.#{does}\n"
      end)
  end

  defp flows(_intake), do: nil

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
      {"Status", Flow.label(intake.status, intake.built_version)},
      {"Version",
       if((intake.version || 0) >= 1,
         do: "#{intake.version} (the saved version; a draft change is not in this brief)",
         else: "Not submitted yet"
       )},
      {"Requester", Submissions.user_name(intake.requester)},
      {"Assigned to",
       if(intake.assignee, do: Submissions.user_name(intake.assignee), else: "Nobody")},
      {"Started", date(intake.inserted_at)},
      {"Submitted", if(intake.submitted_at, do: date(intake.submitted_at), else: "Not yet")}
    ]

    Enum.map_join(rows, "", fn {label, value} -> "- **#{label}:** #{escape(value)}\n" end)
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
