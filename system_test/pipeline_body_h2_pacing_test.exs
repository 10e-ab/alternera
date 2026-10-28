# Bootstrap system test environment
Code.require_file("system_test/support/system_test_bootstrap.ex")
AlterneraProxy.SystemTest.Bootstrap.start()
Code.require_file("system_test/support/pipeline_matrix.ex")
Code.require_file("system_test/support/remote_telemetry.ex")

ExUnit.start(autorun: false)

defmodule AlterneraProxy.SystemTest.PipelineBodyH2PacingTest do
  @moduledoc """
  Rewritten bodies over the HTTP/2 send caps (spec 047, T068: B-31), in
  every door × evaluation mode × h2c and HTTP/2 (h2c at the forward door
  only). A held body a pipeline rewrote is sent paced, in 64 KiB pieces
  under a high-water mark, so a peer granting flow-control window a
  little at a time gets it whole although it is larger than the 16 MiB a
  stream may queue. Until now this had only run with the cap lowered to
  128 KiB in unit tests.

    1. A rewritten 17 MiB response, and a 64 MiB one (`:large_body`), to a
       client with a 64 KiB stream window that Mint widens as it reads.
    2. A rewritten 17 MiB request to the upstream (the forward door dials
       the file's upstream over HTTP/2 too, with its default window).
    3. Four rewritten 17 MiB responses as concurrent streams on one client
       connection (`:large_body`).

  Each arrives whole (hash of the rewritten bytes), no stream is reset,
  and the proxy emits no `[:alternera_proxy, :streaming, :send_queue,
  :overflow | :stalled]` event (`RemoteTelemetry`). Every test ends with
  `ProxyProbe.await_baseline!/3`.

  Run with: ./system_test/run_system_test.sh system_test/pipeline_body_h2_pacing_test.exs
  """

  alias AlterneraProxy.SystemTest.PipelineMatrix

  use ExUnit.Case,
    async: false,
    parameterize: PipelineMatrix.rows(protocols: [:h2c, :http2])

  alias AlterneraProxy.SystemTest.BodyGen
  alias AlterneraProxy.SystemTest.PipelineClient
  alias AlterneraProxy.SystemTest.PipelineScenarioHelper, as: H
  alias AlterneraProxy.SystemTest.ProxyProbe
  alias AlterneraProxy.SystemTest.RemoteTelemetry

  @moduletag :system_test

  @mib 1_048_576
  @window 65_535
  @events [
    [:alternera_proxy, :streaming, :send_queue, :overflow],
    [:alternera_proxy, :streaming, :send_queue, :stalled]
  ]

  setup_all ctx do
    ctx = PipelineMatrix.setup!(ctx, "ST047 BodyH2Pacing")
    PipelineMatrix.put_tenant_settings!(ctx, %{body_transformations_enabled: true})

    rewrite = fn id ->
      Map.put(
        H.transform([%{"action" => "regex_replace", "pattern" => "A", "replacement" => "a"}]),
        "id",
        id
      )
    end

    # A limit, not 0, so the bodies are held whatever becomes of D-10.
    H.create_pipeline!(ctx, "paced", "/pace/", %{
      body_max_bytes: 128 * @mib,
      on_receive: [rewrite.("pace-req")],
      on_send: [rewrite.("pace-resp")]
    })

    {:ok, ctx}
  end

  setup ctx do
    handler = "st047-pacing-#{System.unique_integer([:positive])}"
    :ok = RemoteTelemetry.attach(handler, @events)
    on_exit(fn -> RemoteTelemetry.detach(handler) end)
    {:ok, baseline: ProxyProbe.baseline(ctx.tenant.id)}
  end

  defp settle(ctx) do
    assert RemoteTelemetry.drain(200) == [],
           "#{ctx.label}: the proxy reported a send-queue overflow or stall"

    ProxyProbe.await_baseline!(ctx.baseline, ctx.tenant.id)
  end

  defp hex(sha), do: Base.encode16(sha, case: :lower)

  defp rewritten_sha(bytes, seed) do
    bytes
    |> BodyGen.stream(seed, :binary)
    |> Stream.map(&String.replace(&1, "A", "a"))
    |> BodyGen.sha256_of()
  end

  defp get(ctx, bytes, seed),
    do:
      PipelineMatrix.send!(ctx,
        path: "/pace/gen/#{bytes}/#{seed}/binary",
        read: :hash,
        window: @window
      )

  defp assert_whole(ctx, response, bytes, seed) do
    assert response.status == 200,
           "#{ctx.label}: #{inspect(response.status)} #{inspect(response.error)}"

    assert response.error == nil, "#{ctx.label}: the stream ended with #{inspect(response.error)}"
    assert response.body_bytes == bytes, "#{ctx.label}: #{response.body_bytes} of #{bytes} bytes"
    assert response.body_sha256 == rewritten_sha(bytes, seed)
  end

  test "1. a rewritten 17 MiB response reaches a small-window client whole", ctx do
    response = get(ctx, 17 * @mib, 90)
    assert_whole(ctx, response, 17 * @mib, 90)
    settle(ctx)
  end

  @tag :large_body
  test "1. a rewritten 64 MiB response reaches a small-window client whole", ctx do
    response = get(ctx, 64 * @mib, 91)
    assert_whole(ctx, response, 64 * @mib, 91)
    settle(ctx)
  end

  test "2. a rewritten 17 MiB request reaches the upstream whole", ctx do
    size = 17 * @mib

    response =
      PipelineMatrix.send!(ctx,
        method: "POST",
        path: "/pace/echo",
        body: {:gen, size, 92, :binary},
        read: :full
      )

    assert response.status == 200,
           "#{ctx.label}: #{inspect(response.status)} #{inspect(response.error)}"

    echoed = Jason.decode!(response.body)
    assert echoed["body_bytes"] == size
    assert echoed["body_sha256"] == hex(rewritten_sha(size, 92))
    settle(ctx)
  end

  @tag :large_body
  test "3. four rewritten 17 MiB responses on one connection arrive whole", ctx do
    size = 17 * @mib
    seeds = [93, 94, 95, 96]

    responses =
      PipelineClient.concurrent(
        ctx,
        Enum.map(seeds, &[path: "/pace/gen/#{size}/#{&1}/binary", window: @window])
      )

    for {response, seed} <- Enum.zip(responses, seeds),
        do: assert_whole(ctx, response, size, seed)

    settle(ctx)
  end
end

%{failures: failures} = ExUnit.run()
System.halt(min(failures, 1))
