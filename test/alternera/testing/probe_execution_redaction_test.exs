defmodule Alternera.Testing.ProbeExecutionRedactionTest do
  @moduledoc """
  A probe's own execution keeps the response's headers, the start of its
  body and what its assertions compared. What the tenant redacts is not in
  it, while the assertions are judged on the real response.

  async: false — starts the forward listener (its bound port is global) and
  the rows are written by the application's recorder in shared sandbox mode.
  """
  use ExUnit.Case, async: false

  require Ash.Query

  import Alternera.PipelineFactory, only: [insert_pipeline: 1]
  import Alternera.SecureIngressTestHelpers
  import Alternera.TestHelpers
  import ExUnit.CaptureLog

  alias Alternera.Pipelines
  alias Alternera.Proxy.InternalHttpClient
  alias Alternera.Testing.ProbeExecutor
  alias Alternera.Testing.Test
  alias Alternera.Testing.TestExecution

  @moduletag timeout: 60_000

  @redacted Alternera.DataRedactor.redacted_value()

  setup do
    checkout_proxy_repos!()
    tenant = create_tenant(%{})
    start_forward_proxy!()
    %{tenant: tenant}
  end

  test "the tenant's lists apply to the row and the failure reason", %{tenant: tenant} do
    redact!(tenant)

    log =
      capture_log(fn ->
        row = run_probe(tenant, ~s({"token":"body-secret","room":"1"}))

        assert row.snapshot["status_code"] == 200
        assert row.snapshot["headers"]["x-session"] == [@redacted]
        assert row.snapshot["headers"]["x-room"] == ["1"]
        assert row.snapshot["body_preview"] =~ @redacted
        assert row.snapshot["body_preview"] =~ ~s("room":"1")

        # The first two hold only on the real values.
        assert %{"session" => true, "token" => true, "wrong" => false, "room" => false} =
                 row.passed

        assert row.failure_reason =~ "x-session"
        assert row.failure_reason =~ "expected '2', got '1'"
        refute inspect(row, limit: :infinity) =~ "-secret"
      end)

    refute log =~ "-secret"
  end

  test "a secret the preview's cut would split is redacted first", %{tenant: tenant} do
    redact!(tenant)
    padding = String.duplicate("x", 975)
    row = run_probe(tenant, ~s({"pad":"#{padding}","token":"body-secret"}))

    refute row.snapshot["body_preview"] =~ "body-"
  end

  test "a tenant without redaction keeps the values", %{tenant: tenant} do
    set_tenant!(tenant, %{redaction_enabled: false})
    row = run_probe(tenant, ~s({"token":"body-secret","room":"1"}))

    assert row.snapshot["headers"]["x-session"] == ["header-secret"]
    assert row.snapshot["body_preview"] =~ "body-secret"
    assert row.failure_reason =~ "header-secret"
  end

  test "what a pipeline's Configuration step redacts applies to the row too", %{tenant: tenant} do
    set_tenant!(tenant, %{redaction_enabled: false})

    insert_pipeline(%{
      tenant_id: tenant.id,
      name: "redacts",
      host_pattern: "127.0.0.1",
      enabled: true,
      priority: 10,
      continue: true,
      conditions: [],
      on_receive: [
        %{
          "plugin" => "configuration",
          "settings" => %{
            "redact_headers" => ["x-session"],
            "redact_response_body" => [~s("token":"[^"]+")]
          }
        }
      ]
    })

    Pipelines.Engine.clear_cache(tenant.id)
    Pipelines.Evaluator.invalidate_host_pipelines_cache(tenant.id)
    Pipelines.Evaluator.invalidate_eval_mode_cache(tenant.id)

    row = run_probe(tenant, ~s({"token":"body-secret","room":"1"}))

    assert row.snapshot["headers"]["x-session"] == [@redacted]
    assert row.snapshot["headers"]["x-room"] == ["1"]
    assert row.snapshot["body_preview"] =~ @redacted
    assert row.snapshot["body_preview"] =~ ~s("room":"1")
    assert %{"session" => true, "token" => true, "wrong" => false} = row.passed
    refute inspect(row, limit: :infinity) =~ "-secret"
  end

  test "a host the tenant does not record answers at once and keeps its values", %{
    tenant: tenant
  } do
    set_tenant!(tenant, %{redaction_enabled: false, ignored_hosts: ["127.0.0.1"]})

    log =
      capture_log(fn ->
        row = run_probe(tenant, ~s({"token":"body-secret","room":"1"}))
        assert row.snapshot["headers"]["x-session"] == ["header-secret"]
        assert row.snapshot["body_preview"] =~ "body-secret"
      end)

    refute log =~ "did not say what the pipelines"
  end

  defmodule SilentClient do
    @moduledoc false
    # The proxy answered and never said what it redacted.
    def request(_method, _url, _headers, _body, opts) do
      true = opts[:redaction]

      {:ok,
       %{
         status: 200,
         headers: [{"x-session", "header-secret"}, {"x-room", "1"}],
         body: ~s({"token":"body-secret"}),
         redaction: :unknown
       }}
    end
  end

  test "with no word on what applies, no value of the answer is kept", %{tenant: tenant} do
    set_tenant!(tenant, %{redaction_enabled: false})
    Application.put_env(:alternera, :internal_http_client, SilentClient)
    on_exit(fn -> Application.delete_env(:alternera, :internal_http_client) end)

    row = run_probe(tenant, "")
    assert row.snapshot["status_code"] == 200
    assert row.snapshot["headers"]["x-session"] == [@redacted]
    refute inspect(row, limit: :infinity) =~ "-secret"
  end

  test "a request that does not ask is told nothing", %{tenant: tenant} do
    port =
      Alternera.H1ResponseBodyTransformHelpers.start_upstream(
        "HTTP/1.1 200 OK\r\nContent-Length: 2\r\nConnection: close\r\n\r\nok"
      )

    assert {:ok, response} =
             InternalHttpClient.request("GET", "http://127.0.0.1:#{port}/", [], nil,
               tenant_id: tenant.id
             )

    refute is_map_key(response, :redaction)
  end

  defp redact!(tenant) do
    set_tenant!(tenant, %{
      redaction_enabled: true,
      redact_headers: ["X-Session"],
      redact_query_params: ["key"],
      redact_body_patterns: [~s("token":"[^"]+")]
    })
  end

  defp run_probe(tenant, body) do
    port =
      Alternera.H1ResponseBodyTransformHelpers.start_upstream(
        "HTTP/1.1 200 OK\r\nContent-Type: application/json\r\nX-Session: header-secret\r\n" <>
          "X-Room: 1\r\nContent-Length: #{byte_size(body)}\r\nConnection: close\r\n\r\n" <> body
      )

    probe =
      Test
      |> Ash.Changeset.for_create(
        :create,
        %{
          tenant_id: tenant.id,
          name: "Probe #{System.unique_integer([:positive])}",
          type: :probe,
          enabled: true,
          status_code: 200,
          target_url: "http://127.0.0.1:#{port}/probed?key=query-secret",
          timeout_ms: 5_000,
          conditions: %{},
          assertions: %{
            "combinator" => "and",
            "groups" => [],
            "assertions" => [
              header("session", "x-session", "header-secret"),
              header("wrong", "x-session", "another"),
              header("room", "x-room", "2"),
              %{
                "id" => "token",
                "type" => "response_body",
                "operator" => "contains",
                "value" => "body-secret"
              }
            ]
          }
        },
        authorize?: false
      )
      |> Ash.create!(authorize?: false, tenant: tenant.id)

    assert {:ok, _execution} = ProbeExecutor.execute(probe, tenant.id)

    # The partitioned table refuses a read without a time.
    since = DateTime.add(DateTime.utc_now(), -60, :second)

    [row] =
      TestExecution
      |> Ash.Query.filter(test_id == ^probe.id and inserted_at >= ^since)
      |> Ash.read!(authorize?: false, tenant: tenant.id)

    results = row.assertion_results

    %{
      snapshot: row.request_snapshot,
      results: results,
      passed: Map.new(results["assertions"], &{&1["assertion_id"], &1["passed"]}),
      failure_reason: row.failure_reason
    }
  end

  defp header(id, name, value) do
    %{
      "id" => id,
      "type" => "response_header",
      "header_name" => name,
      "operator" => "equals",
      "value" => value
    }
  end
end
