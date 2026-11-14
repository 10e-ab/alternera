defmodule AlterneraProxy.Pipelines.RunnerFailedCallTest do
  @moduledoc """
  A called pipeline's failure is its Call step's (FR-072), and the failed
  step keeps what the callee did: its steps' outcomes under `calls`, and
  which pipeline it called. Without them a failing callee got no row of its
  own (`CalledExecutions`), and the flow showed nothing of the step that
  failed.
  """
  use ExUnit.Case, async: true

  alias AlterneraProxy.Pipelines.CalledExecutions
  alias AlterneraProxy.Pipelines.Runner

  @request %{method: "GET", host: "h", url: "http://h/", path: "/", headers: %{}}

  setup do
    tenant = "tenant-#{System.unique_integer([:positive])}"
    on_exit(fn -> :ets.delete(:pipelines_cache, {tenant, :pipelines}) end)

    callee = %{
      id: "callee",
      name: "callee",
      tenant_id: tenant,
      revision: 3,
      parameters: [],
      before: [],
      after: [],
      on_error: [],
      implementation: [
        %{"id" => "fine", "plugin" => "set", "settings" => %{"rows" => []}},
        %{"id" => "boom", "plugin" => "fail", "settings" => %{"message" => "no"}}
      ]
    }

    :ets.insert(:pipelines_cache, {{tenant, :pipelines}, [callee]})
    %{tenant: tenant}
  end

  defp caller(tenant) do
    call = %{
      "id" => "greet",
      "plugin" => "call",
      "settings" => %{"pipeline_id" => "callee", "inputs" => [], "targets" => []}
    }

    %{id: "caller", name: "caller", tenant_id: tenant}
    |> Map.merge(Runner.prepare(%{before: [call]}, %{tenant_id: tenant, pipeline_id: "caller"}))
  end

  test "the failed Call step keeps the callee's outcomes and names it", %{tenant: t} do
    result = Runner.run_request(caller(t), @request)

    assert result.status == :error
    assert [%{id: "greet", outcome: :failed, error: "no"} = greet] = List.flatten(result.outcomes)
    assert greet.summary.pipeline_id == "callee"
    assert greet.summary.pipeline_revision == 3
    assert [%{id: "fine"}, %{id: "boom", outcome: :failed}] = greet.calls
  end

  test "so the callee gets a failed row of its own", %{tenant: t} do
    result = Runner.run_request(caller(t), @request)

    steps =
      Enum.map(
        List.flatten(result.outcomes),
        &Map.take(&1, [:id, :path, :plugin, :outcome, :error, :summary, :calls])
      )

    row = %{
      id: "caller",
      execution_data: %{
        pipeline_id: "caller",
        pipeline_revision: nil,
        summary: %{steps: steps},
        success: false,
        error_message: "step greet (failed): no"
      }
    }

    assert [%{id: "callee", execution_data: callee}] = CalledExecutions.rows([row])
    refute callee.success
    assert callee.pipeline_revision == 3
    assert [%{id: "fine"}, %{id: "boom"}] = callee.summary.steps
  end
end
