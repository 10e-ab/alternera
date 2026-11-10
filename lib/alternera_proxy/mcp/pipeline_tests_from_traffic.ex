defmodule AlterneraProxy.Mcp.PipelineTestsFromTraffic do
  @moduledoc """
  Pipeline tests made from recorded traffic for pipelines that have none
  (`create_pipeline_tests_from_traffic`): for each pipeline named, or
  else each one `lint_pipelines`' `untested` check finds, the newest
  exchanges it matched (`Mcp.PipelineReplay.exchange_ids/3`) are tried in
  turn as `create_pipeline_test` saves one
  (`Testing.PipelineTestApi.create_from_exchange/2`, built by
  `Testing.PipelineTestFromExchange`) until `per_pipeline` tests are
  saved. An exchange the save refuses (not complete, no final status, cut
  short, the pipeline no longer applies) is passed over; a pipeline with
  no exchange that takes is listed under `skipped`, with the last reason.

  The answer names each test and its exchange, never a recorded value:
  `get_pipeline_test` shows a test.
  """

  require Logger

  alias AlterneraProxy.Mcp.ErrorLog
  alias AlterneraProxy.Mcp.PipelineExploreTools
  alias AlterneraProxy.Mcp.PipelineReplay
  alias AlterneraProxy.Pipelines.Explore
  alias AlterneraProxy.Pipelines.Pipeline
  alias AlterneraProxy.Testing.PipelineTestApi

  @tried 10
  @max_pipelines 50

  @doc "`{:ok, %{created, skipped}}` or `{:error, message}`."
  @spec create(map(), map()) :: {:ok, map()} | {:error, String.t()}
  def create(arguments, context) do
    per = arguments[:per_pipeline] || 1

    with {:ok, pipelines} <- read_pipelines(context),
         {:ok, targets} <- targets(arguments[:pipelines], pipelines, context) do
      rows = Enum.map(targets, &one(&1, per, context))

      {:ok,
       %{
         created: for({:created, tests} <- rows, test <- tests, do: test),
         skipped: for({:skipped, row} <- rows, do: row)
       }
       |> note_cap(length(targets))}
    end
  end

  defp note_cap(result, @max_pipelines),
    do: Map.put(result, :note, "At most #{@max_pipelines} pipelines a call: call again for more")

  defp note_cap(result, _count), do: result

  # The pipelines named, or the enabled public ones without tests.
  defp targets(names, pipelines, _context) when is_list(names) and names != [] do
    names
    |> Enum.map(&Explore.find_pipeline(pipelines, &1))
    |> Enum.reduce_while({:ok, []}, fn
      {:ok, pipeline}, {:ok, acc} -> {:cont, {:ok, [pipeline | acc]}}
      {:error, message}, _acc -> {:halt, {:error, message}}
    end)
    |> case do
      {:ok, found} ->
        {:ok, found |> Enum.reverse() |> Enum.uniq_by(& &1.id) |> Enum.take(@max_pipelines)}

      error ->
        error
    end
  end

  defp targets(_none, pipelines, context) do
    case PipelineExploreTools.lint(%{checks: ["untested"]}, context) do
      {:ok, %{findings: findings}} ->
        names = MapSet.new(findings, & &1.pipeline)

        {:ok,
         pipelines |> Enum.filter(&MapSet.member?(names, &1.name)) |> Enum.take(@max_pipelines)}

      {:error, message} ->
        {:error, "Lint could not run: #{inspect(message)}"}
    end
  end

  defp one(pipeline, per, context) do
    pipeline
    |> PipelineReplay.exchange_ids(@tried, context)
    |> Enum.reduce_while({[], nil}, fn exchange_id, {made, _last} ->
      case PipelineTestApi.create_from_exchange(
             %{exchange_id: exchange_id, pipeline_id: to_string(pipeline.id)},
             context
           ) do
        {:ok, test} ->
          made = [
            %{
              pipeline: pipeline.name,
              test_id: test["id"],
              name: test["name"],
              exchange_id: exchange_id
            }
            | made
          ]

          if length(made) >= per, do: {:halt, {made, nil}}, else: {:cont, {made, nil}}

        {:error, error} ->
          Logger.warning(
            "Test from traffic: exchange #{exchange_id} for #{pipeline.name} refused: " <>
              message(error)
          )

          {:cont, {made, message(error)}}
      end
    end)
    |> case do
      {[], reason} ->
        {:skipped,
         %{
           pipeline: pipeline.name,
           reason: reason || "No recorded exchange in the traffic window ran it"
         }}

      {made, _reason} ->
        {:created, Enum.reverse(made)}
    end
  end

  defp message(%{__exception__: true} = error), do: Exception.message(error)
  defp message(error), do: inspect(error)

  defp read_pipelines(context) do
    case Ash.read(Pipeline, actor: Map.get(context, :actor), tenant: context.tenant) do
      {:ok, pipelines} ->
        {:ok, pipelines}

      {:error, error} ->
        ErrorLog.log("read the pipelines to test from traffic", error)
        {:error, "Could not read the pipelines: #{inspect(error)}"}
    end
  end
end
