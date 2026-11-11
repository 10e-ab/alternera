defmodule AlterneraProxy.Pipelines.RunnerVariableCapTest do
  @moduledoc """
  FR-096: a variable may hold up to the tenant's `body_inspect_max_bytes`
  (as JSON), so a step can keep a body in one. 64 KiB stays the floor: a
  tenant whose inspection cap is lower keeps today's limit, and a pipeline
  run without a tenant (a unit test, a preview without one) has it too.
  """
  use AlterneraProxy.DataCase, async: true

  import ExUnit.CaptureLog

  alias AlterneraProxy.Pipelines.Runner
  alias AlterneraProxy.Pipelines.Runner.Result
  alias AlterneraProxy.Plugin.Location

  # Writes `value` (its settings) to variable `big`.
  defmodule Put do
    use AlterneraProxy.Plugin,
      id: "test-put",
      name: "Put",
      description: "Writes a value to a variable."

    alias AlterneraProxy.Plugin.Location

    @impl true
    def init(%{"bytes" => bytes}), do: {:ok, %{bytes: bytes}}

    @impl true
    def editor, do: nil

    @impl true
    def describe(_settings), do: "Puts"

    @impl true
    def signature(_settings, derived),
      do: %{derived | writes: derived.writes ++ [%{location: target(), at: []}]}

    @impl true
    def call(_inputs, %{bytes: bytes}, _context),
      do: {:ok, [{target(), String.duplicate("x", bytes)}]}

    defp target do
      {:ok, target} = Location.parse(%{"in" => "vars", "name" => "big"})
      target
    end
  end

  defp pipeline(tenant_id, bytes) do
    %{
      id: "p",
      name: "x",
      tenant_id: tenant_id,
      on_receive: [
        Runner.prepare_with(Put, %{"bytes" => bytes}, "on_receive/0", %{pipeline_name: "x"}, nil,
          policy: :continue
        )
      ],
      on_send: []
    }
  end

  defp tenant(inspect_bytes),
    do: AlterneraProxy.TestHelpers.create_tenant(%{body_inspect_max_bytes: inspect_bytes}).id

  defp run(tenant_id, bytes) do
    {result, _log} =
      with_log(fn -> Runner.run_request(pipeline(tenant_id, bytes), %{headers: %{}}) end)

    result
  end

  test "a variable may hold up to the tenant's body inspection size" do
    tenant_id = tenant(200_000)

    %Result{message: request, outcomes: [outcome]} = run(tenant_id, 150_000)
    assert outcome.outcome == :applied
    assert byte_size(request.pipeline_vars["big"]) == 150_000

    %Result{outcomes: [outcome]} = run(tenant_id, 250_000)
    assert outcome.outcome == :failed
    assert outcome.error =~ "over 200000"
  end

  test "64 KiB is the floor: a smaller inspection size keeps it" do
    tenant_id = tenant(16_384)

    %Result{outcomes: [outcome]} = run(tenant_id, 60_000)
    assert outcome.outcome == :applied

    %Result{outcomes: [outcome]} = run(tenant_id, Location.max_var_bytes() + 10)
    assert outcome.outcome == :failed
  end

  test "without a tenant the cap is 64 KiB" do
    %Result{outcomes: [outcome]} = run(nil, 70_000)
    assert outcome.outcome == :failed
    assert outcome.error =~ "over #{Location.max_var_bytes()}"
  end
end
