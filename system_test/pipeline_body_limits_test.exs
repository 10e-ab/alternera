# Bootstrap system test environment
Code.require_file("system_test/support/system_test_bootstrap.ex")
AlterneraProxy.SystemTest.Bootstrap.start()
Code.require_file("system_test/support/pipeline_matrix.ex")

ExUnit.start(autorun: false)

defmodule AlterneraProxy.SystemTest.PipelineBodyLimitsTest do
  @moduledoc """
  A pipeline's body limit (`body_max_bytes`, `over_limit`) against the
  tenant's cap through the live proxy (spec 047, T060: B-1…B-6), in every
  door × evaluation mode × HTTP/1.1, h2c and HTTP/2. HTTP/1.1 sends its
  bodies with a content-length; the refusal case sends one chunked too.

    * B-1: no pipeline limit, a 1.5 MiB body: over the tenant's 1 MiB cap,
      so it is not held; with `over_limit: bypass` it goes through
      untouched and the body phase is recorded skipped with "body over the
      cap" (the default, refuse, fails the body step instead).
    * B-2: a 4 MiB limit, 3 MiB request and response bodies: held and
      rewritten; the original and the rewritten body are both recorded.
    * B-3: a 4 MiB limit refusing a 6 MiB request: 413 with
      `body_too_large`, and on HTTP/1.1 the connection is closed. Then the
      same with an On error answering `${error.status}`.
    * B-4: a 6 MiB response refused: 502. A second request on the same
      client connection succeeds, and from an HTTP/1.1 client the upstream
      sees it on a new connection: the refused one was not put back in the
      pool. Behind an HTTP/2 client the bridge may have drained the body
      before the refusal stopped it, so its connection may be reused.
    * B-5: `over_limit: bypass`: the body goes through byte for byte, with
      "body over the limit".
    * B-6: two pipelines on one path with limits of 4 and 8 MiB and a
      6 MiB body: the hold takes the larger limit and both body phases run.

  B-8 (a bypass limit over 16 MiB is refused at save) is in the second
  module below; it does not depend on the door or the mode.

  Every test ends with `ProxyProbe.await_baseline!/3` (FR-049): no held
  bytes, no new spool file, memory back.

  Run with: ./system_test/run_system_test.sh system_test/pipeline_body_limits_test.exs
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

  @moduletag :system_test

  @mib 1_048_576
  @limit 4 * @mib

  setup_all ctx do
    ctx = PipelineMatrix.setup!(ctx, "ST047 BodyLimits")
    PipelineMatrix.put_tenant_settings!(ctx, %{body_transformations_enabled: true})

    H.create_pipeline!(ctx, "b1 no limit", "/lim-b1/", %{
      over_limit: "bypass",
      on_receive: [rewrite("b1-req")],
      on_send: [rewrite("b1-resp")]
    })

    H.create_pipeline!(ctx, "b2 limit", "/lim-b2/", %{
      body_max_bytes: @limit,
      on_receive: [rewrite("b2-req")],
      on_send: [rewrite("b2-resp")]
    })

    H.create_pipeline!(ctx, "b3 refuse", "/lim-b3/", %{
      body_max_bytes: @limit,
      on_receive: [rewrite("b3-req")],
      on_send: [rewrite("b3-resp")]
    })

    H.create_pipeline!(ctx, "b3 refuse answered", "/lim-b3a/", %{
      body_max_bytes: @limit,
      on_receive: [rewrite("b3a-req")],
      on_error: [H.respond("${error.status}", "${error.type}")]
    })

    H.create_pipeline!(ctx, "b5 bypass", "/lim-b5/", %{
      body_max_bytes: @limit,
      over_limit: "bypass",
      on_receive: [rewrite("b5-req")],
      on_send: [rewrite("b5-resp")]
    })

    # Two pipelines on one path: the first goes on to the second.
    H.create_pipeline!(ctx, "b6 four", "/lim-b6/", %{
      priority: 1,
      continue: true,
      body_max_bytes: @limit,
      on_receive: [rewrite("b6-four", "A", "a")]
    })

    H.create_pipeline!(ctx, "b6 eight", "/lim-b6/", %{
      priority: 2,
      body_max_bytes: 8 * @mib,
      on_receive: [rewrite("b6-eight", "B", "b")]
    })

    {:ok, ctx}
  end

  setup ctx do
    {:ok, baseline: ProxyProbe.baseline(ctx.tenant.id)}
  end

  # A step that needs the body held: a regex is not a streaming filter.
  defp rewrite(id, from \\ "A", to \\ "a"),
    do:
      Map.put(
        H.transform([%{"action" => "regex_replace", "pattern" => from, "replacement" => to}]),
        "id",
        id
      )

  defp post(ctx, path, bytes, opts) do
    PipelineMatrix.send!(
      ctx,
      opts ++ [method: "POST", path: path, body: {:gen, bytes, 11, :binary}, read: :hash]
    )
  end

  defp get(ctx, path), do: PipelineMatrix.send!(ctx, path: path, read: :hash)

  defp gen_path(prefix, bytes), do: "#{prefix}gen/#{bytes}/12/binary?length=1"

  # The SHA-256 of the generated body after replacing `from` with `to`.
  defp rewritten_sha(bytes, seed, replacements) do
    bytes
    |> BodyGen.stream(seed, :binary)
    |> Stream.map(fn chunk ->
      Enum.reduce(replacements, chunk, fn {from, to}, acc -> String.replace(acc, from, to) end)
    end)
    |> BodyGen.sha256_of()
  end

  defp hex(sha), do: Base.encode16(sha, case: :lower)

  defp echo(response) do
    assert response.status == 200,
           "expected the upstream's echo, got #{response.status} #{inspect(response.error)}"

    Jason.decode!(response.body)
  end

  defp body_phase(ctx, response, side) do
    get_in(H.execution!(ctx, response.test_id), ["summary", "body", side])
  end

  defp settle(ctx), do: ProxyProbe.await_baseline!(ctx.baseline, ctx.tenant.id)

  defp h1?(ctx), do: ctx.protocol in [:http1, :https1]

  test "B-1: with no pipeline limit, a body over the tenant's cap goes through untouched", ctx do
    size = 3 * div(@mib, 2)

    request = post(ctx, "/lim-b1/echo", size, read: :full)
    echoed = echo(request)
    assert echoed["body_bytes"] == size
    assert echoed["body_sha256"] == hex(BodyGen.sha256(size, 11, :binary))

    assert %{"status" => "skipped", "reason" => "body over the cap"} =
             body_phase(ctx, request, "request")

    response = get(ctx, gen_path("/lim-b1/", size))
    assert response.status == 200, "#{ctx.label}: #{response.status} #{inspect(response.error)}"
    assert response.body_sha256 == BodyGen.sha256(size, 12, :binary)

    assert %{"status" => "skipped", "reason" => "body over the cap"} =
             body_phase(ctx, response, "response")

    settle(ctx)
  end

  test "B-2: under a 4 MiB limit, 3 MiB bodies are held, rewritten and both copies recorded",
       ctx do
    size = 3 * @mib

    request = post(ctx, "/lim-b2/echo", size, read: :full)
    echoed = echo(request)
    assert echoed["body_bytes"] == size
    assert echoed["body_sha256"] == hex(rewritten_sha(size, 11, [{"A", "a"}]))
    assert %{"status" => "applied"} = body_phase(ctx, request, "request")

    exchange = H.recorded!(ctx, request.test_id)
    assert exchange.request_body_size == size
    assert %{"request" => %{"size" => ^size}} = exchange.rewritten_bodies

    response = get(ctx, gen_path("/lim-b2/", size))
    assert response.status == 200, "#{ctx.label}: #{response.status} #{inspect(response.error)}"
    assert response.body_bytes == size
    assert response.body_sha256 == rewritten_sha(size, 12, [{"A", "a"}])
    assert %{"status" => "applied"} = body_phase(ctx, response, "response")

    exchange = H.recorded!(ctx, response.test_id)
    assert exchange.response_body_size == size
    assert %{"response" => %{"size" => ^size}} = exchange.rewritten_bodies

    settle(ctx)
  end

  test "B-3: a request body over the limit is refused with 413 body_too_large", ctx do
    size = 6 * @mib

    for chunked? <- if(h1?(ctx), do: [false, true], else: [false]) do
      label = "#{ctx.label} chunked=#{chunked?}"
      refused = post(ctx, "/lim-b3/echo", size, chunked: chunked?)

      assert PipelineUpstream.seen(ctx.upstreams, refused.test_id) == [],
             "#{label}: a refused body reached the upstream"

      execution = H.execution!(ctx, refused.test_id)

      assert get_in(execution, ["summary", "error", "type"]) == "body_too_large",
             "#{label}: #{inspect(execution["summary"])}"

      assert get_in(execution, ["summary", "error", "status"]) == 413
      assert H.recorded!(ctx, refused.test_id).status_code == 413

      # Over HTTP/1.1 the proxy lingers after the 413 and drains the upload
      # (D-9, fixed), so a client still sending reads the answer.
      assert refused.status == 413,
             "#{label}: #{inspect(refused.status)} #{inspect(refused.error)}"

      if h1?(ctx) and refused.status == 413 do
        assert PipelineClient.header(refused, "connection") == "close",
               "#{label}: #{inspect(refused.headers)}"
      end
    end

    answered = post(ctx, "/lim-b3a/echo", size, chunked: h1?(ctx), read: :full)

    assert answered.status == 413,
           "#{ctx.label}: #{inspect(answered.status)} #{inspect(answered.error)}"

    assert answered.body == "body_too_large"

    settle(ctx)
  end

  test "B-4: a response body over the limit is refused with 502; the connection carries on",
       ctx do
    [refused, next] =
      PipelineClient.sequence(ctx, [
        [path: gen_path("/lim-b3/", 6 * @mib), read: :full],
        [path: "/lim-b3/echo", read: :full]
      ])

    assert refused.status == 502,
           "#{ctx.label}: #{inspect(refused.status)} #{inspect(refused.error)}"

    execution = H.execution!(ctx, refused.test_id)
    assert get_in(execution, ["summary", "error", "type"]) == "body_too_large"
    assert get_in(execution, ["summary", "body", "response", "status"]) == "failed"

    assert next.status == 200,
           "#{ctx.label}: the next request: #{inspect(next.status)} #{inspect(next.error)}"

    assert echo(next)["path"] == "/lim-b3/echo"

    # An HTTP/1.1 upstream connection still carrying the refused body must
    # not serve the next request. Over HTTP/2 (the forward door dials the
    # plain upstream with h2c prior knowledge) the refused stream is
    # cancelled and the connection rightly carries on. An HTTP/2 client on
    # an HTTP/1.1 upstream goes through the bridge translator, which the
    # refusal kills; the pool drops a connection whose holder dies, but a
    # translator that already read the whole body checks it in drained
    # first, and that connection is rightly reused. Only the HTTP/1.1
    # client's forwarder stops reading mid-body every time.
    assert [%{peer_port: refused_port, protocol: upstream_protocol}] =
             PipelineUpstream.seen(ctx.upstreams, refused.test_id)

    assert [%{peer_port: next_port}] = PipelineUpstream.seen(ctx.upstreams, next.test_id)

    if upstream_protocol == :"HTTP/1.1" and h1?(ctx) do
      refute refused_port == next_port, "#{ctx.label}: the refused upstream connection was reused"
    end

    settle(ctx)
  end

  test "B-5: bypass sends a body over the limit on byte for byte", ctx do
    size = 6 * @mib

    request = post(ctx, "/lim-b5/echo", size, read: :full)
    echoed = echo(request)
    assert echoed["body_sha256"] == hex(BodyGen.sha256(size, 11, :binary))

    assert %{"status" => "skipped", "reason" => "body over the limit"} =
             body_phase(ctx, request, "request")

    response = get(ctx, gen_path("/lim-b5/", size))
    assert response.status == 200, "#{ctx.label}: #{response.status} #{inspect(response.error)}"
    assert response.body_sha256 == BodyGen.sha256(size, 12, :binary)

    assert %{"status" => "skipped", "reason" => "body over the limit"} =
             body_phase(ctx, response, "response")

    settle(ctx)
  end

  test "B-6: two pipelines with limits of 4 and 8 MiB both run their body phase on 6 MiB", ctx do
    size = 6 * @mib

    request = post(ctx, "/lim-b6/echo", size, read: :full)
    echoed = echo(request)
    assert echoed["body_sha256"] == hex(rewritten_sha(size, 11, [{"A", "a"}, {"B", "b"}]))

    # One row per pipeline; rows written in the same instant have no order.
    executions = H.executions!(ctx, request.test_id, count: 2)

    for id <- ["b6-four", "b6-eight"] do
      execution =
        Enum.find(executions, &(inspect(&1["summary"]) =~ ~s("#{id}"))) ||
          flunk("no row for #{id}")

      H.assert_outcome(body_entry(execution, id), id, "applied")
    end

    settle(ctx)
  end

  # The execution row with the step's request-body entry where
  # `assert_outcome/4` looks for it.
  defp body_entry(execution, id) do
    step = H.step!(execution, id)
    put_in(execution, ["summary", "steps"], [Map.put(step["request_body"] || step, "id", id)])
  end
end

defmodule AlterneraProxy.SystemTest.PipelineBodyLimitsSaveTest do
  @moduledoc """
  B-8: a pipeline that bypasses bodies over its limit cannot set a limit
  over 16 MiB (the bypass prefix is held in memory). Refused at save by the
  JSON:API.
  """

  use ExUnit.Case, async: false

  alias AlterneraProxy.SystemTest.PipelineScenarioHelper, as: H

  @moduletag :system_test

  setup_all do
    {:ok, H.setup_context!("ST047 SaveLimits")}
  end

  test "B-8: a bypass limit over 16 MiB is refused at save", ctx do
    url = "#{H.api_base()}/tenants/#{ctx.tenant.id}/pipelines"

    attrs = %{
      name: "#{ctx.prefix} b8",
      enabled: true,
      host_pattern: "localhost",
      priority: 1,
      tenant_id: ctx.tenant.id,
      body_max_bytes: 16 * 1_048_576 + 1,
      over_limit: "bypass",
      before: [H.set_header("x-b8", "1")],
      implementation: [H.upstream_step()]
    }

    headers = [
      {"authorization", "Bearer #{ctx.api_key}"},
      {"content-type", "application/vnd.api+json"}
    ]

    body = Jason.encode!(%{data: %{type: "pipeline", attributes: attrs}})
    {:ok, response} = Req.post(url, body: body, headers: headers, retry: false)

    assert response.status in [400, 422],
           "a bypass limit over 16 MiB was saved: #{inspect(response.body)}"

    assert inspect(response.body) =~ "body_max_bytes"

    at_cap =
      Jason.encode!(%{
        data: %{type: "pipeline", attributes: %{attrs | body_max_bytes: 16 * 1_048_576}}
      })

    {:ok, saved} = Req.post(url, body: at_cap, headers: headers, retry: false)

    assert saved.status in [200, 201],
           "a bypass limit of exactly 16 MiB was refused: #{inspect(saved.body)}"
  end
end

%{failures: failures} = ExUnit.run()
System.halt(min(failures, 1))
