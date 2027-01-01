defmodule Alternera.PipelineExecutionHelpers do
  @moduledoc """
  Reads what a codec recorded on a tenant's pipeline execution, and how
  its exchange ended. Executions are written from an unlinked Task through
  the `:traffic_repo` app env, which the test config points at the
  sandboxed `Repo` (`Pipelines.Engine.traffic_repo/0`), so the read polls,
  for up to 8 s: under a loaded async phase that write can take seconds.

  An execution is written once its exchange's row is durable, so
  `await_exchange_row/1` comes first. A connection creating a partition
  (another run of the suite on the same database) locks `http_exchanges`:
  the exchange's insert waits for it, and a poll of `pipeline_executions`,
  which is not locked, ran out of time meanwhile. A read of `http_exchanges`
  waits for the same lock instead.
  """

  import ExUnit.Assertions, only: [flunk: 1]

  @doc """
  Waits until an exchange of the tenant's is recorded. The exchange is in
  `TrafficRepo`: a test module needs `@moduletag :use_traffic_repo`.
  """
  @spec await_exchange_row(String.t(), non_neg_integer()) :: :ok
  def await_exchange_row(tenant_id, attempts \\ 400) do
    result =
      Alternera.TrafficRepo.query(
        "SELECT 1 FROM http_exchanges WHERE tenant_id = $1 LIMIT 1",
        [Ecto.UUID.dump!(tenant_id)]
      )

    case result do
      {:ok, %{rows: [_exchange]}} ->
        :ok

      _ when attempts > 0 ->
        Process.sleep(20)
        await_exchange_row(tenant_id, attempts - 1)

      other ->
        flunk("no exchange recorded: #{inspect(other)}")
    end
  end

  @doc """
  The `summary` of the tenant's first pipeline execution whose summary
  says what became of `side`'s body (`summary.body.<side>`), and its
  `success` flag.
  """
  @spec await_body_outcome(String.t(), :request | :response, non_neg_integer()) ::
          {map(), map(), boolean()}
  def await_body_outcome(tenant_id, side, attempts \\ 400) do
    await_exchange_row(tenant_id)
    poll_body_outcome(tenant_id, side, attempts)
  end

  defp poll_body_outcome(tenant_id, side, attempts) do
    key = Atom.to_string(side)

    result =
      Alternera.Repo.query(
        "SELECT summary, success FROM pipeline_executions WHERE tenant_id = $1",
        [Ecto.UUID.dump!(tenant_id)]
      )

    found =
      case result do
        {:ok, %{rows: rows}} ->
          Enum.find_value(rows, fn
            [%{"body" => %{^key => outcome}} = summary, success] -> {outcome, summary, success}
            _ -> nil
          end)

        _ ->
          nil
      end

    cond do
      found ->
        found

      attempts > 0 ->
        Process.sleep(20)
        poll_body_outcome(tenant_id, side, attempts - 1)

      true ->
        flunk("no pipeline execution with a #{key} body outcome: #{inspect(result)}")
    end
  end

  @doc """
  The termination of the tenant's first exchange that has one
  (`termination`, `termination_phase`, `termination_reason`, as stored).
  The exchange is in `TrafficRepo`: a test module reading it needs
  `@moduletag :use_traffic_repo` when it is async.
  """
  @spec await_termination(String.t(), non_neg_integer()) :: map()
  def await_termination(tenant_id, attempts \\ 400) do
    result =
      Alternera.TrafficRepo.query(
        "SELECT termination, termination_phase, termination_reason FROM http_exchanges " <>
          "WHERE tenant_id = $1 AND termination IS NOT NULL LIMIT 1",
        [Ecto.UUID.dump!(tenant_id)]
      )

    case result do
      {:ok, %{rows: [[termination, phase, reason]]}} ->
        %{termination: termination, termination_phase: phase, termination_reason: reason}

      _ when attempts > 0 ->
        Process.sleep(20)
        await_termination(tenant_id, attempts - 1)

      other ->
        flunk("no terminated exchange recorded: #{inspect(other)}")
    end
  end
end
