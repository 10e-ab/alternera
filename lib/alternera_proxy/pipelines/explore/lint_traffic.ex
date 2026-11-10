defmodule AlterneraProxy.Pipelines.Explore.LintTraffic do
  @moduledoc """
  What `Explore.Lint`'s traffic checks read (`:traffic`), for the last
  `days` days of a tenant:

    * `matched`: the exchanges each pipeline matched, summed from the
      pipeline metrics (`Telemetry.PipelineMetricSnapshot`, one row per
      pipeline and node per minute, read by the tenant's index on its
      time-ordered id). Nil when the tenant has no snapshot in the window
      (metrics off or kept for less), so no pipeline reads as idle for
      lack of metrics.
    * `sampled`: from the tenant's newest #{2_000} pipeline executions in
      the window, each pipeline's count and the ids of the steps that ran
      (an outcome other than skipped or disabled, at any depth of the
      execution's `summary.steps`). Executions may be sampled when they are
      written, so a step none of them ran may still run sometimes.
  """

  import Ecto.Query

  require Ash.Query
  require Logger

  alias AlterneraProxy.Partition.UUIDv7
  alias AlterneraProxy.Pipelines.PipelineExecution
  alias AlterneraProxy.Repo

  @sample 2_000
  @not_run ["skipped", "disabled"]

  @doc "The traffic of `tenant_id` in the last `days` days, read as `actor`."
  @spec load(String.t(), term(), pos_integer()) :: {:ok, map()} | {:error, String.t()}
  def load(tenant_id, actor, days) do
    floor = DateTime.utc_now() |> DateTime.add(-days, :day) |> UUIDv7.from_datetime()

    with {:ok, matched} <- matched(tenant_id, floor),
         {:ok, sampled} <- sampled(tenant_id, actor, floor) do
      {:ok, %{days: days, matched: matched, sampled: sampled}}
    end
  end

  defp matched(tenant_id, floor) do
    {:ok, tenant} = Ecto.UUID.dump(tenant_id)
    {:ok, floor} = Ecto.UUID.dump(floor)

    query =
      from s in "pipeline_metric_snapshots",
        where: s.tenant_id == ^tenant and s.id >= ^floor,
        group_by: s.pipeline_id,
        select: {s.pipeline_id, sum(s.matched)}

    case Repo.all(query) do
      [] -> {:ok, nil}
      rows -> {:ok, Map.new(rows, fn {id, sum} -> {Ecto.UUID.load!(id), to_integer(sum)} end)}
    end
  rescue
    error ->
      Logger.error("Lint: reading the pipeline metrics failed: #{Exception.message(error)}")
      {:error, "The pipeline metrics could not be read"}
  end

  defp to_integer(%Decimal{} = value), do: Decimal.to_integer(value)
  defp to_integer(value) when is_integer(value), do: value
  defp to_integer(_none), do: 0

  defp sampled(tenant_id, actor, floor) do
    PipelineExecution
    |> Ash.Query.filter(id >= ^floor)
    |> Ash.Query.sort(id: :desc)
    |> Ash.Query.limit(@sample)
    |> Ash.Query.select([:id, :pipeline_id, :summary])
    |> Ash.read(actor: actor, tenant: tenant_id)
    |> case do
      {:ok, executions} ->
        {:ok,
         executions
         |> Enum.group_by(&to_string(&1.pipeline_id))
         |> Map.new(fn {id, rows} ->
           {id, {length(rows), rows |> Enum.flat_map(&ran(steps(&1.summary))) |> MapSet.new()}}
         end)}

      {:error, error} ->
        Logger.error("Lint: reading the pipeline executions failed: #{inspect(error)}")
        {:error, "The pipeline executions could not be read"}
    end
  end

  defp steps(%{} = summary), do: Map.get(summary, "steps") || Map.get(summary, :steps) || []
  defp steps(_summary), do: []

  # The ids of the entries that ran, containers' inner steps included.
  defp ran(entries) when is_list(entries) do
    Enum.flat_map(entries, fn
      %{} = entry ->
        own =
          case {field(entry, "id"), field(entry, "outcome")} do
            {id, outcome} when is_binary(id) and outcome not in @not_run -> [id]
            _other -> []
          end

        own ++ ran(field(entry, "steps"))

      _other ->
        []
    end)
  end

  defp ran(_other), do: []

  defp field(map, key), do: Map.get(map, key) || Map.get(map, String.to_existing_atom(key))
end
