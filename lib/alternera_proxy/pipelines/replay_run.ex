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

  The replay's exchange is the one in the trace, with no parent, that the
  pipeline ran on. A token fetch has no parent and shares the trace, before
  the replay (an auth profile's) or after it (a pipeline step's), so order
  does not tell them apart; a pipeline's calls are children. A pipeline that
  did not run is reported on the exchange others ran on, else the newest.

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
  # The replay and the token fetches around it.
  @exchanges_read 5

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
    with {:ok, exchange_ids} <- exchange_ids(args),
         {:ok, reads} <- read_executions(exchange_ids, args) do
      case Enum.find_value(reads, &own_run(&1, args)) do
        nil -> not_run(reads)
        ran -> ran
      end
    else
      _none_or_logged -> :not_found
    end
  end

  defp read_executions(exchange_ids, args) do
    Enum.reduce_while(exchange_ids, {:ok, []}, fn exchange_id, {:ok, reads} ->
      case ExchangeExecutions.load(exchange_id, args.actor, args.tenant_id) do
        {:ok, %{executions: executions}} ->
          {:cont, {:ok, reads ++ [{exchange_id, executions}]}}

        {:error, _logged} = error ->
          {:halt, error}
      end
    end)
  end

  defp own_run({exchange_id, executions}, args) do
    case Enum.split_with(executions, &(to_string(&1.pipeline_id) == args.pipeline_id)) do
      {[execution | _], others} ->
        {:ran, %{exchange_id: exchange_id, execution: execution, others: others}}

      {[], _others} ->
        nil
    end
  end

  # Nothing of the pipeline's: the exchange other pipelines ran on, which a
  # token fetch is not, else the newest.
  defp not_run([{newest, _none} | _rest] = reads) do
    {exchange_id, others} =
      Enum.find(reads, {newest, []}, fn {_exchange_id, executions} -> executions != [] end)

    {:not_run, %{exchange_id: exchange_id, others: others}}
  end

  defp exchange_ids(%{trace_id: trace_id} = args) do
    HttpExchange
    |> Ash.Query.filter(
      trace_id == ^trace_id and is_nil(parent_exchange_id) and
        id >= ^TrafficQuery.id_floor_for(trace_id)
    )
    |> Ash.Query.select([:id])
    |> Ash.Query.sort(id: :desc)
    |> Ash.Query.limit(@exchanges_read)
    |> Ash.read(actor: args.actor, tenant: args.tenant_id)
    |> case do
      {:ok, []} ->
        :none

      {:ok, exchanges} ->
        {:ok, Enum.map(exchanges, & &1.id)}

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
