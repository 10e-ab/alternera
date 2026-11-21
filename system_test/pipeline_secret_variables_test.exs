# Bootstrap system test environment
Code.require_file("system_test/support/system_test_bootstrap.ex")
Code.require_file("system_test/support/streaming_raw_upstream_helper.ex")
AlterneraProxy.SystemTest.Bootstrap.start()
Code.require_file("system_test/support/pipeline_matrix.ex")

ExUnit.start(autorun: false)

defmodule AlterneraProxy.SystemTest.PipelineSecretVariablesTest do
  @moduledoc """
  Tenant variables in pipeline steps through the live proxy, in every door
  (forward, reverse) × evaluation mode × HTTP/1.1 and HTTP/2 (spec 047,
  T030; feature 046 resolves secrets at the wire):

    1. A Rewrite step sets a header from a secret (`Bearer
       {{secret.KEY}}`), a header from a plain variable (`{{ENV}}`) and a
       query parameter from the secret. The upstream receives the values;
       the recorded exchange holds the references where they went
       (`request_headers`, `forwarded_url`) and neither the value nor a
       per-exchange token anywhere on the request side.
    2. A step referencing a variable the tenant does not define fails the
       exchange closed (500, code `unresolved_variable`)
       and nothing reaches the upstream.
    3. A `{{secret.KEY}}` the client writes itself, in a header and the
       query, reaches the upstream as the text it wrote, beside a pipeline
       that sends the secret in another header: only a step's reference,
       stamped with the exchange's token, is resolved.

  The upstream echoes what it received, so its response body holds the
  value: an upstream echo is recorded as it came (a documented limit), and
  the recording check covers the request side.

  The bridges and the WebSocket upgrade through the forward door's CONNECT
  tunnel are `PipelineSecretVariablesBridgeTest` below.

  Run with: ./system_test/run_system_test.sh system_test/pipeline_secret_variables_test.exs
  """

  alias AlterneraProxy.SystemTest.PipelineMatrix

  use ExUnit.Case,
    async: false,
    parameterize: PipelineMatrix.rows(protocols: [:http1, :http2])

  alias AlterneraProxy.SystemTest.PipelineScenarioHelper, as: H
  alias AlterneraProxy.SystemTest.PipelineUpstream
  alias AlterneraProxy.SystemTest.SecretVars

  @moduletag :system_test

  @key "ST047_PV_KEY"
  @env "ST047_PV_ENV"
  @secret_value "pv-s3cr3t-#{System.unique_integer([:positive])}"

  setup_all ctx do
    ctx = PipelineMatrix.setup!(ctx, "ST047 SecretVars")
    SecretVars.sweep(ctx, "ST047_PV_")
    SecretVars.create!(ctx, @key, @secret_value, true)
    SecretVars.create!(ctx, @env, "staging", false)

    H.create_pipeline!(ctx, "secret", "/pv-secret", %{
      on_receive: [
        %{
          "plugin" => "rewrite",
          "settings" => %{
            "rewrites" => [
              %{
                "type" => "headers",
                "set" => %{
                  "X-Partner-Token" => "Bearer #{SecretVars.ref(@key)}",
                  "X-Partner-Env" => SecretVars.plain_ref(@env)
                }
              },
              %{"type" => "query", "add" => %{"pkey" => SecretVars.ref(@key)}}
            ]
          }
        }
      ]
    })

    H.create_pipeline!(ctx, "missing", "/pv-missing", %{
      on_receive: [
        Map.put(H.set_header("X-Partner-Token", "{{ST047_PV_NOT_DEFINED}}"), "id", "missing-var")
      ]
    })

    H.create_pipeline!(ctx, "client", "/pv-client", %{
      on_receive: [H.set_header("X-Partner-Token", "Bearer #{SecretVars.ref(@key)}")]
    })

    {:ok, ctx}
  end

  test "1. a secret reaches the upstream and is recorded as its reference", ctx do
    response = PipelineMatrix.send!(ctx, path: "/pv-secret/echo?page=2")
    assert response.status == 200, "#{ctx.label}: #{response.status} #{inspect(response.error)}"

    echo = Jason.decode!(response.body)
    assert echo["headers"]["x-partner-token"] == ["Bearer #{@secret_value}"]
    assert echo["headers"]["x-partner-env"] == ["staging"]
    assert URI.decode_query(echo["query"])["pkey"] == @secret_value

    exchange = H.recorded!(ctx, response.test_id)
    request_side = Map.take(exchange, [:url, :forwarded_url, :request_headers, :query_params])
    SecretVars.refute_leak(request_side, @key, @secret_value, "the recorded request")

    assert SecretVars.header(exchange.request_headers, "x-partner-token") ==
             "Bearer #{SecretVars.ref(@key)}"

    assert SecretVars.header(exchange.request_headers, "x-partner-env") == "staging"
    assert URI.decode_www_form(exchange.forwarded_url || "") =~ "pkey=#{SecretVars.ref(@key)}"

    SecretVars.refute_leak(H.execution!(ctx, response.test_id), @key, @secret_value, "the execution row")
  end

  test "2. a variable the tenant does not define fails closed and sends nothing", ctx do
    response = PipelineMatrix.send!(ctx, path: "/pv-missing/echo")

    assert response.status == 500, "#{ctx.label}: #{response.status} #{response.body}"
    assert response.body =~ ~s({"error":{"code":"unresolved_variable")
    assert PipelineUpstream.seen(ctx.upstreams, response.test_id) == []

    execution = H.execution!(ctx, response.test_id)
    H.assert_outcome(execution, "missing-var", "failed", error_type: "unresolved_variable")
  end

  test "3. a reference the client writes reaches the upstream as its text", ctx do
    reference = SecretVars.ref(@key)

    response =
      PipelineMatrix.send!(ctx,
        path: "/pv-client/echo?ckey=" <> URI.encode_www_form(reference),
        headers: [{"x-client-token", reference}]
      )

    assert response.status == 200, "#{ctx.label}: #{response.status} #{inspect(response.error)}"

    echo = Jason.decode!(response.body)
    assert echo["headers"]["x-partner-token"] == ["Bearer #{@secret_value}"]
    assert echo["headers"]["x-client-token"] == [reference]
    assert URI.decode_query(echo["query"])["ckey"] == reference
  end
end

defmodule AlterneraProxy.SystemTest.PipelineSecretVariablesBridgeTest do
  @moduledoc """
  The forward door's protocol bridges and WebSocket upgrade with a secret
  (spec 047, T030), in both evaluation modes:

    4. Through the HTTP/1.1 → HTTP/2 bridge (an h2c-only upstream, the
       tenant's outbound protocol HTTP/2).
    5. Through the HTTP/2 → HTTP/1.1 bridge (HTTP/2 inside the CONNECT
       tunnel, an upstream that speaks only HTTP/1.1).
    6. On a WebSocket upgrade request (`wss://` through the CONNECT
       tunnel), with the upgrade head the upstream received.

  Each checks that the step's reference reached the upstream as the value,
  the client's own `{{secret.KEY}}` as its text, and that the recorded
  request holds the reference, never stamped with the exchange's token.
  The cases change the tenant's protocol settings and put them back.
  """

  alias AlterneraProxy.SystemTest.PipelineMatrix

  use ExUnit.Case,
    async: false,
    parameterize: PipelineMatrix.rows(doors: [:forward], protocols: [:http1])

  alias AlterneraProxy.SystemTest.PipelineScenarioHelper, as: H
  alias AlterneraProxy.SystemTest.SecretVars
  alias AlterneraProxy.SystemTest.StreamingRawUpstreamHelper, as: RawUpstream
  alias AlterneraProxy.SystemTest.SystemTestHelper

  @moduletag :system_test

  @key "ST047_PVB_KEY"
  @secret_value "pvb-s3cr3t-#{System.unique_integer([:positive])}"

  setup_all ctx do
    ctx = PipelineMatrix.setup!(ctx, "ST047 SecretBridges")
    SecretVars.sweep(ctx, "ST047_PVB_")
    SecretVars.create!(ctx, @key, @secret_value, true)
    {:ok, ctx}
  end

  test "4. through the HTTP/1.1 → HTTP/2 bridge", ctx do
    tenant = SystemTestHelper.get_system_test_tenant()
    {:ok, _} = SystemTestHelper.update_tenant_inbound_protocol(tenant, :http1)
    {:ok, _} = SystemTestHelper.update_tenant_outbound_protocol(tenant, :http2)

    on_exit(fn ->
      # The HTTP/1.1 inbound list drops `ws`/`wss`: left in place, it refuses
      # case 6's upgrade (`:ws_not_allowed`) whenever that case runs later.
      {:ok, _} =
        SystemTestHelper.update_tenant_via_api(tenant.id, %{
          allowed_inbound_protocols: tenant.allowed_inbound_protocols,
          inbound_protocol_preference: tenant.inbound_protocol_preference
        })

      tenant = SystemTestHelper.get_system_test_tenant()
      SystemTestHelper.update_tenant_outbound_protocol(tenant, :http1)
    end)

    {:ok, _} =
      TestServer.start(
        scheme: :http,
        http_server:
          {TestServer.HTTPServer.Bandit,
           [http_1_options: [enabled: false], http_2_options: [enabled: true]]}
      )

    H.create_pipeline!(ctx, "h1-h2", "/pvb-h1h2", %{on_receive: [secret_header_step()]})
    TestServer.add("/pvb-h1h2", via: :get, to: &echo_headers/1)

    {response, test_id} =
      SystemTestHelper.make_proxy_request(
        to: TestServer.url("/pvb-h1h2"),
        headers: [{"x-client-token", SecretVars.ref(@key)}]
      )

    assert response.status == 200, "the bridge must reach the upstream, got #{response.status}"
    assert_values_and_text(Jason.decode!(response.body))

    exchange = H.recorded!(ctx, test_id)
    assert exchange.upstream_protocol == "HTTP/2", "the H1→H2 bridge did not engage"
    assert_recorded_reference(exchange)
  end

  test "5. through the HTTP/2 → HTTP/1.1 bridge", ctx do
    tenant = SystemTestHelper.get_system_test_tenant()
    {:ok, _} = SystemTestHelper.update_tenant_outbound_protocol(tenant, :http2)

    on_exit(fn ->
      tenant = SystemTestHelper.get_system_test_tenant()
      SystemTestHelper.update_tenant_outbound_protocol(tenant, :http1)
    end)

    port = start_https_h1_upstream()

    H.create_pipeline!(ctx, "h2-h1", "/pvb-h2h1", %{on_receive: [secret_header_step()]})

    {response, test_id} =
      SystemTestHelper.make_proxy_request(
        to: "https://localhost:#{port}/pvb-h2h1",
        headers: [{"x-client-token", SecretVars.ref(@key)}]
      )

    assert response.status == 200, "the bridge must reach the upstream, got #{response.status}"
    assert_values_and_text(Jason.decode!(response.body))

    exchange = H.recorded!(ctx, test_id)

    assert exchange.upstream_protocol in ["HTTP/1.1", "HTTP/1.0"],
           "the H2→H1 bridge did not engage"

    assert_recorded_reference(exchange)
  end

  test "6. on a WebSocket upgrade request", ctx do
    key = Base.encode64(:crypto.strong_rand_bytes(16))
    accept = Base.encode64(:crypto.hash(:sha, key <> "258EAFA5-E914-47DA-95CA-C5AB0DC85B11"))

    {port, upstream} =
      RawUpstream.start_tls_capture_upstream(
        response:
          "HTTP/1.1 101 Switching Protocols\r\nUpgrade: websocket\r\n" <>
            "Connection: Upgrade\r\nSec-WebSocket-Accept: #{accept}\r\n\r\n"
      )

    H.create_pipeline!(ctx, "ws", "/pvb-ws", %{on_receive: [secret_header_step()]})

    test_id = "pvb-ws-#{System.unique_integer([:positive])}"
    {:ok, sock} = RawUpstream.connect_https_proxy("localhost", port)

    :ok =
      :ssl.send(
        sock,
        "GET /pvb-ws HTTP/1.1\r\n" <>
          "Host: localhost:#{port}\r\n" <>
          "Upgrade: websocket\r\nConnection: Upgrade\r\n" <>
          "Sec-WebSocket-Key: #{key}\r\nSec-WebSocket-Version: 13\r\n" <>
          "x-test-request-id: #{test_id}\r\n" <>
          "X-Client-Token: #{SecretVars.ref(@key)}\r\n\r\n"
      )

    head = Task.await(upstream, 15_000)
    response = RawUpstream.recv_tls_response(sock, 2_000)
    :ssl.close(sock)

    assert is_binary(head), "the upgrade did not reach the upstream: #{inspect(head)}"
    assert response =~ "101", "the upgrade must be switched, got #{inspect(response)}"
    assert head =~ ~r/x-partner-token: Bearer #{Regex.escape(@secret_value)}\r\n/i
    assert head =~ ~r/x-client-token: #{Regex.escape(SecretVars.ref(@key))}\r\n/i
    refute head =~ SecretVars.stamped(@key)

    exchange = H.recorded!(ctx, test_id)
    assert exchange.status_code == 101
    assert_recorded_reference(exchange)
  end

  ## helpers

  defp secret_header_step, do: H.set_header("X-Partner-Token", "Bearer #{SecretVars.ref(@key)}")

  defp echo_headers(conn) do
    body =
      Jason.encode!(%{
        token: Plug.Conn.get_req_header(conn, "x-partner-token"),
        client: Plug.Conn.get_req_header(conn, "x-client-token")
      })

    Plug.Conn.send_resp(conn, 200, body)
  end

  # The step's reference reached the upstream as the value, the client's as
  # the text it wrote.
  defp assert_values_and_text(received) do
    assert received["token"] == ["Bearer #{@secret_value}"]
    assert received["client"] == [SecretVars.ref(@key)]
  end

  # The recorded request holds the step's reference as the setting writes
  # it: no value, no token.
  defp assert_recorded_reference(exchange) do
    request_side = Map.take(exchange, [:url, :forwarded_url, :request_headers, :query_params])
    SecretVars.refute_leak(request_side, @key, @secret_value, "the recorded request")

    assert SecretVars.header(exchange.request_headers, "x-partner-token") ==
             "Bearer #{SecretVars.ref(@key)}"
  end

  # An HTTPS upstream that speaks only HTTP/1.1 (ALPN `http/1.1`), with a
  # self-signed certificate written to a temporary directory.
  defp start_https_h1_upstream do
    dir = Path.join(System.tmp_dir!(), "pvb-systest-#{System.unique_integer([:positive])}")
    File.mkdir_p!(dir)
    cert = Path.join(dir, "cert.pem")
    key = Path.join(dir, "key.pem")

    {_output, 0} =
      System.cmd(
        "openssl",
        ~w(req -x509 -newkey rsa:2048 -nodes -keyout #{key} -out #{cert} -days 1 -subj /CN=localhost),
        stderr_to_stdout: true
      )

    {:ok, pid} =
      Bandit.start_link(
        plug: __MODULE__.EchoPlug,
        scheme: :https,
        port: 0,
        ip: {127, 0, 0, 1},
        thousand_island_options: [transport_options: [certfile: cert, keyfile: key]],
        http_1_options: [enabled: true],
        http_2_options: [enabled: false]
      )

    {:ok, {_ip, port}} = ThousandIsland.listener_info(pid)

    on_exit(fn ->
      File.rm_rf(dir)

      if Process.alive?(pid) do
        try do
          Supervisor.stop(pid, :normal, 1_000)
        catch
          :exit, _ -> :ok
        end
      end
    end)

    port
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
