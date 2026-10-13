# Bootstrap system test environment
Code.require_file("system_test/support/system_test_bootstrap.ex")
ReactiveProxy.SystemTest.Bootstrap.start()
Code.require_file("system_test/support/pipeline_matrix.ex")

ExUnit.start(autorun: false)

defmodule ReactiveProxy.SystemTest.PipelineUpstreamFailureTest do
  @moduledoc """
  An upstream failure reaches On error through the live proxy, in every
  door × evaluation mode × HTTP/1.1, h2c and HTTP/2 (spec 047, T043;
  quickstart §4 of 043):

    1. To a port nothing listens on: On error answers instead of the
       proxy's 502, with `${error.type}` (`connection`, or `tls` for a TLS
       dial) and `${error.status}` (502).
    2. Without On error the proxy's own 502 is unchanged.

  The forward door aims the request at an unused port; the reverse door
  has a second site of its own whose upstream is that port. The HTTP/2
  upstream that is too slow or resets the stream is in the two modules
  below, one per door.

  Run with: ./system_test/run_system_test.sh system_test/pipeline_upstream_failure_test.exs
  """

  alias ReactiveProxy.SystemTest.PipelineMatrix

  use ExUnit.Case,
    async: false,
    parameterize: PipelineMatrix.rows(protocols: [:http1, :h2c, :http2])

  alias ReactiveProxy.SystemTest.PipelineScenarioHelper, as: H
  alias ReactiveProxy.SystemTest.ReverseSite

  @moduletag :system_test

  setup_all ctx do
    ctx = PipelineMatrix.setup!(ctx, "ST047 UpstreamFailure")
    dead = dead_upstream(ctx)

    H.create_pipeline!(dead, "handled", "/upfail-handled", %{
      on_error: [H.respond(503, "${error.type} ${error.status}")]
    })

    H.create_pipeline!(dead, "plain", "/upfail-plain", %{on_receive: [H.set_header("X-A", "1")]})

    {:ok, Map.put(ctx, :dead, dead)}
  end

  # A context whose requests reach a port nothing listens on.
  defp dead_upstream(%{door: :forward} = ctx),
    do: %{ctx | upstream: %{ctx.upstream | port: H.unused_port()}}

  defp dead_upstream(%{door: :reverse} = ctx) do
    upstream = %{scheme: "http", host: "127.0.0.1", port: H.unused_port()}

    case ReverseSite.start(ctx, "upfail-dead-#{ctx.mode}-#{ctx.protocol}", upstream) do
      {:ok, site} ->
        ExUnit.Callbacks.on_exit(fn -> ReverseSite.stop(site) end)
        %{ctx | site: site, host_pattern: "^" <> Regex.escape(site.host) <> "(:\\d+)?$"}

      {:skip, reason} ->
        raise "the dead-upstream reverse site could not be created: #{reason}"
    end
  end

  test "1. On error answers a refused connection", ctx do
    response = PipelineMatrix.send!(ctx.dead, path: "/upfail-handled/x")

    assert response.status == 503, "#{ctx.label}: #{response.status} #{inspect(response.error)}"
    assert response.body in ["connection 502", "tls 502"]
    assert H.recorded!(ctx, response.test_id).answered_by == "pipeline"
  end

  test "2. without On error the proxy answers as before", ctx do
    response = PipelineMatrix.send!(ctx.dead, path: "/upfail-plain/x")

    if ctx.door == :reverse and ctx.protocol == :http2 do
      # Pins D-7 (spec 047): the reverse door's HTTP/2 path resets the
      # stream (INTERNAL_ERROR) on a refused upstream instead of answering
      # the proxy's 502, the same way it does for an unsendable secret.
      # Flip when D-7 is fixed.
      assert match?(%{reason: {:server_closed_request, :internal_error}}, response.error),
             "#{ctx.label}: #{inspect(response.status)} #{inspect(response.error)}"
    else
      assert response.status == 502, "#{ctx.label}: #{response.status} #{inspect(response.error)}"
    end
  end
end

defmodule ReactiveProxy.SystemTest.PipelineUpstreamH2FailureForwardTest do
  @moduledoc """
  The forward door to an HTTPS upstream that speaks HTTP/2 only, so the
  stream is promoted to an H2 holder before it fails (043 FR-097), in both
  evaluation modes:

    1. No head within the tenant's read timeout: On error answers
       `timeout 504`.
    2. The upstream resets the stream before a head: On error answers
       `connection 502`.
  """

  alias ReactiveProxy.SystemTest.PipelineMatrix

  use ExUnit.Case,
    async: false,
    parameterize: PipelineMatrix.rows(doors: [:forward], protocols: [:http2])

  alias ReactiveProxy.SystemTest.PipelineClient
  alias ReactiveProxy.SystemTest.PipelineScenarioHelper, as: H
  alias ReactiveProxy.SystemTest.SystemTestHelper

  @moduletag :system_test

  setup_all ctx do
    {:ok, PipelineMatrix.setup!(ctx, "ST047 UpstreamH2Forward")}
  end

  test "1. no head in time: On error answers timeout 504", ctx do
    {instance, upstream} = start_h2_upstream()
    TestServer.add("/upfail-slow-h2", to: fn conn -> Process.sleep(2_000) && Plug.Conn.send_resp(conn, 200, "late") end)
    short_read_timeout()

    H.create_pipeline!(ctx, "h2 slow", "/upfail-slow-h2", %{on_error: [H.respond(503, "slow ${error.type} ${error.status}")]})

    started = System.monotonic_time(:millisecond)
    response = PipelineClient.request(%{ctx | upstream: upstream}, path: "/upfail-slow-h2")

    assert response.status == 503, "#{ctx.label}: #{response.status} #{inspect(response.error)}"
    assert response.body == "slow timeout 504"
    assert System.monotonic_time(:millisecond) - started < 3_500
    assert H.recorded!(ctx, response.test_id).answered_by == "pipeline"

    # The route is still sleeping inside the TestServer: kill it, or its
    # exit check waits on it.
    Process.exit(instance, :kill)
  end

  test "2. the upstream resets the stream: On error answers", ctx do
    {_instance, upstream} = start_h2_upstream()
    TestServer.add("/upfail-reset-h2", to: fn _conn -> Process.exit(self(), :kill) end)

    H.create_pipeline!(ctx, "h2 reset", "/upfail-reset-h2", %{on_error: [H.respond(503, "reset ${error.type} ${error.status}")]})

    response = PipelineClient.request(%{ctx | upstream: upstream}, path: "/upfail-reset-h2")

    assert response.status == 503, "#{ctx.label}: #{response.status} #{inspect(response.error)}"
    assert response.body == "reset connection 502"
    assert H.recorded!(ctx, response.test_id).answered_by == "pipeline"
  end

  defp start_h2_upstream do
    {:ok, instance} =
      TestServer.start(
        scheme: :https,
        http_server:
          {TestServer.HTTPServer.Bandit, [http_1_options: [enabled: false], http_2_options: [enabled: true]]}
      )

    {instance, %{scheme: "https", host: "localhost", port: URI.parse(TestServer.url("/")).port}}
  end

  defp short_read_timeout do
    tenant = SystemTestHelper.get_system_test_tenant()
    {:ok, _} = SystemTestHelper.update_tenant_response_timeout(tenant, 1_000)
    on_exit(fn -> SystemTestHelper.reset_tenant_response_timeout(SystemTestHelper.get_system_test_tenant()) end)
    Process.sleep(500)
  end
end

defmodule ReactiveProxy.SystemTest.PipelineUpstreamH2FailureReverseTest do
  @moduledoc """
  The reverse door to a site whose upstream is an HTTPS server speaking
  HTTP/2 only, in both evaluation modes, over the TLS listener's HTTP/2:

    1. No head within the tenant's read timeout: On error answers
       `timeout 504`.
    2. The upstream resets the stream before a head: On error answers
       `connection 502`.
  """

  alias ReactiveProxy.SystemTest.PipelineMatrix

  use ExUnit.Case,
    async: false,
    parameterize: PipelineMatrix.rows(doors: [:reverse], protocols: [:http2])

  alias ReactiveProxy.SystemTest.PipelineClient
  alias ReactiveProxy.SystemTest.PipelineScenarioHelper, as: H
  alias ReactiveProxy.SystemTest.ReverseSite
  alias ReactiveProxy.SystemTest.SystemTestHelper

  @moduletag :system_test

  setup_all ctx do
    {:ok, PipelineMatrix.setup!(ctx, "ST047 UpstreamH2Reverse")}
  end

  test "1. no head in time: On error answers timeout 504", ctx do
    {instance, port} = start_h2_upstream()
    TestServer.add("/upfail-slow-h2", to: fn conn -> Process.sleep(2_000) && Plug.Conn.send_resp(conn, 200, "late") end)
    site_ctx = site!(ctx, "upfail-slow", port)
    short_read_timeout()

    H.create_pipeline!(site_ctx, "h2 slow", "/upfail-slow-h2", %{on_error: [H.respond(503, "slow ${error.type} ${error.status}")]})

    response = PipelineClient.request(site_ctx, path: "/upfail-slow-h2")

    assert response.status == 503, "#{ctx.label}: #{response.status} #{inspect(response.error)}"
    assert response.body == "slow timeout 504"
    assert H.recorded!(ctx, response.test_id).answered_by == "pipeline"
    Process.exit(instance, :kill)
  end

  test "2. the upstream resets the stream: On error answers", ctx do
    {_instance, port} = start_h2_upstream()
    TestServer.add("/upfail-reset-h2", to: fn _conn -> Process.exit(self(), :kill) end)
    site_ctx = site!(ctx, "upfail-reset", port)

    H.create_pipeline!(site_ctx, "h2 reset", "/upfail-reset-h2", %{on_error: [H.respond(503, "reset ${error.type} ${error.status}")]})

    response = PipelineClient.request(site_ctx, path: "/upfail-reset-h2")

    assert response.status == 503, "#{ctx.label}: #{response.status} #{inspect(response.error)}"
    assert response.body == "reset connection 502"
  end

  defp start_h2_upstream do
    {:ok, instance} =
      TestServer.start(
        scheme: :https,
        http_server:
          {TestServer.HTTPServer.Bandit, [http_1_options: [enabled: false], http_2_options: [enabled: true]]}
      )

    {instance, URI.parse(TestServer.url("/")).port}
  end

  defp site!(ctx, slug, port) do
    case ReverseSite.start(ctx, "#{slug}-#{ctx.mode}", %{scheme: "https", host: "localhost", port: port}) do
      {:ok, site} ->
        on_exit(fn -> ReverseSite.stop(site) end)
        %{ctx | site: site, host_pattern: "^" <> Regex.escape(site.host) <> "(:\\d+)?$"}

      {:skip, reason} ->
        flunk("reverse site for #{slug}: #{reason}")
    end
  end

  defp short_read_timeout do
    tenant = SystemTestHelper.get_system_test_tenant()
    {:ok, _} = SystemTestHelper.update_tenant_response_timeout(tenant, 1_000)
    on_exit(fn -> SystemTestHelper.reset_tenant_response_timeout(SystemTestHelper.get_system_test_tenant()) end)
    Process.sleep(500)
  end
end

%{failures: failures} = ExUnit.run()
System.halt(min(failures, 1))
