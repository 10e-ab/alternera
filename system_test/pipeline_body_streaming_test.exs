# Bootstrap system test environment
Code.require_file("system_test/support/system_test_bootstrap.ex")
AlterneraProxy.SystemTest.Bootstrap.start()
Code.require_file("system_test/support/pipeline_matrix.ex")

ExUnit.start(autorun: false)

defmodule AlterneraProxy.SystemTest.PipelineBodyStreamingTest do
  @moduledoc """
  Body steps that stream instead of holding (spec 047, T064: B-24…B-27),
  in every door × evaluation mode × HTTP/1.1, h2c and HTTP/2:

    * B-24: an append-only pipeline and 50 MB request and response bodies
      (`:large_body`). The bodies are not held: the client has the
      response's head and first bytes while the upstream is still sending,
      and the upstream has the request's first bytes while the client is
      still sending (each side pauses 2 s after 1 MiB, so held and streamed
      are told apart by the clock). HTTP/1.1 answers chunked and HTTP/2
      without a content-length. The streamed output is recorded.
    * B-25: a Map over a 100 MB root JSON array (`:large_body`) maps every
      element. An array that ends mid-document: a response is cut off
      (HTTP/1.1) or reset (HTTP/2) after elements went out; a request is
      answered 400. Map is an experimental plugin, installed only with the
      proxy's `:experimental_plugins` on: without it the B-25 cases are
      skipped with that reason.
    * B-26 (forward door): an HTTP/1.0 client cannot take a chunked
      answer, so a response within the pipeline's hold is held and sent
      with a length. One over the hold, in a pipeline whose `over_limit` is
      bypass, goes through untouched, close-delimited: no
      `Transfer-Encoding`, the upstream's chunks decoded, the connection
      closed after it (D-11, fixed as F38).
    * B-27: the upstream drops the connection after a streamed 10 MiB
      request began: the proxy does not retry it (the upstream sees the
      request once).
    * D-10: the same append in a pipeline with `body_max_bytes: 0` (no
      limit) streams too: nothing can be over an unlimited limit.

  Every test ends with `ProxyProbe.await_baseline!/3`.

  Run with: ./system_test/run_system_test.sh system_test/pipeline_body_streaming_test.exs
  """

  alias AlterneraProxy.SystemTest.PipelineMatrix

  use ExUnit.Case,
    async: false,
    parameterize: PipelineMatrix.rows(protocols: [:http1, :h2c, :http2])

  alias AlterneraProxy.SystemTest.BodyGen
  alias AlterneraProxy.SystemTest.PipelineClient
  alias AlterneraProxy.SystemTest.PipelineScenarioHelper, as: H
  alias AlterneraProxy.SystemTest.PipelineUpstream
  alias AlterneraProxy.SystemTest.ProxyProbe
  alias AlterneraProxy.SystemTest.TestIdentity

  @moduletag :system_test

  @mib 1_048_576

  # Map is installed only with the proxy's `:experimental_plugins` on.
  @map_skip (case ProxyProbe.available?() do
               :ok ->
                 if ProxyProbe.call!(AlterneraProxy.Pipelines.PluginRegistry, :fetch, ["map"]) == :error,
                   do: "the Map plugin is not installed on the proxy (experimental_plugins off)"

               {:skip, reason} ->
                 reason
             end)
  @stall_ms 2_000
  @suffix "+X"

  setup_all ctx do
    ctx = PipelineMatrix.setup!(ctx, "ST047 BodyStreaming")
    PipelineMatrix.put_tenant_settings!(ctx, %{body_transformations_enabled: true})

    append = fn id ->
      Map.put(H.transform([%{"action" => "append", "value" => @suffix}]), "id", id)
    end

    map = fn id ->
      %{
        "id" => id,
        "plugin" => "map",
        "settings" => %{
          "each" => "",
          "fields" => [%{"to" => "n", "from" => "id"}]
        }
      }
    end

    H.create_pipeline!(ctx, "append", "/stream-append/", %{
      on_receive: [append.("append-req")],
      on_send: [append.("append-resp")]
    })

    # Over the hold its steps are bypassed, not refused (B-26).
    H.create_pipeline!(ctx, "append bypass", "/stream-bypass/", %{
      over_limit: "bypass",
      on_receive: [append.("bypass-req")],
      on_send: [append.("bypass-resp")]
    })

    H.create_pipeline!(ctx, "append held", "/stream-held/", %{
      body_max_bytes: 8 * @mib,
      on_send: [append.("held-resp")]
    })

    H.create_pipeline!(ctx, "append unlimited", "/stream-unlimited/", %{
      body_max_bytes: 0,
      on_receive: [append.("unlimited-req")],
      on_send: [append.("unlimited-resp")]
    })

    unless @map_skip do
      H.create_pipeline!(ctx, "map", "/stream-map/", %{
        on_receive: [map.("map-req")],
        on_send: [map.("map-resp")]
      })
    end

    {:ok, ctx}
  end

  setup ctx do
    {:ok, baseline: ProxyProbe.baseline(ctx.tenant.id)}
  end

  defp settle(ctx), do: ProxyProbe.await_baseline!(ctx.baseline, ctx.tenant.id)

  defp hex(sha), do: Base.encode16(sha, case: :lower)

  defp appended_sha(bytes, seed),
    do: BodyGen.sha256_of(Stream.concat(BodyGen.stream(bytes, seed, :binary), [@suffix]))

  defp h1?(ctx), do: ctx.protocol in [:http1, :https1]

  # The upstream's echo, with the suffix the response side appended to it.
  defp echo(response) do
    size = byte_size(response.body) - byte_size(@suffix)
    assert <<json::binary-size(^size), @suffix>> = response.body
    Jason.decode!(json)
  end

  @tag :large_body
  test "B-24: an append streams 50 MB both ways without holding", ctx do
    size = 50_000_000

    request =
      PipelineMatrix.send!(ctx,
        method: "POST",
        path: "/stream-append/echo",
        body: {:gen, size, 51, :binary},
        chunked: h1?(ctx),
        stall: {@mib, @stall_ms},
        read: :full
      )

    assert request.status == 200,
           "#{ctx.label}: #{inspect(request.status)} #{inspect(request.error)}"

    echoed = echo(request)
    assert echoed["body_bytes"] == size + byte_size(@suffix)
    assert echoed["body_sha256"] == hex(appended_sha(size, 51))

    # The upstream had the first bytes before the client's pause ended.
    upstream = PipelineUpstream.timing(ctx.upstreams, request.test_id)

    assert upstream.body_first_at < request.sent_done_at - div(@stall_ms, 2),
           "#{ctx.label}: the request was held: #{inspect(upstream)}"

    response =
      PipelineMatrix.send!(ctx,
        path: "/stream-append/gen/#{size}/52/binary?stall_after=#{@mib}&stall_ms=#{@stall_ms}",
        read: :hash
      )

    assert response.status == 200,
           "#{ctx.label}: #{inspect(response.status)} #{inspect(response.error)}"

    assert response.body_bytes == size + byte_size(@suffix)
    assert response.body_sha256 == appended_sha(size, 52)

    upstream = PipelineUpstream.timing(ctx.upstreams, response.test_id)

    assert response.first_byte_at < upstream.sent_done_at - div(@stall_ms, 2),
           "#{ctx.label}: the response was held"

    assert PipelineClient.header(response, "content-length") == nil

    if h1?(ctx), do: assert(PipelineClient.header(response, "transfer-encoding") == "chunked")

    for {test_id, side} <- [{request.test_id, "request"}, {response.test_id, "response"}] do
      assert %{"status" => "streamed"} =
               get_in(H.execution!(ctx, test_id), ["summary", "body", side])

      exchange = H.recorded!(ctx, test_id)
      expected = size + byte_size(@suffix)

      assert %{^side => %{"size" => ^expected}} = exchange.rewritten_bodies,
             "#{ctx.label}: #{side}: #{inspect(exchange.rewritten_bodies)}"
    end

    settle(ctx)
  end

  if @map_skip, do: @tag(skip: @map_skip)
  @tag :large_body
  test "B-25: a Map over a 100 MB root array maps every element as it streams", ctx do
    size = 100_000_000

    response =
      PipelineMatrix.send!(ctx, path: "/stream-map/gen/#{size}/53/json_array", read: :full)

    assert response.status == 200,
           "#{ctx.label}: #{inspect(response.status)} #{inspect(response.error)}"

    mapped = Jason.decode!(response.body)
    assert length(mapped) > 100_000
    assert mapped |> Enum.with_index() |> Enum.all?(fn {element, i} -> element == %{"n" => i} end)

    assert %{"status" => "streamed"} =
             get_in(H.execution!(ctx, response.test_id), ["summary", "body", "response"])

    settle(ctx)
  end

  if @map_skip, do: @tag(skip: @map_skip)

  test "B-25: an array cut off mid-document is cut off, reset or refused", ctx do
    size = 4 * @mib
    cut = div(size, 2)

    response =
      PipelineMatrix.send!(ctx,
        path: "/stream-map/gen/#{size}/54/json_array?truncate=#{cut}",
        read: :hash
      )

    # Elements went out before the break: the response cannot be answered
    # any more, so it is broken off.
    assert response.status == 200,
           "#{ctx.label}: #{inspect(response.status)} #{inspect(response.error)}"

    assert response.error != nil, "#{ctx.label}: a cut-off array arrived as a complete response"
    assert response.body_bytes > 0

    if h1?(ctx),
      do:
        assert(
          match?(%Mint.TransportError{reason: :closed}, response.error) or
            match?(%Mint.HTTPError{}, response.error),
          inspect(response.error)
        ),
      else:
        assert(
          match?(%Mint.HTTPError{reason: {:server_closed_request, _}}, response.error),
          inspect(response.error)
        )

    cut_body =
      size
      |> BodyGen.stream(55, :json_array)
      |> Enum.to_list()
      |> IO.iodata_to_binary()
      |> binary_part(0, cut)

    request =
      PipelineMatrix.send!(ctx,
        method: "POST",
        path: "/stream-map/echo",
        headers: [{"content-type", "application/json"}],
        body: cut_body,
        read: :full
      )

    assert request.status == 400,
           "#{ctx.label}: #{inspect(request.status)} #{inspect(request.error)} #{inspect(request.body)}"

    settle(ctx)
  end

  test "B-26: an HTTP/1.0 client gets the streamed response held, with a length", ctx do
    if ctx.door != :forward or ctx.protocol != :http1 do
      IO.puts("B-26 runs at the forward door over HTTP/1.1 only (#{ctx.label})")
    else
      size = 3 * @mib
      upstream = "http://#{ctx.upstreams.plain.host}:#{ctx.upstreams.plain.port}"

      {status, headers, body} =
        http10_get(PipelineClient.new_test_id(), "#{upstream}/stream-held/gen/#{size}/56/binary")

      assert status == 200, "#{ctx.label}: HTTP/1.0 got #{status}"

      assert headers["content-length"] == Integer.to_string(size + byte_size(@suffix)),
             inspect(headers)

      refute Map.has_key?(headers, "transfer-encoding")
      assert BodyGen.sha256_of(body) == appended_sha(size, 56)

      # Over the hold (no pipeline limit, so the tenant's 1 MiB cap) a
      # bypassing pipeline's steps are skipped and the upstream's chunked
      # answer goes through untouched. RFC 9112 §6.1: never `Transfer-Encoding` to an HTTP/1.0
      # client, so it is decoded and close-delimited (D-11, fixed as F38).
      {status, headers, body} =
        http10_get(
          PipelineClient.new_test_id(),
          "#{upstream}/stream-bypass/gen/#{size}/56/binary"
        )

      assert status == 200
      refute Map.has_key?(headers, "transfer-encoding"), "#{ctx.label}: #{inspect(headers)}"
      refute Map.has_key?(headers, "content-length"), "#{ctx.label}: #{inspect(headers)}"
      assert headers["connection"] == "close", "#{ctx.label}: #{inspect(headers)}"
      assert byte_size(body) == size
      assert BodyGen.sha256_of(body) == BodyGen.sha256(size, 56, :binary)

      settle(ctx)
    end
  end

  test "B-27: an upstream dropping a streamed request is not retried", ctx do
    response =
      PipelineMatrix.send!(ctx,
        method: "POST",
        path: "/stream-append/echo?reset_after=#{@mib}",
        body: {:gen, 10 * @mib, 57, :binary},
        chunked: h1?(ctx)
      )

    assert response.status == 502 or (response.status == nil and response.error != nil),
           "#{ctx.label}: #{inspect(response.status)} #{inspect(response.error)}"

    assert length(PipelineUpstream.seen(ctx.upstreams, response.test_id)) == 1,
           "#{ctx.label}: a streamed request was sent again: #{length(PipelineUpstream.seen(ctx.upstreams, response.test_id))} times"

    settle(ctx)
  end

  test "D-10: an append under body_max_bytes 0 streams", ctx do
    size = 3 * @mib

    request =
      PipelineMatrix.send!(ctx,
        method: "POST",
        path: "/stream-unlimited/echo",
        body: {:gen, size, 58, :binary},
        chunked: h1?(ctx),
        read: :full
      )

    assert request.status == 200,
           "#{ctx.label}: #{inspect(request.status)} #{inspect(request.error)}"

    execution = H.execution!(ctx, request.test_id)

    assert String.ends_with?(request.body, @suffix),
           "#{ctx.label}: the response was not appended to: #{inspect(execution["summary"])}"

    assert echo(request)["body_sha256"] == hex(appended_sha(size, 58))

    # No limit means nothing to refuse, so the append streams (D-10, fixed).
    assert %{"status" => "streamed"} = get_in(execution, ["summary", "body", "request"])

    settle(ctx)
  end

  # A GET in HTTP/1.0 through the forward door, read to the close.
  defp http10_get(test_id, url) do
    proxy_port = String.to_integer(System.get_env("PROXY_PORT", "8888"))
    bind = Keyword.take(TestIdentity.bind_opts(:primary), [:ip])

    {:ok, socket} =
      :gen_tcp.connect(~c"127.0.0.1", proxy_port, [:binary, active: false] ++ bind, 10_000)

    head =
      [
        "GET #{url} HTTP/1.0",
        "host: #{URI.parse(url).authority}",
        "x-test-request-id: #{test_id}"
      ] ++
        Enum.map(TestIdentity.proxy_auth_headers(), fn {name, value} -> "#{name}: #{value}" end)

    :ok = :gen_tcp.send(socket, Enum.join(head, "\r\n") <> "\r\n\r\n")
    raw = read_to_close(socket, [])
    [head_text, body] = :binary.split(raw, "\r\n\r\n")
    [status_line | lines] = String.split(head_text, "\r\n")
    [_version, status | _] = String.split(status_line, " ")

    headers =
      Map.new(lines, fn line ->
        [name, value] = String.split(line, ":", parts: 2)
        {String.downcase(name), String.trim(value)}
      end)

    {String.to_integer(status), headers, body}
  end

  defp read_to_close(socket, acc) do
    case :gen_tcp.recv(socket, 0, 30_000) do
      {:ok, data} -> read_to_close(socket, [acc, data])
      {:error, :closed} -> IO.iodata_to_binary(acc)
    end
  end
end

%{failures: failures} = ExUnit.run()
System.halt(min(failures, 1))
