# Bootstrap system test environment
Code.require_file("system_test/support/system_test_bootstrap.ex")
Code.require_file("system_test/support/streaming_raw_upstream_helper.ex")
ReactiveProxy.SystemTest.Bootstrap.start()
Code.require_file("system_test/support/pipeline_matrix.ex")

ExUnit.start(autorun: false)

defmodule ReactiveProxy.SystemTest.PipelineSecretsWireWritersTest do
  @moduledoc """
  A step's secret reference resolved by each writer that sends bytes to the
  upstream (spec 047, T032: FR-022, FR-025, V-3, V-12, V-14, V-16), in
  every door × evaluation mode × HTTP/1.1, h2c and HTTP/2:

    1. A Transform `json_set` writes `{{secret.KEY}}` into the request body
       (`BodyRewrite`'s request side). The upstream gets the value; the
       recorded rewritten body holds the reference, no value, no token.
    2. A Script's `tenant.secret("KEY")` written to a request header.
    3. A secret in a query parameter is percent-encoded on the wire: a
       value with a space, `&` and `=` arrives as one parameter.
    4. A secret whose value holds CR LF is refused for a header (502) and
       nothing reaches the upstream.
    5. A secret deleted after the pipeline was saved fails the exchange
       closed (`unresolved_variable`) and nothing reaches the upstream.

  The forward door's pool retry and the reverse door's bridges and
  WebSocket upgrade are the two modules below.

  Run with: ./system_test/run_system_test.sh system_test/pipeline_secrets_wire_writers_test.exs
  """

  alias ReactiveProxy.SystemTest.PipelineMatrix

  use ExUnit.Case,
    async: false,
    parameterize: PipelineMatrix.rows(protocols: [:http1, :h2c, :http2])

  alias ReactiveProxy.SystemTest.PipelineScenarioHelper, as: H
  alias ReactiveProxy.SystemTest.PipelineUpstream
  alias ReactiveProxy.SystemTest.SecretVars

  @moduletag :system_test

  @key "ST047_WW_KEY"
  @query_key "ST047_WW_QUERY"
  @crlf_key "ST047_WW_CRLF"
  @gone_key "ST047_WW_GONE"
  @secret_value "ww-s3cr3t-#{System.unique_integer([:positive])}"
  @query_value "a b&c=d #{System.unique_integer([:positive])}"

  setup_all ctx do
    ctx = PipelineMatrix.setup!(ctx, "ST047 WireWriters")
    PipelineMatrix.put_tenant_settings!(ctx, %{body_transformations_enabled: true})
    SecretVars.sweep(ctx, "ST047_WW_")
    SecretVars.create!(ctx, @key, @secret_value, true)
    SecretVars.create!(ctx, @query_key, @query_value, true)
    SecretVars.create!(ctx, @crlf_key, "line1\r\nInjected: yes", true)

    H.create_pipeline!(ctx, "body", "/ww-body", %{
      on_receive: [
        H.transform([%{"action" => "json_set", "field" => "token", "value" => SecretVars.ref(@key)}])
      ]
    })

    H.create_pipeline!(ctx, "script", "/ww-script", %{
      on_receive: [
        Map.put(
          H.script(~s{return "Bearer " .. tenant.secret("#{@key}")}, %{
            "target" => %{"in" => "request_headers", "name" => "X-Script-Token"}
          }),
          "id",
          "script-secret"
        )
      ]
    })

    H.create_pipeline!(ctx, "query", "/ww-query", %{
      on_receive: [
        %{
          "plugin" => "rewrite",
          "settings" => %{
            "rewrites" => [%{"type" => "query", "add" => %{"q" => SecretVars.ref(@query_key)}}]
          }
        }
      ]
    })

    H.create_pipeline!(ctx, "crlf", "/ww-crlf", %{
      on_receive: [H.set_header("X-Crlf", SecretVars.ref(@crlf_key))]
    })

    {:ok, ctx}
  end

  test "1. a secret a step writes into the request body", ctx do
    response =
      PipelineMatrix.send!(ctx,
        method: "POST",
        path: "/ww-body/echo",
        headers: [{"content-type", "application/json"}],
        body: Jason.encode!(%{order: 7})
      )

    echo = echo!(ctx, response)
    sent = Jason.decode!(echo["body"])
    assert sent == %{"order" => 7, "token" => @secret_value}

    exchange = H.recorded!(ctx, response.test_id)
    recorded = Map.take(exchange, [:request_text_body, :rewritten_bodies, :request_headers])
    SecretVars.refute_leak(recorded, @key, @secret_value, "the recording (#{ctx.label})")

    assert inspect(exchange.rewritten_bodies, printable_limit: :infinity) =~ SecretVars.ref(@key),
           "the rewritten body should hold the reference: #{inspect(exchange.rewritten_bodies)}"
  end

  test "2. a Script's tenant.secret written to a request header", ctx do
    response = PipelineMatrix.send!(ctx, path: "/ww-script/echo")

    echo = echo!(ctx, response)
    assert echo["headers"]["x-script-token"] == ["Bearer #{@secret_value}"]

    exchange = H.recorded!(ctx, response.test_id)
    assert SecretVars.header(exchange.request_headers, "x-script-token") == "Bearer #{SecretVars.ref(@key)}"
    SecretVars.refute_leak(exchange.request_headers, @key, @secret_value, "the recorded headers")

    execution = H.execution!(ctx, response.test_id)
    H.assert_outcome(execution, "script-secret", "applied")
    SecretVars.refute_leak(execution, @key, @secret_value, "the execution row")
  end

  test "3. a secret in the query is percent-encoded on the wire", ctx do
    response = PipelineMatrix.send!(ctx, path: "/ww-query/echo?page=1")

    echo = echo!(ctx, response)
    query = URI.decode_query(echo["query"])
    assert query["q"] == @query_value, "raw query: #{echo["query"]}"
    assert query["page"] == "1"
    refute echo["query"] =~ " "
  end

  test "4. a secret with a line break is refused for a header and nothing is sent", ctx do
    response = PipelineMatrix.send!(ctx, path: "/ww-crlf/echo")

    assert PipelineUpstream.seen(ctx.upstreams, response.test_id) == [],
           "#{ctx.label}: the request reached the upstream"

    if ctx.door == :reverse and ctx.protocol == :http2 do
      # Pins D-7 (spec 047): at the reverse door over HTTP/2 the refusal
      # resets the stream (INTERNAL_ERROR) instead of answering 502 as the
      # forward door does; it still fails closed. Flip when D-7 is fixed.
      assert match?(%{reason: {:server_closed_request, :internal_error}}, response.error),
             "#{ctx.label}: status #{inspect(response.status)} error #{inspect(response.error)}"
    else
      assert response.status == 502,
             "#{ctx.label}: status #{inspect(response.status)} error #{inspect(response.error)} body #{inspect(response.body)}"
    end
  end

  test "5. a secret deleted after the pipeline was saved fails closed", ctx do
    id = SecretVars.create!(ctx, @gone_key, "gone-#{System.unique_integer([:positive])}", true)
    path = "/ww-gone-#{ctx.mode}-#{ctx.protocol}"

    H.create_pipeline!(ctx, "gone #{ctx.protocol}", path, %{
      on_receive: [Map.put(H.set_header("X-Gone", SecretVars.ref(@gone_key)), "id", "gone-secret")]
    })

    :ok = SecretVars.delete(ctx, id)
    H.propagate(ctx)

    response = PipelineMatrix.send!(ctx, path: path <> "/echo")

    assert response.status == 502, "#{ctx.label}: #{response.status} #{response.body}"
    assert PipelineUpstream.seen(ctx.upstreams, response.test_id) == []
  end

  defp echo!(ctx, response) do
    assert response.error == nil, "#{ctx.label}: #{inspect(response.error)}"
    assert response.status == 200, "#{ctx.label}: #{response.status} #{response.body}"
    Jason.decode!(response.body)
  end
end

defmodule ReactiveProxy.SystemTest.PipelineSecretsRetryTest do
  @moduledoc """
  The forward door's pool retry resends a step's secret (spec 047, V-17),
  in both evaluation modes: the upstream closes the first connection after
  reading the head, the proxy retries the safe GET on a new connection, and
  the retry carries the value too. The exchange is recorded once, holding
  the reference.
  """

  alias ReactiveProxy.SystemTest.PipelineMatrix

  use ExUnit.Case,
    async: false,
    parameterize: PipelineMatrix.rows(doors: [:forward], protocols: [:http1])

  alias ReactiveProxy.SystemTest.PipelineScenarioHelper, as: H
  alias ReactiveProxy.SystemTest.SecretVars
  alias ReactiveProxy.SystemTest.SystemTestHelper

  @moduletag :system_test

  @key "ST047_WWR_KEY"
  @secret_value "wwr-s3cr3t-#{System.unique_integer([:positive])}"

  setup_all ctx do
    ctx = PipelineMatrix.setup!(ctx, "ST047 WireRetry")
    SecretVars.sweep(ctx, "ST047_WWR_")
    SecretVars.create!(ctx, @key, @secret_value, true)
    {:ok, ctx}
  end

  test "a retried request carries the secret again", ctx do
    {port, heads} = start_close_then_answer_upstream()

    H.create_pipeline!(ctx, "retry", "/wwr", %{
      on_receive: [
        H.configuration(%{"retry_policy" => "safe"}),
        H.set_header("X-Partner-Token", "Bearer #{SecretVars.ref(@key)}")
      ]
    })

    {response, test_id} = SystemTestHelper.make_proxy_request(to: "http://localhost:#{port}/wwr")
    assert response.status == 200, "the retry did not get through: #{response.status} #{response.body}"

    [first, second] = Task.await(heads, 15_000)
    assert first =~ "x-partner-token: Bearer #{@secret_value}\r\n" or first =~ ~r/x-partner-token: Bearer #{Regex.escape(@secret_value)}/i
    assert second =~ ~r/x-partner-token: Bearer #{Regex.escape(@secret_value)}/i

    exchange = H.recorded!(ctx, test_id)
    assert SecretVars.header(exchange.request_headers, "x-partner-token") == "Bearer #{SecretVars.ref(@key)}"
    SecretVars.refute_leak(Map.take(exchange, [:request_headers, :url]), @key, @secret_value, "the recording")
  end

  # Accepts two connections: closes the first after reading its head, and
  # answers the second with 200. The task returns both heads.
  defp start_close_then_answer_upstream do
    {:ok, listen} = :gen_tcp.listen(0, [:binary, active: false, reuseaddr: true, ip: {127, 0, 0, 1}])
    {:ok, port} = :inet.port(listen)

    task =
      Task.async(fn ->
        {:ok, first} = :gen_tcp.accept(listen, 10_000)
        first_head = recv_head(first, <<>>)
        :gen_tcp.close(first)

        {:ok, second} = :gen_tcp.accept(listen, 10_000)
        second_head = recv_head(second, <<>>)
        :ok = :gen_tcp.send(second, "HTTP/1.1 200 OK\r\ncontent-length: 2\r\nconnection: close\r\n\r\nok")
        :gen_tcp.close(second)
        :gen_tcp.close(listen)
        [first_head, second_head]
      end)

    {port, task}
  end

  defp recv_head(socket, acc) do
    if String.contains?(acc, "\r\n\r\n") do
      acc
    else
      case :gen_tcp.recv(socket, 0, 10_000) do
        {:ok, data} -> recv_head(socket, acc <> data)
        {:error, _} -> acc
      end
    end
  end
end

defmodule ReactiveProxy.SystemTest.PipelineSecretsReverseWritersTest do
  @moduledoc """
  The reverse door's other wire writers with a secret (spec 047, V-15), in
  both evaluation modes — each with a reverse site of its own whose fixed
  upstream speaks what the case needs:

    1. HTTP/1.1 client → HTTP/2-only (h2c) upstream: the H1→H2 bridge.
    2. HTTP/2 client (TLS listener) → HTTP/1.1-only upstream: the H2→H1
       translator.
    3. A WebSocket upgrade on the plain listener: the upgrade head.

  Each checks the value reached the upstream, the client's own reference
  went as text, and the recording holds the reference.
  """

  alias ReactiveProxy.SystemTest.PipelineMatrix

  use ExUnit.Case,
    async: false,
    parameterize: PipelineMatrix.rows(doors: [:reverse], protocols: [:http1])

  alias ReactiveProxy.SystemTest.PipelineClient
  alias ReactiveProxy.SystemTest.PipelineScenarioHelper, as: H
  alias ReactiveProxy.SystemTest.ReverseSite
  alias ReactiveProxy.SystemTest.SecretVars
  alias ReactiveProxy.SystemTest.StreamingRawUpstreamHelper, as: RawUpstream
  alias ReactiveProxy.SystemTest.SystemTestHelper

  @moduletag :system_test

  @key "ST047_WWV_KEY"
  @secret_value "wwv-s3cr3t-#{System.unique_integer([:positive])}"

  setup_all ctx do
    ctx = PipelineMatrix.setup!(ctx, "ST047 ReverseWriters")
    SecretVars.sweep(ctx, "ST047_WWV_")
    SecretVars.create!(ctx, @key, @secret_value, true)
    {:ok, ctx}
  end

  test "1. HTTP/1.1 client to an h2c-only upstream (H1→H2 bridge)", ctx do
    tenant = SystemTestHelper.get_system_test_tenant()
    {:ok, _} = SystemTestHelper.update_tenant_outbound_protocol(tenant, :http2)

    on_exit(fn ->
      SystemTestHelper.update_tenant_outbound_protocol(SystemTestHelper.get_system_test_tenant(), :http1)
    end)

    {:ok, _} =
      TestServer.start(
        scheme: :http,
        http_server:
          {TestServer.HTTPServer.Bandit,
           [http_1_options: [enabled: false], http_2_options: [enabled: true]]}
      )

    TestServer.add("/wwv-h1h2", via: :get, to: &echo_headers/1)
    site_ctx = site!(ctx, "wwv-h1h2", URI.parse(TestServer.url("/")).port)
    H.create_pipeline!(site_ctx, "h1-h2", "/wwv-h1h2", %{on_receive: [secret_header()]})

    response = request(site_ctx, :http1, "/wwv-h1h2")
    assert_values_and_text(site_ctx, response)
    assert H.recorded!(ctx, response.test_id).upstream_protocol == "HTTP/2", "the bridge did not engage"
  end

  test "2. HTTP/2 client to an HTTP/1.1-only upstream (H2→H1)", ctx do
    {:ok, pid} =
      Bandit.start_link(
        plug: __MODULE__.EchoPlug,
        port: 0,
        ip: {127, 0, 0, 1},
        startup_log: false,
        http_1_options: [enabled: true],
        http_2_options: [enabled: false]
      )

    {:ok, {_, port}} = ThousandIsland.listener_info(pid)
    site_ctx = site!(ctx, "wwv-h2h1", port)
    H.create_pipeline!(site_ctx, "h2-h1", "/wwv-h2h1", %{on_receive: [secret_header()]})

    response = request(site_ctx, :http2, "/wwv-h2h1")
    assert_values_and_text(site_ctx, response)

    assert H.recorded!(ctx, response.test_id).upstream_protocol in ["HTTP/1.1", "HTTP/1.0"],
           "the H2→H1 translator did not engage"
  end

  test "3. a WebSocket upgrade on the reverse plain listener", ctx do
    key = Base.encode64(:crypto.strong_rand_bytes(16))
    accept = Base.encode64(:crypto.hash(:sha, key <> "258EAFA5-E914-47DA-95CA-C5AB0DC85B11"))

    {port, upstream} =
      RawUpstream.start_capture_upstream(
        response:
          "HTTP/1.1 101 Switching Protocols\r\nUpgrade: websocket\r\n" <>
            "Connection: Upgrade\r\nSec-WebSocket-Accept: #{accept}\r\n\r\n"
      )

    site_ctx = site!(ctx, "wwv-ws", port)
    H.create_pipeline!(site_ctx, "ws", "/wwv-ws", %{on_receive: [secret_header()]})

    test_id = "wwv-ws-#{System.unique_integer([:positive])}"
    {:ok, sock} = :gen_tcp.connect(~c"127.0.0.1", ReverseSite.http_port(), [:binary, active: false], 5_000)

    :ok =
      :gen_tcp.send(
        sock,
        "GET /wwv-ws HTTP/1.1\r\nHost: #{site_ctx.site.host}\r\n" <>
          "Upgrade: websocket\r\nConnection: Upgrade\r\n" <>
          "Sec-WebSocket-Key: #{key}\r\nSec-WebSocket-Version: 13\r\n" <>
          "x-test-request-id: #{test_id}\r\n" <>
          "X-Client-Token: #{SecretVars.ref(@key)}\r\n\r\n"
      )

    head = Task.await(upstream, 15_000)
    {:ok, reply} = :gen_tcp.recv(sock, 0, 5_000)
    :gen_tcp.close(sock)

    assert reply =~ "101", "the upgrade must be switched, got #{inspect(reply)}"
    assert head =~ ~r/x-partner-token: Bearer #{Regex.escape(@secret_value)}\r\n/i
    assert head =~ ~r/x-client-token: #{Regex.escape(SecretVars.ref(@key))}\r\n/i
    refute head =~ SecretVars.stamped(@key)

    exchange = H.recorded!(ctx, test_id)
    assert SecretVars.header(exchange.request_headers, "x-partner-token") == "Bearer #{SecretVars.ref(@key)}"
  end

  defp secret_header, do: H.set_header("X-Partner-Token", "Bearer #{SecretVars.ref(@key)}")

  # A site of its own for one case, and a context whose pipelines match it.
  defp site!(ctx, slug, port) do
    case ReverseSite.start(ctx, "#{slug}-#{ctx.mode}", %{scheme: "http", host: "127.0.0.1", port: port}) do
      {:ok, site} ->
        on_exit(fn -> ReverseSite.stop(site) end)
        %{ctx | site: site, host_pattern: "^" <> Regex.escape(site.host) <> "(:\\d+)?$"}

      {:skip, reason} ->
        flunk("reverse site for #{slug}: #{reason}")
    end
  end

  defp request(site_ctx, protocol, path) do
    PipelineClient.request(%{door: :reverse, protocol: protocol, site: site_ctx.site},
      path: path,
      headers: [{"x-client-token", SecretVars.ref(@key)}]
    )
  end

  defp assert_values_and_text(ctx, response) do
    assert response.error == nil, "#{inspect(response.error)}"
    assert response.status == 200, "#{response.status} #{response.body}"
    received = Jason.decode!(response.body)
    assert received["token"] == ["Bearer #{@secret_value}"]
    assert received["client"] == [SecretVars.ref(@key)]

    exchange = H.recorded!(ctx, response.test_id)
    assert SecretVars.header(exchange.request_headers, "x-partner-token") == "Bearer #{SecretVars.ref(@key)}"
    SecretVars.refute_leak(Map.take(exchange, [:request_headers, :url]), @key, @secret_value, "the recording")
  end

  defp echo_headers(conn) do
    body =
      Jason.encode!(%{
        token: Plug.Conn.get_req_header(conn, "x-partner-token"),
        client: Plug.Conn.get_req_header(conn, "x-client-token")
      })

    Plug.Conn.send_resp(conn, 200, body)
  end

  defmodule EchoPlug do
    @moduledoc false
    @behaviour Plug

    @impl Plug
    def init(opts), do: opts

    @impl Plug
    def call(conn, _opts) do
      body =
        Jason.encode!(%{
          token: Plug.Conn.get_req_header(conn, "x-partner-token"),
          client: Plug.Conn.get_req_header(conn, "x-client-token")
        })

      Plug.Conn.send_resp(conn, 200, body)
    end
  end
end

%{failures: failures} = ExUnit.run()
System.halt(min(failures, 1))
