defmodule AlterneraProxy.Integration.ReverseProxySpyOnAnswerTest do
  @moduledoc """
  On the HTTP/1.1 reverse door a spy watches the answer a pipeline gives on
  the request (a Respond step), as it does at the forward door
  (`test/alternera_proxy/proxy/streaming/spy_on_local_answer_test.exs`): the
  answer carries the spy's `alternera-proxy-test-*` lines and the spy leaves
  a test execution. This door routes by a site in `SiteCache`, so it needs a
  real site and listener.
  """

  # async: false — shared-mode sandbox so listener/recorder processes can reach
  # Repo + TrafficRepo.
  use AlterneraProxy.DataCase, async: false

  @moduletag :integration
  @moduletag :use_traffic_repo
  @moduletag timeout: 120_000

  import AlterneraProxy.TestHelpers

  alias AlterneraProxy.Pipelines
  alias AlterneraProxy.Pipelines.Pipeline
  alias AlterneraProxy.ReverseProxyTestHelpers, as: RP
  alias AlterneraProxy.Testing.{Test, TestExecutionBuffer, TestMatcher}
  alias AlterneraProxy.TrafficRepo

  setup do
    tenant =
      RP.create_reverse_tenant!(%{name: "Reverse Spy #{System.unique_integer([:positive])}"})

    upstream = RP.start_upstream!()
    host = RP.unique_hostname("spy")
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

  test "a Respond step's answer is watched by the spy", ctx do
    Pipeline
    |> Ash.Changeset.for_create(
      :create,
      AlterneraProxy.PipelineFactory.to_flow(%{
        tenant_id: ctx.tenant.id,
        name: "answers",
        host_pattern: ctx.host,
        enabled: true,
        on_receive: [
          %{"plugin" => "respond", "settings" => %{"status" => 201, "body" => "answered"}}
        ]
      })
    )
    |> Ash.create!(authorize?: false, tenant: ctx.tenant.id)

    Pipelines.Engine.clear_cache(ctx.tenant.id)
    Pipelines.Evaluator.invalidate_host_pipelines_cache(ctx.tenant.id)
    Pipelines.Evaluator.invalidate_eval_mode_cache(ctx.tenant.id)

    spy =
      Test
      |> Ash.Changeset.for_create(:create, %{
        tenant_id: ctx.tenant.id,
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
            %{"id" => "s", "type" => "status_code", "operator" => "equals", "value" => "201"}
          ]
        }
      })
      |> Ash.create!(authorize?: false, tenant: ctx.tenant.id)

    :ok = TestMatcher.invalidate_test_list_cache(ctx.tenant.id)
    :ok = TestMatcher.invalidate_host_no_match_cache(ctx.tenant.id)

    request = "GET /watched HTTP/1.1\r\nHost: #{ctx.host}\r\nConnection: close\r\n\r\n"
    assert {:ok, %{status: 201, raw: raw}} = RP.raw_h1_request(ctx.http_port, request)
    assert raw =~ ~r/alternera-proxy-test-result: success\r\n/i
    assert RP.upstream_requests(ctx.upstream) == []

    assert_eventually(
      fn ->
        {:ok, _flushed} = TestExecutionBuffer.flush()

        assert {:ok, %{rows: [["spy", "success"]]}} =
                 TrafficRepo.query(
                   "SELECT execution_type, execution_result FROM test_executions " <>
                     "WHERE test_id = $1",
                   [Ecto.UUID.dump!(spy.id)]
                 )
      end,
      timeout: 10_000
    )
  end
end
