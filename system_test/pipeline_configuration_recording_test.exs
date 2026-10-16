# Bootstrap system test environment
Code.require_file("system_test/support/system_test_bootstrap.ex")
ReactiveProxy.SystemTest.Bootstrap.start()
Code.require_file("system_test/support/pipeline_matrix.ex")

ExUnit.start(autorun: false)

defmodule ReactiveProxy.SystemTest.PipelineConfigurationRecordingTest do
  @moduledoc """
  The Configuration plugin's recording and redaction keys against a live
  proxy (spec 053), at both doors in both evaluation modes, over HTTP/1.1,
  h2c (forward only) and HTTP/2 over TLS, so both codecs record through
  them (`H1PoolForwarder`, `H2HolderCodec`); the compiled mode embeds the
  step's lists as literals:

    1. `record_exchange: false`: the request is served, and no exchange is
       recorded for it.
    2. The same step on an upstream that cannot be reached: answered 502
       at every row (the reverse door's HTTP/2 row through the H2→H1
       bridge), and the failure is recorded anyway.
    3. `redact_headers`, `redact_query_params` and `redact_request_body`
       with the tenant's redaction off: the recorded request has the
       header, the query value and the body match redacted, the tenant's
       own lists stay off, and the response body (the upstream's echo of
       the request) is not redacted, since only the request side was named.

  Run with: ./system_test/run_system_test.sh system_test/pipeline_configuration_recording_test.exs
  """

  alias ReactiveProxy.SystemTest.PipelineMatrix

  use ExUnit.Case,
    async: false,
    parameterize: PipelineMatrix.rows(protocols: [:http1, :h2c, :http2])

  alias ReactiveProxy.SystemTest.PipelineClient
  alias ReactiveProxy.SystemTest.PipelineScenarioHelper, as: H
  alias ReactiveProxy.SystemTest.ReverseSite
  alias ReactiveProxy.SystemTest.SystemTestHelper

  @moduletag :system_test

  @marker "[REDACTED]"

  setup_all ctx do
    ctx = PipelineMatrix.setup!(ctx, "ST053 ConfigurationRecording")

    # The tenant's own redaction is off; the step's lists apply anyway.
    PipelineMatrix.put_tenant_settings!(ctx, %{
      redaction_enabled: false,
      redact_headers: ["authorization"]
    })

    {:ok, ctx}
  end

  test "1. record_exchange false serves the request and records nothing", ctx do
    H.create_pipeline!(ctx, "unrecorded", "/cfg-norec", %{
      on_receive: [H.configuration(%{"record_exchange" => false})]
    })

    response = PipelineClient.request(ctx, path: "/cfg-norec/echo")
    assert response.status == 200, "#{ctx.label}: #{response.status} #{inspect(response.error)}"

    found =
      SystemTestHelper.wait_for_exchange_by_test_id(ctx.tenant.id, response.test_id, timeout: 3_000)

    assert found == nil, "#{ctx.label}: the exchange was recorded although the step said not to"
  end

  test "2. a failed exchange is recorded although record_exchange is false", ctx do
    target = unreachable_target!(ctx)

    H.create_pipeline!(target, "unrecorded failure", "/cfg-norec-fail", %{
      on_receive: [H.configuration(%{"record_exchange" => false})]
    })

    response = PipelineClient.request(target, path: "/cfg-norec-fail/echo")
    assert response.status == 502, "#{ctx.label}: #{response.status} #{inspect(response.error)}"

    exchange = H.recorded!(ctx, response.test_id)
    assert exchange.status_code == 502
  end

  test "3. the step's redaction lists apply with the tenant's redaction off", ctx do
    H.create_pipeline!(ctx, "redacting", "/cfg-redact", %{
      on_receive: [
        H.configuration(%{
          "redact_headers" => ["x-api-key"],
          "redact_query_params" => ["sig"],
          "redact_request_body" => [~S("password"\s*:\s*"[^"]*")]
        })
      ]
    })

    body = ~s({"user":"u","password":"hunter2"})

    response =
      PipelineClient.request(ctx,
        method: :post,
        path: "/cfg-redact/echo?sig=s1&page=2",
        headers: [
          {"x-api-key", "k1"},
          {"authorization", "Bearer a1"},
          {"content-type", "application/json"}
        ],
        body: body
      )

    assert response.status == 200, "#{ctx.label}: #{response.status} #{inspect(response.error)}"

    exchange = H.recorded!(ctx, response.test_id)
    headers = Map.new(exchange.request_headers, fn {k, v} -> {String.downcase(k), v} end)

    assert headers["x-api-key"] == @marker, "#{ctx.label}: #{inspect(headers)}"
    assert headers["authorization"] == "Bearer a1", "the tenant's own list is off"
    assert exchange.query_params["sig"] == @marker
    assert exchange.query_params["page"] == "2"
    refute exchange.url =~ "s1"

    assert exchange.request_text_body =~ @marker
    refute exchange.request_text_body =~ "hunter2"
    # The echo carries the request body back; the response side was not named.
    assert exchange.response_text_body =~ "hunter2"
  end

  # A row whose upstream refuses the connection: the forward door aims at an
  # unused port; the reverse door gets a site of its own pointing there, its
  # upstream being fixed when the site is created.
  defp unreachable_target!(%{door: :forward} = ctx),
    do: %{ctx | upstream: %{ctx.upstream | port: H.unused_port()}}

  defp unreachable_target!(%{door: :reverse} = ctx) do
    upstream = %{scheme: "http", host: "127.0.0.1", port: H.unused_port()}

    case ReverseSite.start(ctx, "cfgrec-#{ctx.mode}-#{System.unique_integer([:positive])}", upstream) do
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
