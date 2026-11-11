defmodule AlterneraProxy.Pipelines.Constructs.RunnerConstructsTest do
  @moduledoc """
  The constructs the runner runs itself (`Pipelines.Constructs`), on the
  paths a save refuses or a run never takes on its own: a Close outside
  the response head, a crash at a Close, a pivot a walk reached, and a
  step prepared before it carried `construct:`. The pipeline is prepared
  as a save would leave it, then changed by hand, as `GuardsTest` puts its
  test plugin in place of a Throttle step.
  """
  use ExUnit.Case, async: true

  import ExUnit.CaptureLog

  alias AlterneraProxy.HoldTestPlugin
  alias AlterneraProxy.LogLevelHelpers
  alias AlterneraProxy.Pipelines.Constructs
  alias AlterneraProxy.Pipelines.Runner
  alias AlterneraProxy.Pipelines.Runner.Result

  @tenant "tenant-runner-constructs"
  @request %{id: "exchange-1", method: "GET", url: "http://h/x", path: "/x", headers: %{}}

  defp close(of), do: %{"id" => "#{of}-close", "plugin" => "close", "settings" => %{"of" => of}}

  # A pipeline whose Before holds (the test plugin in a Throttle step's
  # place) and whose After closes it.
  defp holder(id) do
    p =
      Map.merge(
        %{id: "p", name: "t", tenant_id: @tenant},
        Runner.prepare(
          %{
            before: [
              %{"id" => id, "plugin" => "throttle", "settings" => %{"max_concurrent" => 1}}
            ],
            implementation: [%{"id" => "continue", "type" => "continue"}],
            after: [close(id)]
          },
          %{tenant_id: @tenant, pipeline_id: "p"}
        )
      )

    update_steps(p, :request, &if(&1.id == id, do: %{&1 | module: HoldTestPlugin}, else: &1))
  end

  defp update_steps(p, side, fun), do: put_in(p.flow[side], Enum.map(p.flow[side], fun))

  defp close_step(p, of), do: Enum.find(p.flow.response, &(&1.id == "#{of}-close"))

  defp request_side(p) do
    request = Map.put(@request, :pipeline_owner, self())
    Task.async(fn -> Runner.run_request(p, request) end) |> Task.await(5_000)
  end

  defp response_back(p, result, exchange \\ nil) do
    Runner.run_response(
      [Runner.applied(p, result)],
      %{status: 200, headers: %{}},
      exchange || Runner.exchange(result.message)
    )
  end

  defp outcome(result, id), do: result.outcomes |> List.flatten() |> Enum.find(&(&1.id == id))

  setup do
    LogLevelHelpers.raise_module_level(Runner, :error)
    :ok
  end

  test "a Close the walk reaches in the request head fails, logged" do
    p = holder("plain")
    close = close_step(p, "plain")
    stray = %{close | needs: [:request], contexts: %{request: close.contexts.response}}
    p = put_in(p.flow.request, p.flow.request ++ [stray])

    log =
      capture_log(fn ->
        assert %Result{status: :error} = result = request_side(p)

        assert %{outcome: :failed, error_type: "invalid_result"} =
                 outcome(result, "plain-close")
      end)

    assert log =~ "a Close reached in the request phase, where it closes nothing"
  end

  test "a hold that cannot be given back at its Close is logged, and the Close goes on" do
    p = holder("plain")
    first = request_side(p)

    # A hold whose context is no map: the plugin's `leave/3` cannot be
    # given the exchange, so the release fails, logged with what the
    # runner can tell of the step, and the Close still takes the hold off
    # the exchange: its end gives nothing back a second time.
    exchange = Runner.exchange(first.message)

    decisions =
      Map.new(exchange.decisions, fn
        {key, {:hold, hold}} -> {key, {:hold, %{hold | context: []}}}
        other -> other
      end)

    log =
      capture_log(fn ->
        back = response_back(p, first, %{exchange | decisions: decisions})
        assert %{outcome: :applied, summary: %{released: "plain"}} = outcome(back, "plain-close")
      end)

    assert log =~ "failed to release its hold"
    refute_received {:released, "plain", _outcome, _context}
  end

  test "a pivot a walk reached fails as misplaced" do
    p = holder("plain")
    [first | _rest] = p.flow.request

    stray = %{
      first
      | id: "stray",
        module: Constructs.Continue,
        plugin: "continue",
        construct: :continue
    }

    p = put_in(p.flow.request, [stray | p.flow.request])

    capture_log(fn ->
      assert %Result{status: :error} = result = request_side(p)
      assert %{outcome: :failed, error_type: "pivot_misplaced"} = outcome(result, "stray")
    end)
  end

  test "a Close prepared before steps carried construct: still gives the hold back" do
    p =
      "plain"
      |> holder()
      |> update_steps(:response, fn
        %{id: "plain-close"} = step ->
          step |> Map.delete(:construct) |> Map.put(:module, AlterneraProxy.Plugins.Close)

        step ->
          step
      end)

    first = request_side(p)
    back = response_back(p, first)

    assert_received {:released, "plain", {:response, 200, _headers}, _context}
    assert %{outcome: :applied, summary: %{released: "plain"}} = outcome(back, "plain-close")
  end
end
