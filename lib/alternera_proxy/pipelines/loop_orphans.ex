defmodule AlterneraProxy.Pipelines.LoopOrphans do
  @moduledoc """
  The private pipelines **Make it a pipeline** made for a draft that was
  then discarded. That action saves the pipeline at once, for the draft's
  For each to call, so a discard would leave it behind, called by nothing.

  `clear/2` deletes one only when all of it holds: it carries `label/0`, so
  the action made it; it was never changed since; and no stored pipeline
  calls it (`Pipelines.Callers`). A pipeline in doubt stays: a failed check
  is logged and deletes nothing.
  """

  require Ash.Query
  require Logger

  alias AlterneraProxy.Pipelines.Callers
  alias AlterneraProxy.Pipelines.Flow
  alias AlterneraProxy.Pipelines.Node
  alias AlterneraProxy.Pipelines.Pipeline
  alias AlterneraProxy.SystemActor

  @label_key "made-from"
  @label_value "for-each"

  @doc "The label Make it a pipeline puts on what it makes."
  @spec label() :: %{String.t() => String.t()}
  def label, do: %{@label_key => @label_value}

  @doc "Deletes the unused pipelines the For each steps of `document` were pointed at."
  @spec clear(map() | nil, term()) :: :ok
  def clear(document, tenant_id) when is_map(document) do
    case targets(document) do
      [] -> :ok
      ids -> ids |> read(tenant_id) |> Enum.each(&clear_one(&1, tenant_id))
    end
  end

  def clear(_document, _tenant_id), do: :ok

  defp targets(document) do
    Flow.names()
    |> Enum.flat_map(&Node.steps_in(List.wrap(document[&1])))
    |> Enum.filter(&(Node.step_kind(&1) == "for_each"))
    |> Enum.map(&get_in(&1, ["settings", "pipeline_id"]))
    |> Enum.filter(&match?({:ok, _uuid}, Ecto.UUID.cast(&1 || "")))
    |> Enum.uniq()
  end

  defp read(ids, tenant_id) do
    Pipeline
    |> Ash.Query.filter(id in ^ids and private == true)
    |> Ash.read(actor: SystemActor.new(), tenant: tenant_id, authorize?: false)
    |> case do
      {:ok, pipelines} ->
        Enum.filter(pipelines, &made_and_unchanged?/1)

      {:error, error} ->
        Logger.error("Could not read the pipelines of a discarded draft: #{inspect(error)}")
        []
    end
  end

  defp made_and_unchanged?(pipeline) do
    (pipeline.labels || %{})[@label_key] == @label_value and
      DateTime.compare(pipeline.updated_at, pipeline.inserted_at) == :eq
  end

  defp clear_one(pipeline, tenant_id) do
    case Callers.passed_inputs(pipeline) do
      {:ok, %{callers: 0, unknown?: false}} ->
        destroy(pipeline, tenant_id)

      {:ok, _called} ->
        :ok

      {:error, error} ->
        Logger.error("Could not read the callers of #{pipeline.id}: #{inspect(error)}")
    end
  end

  defp destroy(pipeline, tenant_id) do
    case Ash.destroy(pipeline, actor: SystemActor.new(), tenant: tenant_id, authorize?: false) do
      :ok ->
        Logger.info("Deleted #{pipeline.name}: made for a draft that was discarded")

      {:error, error} ->
        Logger.error("Could not delete unused pipeline #{pipeline.id}: #{inspect(error)}")
    end
  end
end
