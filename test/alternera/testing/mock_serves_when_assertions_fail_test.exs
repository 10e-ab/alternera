defmodule Alternera.Testing.MockServesWhenAssertionsFailTest do
  @moduledoc """
  A mock's request assertions are DIAGNOSTIC: the request matched the mock's
  conditions, so the mock answers — a failing assertion is recorded, never a
  reason to withhold the response.

  It used to be exactly that. `RequestBodyAssertion` reports a JSON mismatch as
  a MAP (`%{reason:, actual:, expected:}`), and the failure-logging line
  interpolated it straight into a string:

      Logger.warning("... reason: \#{details.reason}")

  which raised `Protocol.UndefinedError` (String.Chars not implemented for Map).
  The streaming codec's `rescue` then turned the whole match into
  `{:no_mock, ...}` and the request went to the REAL upstream — silently, on
  every request whose body had drifted from the recorded one (a timestamp in
  the payload is enough).
  """

  use Alternera.DataCase, async: false

  import ExUnit.CaptureLog

  alias Alternera.Testing.TestExecutor

  @moduletag :use_traffic_repo

  setup do
    {:ok, tenant_id: Ecto.UUID.generate(), test_id: Ecto.UUID.generate()}
  end

  # `config :logger, level: :none` in the test env means Logger macros never
  # evaluate their arguments, so the original crash — string interpolation of a
  # MAP inside the failure log line — is INVISIBLE to a plain test run. Every
  # assertion-failure case therefore raises the primary level for the call so
  # the log line is actually built.
  defp execute_mock_logging(test, request, tenant_id) do
    # Module-scoped: the primary level is global and would unmute the rest of
    # the suite for the duration of the call.
    Logger.put_module_level(Alternera.Testing.TestExecutor, :warning)

    try do
      log =
        capture_log(fn ->
          send(self(), {:executed, TestExecutor.execute_mock(test, request, tenant_id)})
        end)

      receive do
        {:executed, result} -> {result, log}
      after
        0 -> flunk("execute_mock/3 did not return")
      end
    after
      Logger.delete_module_level(Alternera.Testing.TestExecutor)
    end
  end

  defp mock_with_body_assertion(test_id, expected_body) do
    %{
      id: test_id,
      name: "PUT /engineering-parts/300011133",
      type: :mock,
      status_code: 200,
      response_headers: %{"content-type" => "application/json"},
      response_text_body: ~s({"item_number":"300011133"}),
      assertions: %{
        "request" => %{
          "assertions" => [
            %{
              "id" => "auto-request-body-presence",
              "type" => "request_body",
              "operator" => "equals",
              "normalize_json" => true,
              "enabled" => true,
              "value" => expected_body
            }
          ],
          "combinator" => "and",
          "enabled" => true,
          "groups" => [],
          "not" => false
        }
      }
    }
  end

  defp request(body) do
    %{
      method: "PUT",
      url: "https://api.example.com/engineering-parts/300011133",
      headers: %{"content-type" => "application/json"},
      body: body
    }
  end

  test "a JSON body mismatch still serves the mock", ctx do
    # The recorded body pins a timestamp the caller regenerates every run — the
    # exact shape that used to take the mock down.
    recorded = ~s({"created_by":"ERPCONNECT","created_date":"2026-08-25T11:50:50Z"})
    sent = ~s({"created_by":"ERPCONNECT","created_date":"2026-08-25T14:07:03Z"})

    {result, log} =
      execute_mock_logging(
        mock_with_body_assertion(ctx.test_id, recorded),
        request(sent),
        ctx.tenant_id
      )

    assert {:ok, response} = result

    assert log =~ "serving the mock anyway",
           "the failure must be logged — building that line is what used to crash"

    refute log =~ "crashed", "the log line itself must not blow up"

    assert response.status_code == 200
    assert response.body == ~s({"item_number":"300011133"})
    assert response.metadata.assertion_failed
    # The failure is visible, not swallowed: an execution row was written and
    # the exchange can colour its badge from this flag.
    assert response.metadata.test_execution_id

    # Reported as a real assertion FAILURE with its details — not as a crashed
    # evaluation. `reason` must be a string: it is rendered straight into HEEx
    # in the exchange details and the Executions tab.
    results = response.metadata.assertion_results
    assert results["failed_count"] == 1
    assert [failed] = results["assertions"]
    assert failed["assertion_type"] == "request_body"
    assert is_binary(failed["reason"])
    assert failed["reason"] =~ "does not match expected JSON"
    assert failed["actual"] =~ "14:07:03"
    assert failed["expected"] =~ "11:50:50"
  end

  test "a mismatched header's value is not written to the log", ctx do
    mock = %{
      id: ctx.test_id,
      name: "GET /whoami",
      type: :mock,
      status_code: 200,
      response_headers: %{},
      response_text_body: "{}",
      assertions: %{
        "request" => %{
          "combinator" => "and",
          "enabled" => true,
          "groups" => [],
          "not" => false,
          "assertions" => [
            %{
              "id" => "session",
              "type" => "request_header",
              "operator" => "equals",
              "header_name" => "x-session",
              "enabled" => true,
              "value" => "expected-secret"
            }
          ]
        }
      }
    }

    {result, log} =
      execute_mock_logging(
        mock,
        %{
          method: "GET",
          url: "https://api.example.com/whoami",
          headers: %{"x-session" => "sent-secret"},
          body: nil
        },
        ctx.tenant_id
      )

    assert {:ok, _response} = result
    assert log =~ "Mock request assertions failed"
    refute log =~ "expected-secret"
    refute log =~ "sent-secret"
  end

  test "a matching body serves the mock with no assertion failure", ctx do
    body = ~s({"created_by":"ERPCONNECT"})

    assert {:ok, response} =
             TestExecutor.execute_mock(
               mock_with_body_assertion(ctx.test_id, body),
               # Same JSON, different formatting — normalize_json is on.
               request(~s({ "created_by" : "ERPCONNECT" })),
               ctx.tenant_id
             )

    refute response.metadata.assertion_failed
  end

  test "a crashed evaluation still records an execution row", ctx do
    # The exchange gets `test_assertion_failed: true` (the orange badge), and
    # the badge links to the execution. Recording only :failed left the crash
    # case with a badge pointing at nothing and no trace outside error.log.
    exploding =
      ctx.test_id
      |> mock_with_body_assertion(~s({"a":1}))
      |> put_in([:assertions, "request", "assertions"], :not_a_list)

    {result, _log} = execute_mock_logging(exploding, request("{}"), ctx.tenant_id)

    assert {:ok, response} = result
    assert response.metadata.test_execution_id
  end

  test "an assertion evaluator that raises still serves the mock", ctx do
    # Defence in depth for the class of bug, not just the one shape: whatever
    # goes wrong while judging the request, the mock still answers.
    exploding =
      ctx.test_id
      |> mock_with_body_assertion(~s({"a":1}))
      |> put_in([:assertions, "request", "assertions"], :not_a_list)

    {result, _log} = execute_mock_logging(exploding, request("{}"), ctx.tenant_id)

    assert {:ok, response} = result
    assert response.status_code == 200
    assert response.metadata.assertion_failed
  end
end
