defmodule AlterneraProxy.Assistant.PipelineSaveCard do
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
  """

  require Logger

  alias AlterneraProxy.ExportImport.PipelineText
  alias AlterneraProxy.Pipelines.Pipeline
  alias AlterneraProxy.SystemActor

  @max_hunks 12

  @doc """
  `{title, target, change}` for a card over `args`, the call's arguments,
  in `tenant_id`. `change` is `%{edits: [%{"old_string", "new_string"}]}`,
  `%{content: text}` for a new pipeline, or nil when there is nothing to
  show.
  """
  @spec details(String.t(), map()) :: {String.t(), String.t() | nil, map() | nil}
  def details(tenant_id, %{"pipeline_id" => id} = args) when is_binary(id) and id != "" do
    text = args["text"]

    case stored(tenant_id, id) do
      {:ok, pipeline, names} ->
        old = pipeline |> Map.from_struct() |> PipelineText.render(names)
        {"Save pipeline " <> pipeline.name, nil, change(old, text)}

      :error ->
        {"Save pipeline text", "pipeline_id: " <> id, content(text)}
    end
  end

  def details(_tenant_id, args), do: {"Create a pipeline", nil, content(args["text"])}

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
         {:ok, pipelines} <-
           Pipeline
           |> Ash.Query.select([:id, :name])
           |> Ash.read(tenant: tenant_id, actor: SystemActor.new()) do
      {:ok, pipeline, Map.new(pipelines, &{to_string(&1.id), &1.name})}
    else
      {:error, error} ->
        Logger.warning(
          "Assistant: pipeline #{id} not read for its save card: #{inspect(error, limit: 5)}"
        )

        :error
    end
  end
end
