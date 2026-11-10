defmodule AlterneraProxy.Mcp.PipelineReplace do
  @moduledoc """
  Search and replace over the YAML text of the tenant's pipelines
  (`replace_in_pipelines`): `grep_pipelines`' pattern, per line, with a
  replacement, giving a change set (`Mcp.PipelineChangeSet`) that is
  checked, tests and all, before anything is saved. A moved upstream host,
  a renamed header, one setting changed everywhere.

  The pattern is compiled as grep compiles it (`Explore.Grep.compile/2`)
  and replaced under the regex engine's match limit
  (`RegexCache.replace/3`); a replacement string refers to groups as
  `\\\\1`, and with `literal: true` it is put in as written.
  """

  alias AlterneraProxy.ExportImport.PipelineText
  alias AlterneraProxy.Mcp.ErrorLog
  alias AlterneraProxy.Pipelines.Explore
  alias AlterneraProxy.Pipelines.Explore.Grep
  alias AlterneraProxy.Pipelines.Pipeline
  alias AlterneraProxy.RegexCache

  @doc """
  The change set replacing `pattern` with `replacement` in the pipelines
  the filters (`pipeline`, `private`, `enabled`) keep: `{:ok, %{changes,
  pipelines}}`, each pipeline with how many lines changed, or `{:error,
  message}`.
  """
  @spec plan(map(), map()) :: {:ok, map()} | {:error, String.t()}
  def plan(arguments, context) do
    literal? = arguments[:literal] == true

    with {:ok, regex} <-
           Grep.compile(arguments[:pattern] || "",
             literal: literal?,
             case_sensitive: arguments[:case_sensitive]
           ),
         {:ok, replacement} <- replacement(arguments[:replacement], literal?),
         {:ok, pipelines} <- read_pipelines(context),
         {:ok, kept} <- keep(pipelines, arguments) do
      names = Map.new(pipelines, &{to_string(&1.id), &1.name})

      kept
      |> Enum.map(&replace_in(&1, regex, replacement, names))
      |> collect(arguments[:pattern])
    end
  end

  defp replacement(nil, _literal?), do: {:error, "Give replacement (\"\" removes the matches)"}
  defp replacement("", _literal?), do: {:ok, ""}
  defp replacement(text, true) when is_binary(text), do: {:ok, fn _match -> text end}
  defp replacement(text, false) when is_binary(text), do: {:ok, text}

  defp keep(pipelines, arguments) do
    pipelines =
      pipelines
      |> keep_if(arguments[:private], &(&1.private == arguments[:private]))
      |> keep_if(arguments[:enabled], &(&1.enabled == arguments[:enabled]))

    case arguments[:pipeline] do
      blank when blank in [nil, ""] ->
        {:ok, pipelines}

      name ->
        with {:ok, pipeline} <- Explore.find_pipeline(pipelines, name), do: {:ok, [pipeline]}
    end
  end

  defp keep_if(pipelines, nil, _keep?), do: pipelines
  defp keep_if(pipelines, _value, keep?), do: Enum.filter(pipelines, keep?)

  defp replace_in(pipeline, regex, replacement, names) do
    text = pipeline |> Map.from_struct() |> PipelineText.render(names)
    lines = String.split(text, "\n")

    lines
    |> Enum.reduce_while({:ok, [], 0}, fn line, {:ok, acc, count} ->
      case RegexCache.replace(regex, line, replacement) do
        {:ok, ^line} -> {:cont, {:ok, [line | acc], count}}
        {:ok, changed} -> {:cont, {:ok, [changed | acc], count + 1}}
        {:error, reason} -> {:halt, {:error, pipeline.name, reason}}
      end
    end)
    |> case do
      {:ok, _lines, 0} ->
        :unchanged

      {:ok, changed, count} ->
        {:changed,
         %{
           pipeline: to_string(pipeline.id),
           text: changed |> Enum.reverse() |> Enum.join("\n"),
           expected_updated_at: pipeline.updated_at
         }, %{pipeline: pipeline.name, lines_changed: count}}

      {:error, name, reason} ->
        {:error, "#{name}: the pattern ran past the match limit (#{inspect(reason)})"}
    end
  end

  defp collect(results, pattern) do
    case for({:error, message} <- results, do: message) do
      [] ->
        case for({:changed, change, summary} <- results, do: {change, summary}) do
          [] ->
            {:error, "No pipeline's text matches #{inspect(pattern)}: nothing to replace"}

          changed ->
            {:ok,
             %{
               changes: Enum.map(changed, &elem(&1, 0)),
               pipelines: Enum.map(changed, &elem(&1, 1))
             }}
        end

      errors ->
        {:error, Enum.join(errors, "\n")}
    end
  end

  defp read_pipelines(context) do
    Pipeline
    |> Ash.Query.sort(name: :asc)
    |> Ash.read(actor: Map.get(context, :actor), tenant: context.tenant)
    |> case do
      {:ok, pipelines} ->
        {:ok, pipelines}

      {:error, error} ->
        ErrorLog.log("read the pipelines to replace in", error)
        {:error, "Could not read the pipelines: #{inspect(error)}"}
    end
  end
end
