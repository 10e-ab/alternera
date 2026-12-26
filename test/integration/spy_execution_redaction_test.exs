defmodule Alternera.Integration.SpyExecutionRedactionTest do
  @moduledoc """
  A matched spy leaves a `test_executions` row beside the exchange's. What
  the exchange's row lost to redaction, by the tenant's lists or by those of
  a Configuration step, is not in the spy's row either, while the upstream
  gets the request and the spy judges it as they were sent.
  """

  # async: false — shared-mode sandbox so listener/recorder processes can reach
  # Repo + TrafficRepo.
  use Alternera.DataCase, async: false

  @moduletag :integration
  @moduletag :use_traffic_repo
  @moduletag timeout: 120_000

  import Alternera.TestHelpers

  alias Alternera.Pipelines
  alias Alternera.Pipelines.Pipeline
  alias Alternera.ReverseProxyTestHelpers, as: RP
  alias Alternera.SecureIngressTestHelpers
  alias Alternera.Testing.{Test, TestExecutionBuffer, TestMatcher}
  alias Alternera.TrafficRepo

  @redacted Alternera.DataRedactor.redacted_value()

  setup do
    tenant =
      RP.create_reverse_tenant!(%{name: "Spy redaction #{System.unique_integer([:positive])}"})

    upstream = RP.start_upstream!()
    host = RP.unique_hostname("spyredact")
    {cert, _fixture} = RP.create_server_certificate!(tenant, hostname: host)

    RP.create_reverse_site!(tenant,
      hostnames: [host],
      upstream_port: upstream.port,
      server_certificate_id: cert.id
    )

    %{http_port: http_port} = RP.start_reverse_listeners!()
    on_exit(fn -> TestMatcher.invalidate_host_no_match_cache(tenant.id) end)

    %{tenant: tenant, host: host, http_port: http_port, upstream: upstream}
  end

  test "by the tenant's lists", ctx do
    SecureIngressTestHelpers.set_tenant!(ctx.tenant, %{
      redaction_enabled: true,
      redact_headers: ["x-api-key"],
      redact_query_params: ["token"]
    })

    assert_spy_stored_redacted(ctx)
  end

  test "by a Configuration step's lists while the tenant's redaction is off", ctx do
    SecureIngressTestHelpers.set_tenant!(ctx.tenant, %{redaction_enabled: false})

    Pipeline
    |> Ash.Changeset.for_create(
      :create,
      Alternera.PipelineFactory.to_flow(%{
        tenant_id: ctx.tenant.id,
        name: "redacts",
        host_pattern: ctx.host,
        enabled: true,
        on_receive: [
          %{
            "plugin" => "configuration",
            "settings" => %{
              "redact_headers" => ["x-api-key"],
              "redact_query_params" => ["token"]
            }
          }
        ]
      })
    )
    |> Ash.create!(authorize?: false, tenant: ctx.tenant.id)

    Pipelines.Engine.clear_cache(ctx.tenant.id)
    Pipelines.Evaluator.invalidate_host_pipelines_cache(ctx.tenant.id)
    Pipelines.Evaluator.invalidate_eval_mode_cache(ctx.tenant.id)

    assert_spy_stored_redacted(ctx)
  end

  defp assert_spy_stored_redacted(ctx) do
    spy = create_spy(ctx.tenant)

    request =
      "GET /watched?token=query-secret&room=1 HTTP/1.1\r\nHost: #{ctx.host}\r\n" <>
        "X-Api-Key: header-secret\r\nConnection: close\r\n\r\n"

    assert {:ok, %{status: 200, raw: raw}} = RP.raw_h1_request(ctx.http_port, request)
    # Judged on the real values: the first two assertions hold only on them.
    assert raw =~ ~r/alternera-test-result: failure\r\n/i
    assert [sent] = RP.upstream_requests(ctx.upstream)
    assert inspect(sent) =~ "token=query-secret"

    assert_eventually(
      fn ->
        {:ok, _flushed} = TestExecutionBuffer.flush()

        assert {:ok, %{rows: [[snapshot, results, conditions]]}} =
                 TrafficRepo.query(
                   "SELECT request_snapshot, assertion_results, matched_conditions " <>
                     "FROM test_executions WHERE test_id = $1",
                   [Ecto.UUID.dump!(spy.id)]
                 )

        assert snapshot["query_string"] == "token=#{@redacted}&room=1"

        assert %{"token" => true, "key" => true, "wrong" => false, "room" => false} =
                 Map.new(results["assertions"], &{&1["assertion_id"], &1["passed"]})

        room = Enum.find(results["assertions"], &(&1["assertion_id"] == "room"))
        assert room["reason"] =~ "has value '1'"

        refute inspect([snapshot, results, conditions], limit: :infinity) =~ "-secret"
      end,
      timeout: 10_000
    )
  end

  defp create_spy(tenant) do
    spy =
      Test
      |> Ash.Changeset.for_create(:create, %{
        tenant_id: tenant.id,
        name: "spy /watched",
        type: :spy,
        enabled: true,
        priority: 100,
        status_code: 200,
        conditions: %{
          "1" => %{
            "type" => "path",
            "pattern" => "/watched",
            "operator" => "equals",
            "enabled" => true
          }
        },
        assertions: %{
          "combinator" => "and",
          "groups" => [],
          "assertions" => [
            query("token", "token", "query-secret"),
            %{
              "id" => "key",
              "type" => "request_header",
              "header_name" => "X-Api-Key",
              "operator" => "equals",
              "value" => "header-secret"
            },
            query("wrong", "token", "another"),
            query("room", "room", "2")
          ]
        }
      })
      |> Ash.create!(authorize?: false, tenant: tenant.id)

    :ok = TestMatcher.invalidate_test_list_cache(tenant.id)
    :ok = TestMatcher.invalidate_host_no_match_cache(tenant.id)
    spy
  end

  defp query(id, name, value) do
    %{
      "id" => id,
      "type" => "request_query",
      "param_name" => name,
      "operator" => "equals",
      "value" => value
    }
  end
end
