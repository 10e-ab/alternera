defmodule AlterneraProxy.Testing.MockAssertionExecutionTimingTest do
  @moduledoc """
  A mock with request assertions records its own execution row from inside
  `execute_mock/4` — the generic `record_execution/7` path is skipped for it,
  because only `execute_mock/4` has the assertion results.

  That row used to be written the moment the assertions finished, which was
  before the response existed and therefore before any duration was knowable,
  so it stored a hardcoded `execution_duration_us: 0`. The Executions tab then
  showed 0µs of execution and a Total equal to matching alone — the assertion
  cost, the whole reason the row exists, was invisible.

  The row is now written after the response is built, carrying the measured
  window and the delay actually slept.
  """

  use AlterneraProxy.DataCase, async: false

  import Ecto.Query

  alias AlterneraProxy.Testing.TestExecutor
  alias AlterneraProxy.TrafficRepo

  @moduletag :use_traffic_repo

  setup do
    {:ok, tenant_id: Ecto.UUID.generate(), test_id: Ecto.UUID.generate()}
  end

  # The shape TestMatcher hands to execute_mock/4: a plain map, whether it came
  # from a compiled module or an Ash record.
  defp mock(test_id, attrs \\ %{}) do
    Map.merge(
      %{
        id: test_id,
        name: "GET /languages",
        type: :mock,
        status_code: 200,
        response_headers: %{"content-type" => "application/json"},
        response_text_body: ~s({"languages":[]}),
        assertions: %{
          "request" => %{
            "assertions" => [
              %{"type" => "request_method", "operator" => "equals", "value" => "GET"}
            ]
          }
        }
      },
      attrs
    )
  end

  defp request(attrs \\ %{}) do
    Map.merge(%{method: "GET", url: "https://example.com/languages", headers: %{}}, attrs)
  end

  defp recorded_row(test_id) do
    from(e in "test_executions",
      where: e.test_id == type(^test_id, :binary_id),
      select: %{
        execution_duration_us: e.execution_duration_us,
        matching_duration_us: e.matching_duration_us,
        execution_result: e.execution_result,
        matched_conditions: e.matched_conditions
      }
    )
    |> TrafficRepo.one()
  end

  test "the recorded execution time is measured, not a hardcoded 0", ctx do
    assert {:ok, response} =
             TestExecutor.execute_mock(mock(ctx.test_id), request(), ctx.tenant_id, %{
               matching_duration_us: 137
             })

    assert response.metadata.test_execution_id

    row = recorded_row(ctx.test_id)

    assert row.execution_duration_us > 0
    # Sanity bound: this is the local assertion + response-build window, not a
    # round trip. A wildly larger number would mean something else got billed.
    assert row.execution_duration_us < 1_000_000
    assert row.matching_duration_us == 137
  end

  test "a failed assertion records its time too", ctx do
    test = mock(ctx.test_id)
    mismatched = request(%{method: "POST"})

    assert {:ok, response} = TestExecutor.execute_mock(test, mismatched, ctx.tenant_id)
    assert response.metadata.assertion_failed

    row = recorded_row(ctx.test_id)

    assert row.execution_result == "failure"
    assert row.execution_duration_us > 0
  end

  test "a configured response delay is excluded from the execution time", ctx do
    # The delay is a Process.sleep inside the measured window. Left in, it
    # dwarfs the real work and makes the number meaningless.
    test = mock(ctx.test_id, %{response_delay_ms: 40})

    assert {:ok, response} = TestExecutor.execute_mock(test, request(), ctx.tenant_id)
    assert response.metadata.response_delay_us >= 40_000

    row = recorded_row(ctx.test_id)

    assert row.execution_duration_us > 0
    assert row.execution_duration_us < 40_000
  end

  test "the delay actually slept is recorded on the row", ctx do
    # The assertion-free mock path records this via do_execute_with_timing/2,
    # which runs after execute_mock/4 returns; this path writes its own row and
    # so had only the CONFIGURED value, hiding scheduler overshoot.
    test = mock(ctx.test_id, %{response_delay_ms: 40})

    assert {:ok, _response} = TestExecutor.execute_mock(test, request(), ctx.tenant_id)

    assert recorded_row(ctx.test_id).matched_conditions["response_delay_us"] >= 40_000
  end

  test "the two-phase call reports the lookup its caller measured", ctx do
    # `execute_matched/5` cannot time a lookup that already happened, so a
    # codec matching in one step and executing in another has to hand the
    # duration back — otherwise every mock hit reports matching as free.
    handler = "two-phase-timing-#{System.unique_integer([:positive])}"
    parent = self()

    :telemetry.attach(
      handler,
      [:alternera_proxy, :hot_path, :test_matching],
      fn _event, measurements, _metadata, _config ->
        send(parent, {:test_matching, measurements})
      end,
      nil
    )

    on_exit(fn -> :telemetry.detach(handler) end)

    assert {:ok, _response} =
             TestExecutor.execute_matched(
               mock(ctx.test_id),
               %{tests_checked: 1},
               request(),
               ctx.tenant_id,
               412
             )

    assert_receive {:test_matching, %{lookup_us: 412, match_us: 412}}
    assert recorded_row(ctx.test_id).matching_duration_us == 412
  end

  test "a mock with no assertions records no row here", ctx do
    # It is recorded by do_execute_with_timing/2 instead; writing one here too
    # would double-count the execution.
    test = mock(ctx.test_id, %{assertions: %{}})

    assert {:ok, response} = TestExecutor.execute_mock(test, request(), ctx.tenant_id)

    refute response.metadata.test_execution_id
    assert recorded_row(ctx.test_id) == nil
  end
end
