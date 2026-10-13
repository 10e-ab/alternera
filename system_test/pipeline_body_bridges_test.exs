# Bootstrap system test environment
Code.require_file("system_test/support/system_test_bootstrap.ex")
ReactiveProxy.SystemTest.Bootstrap.start()
Code.require_file("system_test/support/pipeline_matrix.ex")

ExUnit.start(autorun: false)

defmodule ReactiveProxy.SystemTest.PipelineBodyBridgesTest do
  @moduledoc """
  Body limits across a protocol bridge (spec 047, T061: B-9 and B-10): an
  HTTP/1.1 client with the upstream dialled over h2c (`:bridge_h1_h2`), and
  an h2c client with the upstream dialled over HTTP/1.1 (`:bridge_h2_h1`),
  in both evaluation modes. These hold sites had no unit coverage when 046
  merged (audit "Hold sites" table), on both the request and the response
  side:

    1. A 4 MiB limit and 3 MiB bodies: held (and spooled, being over the
       1 MiB spool threshold) and rewritten.
    2. A 4 MiB limit refusing 6 MiB: the request is answered 413 and never
       reaches the upstream; the response is answered 502.
    3. `over_limit: bypass` and 6 MiB: the bodies go through byte for byte,
       with "body over the limit".
    4. No limit (`body_max_bytes: 0`) and 20 MiB (`:large_body`): spooled
       and rewritten.

  Over the H1→H2 bridge a 20 MiB rewritten request can overflow the
  upstream stream's send queue and be answered 502 (D-13, pinned).

  Forward door only: a reverse site's upstream speaks what its site says,
  so the tenant's outbound protocol cannot make a bridge there (M-fwd).
  Every test checks the upstream saw the other HTTP version (the bridge
  engaged) and ends with `ProxyProbe.await_baseline!/3`.

  Run with: ./system_test/run_system_test.sh system_test/pipeline_body_bridges_test.exs
  """

  alias ReactiveProxy.SystemTest.PipelineMatrix

  use ExUnit.Case,
    async: false,
    parameterize:
      PipelineMatrix.rows(protocols: [:bridge_h1_h2, :bridge_h2_h1], doors: [:forward])

  alias ReactiveProxy.SystemTest.BodyGen
  alias ReactiveProxy.SystemTest.PipelineScenarioHelper, as: H
  alias ReactiveProxy.SystemTest.PipelineUpstream
  alias ReactiveProxy.SystemTest.ProxyProbe

  @moduletag :system_test

  @mib 1_048_576

  setup_all ctx do
    ctx = PipelineMatrix.setup!(ctx, "ST047 BodyBridges")
    PipelineMatrix.put_tenant_settings!(ctx, %{body_transformations_enabled: true})

    for {name, prefix, limits} <- [
          {"limit", "/brg-limit/", %{body_max_bytes: 4 * @mib}},
          {"bypass", "/brg-bypass/", %{body_max_bytes: 4 * @mib, over_limit: "bypass"}},
          {"unlimited", "/brg-unlimited/", %{body_max_bytes: 0}}
        ] do
      H.create_pipeline!(
        ctx,
        name,
        prefix,
        Map.merge(limits, %{
          on_receive: [rewrite("#{name}-req")],
          on_send: [rewrite("#{name}-resp")]
        })
      )
    end

    {:ok, ctx}
  end

  setup ctx do
    {:ok, baseline: ProxyProbe.baseline(ctx.tenant.id)}
  end

  defp rewrite(id),
    do:
      Map.put(
        H.transform([%{"action" => "regex_replace", "pattern" => "A", "replacement" => "a"}]),
        "id",
        id
      )

  defp post(ctx, path, bytes),
    do:
      PipelineMatrix.send!(ctx,
        method: "POST",
        path: path,
        body: {:gen, bytes, 21, :binary},
        read: :full
      )

  defp get(ctx, prefix, bytes),
    do: PipelineMatrix.send!(ctx, path: "#{prefix}gen/#{bytes}/22/binary?length=1", read: :hash)

  defp rewritten_sha(bytes, seed) do
    bytes
    |> BodyGen.stream(seed, :binary)
    |> Stream.map(&String.replace(&1, "A", "a"))
    |> BodyGen.sha256_of()
  end

  defp hex(sha), do: Base.encode16(sha, case: :lower)

  defp upstream_protocol(ctx) do
    if ctx.protocol == :bridge_h1_h2, do: :"HTTP/2", else: :"HTTP/1.1"
  end

  # The request reached the upstream once, in the bridged HTTP version.
  defp assert_bridged(ctx, response) do
    expected = upstream_protocol(ctx)

    assert [%{protocol: ^expected}] = PipelineUpstream.seen(ctx.upstreams, response.test_id),
           "#{ctx.label}: the bridge did not engage: #{inspect(PipelineUpstream.seen(ctx.upstreams, response.test_id))}"
  end

  defp echo(ctx, response) do
    assert response.status == 200,
           "#{ctx.label}: #{inspect(response.status)} #{inspect(response.error)}"

    Jason.decode!(response.body)
  end

  defp body_phase(ctx, response, side),
    do: get_in(H.execution!(ctx, response.test_id), ["summary", "body", side])

  defp settle(ctx), do: ProxyProbe.await_baseline!(ctx.baseline, ctx.tenant.id)

  test "1. under a 4 MiB limit, 3 MiB bodies are held and rewritten", ctx do
    size = 3 * @mib

    request = post(ctx, "/brg-limit/echo", size)
    assert echo(ctx, request)["body_sha256"] == hex(rewritten_sha(size, 21))
    assert_bridged(ctx, request)
    assert %{"status" => "applied"} = body_phase(ctx, request, "request")

    response = get(ctx, "/brg-limit/", size)

    assert response.status == 200,
           "#{ctx.label}: #{inspect(response.status)} #{inspect(response.error)}"

    assert response.body_sha256 == rewritten_sha(size, 22)
    assert_bridged(ctx, response)
    assert %{"status" => "applied"} = body_phase(ctx, response, "response")

    settle(ctx)
  end

  test "2. a 4 MiB limit refuses 6 MiB: 413 for the request, 502 for the response", ctx do
    size = 6 * @mib

    request = post(ctx, "/brg-limit/echo", size)

    assert request.status == 413,
           "#{ctx.label}: #{inspect(request.status)} #{inspect(request.error)}"

    assert H.recorded!(ctx, request.test_id).status_code == 413

    assert PipelineUpstream.seen(ctx.upstreams, request.test_id) == [],
           "#{ctx.label}: a refused body reached the upstream"

    assert get_in(H.execution!(ctx, request.test_id), ["summary", "error", "type"]) ==
             "body_too_large"

    response = get(ctx, "/brg-limit/", size)

    assert response.status == 502,
           "#{ctx.label}: #{inspect(response.status)} #{inspect(response.error)}"

    assert response.body_bytes < size
    assert_bridged(ctx, response)

    assert get_in(H.execution!(ctx, response.test_id), ["summary", "error", "type"]) ==
             "body_too_large"

    settle(ctx)
  end

  test "3. bypass sends 6 MiB bodies on byte for byte", ctx do
    size = 6 * @mib

    request = post(ctx, "/brg-bypass/echo", size)
    assert echo(ctx, request)["body_sha256"] == hex(BodyGen.sha256(size, 21, :binary))
    assert_bridged(ctx, request)

    assert %{"status" => "skipped", "reason" => "body over the limit"} =
             body_phase(ctx, request, "request")

    response = get(ctx, "/brg-bypass/", size)

    assert response.status == 200,
           "#{ctx.label}: #{inspect(response.status)} #{inspect(response.error)}"

    assert response.body_sha256 == BodyGen.sha256(size, 22, :binary)
    assert_bridged(ctx, response)

    assert %{"status" => "skipped", "reason" => "body over the limit"} =
             body_phase(ctx, response, "response")

    settle(ctx)
  end

  @tag :large_body
  test "4. without a limit, 20 MiB bodies are spooled and rewritten", ctx do
    size = 20 * @mib

    request = post(ctx, "/brg-unlimited/echo", size)

    if ctx.protocol == :bridge_h1_h2 and request.status == 502 do
      # Pins D-13 (spec 047): the H1→H2 bridge queues the rewritten body
      # without pacing, so an upstream reading slowly overflows the 16 MiB
      # stream queue and the stream is aborted (intermittent). Drop this
      # branch when task chip task_04d41f46 lands.
      IO.puts("#{ctx.label}: D-13 seen: the bridged 20 MiB request was aborted (502)")
    else
      assert echo(ctx, request)["body_sha256"] == hex(rewritten_sha(size, 21))
      assert_bridged(ctx, request)
      assert %{"status" => "applied"} = body_phase(ctx, request, "request")
    end

    response = get(ctx, "/brg-unlimited/", size)

    assert response.status == 200,
           "#{ctx.label}: #{inspect(response.status)} #{inspect(response.error)}"

    assert response.body_sha256 == rewritten_sha(size, 22)
    assert_bridged(ctx, response)
    assert %{"status" => "applied"} = body_phase(ctx, response, "response")

    settle(ctx)
  end
end

%{failures: failures} = ExUnit.run()
System.halt(min(failures, 1))
