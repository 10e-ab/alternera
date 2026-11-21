defmodule AlterneraProxy.Pipelines.LoopOrphans do
  @moduledoc """
  The private pipelines **Make it a pipeline** made for a draft that was
  then discarded. That action saves the pipeline at once, for the draft's
  For each to call or its Async to start, so a discard would leave it
  behind, used by nothing.

  `clear/3` deletes one only when all of it holds: it carries `label/1`,
  so the action made it; it was made after the round being dropped began
  (`made_after`, `Editing.DraftDiff.round_started_at/2`), so this round's
  action made it, not an earlier round's that a step of this one was
  pointed at; it was never changed since; and no stored pipeline calls it
  (`Pipelines.Callers`). A pipeline in doubt stays: a failed check is
  logged and deletes nothing.
  """

  require Ash.Query
  require Logger

  alias AlterneraProxy.Pipelines.Callers
  alias AlterneraProxy.Pipelines.Flow
  alias AlterneraProxy.Pipelines.Node
  alias AlterneraProxy.Pipelines.Pipeline
  alias AlterneraProxy.SystemActor

  @label_key "made-from"
  # The step kinds Make it a pipeline is on, and the label value each puts.
  @label_values %{"for_each" => "for-each", "async" => "async"}
  @kinds Map.keys(@label_values)

  @doc """
  The label Make it a pipeline puts on what it makes from a step of `kind`
  (`"for_each"`, the default, or `"async"`).
  """
  @spec label(String.t()) :: %{String.t() => String.t()}
  def label(kind \\ "for_each") when is_map_key(@label_values, kind),
    do: %{@label_key => Map.fetch!(@label_values, kind)}

  @doc """
  Deletes the unused pipelines the For each and Async steps of `document`
  were pointed at, of those made after `made_after` (the start of the round
  being dropped; nil for no limit).
  """
  @spec clear(map() | nil, term(), made_after: DateTime.t() | nil) :: :ok
  def clear(document, tenant_id, opts \\ [])

  def clear(document, tenant_id, opts) when is_map(document) do
    made_after = Keyword.get(opts, :made_after)

    case targets(document) do
      [] ->
        :ok

      ids ->
        ids
        |> read(tenant_id)
        |> Enum.filter(&made_after?(&1, made_after))
        |> Enum.each(&clear_one(&1, tenant_id))
    end
  end

  def clear(_document, _tenant_id, _opts), do: :ok

  defp made_after?(_pipeline, nil), do: true

  defp made_after?(pipeline, %DateTime{} = since),
    do: DateTime.compare(pipeline.inserted_at, since) != :lt

  defp targets(document) do
    Flow.names()
    |> Enum.flat_map(&Node.steps_in(List.wrap(document[&1])))
    |> Enum.filter(&(Node.step_kind(&1) in @kinds))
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
    (pipeline.labels || %{})[@label_key] in Map.values(@label_values) and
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
        Logger.info(
          "Deleted #{pipeline.name}: made for draft changes that were dropped (discard or Take theirs)"
        )

      {:error, error} ->
        Logger.error("Could not delete unused pipeline #{pipeline.id}: #{inspect(error)}")
    end
  end
end
