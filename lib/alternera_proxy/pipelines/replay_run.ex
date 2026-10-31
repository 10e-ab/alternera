defmodule AlterneraProxy.Pipelines.ReplayRun do
  @moduledoc """
  What a replay made from a pipeline's page did: the exchange it was recorded
  as and whether that pipeline ran on it.

  `Proxy.ReplayExecutor` answers with the response, not with what it was
  recorded as, and the exchange and its executions reach the database by two
  buffers (`Proxy.ExchangeBuffer`, `Pipelines.ExecutionBuffer`) after the
  response. So `find/5` follows the replay's trace, reading every
  `:interval_ms` for up to `:wait_ms`: the exchange first, then the
  pipeline's execution on it. A pipeline with no execution there by the end
  did not run, as when an edited path stopped matching.

  The trace's exchange is its newest with no parent: an auth-profile token
  fetch shares the trace and comes first, a pipeline's calls are children.

  `mark/3` writes the execution the replay came from in the exchange's
  `metadata` (`replay_of`), which the flow's Executions reads. No exchange is
  found for a replay that was not recorded.
  """

  require Ash.Query
  require Logger

  alias AlterneraProxy.Pipelines.ExchangeExecutions
  alias AlterneraProxy.Proxy.HttpExchange
  alias AlterneraProxy.Proxy.TrafficQuery
  alias AlterneraProxy.Repo

  @default_wait_ms 3_000
  @default_interval_ms 150

  @type found ::
          {:ran, %{exchange_id: String.t(), execution: struct(), others: [struct()]}}
          | {:not_run, %{exchange_id: String.t(), others: [struct()]}}
          | :not_found

  @doc """
  The run of the replay in `trace_id`, for the pipeline `pipeline_id`, read
  as `actor` in `tenant_id`. `others` are the other pipelines' executions on
  the exchange.
  """
  @spec find(String.t(), String.t(), term(), String.t(), keyword()) :: found()
  def find(trace_id, pipeline_id, actor, tenant_id, opts \\ []) do
    wait_ms = Keyword.get(opts, :wait_ms, @default_wait_ms)
    interval_ms = Keyword.get(opts, :interval_ms, @default_interval_ms)
    deadline = System.monotonic_time(:millisecond) + wait_ms

    poll(%{
      trace_id: trace_id,
      pipeline_id: to_string(pipeline_id),
      actor: actor,
      tenant_id: tenant_id,
      interval_ms: interval_ms,
      deadline: deadline
    })
  end

  defp poll(args) do
    case read(args) do
      {:ran, _run} = ran ->
        ran

      seen ->
        if System.monotonic_time(:millisecond) >= args.deadline do
          seen
        else
          Process.sleep(args.interval_ms)
          poll(args)
        end
    end
  end

  defp read(args) do
    with {:ok, exchange_id} <- exchange_id(args),
         {:ok, %{executions: executions}} <-
           ExchangeExecutions.load(exchange_id, args.actor, args.tenant_id) do
      {own, others} =
        Enum.split_with(executions, &(to_string(&1.pipeline_id) == args.pipeline_id))

      case own do
        [execution | _] ->
          {:ran, %{exchange_id: exchange_id, execution: execution, others: others}}

        [] ->
          {:not_run, %{exchange_id: exchange_id, others: others}}
      end
    else
      _none_or_logged -> :not_found
    end
  end

  defp exchange_id(%{trace_id: trace_id} = args) do
    HttpExchange
    |> Ash.Query.filter(
      trace_id == ^trace_id and is_nil(parent_exchange_id) and
        id >= ^TrafficQuery.id_floor_for(trace_id)
    )
    |> Ash.Query.select([:id])
    |> Ash.Query.sort(id: :desc)
    |> Ash.Query.limit(1)
    |> Ash.read(actor: args.actor, tenant: args.tenant_id)
    |> case do
      {:ok, [%{id: id}]} ->
        {:ok, id}

      {:ok, []} ->
        :none

      {:error, error} ->
        Logger.error("Replay run: exchange of trace #{trace_id} not read: #{inspect(error)}")
        :none
    end
  end

  @doc "Records on `exchange_id` that it replays `source_exchange_id`."
  @spec mark(String.t(), String.t(), String.t()) :: :ok | :error
  def mark(exchange_id, source_exchange_id, tenant_id) do
    Repo.query(
      "UPDATE http_exchanges SET metadata = metadata || $1 WHERE tenant_id = $2 AND id = $3",
      [
        %{"replay_of" => source_exchange_id},
        Ecto.UUID.dump!(tenant_id),
        Ecto.UUID.dump!(exchange_id)
      ]
    )
    |> case do
      {:ok, _result} ->
        :ok

      {:error, error} ->
        Logger.error("Replay run: exchange #{exchange_id} not marked: #{inspect(error)}")
        :error
    end
  end
end
