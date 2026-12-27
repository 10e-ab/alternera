defmodule Alternera.Pipelines.ExchangeExecutions do
  @moduledoc """
  Everything the Pipeline Executions modal reads for one recorded exchange:
  the exchange itself and the execution of every pipeline its request went
  through, as the viewer may read them. The rows of the pipelines those
  called (`PipelineExecution.called?/1`) are left out: what a called
  pipeline did is under the Call step in its caller's.

  The executions come in the order their pipelines ran (`in_chain_order/1`),
  each with its pipeline loaded; a pipeline deleted since keeps the name its
  versions last recorded, and a Call step's called pipeline is named as it
  is now (`DeletedNames.put_on_executions/2`). The usage plan the exchange
  was counted against is named for the details
  (`Proxy.RecordedClient.put_plan_names/2`).

  The exchange is read apart from its executions because the two are kept
  for different times (`http_exchanges_retention`,
  `pipeline_executions_retention`): an exchange no longer stored still has
  executions to list, and the modal then says its changes are gone.

  What the pipelines changed on the exchange is built from this answer by
  the web layer (`AlterneraWeb.Components.ExchangeChanges.from_read/4`).
  """

  require Ash.Query
  require Logger

  alias Alternera.Pipelines.DeletedNames
  alias Alternera.Pipelines.ExchangeSnapshot
  alias Alternera.Pipelines.Pipeline
  alias Alternera.Pipelines.PipelineExecution
  alias Alternera.Proxy.HttpExchange
  alias Alternera.Proxy.RecordedClient
  alias Alternera.Proxy.TrafficQuery

  @typedoc """
  The exchange as read: the record, `:gone` when it is not stored (or not
  one the viewer may read in the tenant), `:error` when the read failed.
  """
  @type exchange_read :: struct() | :gone | :error

  @type t :: %{
          exchange_id: String.t(),
          exchange: exchange_read(),
          executions: [struct()]
        }

  @doc """
  The exchange `exchange_id` and its executions, read as `actor` in
  `tenant_id`. `{:error, error}` when the executions cannot be read; a
  failed read of the exchange alone is logged and answered as `:error`.
  """
  @spec load(String.t(), term(), String.t()) :: {:ok, t()} | {:error, term()}
  def load(exchange_id, actor, tenant_id) do
    with {:ok, executions} <- list(exchange_id, actor, tenant_id) do
      {:ok,
       %{
         exchange_id: exchange_id,
         exchange: read_exchange(exchange_id, actor, tenant_id),
         executions: executions
       }}
    end
  end

  @doc """
  `load/3` for a value from a URL, which must name a stored exchange the
  viewer may read with at least one execution. Anything else is refused,
  with the reason for the log only: what the viewer sees does not say
  whether an exchange of another tenant exists.
  """
  @spec load_from_param(term(), term(), String.t()) :: {:ok, t()} | {:refused, String.t()}
  def load_from_param(value, actor, tenant_id) do
    with {:ok, id} <- cast_id(value),
         {:ok, %{exchange: %HttpExchange{}, executions: [_ | _]} = read} <-
           load(id, actor, tenant_id) do
      {:ok, read}
    else
      {:refused, _reason} = refused -> refused
      {:ok, %{exchange: :gone}} -> {:refused, "not readable in tenant #{tenant_id}"}
      {:ok, %{exchange: :error}} -> {:refused, "the exchange could not be read"}
      {:ok, %{executions: []}} -> {:refused, "no pipeline ran on the exchange"}
      {:error, error} -> {:refused, "executions not readable (#{inspect(error)})"}
    end
  end

  @doc """
  An exchange's executions in the order their pipelines ran (the
  summary's `pipeline_order`). The rows of one exchange are often written
  in the same instant, so their timestamps do not order them.
  """
  @spec in_chain_order([map()]) :: [map()]
  def in_chain_order(executions), do: Enum.sort_by(executions, &pipeline_order/1)

  @doc """
  The executions of a pipeline's copy of its exchange
  (`ExchangeSnapshot.as_executions/1`) as `load/3` gives them, each with its
  pipeline as stored now: a pipeline is no traffic, and a preview runs the
  outer ones' steps. A pipeline deleted since keeps the name recorded.
  """
  @spec from_copy(map() | nil, term(), String.t()) :: [struct()]
  def from_copy(copy, actor, tenant_id) do
    copy
    |> ExchangeSnapshot.as_executions()
    |> PipelineExecution.matched()
    |> with_stored(actor, tenant_id)
  end

  # No executions (no copy, or one with none): no pipeline to read.
  defp with_stored([], _actor, _tenant_id), do: []

  defp with_stored(executions, actor, tenant_id) do
    ids = executions |> Enum.map(& &1.pipeline_id) |> Enum.uniq()

    stored =
      Pipeline
      |> Ash.Query.filter(id in ^ids)
      |> Ash.read(actor: actor, tenant: tenant_id)
      |> case do
        {:ok, pipelines} ->
          Map.new(pipelines, &{to_string(&1.id), &1})

        {:error, error} ->
          Logger.error(
            "Pipeline executions: failed to read the pipelines of a copy: #{inspect(error)}"
          )

          %{}
      end

    Enum.map(executions, fn execution ->
      %{execution | pipeline: Map.get(stored, execution.pipeline_id, execution.pipeline)}
    end)
  end

  @doc """
  The innermost pipeline of exchange `exchange_id`'s cascade that still
  exists, read as `actor` in `tenant_id`; nil when none does, when the
  exchange is not stored, or when a read failed (logged).

  `applied_pipeline_ids` is in the order the pipelines ran: the recorder maps
  the list the engine numbers `pipeline_order` over, so its last is the one
  `Runner.finish_cascade/2` takes for the innermost. Executions are kept for
  a time of their own, so this reads the exchange rather than them.
  """
  @spec innermost_pipeline(String.t(), term(), String.t()) :: struct() | nil
  def innermost_pipeline(exchange_id, actor, tenant_id) do
    case read_exchange(exchange_id, actor, tenant_id) do
      %HttpExchange{applied_pipeline_ids: [_ | _] = ids} ->
        last_stored(ids, exchange_id, actor, tenant_id)

      _no_pipelines_gone_or_logged ->
        nil
    end
  end

  defp last_stored(ids, exchange_id, actor, tenant_id) do
    Pipeline
    |> Ash.Query.filter(id in ^ids)
    |> Ash.read(actor: actor, tenant: tenant_id)
    |> case do
      {:ok, pipelines} ->
        stored = Map.new(pipelines, &{to_string(&1.id), &1})
        ids |> Enum.reverse() |> Enum.find_value(&Map.get(stored, to_string(&1)))

      {:error, error} ->
        Logger.error(
          "Pipeline executions: failed to read the pipelines of exchange #{exchange_id}: " <>
            inspect(error)
        )

        nil
    end
  end

  @doc """
  The pipelines whose draft ran on exchange `exchange_id`, called ones too
  (`called?`). An error is logged.
  """
  @spec drafted(String.t(), term(), String.t()) ::
          {:ok, [%{pipeline_id: String.t(), called?: boolean()}]} | {:error, term()}
  def drafted(exchange_id, actor, tenant_id) do
    PipelineExecution
    |> Ash.Query.filter(id >= ^TrafficQuery.id_floor_for(exchange_id))
    |> Ash.Query.filter(exchange_id == ^exchange_id and draft_run)
    |> Ash.Query.load(:called)
    |> Ash.read(actor: actor, tenant: tenant_id)
    |> case do
      {:ok, executions} ->
        {:ok, Enum.map(executions, &%{pipeline_id: &1.pipeline_id, called?: &1.called})}

      {:error, error} ->
        Logger.error("The drafts that ran on exchange #{exchange_id} not read: #{inspect(error)}")
        {:error, error}
    end
  end

  defp list(exchange_id, actor, tenant_id) do
    # `pipeline_executions` is partitioned: `exchange_id` alone cannot prune and is
    # refused by `RequireTimeRange`. An execution is written at or after its
    # exchange, so the exchange's own id is the floor.
    query =
      PipelineExecution
      |> Ash.Query.filter(id >= ^TrafficQuery.id_floor_for(exchange_id))
      |> Ash.Query.filter(exchange_id == ^exchange_id)
      # The pipelines the request went through: a called pipeline's run is
      # its caller's Call step's, nested there (`PipelineExecution.called?/1`).
      |> Ash.Query.filter(not called)
      |> Ash.Query.load(:pipeline)
      |> Ash.Query.sort(id: :asc)

    case Ash.read(query, actor: actor, tenant: tenant_id) do
      {:ok, executions} ->
        {:ok,
         executions
         |> in_chain_order()
         |> DeletedNames.put_on_executions(tenant_id)
         |> RecordedClient.put_plan_names(tenant_id)}

      {:error, error} ->
        Logger.error(
          "Pipeline executions: failed to read the executions of exchange #{exchange_id}: " <>
            inspect(error)
        )

        {:error, error}
    end
  end

  defp read_exchange(exchange_id, actor, tenant_id) do
    case Ash.get(HttpExchange, exchange_id, actor: actor, tenant: tenant_id) do
      {:ok, exchange} ->
        exchange

      {:error, error} ->
        if not_found?(error) do
          Logger.info("Pipeline executions: exchange #{exchange_id} is no longer stored")
          :gone
        else
          Logger.error(
            "Pipeline executions: failed to read exchange #{exchange_id}: #{inspect(error)}"
          )

          :error
        end
    end
  end

  defp cast_id(value) do
    case Ecto.UUID.cast(value) do
      {:ok, id} -> {:ok, id}
      :error -> {:refused, "not an exchange id"}
    end
  end

  defp not_found?(%Ash.Error.Query.NotFound{}), do: true
  defp not_found?(%{errors: errors}) when is_list(errors), do: Enum.any?(errors, &not_found?/1)
  defp not_found?(_error), do: false

  defp pipeline_order(execution) do
    case Map.get(execution, :summary) do
      %{} = summary ->
        case Map.get(summary, :pipeline_order) || Map.get(summary, "pipeline_order") do
          order when is_integer(order) -> order
          _ -> 0
        end

      _ ->
        0
    end
  end
end
