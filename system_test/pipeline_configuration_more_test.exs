# Bootstrap system test environment
Code.require_file("system_test/support/system_test_bootstrap.ex")
ReactiveProxy.SystemTest.Bootstrap.start()
Code.require_file("system_test/support/pipeline_matrix.ex")

ExUnit.start(autorun: false)

defmodule ReactiveProxy.SystemTest.PipelineConfigurationMoreTest do
  @moduledoc """
  The rest of the Configuration plugin (spec 047, T054: FR-016), in every
  door × evaluation mode over HTTP/1.1:

    1. Across a cascade the earliest Configuration step wins per key: the
       first pipeline's `timeout_ms: 1000` holds against the second's
       5000 — at the reverse door too, through a site to the slow upstream.
    2. A Configuration step is refused in On send at save: it configures
       the request.

  The unlicensed outcome needs a licence switch on the target and stays
  covered by the unit tests; `retry_policy` and `protocol_preference` are
  `configuration_plugin_test.exs`.

  Run with: ./system_test/run_system_test.sh system_test/pipeline_configuration_more_test.exs
  """

  alias ReactiveProxy.SystemTest.PipelineMatrix

  use ExUnit.Case,
    async: false,
    parameterize: PipelineMatrix.rows(protocols: [:http1])

  alias ReactiveProxy.SystemTest.PipelineClient
  alias ReactiveProxy.SystemTest.PipelineScenarioHelper, as: H
  alias ReactiveProxy.SystemTest.ReverseSite

  @moduletag :system_test

  setup_all ctx do
    {:ok, PipelineMatrix.setup!(ctx, "ST047 ConfigurationMore")}
  end

  test "1. the earliest Configuration step wins per key", ctx do
    {:ok, instance} = TestServer.start(scheme: :http)
    TestServer.add("/cfg-slow", via: :get, to: fn conn -> Process.sleep(3_000) && Plug.Conn.send_resp(conn, 200, "late") end)
    # The route sleeps inside the TestServer: kill it, or its exit check waits.
    on_exit(fn -> Process.alive?(instance) && Process.exit(instance, :kill) end)

    target = target!(ctx, URI.parse(TestServer.url("/")).port)

    H.create_pipeline!(target, "first", "/cfg-slow", %{
      priority: 1,
      continue: true,
      on_receive: [H.configuration(%{"timeout_ms" => 1_000})]
    })

    H.create_pipeline!(target, "second", "/cfg-slow", %{
      priority: 2,
      on_receive: [H.configuration(%{"timeout_ms" => 5_000})]
    })

    started = System.monotonic_time(:millisecond)
    response = PipelineClient.request(target, path: "/cfg-slow")
    elapsed = System.monotonic_time(:millisecond) - started

    assert response.status == 504, "#{ctx.label}: #{response.status} #{inspect(response.error)}"
    assert elapsed < 2_500, "the first pipeline's 1 s timeout should hold, took #{elapsed} ms"
  end

  test "2. a Configuration step is refused in After", ctx do
    attrs = %{
      name: "#{ctx.prefix} on send #{System.unique_integer([:positive])}",
      enabled: true,
      host_pattern: ctx.host_pattern,
      tenant_id: ctx.tenant.id,
      implementation: [H.upstream_step()],
      after: [H.configuration(%{"timeout_ms" => 1_000})]
    }

    {:ok, %{status: status, body: body}} =
      Req.post("#{H.api_base()}/tenants/#{ctx.tenant.id}/pipelines",
        body: Jason.encode!(%{data: %{type: "pipeline", attributes: attrs}}),
        headers: [{"authorization", "Bearer #{ctx.api_key}"}, {"content-type", "application/vnd.api+json"}],
        retry: false
      )

    assert status in [400, 422], "a Configuration step in After was accepted: #{status} #{inspect(body)}"
  end

  # Where a request for `port` goes in this row: the forward door aims at
  # it; the reverse door gets a site of its own whose upstream it is.
  defp target!(%{door: :forward} = ctx, port), do: %{ctx | upstream: %{ctx.upstream | port: port}}

  defp target!(%{door: :reverse} = ctx, port) do
    case ReverseSite.start(ctx, "cfg-#{ctx.mode}-#{System.unique_integer([:positive])}", %{scheme: "http", host: "127.0.0.1", port: port}) do
      {:ok, site} ->
        on_exit(fn -> ReverseSite.stop(site) end)
        %{ctx | site: site, host_pattern: "^" <> Regex.escape(site.host) <> "(:\\d+)?$"}

      {:skip, reason} ->
        flunk("reverse site: #{reason}")
    end
  end
end

%{failures: failures} = ExUnit.run()
System.halt(min(failures, 1))
