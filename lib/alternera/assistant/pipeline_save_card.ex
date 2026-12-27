defmodule Alternera.Assistant.PipelineSaveCard do
  @moduledoc """
  What the permission card of a `save_pipeline_text` call shows
  (`Assistant.ConversationServer`): which pipeline, and what the save
  changes in it.

  A saved pipeline serves traffic at once on a tenant that runs pipelines
  interpreted, so the card is the user's review of the change: the stored
  pipeline's text (`ExportImport.PipelineText.render/2`, Call steps by
  name, as the model reads it) against the text the model sends, as the
  changed lines only. Each change is one hunk, with the unchanged line
  before it on both sides so a line added says where. A new pipeline shows
  its whole text.

  A save to a request's draft (`request`) says so and shows its lines
  against that draft, or against the pipeline a new draft starts from; one
  that says `pipeline_itself` says that it is not the request's draft.

  A save with `tests` names them on the card's target line: the save runs
  them and the pipeline's stored tests first, and goes through only when
  every one passes (`Mcp.PipelineTestsText`), so the user confirms a
  change that has been checked against what they asked for. The names are
  the tests' `name:` lines; the save reads the text itself and refuses
  one that does not read.
  """

  require Logger

  alias Alternera.Assistant.RequestWork
  alias Alternera.ExportImport.PipelineText
  alias Alternera.Intakes.Drafts
  alias Alternera.Intakes.Intake
  alias Alternera.Pipelines.Explore
  alias Alternera.Pipelines.Pipeline
  alias Alternera.Pipelines.RequestDraft
  alias Alternera.SystemActor

  @max_hunks 12

  # A test's own name line: at the top of an item (`- name:`, or `name:`
  # below its first key), under a `tests:` key or not. A request header's
  # `- name:` sits deeper and does not match.
  @test_name ~r/^(?:  )?(?:- |  )?name:\s*(.+?)\s*$/

  @doc """
  `{title, target, change}` for a card over `args`, the call's arguments,
  in `tenant_id`. `change` is `%{edits: [%{"old_string", "new_string"}]}`,
  `%{content: text}` for a new pipeline, or nil when there is nothing to
  show.
  """
  @spec details(String.t(), map()) :: {String.t(), String.t() | nil, map() | nil}
  def details(tenant_id, %{"request" => request_id} = args)
      when is_binary(request_id) and request_id != "" do
    request = request_title(tenant_id, request_id)
    tests = args["tests"]

    {name, change} =
      case named(tenant_id, args) do
        {:ok, pipeline, names} ->
          {base, started} = draft_of(tenant_id, request_id, pipeline)
          old = base |> Map.from_struct() |> PipelineText.render(names)
          {pipeline.name <> started, change(old, args["text"])}

        :error ->
          {to_string(args["pipeline_id"] || args["pipeline"]), content(args["text"])}
      end

    {early(args) <> "Save to the request draft of " <> name,
     Enum.join(["for the request " <> request | request_tests(tests)], "; "),
     change || content(tests)}
  end

  def details(tenant_id, args) do
    if to_string(args["pipeline_id"] || args["pipeline"]) == "",
      do: {"Create a pipeline", tests_line(args["tests"]), content(args["text"])},
      else: saved_details(tenant_id, args)
  end

  defp saved_details(tenant_id, args) do
    text = args["text"]

    case named(tenant_id, args) do
      {:ok, pipeline, names} ->
        old = pipeline |> Map.from_struct() |> PipelineText.render(names)

        {itself(args) <> "Save pipeline " <> pipeline.name, tests_line(args["tests"]),
         change(old, text)}

      :error ->
        wanted = to_string(args["pipeline_id"] || args["pipeline"])
        target = Enum.join(["pipeline: " <> wanted | List.wrap(tests_line(args["tests"]))], "; ")
        {itself(args) <> "Save pipeline text", target, content(text)}
    end
  end

  # The tests a save writes, which the lines of the text say nothing of.
  defp request_tests(tests) when is_binary(tests) and tests != "" do
    case test_names(tests) do
      [] -> ["writes its tests"]
      names -> ["writes the tests: " <> Enum.join(names, ", ")]
    end
  end

  defp request_tests(_tests), do: []

  defp early(args) do
    if RequestWork.without_agreed_tests?(args),
      do: "Before the tests are agreed on: ",
      else: ""
  end

  @doc "The card of a `discard_pipeline_draft` call: which draft, of which request."
  @spec discard_details(String.t(), map()) :: {String.t(), String.t() | nil, nil}
  def discard_details(tenant_id, args) do
    name =
      case named(tenant_id, args) do
        {:ok, pipeline, _names} -> pipeline.name
        :error -> to_string(args["pipeline_id"])
      end

    {"Discard the request draft of " <> name,
     "with its tests, for the request " <>
       request_title(tenant_id, args["request"]) <>
       ". This cannot be undone.", nil}
  end

  @doc """
  What leads a card's title when the call says that the person asked for the
  pipeline itself and not the request's draft; `""` for any other.
  """
  @spec itself(map()) :: String.t()
  def itself(args) do
    if RequestWork.itself?(args),
      do: "Changes the pipeline itself, not the request draft: ",
      else: ""
  end

  # Read as the system for the user's own card; the write reads as the user.
  defp request_title(tenant_id, id) do
    case Ash.get(Intake, id, tenant: tenant_id, actor: SystemActor.new()) do
      {:ok, %{title: title}} ->
        title

      {:error, error} ->
        Logger.warning(
          "Assistant: request #{inspect(id)} not read for its card: #{inspect(error, limit: 5)}"
        )

        to_string(id)
    end
  end

  # What the draft says now, else the pipeline a new draft starts from.
  defp draft_of(tenant_id, request_id, pipeline) do
    case Drafts.fetch(request_id, pipeline.id, SystemActor.new(), tenant_id) do
      {:ok, %{draft: draft}} -> {RequestDraft.pipeline(draft, pipeline), ""}
      # None yet, or unread (logged).
      _none -> {pipeline, " (starts it)"}
    end
  end

  # The tool takes the pipeline's name too.
  defp named(tenant_id, args) do
    wanted = to_string(args["pipeline_id"] || args["pipeline"])

    with {:ok, names} <- names(tenant_id),
         {:ok, %{id: id}} <-
           Explore.find_pipeline(
             Enum.map(names, fn {id, name} -> %{id: id, name: name} end),
             wanted
           ) do
      stored(tenant_id, id)
    else
      {:error, reason} ->
        Logger.warning(
          "Assistant: pipeline #{inspect(wanted)} not found for a card: #{inspect(reason, limit: 5)}"
        )

        :error
    end
  end

  @doc """
  The card's line for a save's `tests`: their names, and that the save
  waits for them; nil without tests.
  """
  @spec tests_line(term()) :: String.t() | nil
  def tests_line(tests) when is_binary(tests) and tests != "" do
    case test_names(tests) do
      [] -> "Saved only if its tests and the stored ones pass"
      names -> "Saved only if these tests pass, with the stored ones: " <> Enum.join(names, ", ")
    end
  end

  def tests_line(_tests), do: nil

  defp test_names(tests) do
    for line <- String.split(tests, "\n"),
        [_, name] <- [Regex.run(@test_name, line)],
        do: String.trim(name, "\"")
  end

  @doc """
  The lines that differ between `old` and `new`, as hunks of
  `"old_string"` and `"new_string"`, each led by the unchanged line before
  it; at most #{@max_hunks}, the last saying how many more there are.
  """
  @spec hunks(String.t(), String.t()) :: [map()]
  def hunks(old, new) do
    old
    |> lines()
    |> List.myers_difference(lines(new))
    |> collect(nil, [])
    |> Enum.reverse()
    |> cap()
  end

  defp change(_old, text) when not is_binary(text), do: nil

  defp change(old, text) do
    case hunks(old, text) do
      [] -> nil
      hunks -> %{edits: hunks}
    end
  end

  defp content(text) when is_binary(text) and text != "", do: %{content: text}
  defp content(_text), do: nil

  defp lines(text), do: String.split(String.trim_trailing(text, "\n"), "\n")

  # `last` is the unchanged line before the hunk being built; a hunk is
  # closed by the next unchanged run.
  defp collect([], _last, acc), do: acc

  defp collect([{:eq, lines} | rest], _last, acc), do: collect(rest, List.last(lines), acc)

  defp collect([{op, _lines} | _] = diff, last, acc) when op in [:del, :ins] do
    {changed, rest} = Enum.split_while(diff, fn {op, _} -> op != :eq end)
    removed = for {:del, lines} <- changed, line <- lines, do: line
    added = for {:ins, lines} <- changed, line <- lines, do: line
    context = if last, do: [last], else: []

    hunk = %{
      "old_string" => Enum.join(context ++ removed, "\n"),
      "new_string" => Enum.join(context ++ added, "\n")
    }

    collect(rest, nil, [hunk | acc])
  end

  defp cap(hunks) when length(hunks) <= @max_hunks, do: hunks

  defp cap(hunks) do
    {shown, rest} = Enum.split(hunks, @max_hunks)
    more = "… #{length(rest)} more changes"
    shown ++ [%{"old_string" => more, "new_string" => more}]
  end

  defp stored(tenant_id, id) do
    with {:ok, %Pipeline{} = pipeline} <-
           Ash.get(Pipeline, id, tenant: tenant_id, actor: SystemActor.new()),
         {:ok, names} <- names(tenant_id) do
      {:ok, pipeline, names}
    else
      {:error, error} ->
        Logger.warning(
          "Assistant: pipeline #{id} not read for its save card: #{inspect(error, limit: 5)}"
        )

        :error
    end
  end

  defp names(tenant_id) do
    with {:ok, pipelines} <-
           Pipeline
           |> Ash.Query.select([:id, :name])
           |> Ash.read(tenant: tenant_id, actor: SystemActor.new()),
         do: {:ok, Map.new(pipelines, &{to_string(&1.id), &1.name})}
  end
end
