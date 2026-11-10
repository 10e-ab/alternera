defmodule AlterneraProxy.Pipelines.Explore.ExecutionCosts do
  @moduledoc """
  What each of a tenant's pipelines cost over a window, summed from its
  matched pipeline executions (`pipeline_executions`, by the tenant's
  index on its time-ordered id): the performance tools' ranking when the
  pipeline metrics (`Telemetry.PipelineMetricSnapshot`) have nothing,
  because metrics are off or not licensed.

  Executions may be sampled when they are written, so the counts are of
  the executions written, not of every exchange matched.
  """

  import Ecto.Query

  require Logger

  alias AlterneraProxy.Partition.UUIDv7
  alias AlterneraProxy.Repo

  @doc """
  One map per pipeline with a matched execution since `from`:
  `pipeline_id`, `executions`, `failed`, `reductions_total`,
  `reductions_avg`, `reductions_max`, `step_time_avg_us`,
  `step_time_max_us`.
  """
  @spec by_pipeline(String.t(), DateTime.t()) :: {:ok, [map()]} | {:error, String.t()}
  def by_pipeline(tenant_id, from) do
    {:ok, tenant} = Ecto.UUID.dump(tenant_id)
    {:ok, floor} = from |> UUIDv7.from_datetime() |> Ecto.UUID.dump()

    query =
      from e in "pipeline_executions",
        where: e.tenant_id == ^tenant and e.id >= ^floor and e.conditions_matched == true,
        group_by: e.pipeline_id,
        select: %{
          pipeline_id: e.pipeline_id,
          executions: count(e.id),
          failed: filter(count(e.id), e.success == false),
          reductions_total: sum(e.reductions),
          reductions_avg: avg(e.reductions),
          reductions_max: max(e.reductions),
          step_time_avg_us: avg(e.step_time_us),
          step_time_max_us: max(e.step_time_us)
        }

    {:ok,
     for row <- Repo.all(query) do
       row
       |> Map.update!(:pipeline_id, &Ecto.UUID.load!/1)
       |> Map.new(fn {key, value} -> {key, number(value)} end)
     end}
  rescue
    error ->
      Logger.error("Reading the pipeline executions' costs failed: #{Exception.message(error)}")
      {:error, "The pipeline executions could not be read"}
  end

  defp number(%Decimal{} = value), do: value |> Decimal.round() |> Decimal.to_integer()
  defp number(value) when is_float(value), do: round(value)
  defp number(nil), do: 0
  defp number(value), do: value
end
