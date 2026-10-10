defmodule ReactiveProxy.PipelineExecutionHelpers do
  @moduledoc """
  Reads what a codec recorded on a tenant's pipeline execution. Executions
  are written from an unlinked Task through the `:traffic_repo` app env,
  which the test config points at the sandboxed `Repo`
  (`Pipelines.Engine.traffic_repo/0`), so the read polls.
  """

  import ExUnit.Assertions, only: [flunk: 1]

  @doc """
  The `summary` of the tenant's first pipeline execution whose summary
  says what became of `side`'s body (`summary.body.<side>`), and its
  `success` flag.
  """
  @spec await_body_outcome(String.t(), :request | :response, non_neg_integer()) ::
          {map(), map(), boolean()}
  def await_body_outcome(tenant_id, side, attempts \\ 150) do
    key = Atom.to_string(side)

    result =
      ReactiveProxy.Repo.query(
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
        await_body_outcome(tenant_id, side, attempts - 1)

      true ->
        flunk("no pipeline execution with a #{key} body outcome: #{inspect(result)}")
    end
  end
end
