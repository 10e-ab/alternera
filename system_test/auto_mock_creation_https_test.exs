# Bootstrap system test environment
Code.require_file("system_test/support/system_test_bootstrap.ex")
AlterneraProxy.SystemTest.Bootstrap.start()

# Start ExUnit before loading test modules
ExUnit.start(autorun: false)

defmodule AlterneraProxy.SystemTest.AutoMockCreationHttpsTest do
  @moduledoc """
  System tests for auto-mock / spy creation via proxy headers over **HTTPS**
  (CONNECT + TLS-MITM).

  The HTTP/1.1 variant lives in `auto_mock_creation_test.exs` and the h2c
  variant in `streaming_h2_auto_mock_dispatch_test.exs`; this file covers the
  same header-driven creation when the request rides a CONNECT-MITM tunnel —
  i.e. the path through `AlterneraProxy.Proxy.Connect` (CONNECT parse →
  intercept → `perform_ssl_handshake` → `do_handle_ssl_requests` →
  `maybe_dispatch_streaming_ssl`) into the streaming auto-mock dispatch.

  The `ALTERNERA-PROXY-TEST-*` headers travel on the decrypted inner request
  (not the CONNECT line), so creation flows through the MITM tunnel exactly as
  it does for cleartext, while exercising the CONNECT/MITM ingress end to end.

  Covers:
  - Auto-create mock from a proxied HTTPS exchange
  - Auto-create spy with auto-generated assertions over HTTPS
  - Custom labels via ALTERNERA-PROXY-TEST-LABELS over HTTPS

  Run with: ./system_test/run_system_test.sh system_test/auto_mock_creation_https_test.exs
  Requires: Proxy server on port 8888, Phoenix server on port 4000
  """

  use ExUnit.Case, async: false

  @moduletag :system_test

  alias AlterneraProxy.Proxy.Authenticator
  alias AlterneraProxy.SystemTest.SystemTestHelper
  alias AlterneraProxy.Testing.Test

  @phoenix_base_url "http://localhost:#{System.get_env("PHOENIX_PORT", "4000")}/api"
  @proxy_port String.to_integer(System.get_env("PROXY_PORT", "8888"))
  # Forward-proxy destination — honors PROXY_HOST for non-loopback targets (027)
  @proxy_host System.get_env("PROXY_HOST", "127.0.0.1")
  # IP-authenticated source for the system-test tenant (matches SystemTestHelper).
  @system_test_ip {127, 0, 0, 3}

  setup_all do
    case SystemTestHelper.ResourceTracker.start_link() do
      {:ok, _pid} -> :ok
      {:error, {:already_started, _pid}} -> :ok
    end

    {proxy_running, phoenix_running} = SystemTestHelper.verify_services_running()
    unless proxy_running, do: raise("Proxy server must be running on port 8888 for system tests")

    unless phoenix_running,
      do: raise("Phoenix server must be running on port 4000 for system tests")

    Authenticator.init_cache()

    tenant = SystemTestHelper.get_system_test_tenant()
    api_key = SystemTestHelper.get_system_test_api_key()
    cleanup_all_tests(tenant.id, api_key)

    :ok
  end

  setup do
    # HTTPS upstream the proxy will MITM. localhost is intercepted by default;
    # skip verification of TestServer's self-signed cert on the proxy->upstream leg.
    {:ok, https_instance} = TestServer.start(scheme: :https)

    tenant = SystemTestHelper.get_system_test_tenant()
    api_key = SystemTestHelper.get_system_test_api_key()
    {:ok, _} = SystemTestHelper.update_tenant_ssl_skip_hosts(tenant, ["localhost"])
    cleanup_all_tests(tenant.id, api_key)

    on_exit(fn ->
      tenant = SystemTestHelper.get_system_test_tenant()
      SystemTestHelper.update_tenant_ssl_skip_hosts(tenant, [])
      cleanup_all_tests(tenant.id, api_key)
    end)

    %{tenant: tenant, api_key: api_key, https_instance: https_instance}
  end

  # ── Helpers ──────────────────────────────────────────────────────────

  defp auth_headers(api_key) do
    [
      {"authorization", "Bearer #{api_key}"},
      {"content-type", "application/vnd.api+json"}
    ]
  end

  defp list_tests(tenant_id, api_key) do
    url = "#{@phoenix_base_url}/tenants/#{tenant_id}/tests"

    case Req.get(url, headers: auth_headers(api_key)) do
      {:ok, %{status: 200, body: body}} -> {:ok, get_in(body, ["data"]) || []}
      {:ok, %{status: status, body: body}} -> {:error, %{status: status, body: body}}
      {:error, error} -> {:error, error}
    end
  end

  defp delete_test(tenant_id, test_id, api_key) do
    url = "#{@phoenix_base_url}/tenants/#{tenant_id}/tests/#{test_id}"

    case Req.delete(url, headers: auth_headers(api_key)) do
      {:ok, %{status: status}} when status in [200, 204] -> :ok
      {:ok, %{status: 404}} -> :ok
      _ -> :ok
    end
  end

  defp cleanup_all_tests(tenant_id, api_key) do
    case list_tests(tenant_id, api_key) do
      {:ok, tests} -> Enum.each(tests, &delete_test(tenant_id, &1["id"], api_key))
      {:error, _} -> :ok
    end
  end

  # Auto-mock/spy creation is async (HttpExchangeRecorder path). Poll for the
  # created test rows up to a deadline instead of a flat sleep: returns as soon
  # as `expected` matching rows exist, otherwise returns whatever it found at the
  # deadline so the caller's `assert length == expected` fails cleanly (no race,
  # no MatchError).
  defp await_tests_by_test_id_header(tenant_id, test_id, expected \\ 1, timeout_ms \\ 8_000) do
    deadline = System.monotonic_time(:millisecond) + timeout_ms

    poll = fn poll ->
      tests = find_tests_by_test_id_header(tenant_id, test_id)

      cond do
        length(tests) >= expected ->
          tests

        System.monotonic_time(:millisecond) >= deadline ->
          tests

        true ->
          Process.sleep(150)
          poll.(poll)
      end
    end

    poll.(poll)
  end

  defp find_tests_by_test_id_header(tenant_id, test_id) do
    tests = Ash.read!(Test, actor: AlterneraProxy.SystemActor.new(), tenant: tenant_id)

    Enum.filter(tests, fn test ->
      conditions = test.conditions || %{}

      Enum.any?(conditions, fn {_key, c} ->
        c["field"] == "ALTERNERA-PROXY-TEST-ID" and c["value"] == test_id
      end)
    end)
  end

  # ── Tests ────────────────────────────────────────────────────────────

  describe "auto-create via proxy headers over HTTPS (CONNECT/MITM)" do
    test "creates a mock when ALTERNERA-PROXY-TEST-CREATE=true over HTTPS", %{
      tenant: tenant,
      https_instance: https_instance
    } do
      test_id = "https-auto-create-#{System.unique_integer([:positive])}"

      TestServer.add(https_instance, "/https-auto-create-basic",
        via: :get,
        to: fn conn -> Plug.Conn.send_resp(conn, 200, ~s({"created": true})) end
      )

      url = TestServer.url(https_instance, "/https-auto-create-basic")

      {response, _req_id} =
        SystemTestHelper.make_proxy_request(
          to: url,
          headers: [
            {"ALTERNERA-PROXY-TEST-ID", test_id},
            {"ALTERNERA-PROXY-TEST-CREATE", "true"}
          ]
        )

      assert response.status == 200, "HTTPS request through CONNECT/MITM should succeed"

      tests = await_tests_by_test_id_header(tenant.id, test_id)
      assert length(tests) == 1, "exactly one mock should be auto-created over HTTPS"

      mock = hd(tests)
      assert mock.type == :mock
      assert mock.enabled == true
      assert mock.status_code == 200
      assert mock.response_text_body =~ "created"
    end

    test "creates a spy when ALTERNERA-PROXY-TEST-CREATE=spy over HTTPS", %{
      tenant: tenant,
      https_instance: https_instance
    } do
      test_id = "https-auto-create-spy-#{System.unique_integer([:positive])}"

      TestServer.add(https_instance, "/https-auto-create-spy",
        via: :get,
        to: fn conn ->
          conn
          |> Plug.Conn.put_resp_content_type("application/json")
          |> Plug.Conn.send_resp(201, ~s({"id": 42, "status": "created"}))
        end
      )

      url = TestServer.url(https_instance, "/https-auto-create-spy")

      {response, _req_id} =
        SystemTestHelper.make_proxy_request(
          to: url,
          headers: [
            {"ALTERNERA-PROXY-TEST-ID", test_id},
            {"ALTERNERA-PROXY-TEST-CREATE", "spy"}
          ]
        )

      assert response.status == 201

      tests = await_tests_by_test_id_header(tenant.id, test_id)
      assert length(tests) == 1, "exactly one spy should be auto-created over HTTPS"

      spy = hd(tests)
      assert spy.type == :spy
      assert spy.assertions != nil
      assert spy.assertions != %{}

      assertions = spy.assertions["assertions"] || []
      types = Enum.map(assertions, & &1["type"])
      assert "status_code" in types
      assert "response_body" in types

      status_assertion = Enum.find(assertions, &(&1["type"] == "status_code"))
      assert status_assertion["value"] == "201"
    end

    test "creates mock with custom labels from ALTERNERA-PROXY-TEST-LABELS over HTTPS", %{
      tenant: tenant,
      https_instance: https_instance
    } do
      test_id = "https-auto-create-labels-#{System.unique_integer([:positive])}"

      TestServer.add(https_instance, "/https-auto-create-labels",
        via: :get,
        to: fn conn -> Plug.Conn.send_resp(conn, 200, "labeled") end
      )

      url = TestServer.url(https_instance, "/https-auto-create-labels")

      {response, _req_id} =
        SystemTestHelper.make_proxy_request(
          to: url,
          headers: [
            {"ALTERNERA-PROXY-TEST-ID", test_id},
            {"ALTERNERA-PROXY-TEST-CREATE", "true"},
            {"ALTERNERA-PROXY-TEST-LABELS", "env:staging,suite:smoke"}
          ]
        )

      assert response.status == 200

      tests = await_tests_by_test_id_header(tenant.id, test_id)
      assert length(tests) == 1

      mock = hd(tests)
      # Labels are stored as a key/value map; "key:value" header entries become
      # explicit pairs alongside the auto-generated host/method labels.
      assert mock.labels["env"] == "staging"
      assert mock.labels["suite"] == "smoke"
    end
  end

  describe "serve mock by CONNECT test-id (fully-mocked SSL island)" do
    test "ALTERNERA-PROXY-TEST-ID on the CONNECT line serves the mock over TLS with no upstream",
         %{
           tenant: tenant,
           https_instance: https_instance
         } do
      test_id = "https-island-#{System.unique_integer([:positive])}"

      # 1) Seed a mock from a real exchange (auto-create over HTTPS).
      TestServer.add(https_instance, "/island-seed",
        via: :get,
        to: fn conn -> Plug.Conn.send_resp(conn, 200, "ISLAND-MOCK-OK") end
      )

      url = TestServer.url(https_instance, "/island-seed")

      {seed_response, _req_id} =
        SystemTestHelper.make_proxy_request(
          to: url,
          headers: [
            {"ALTERNERA-PROXY-TEST-ID", test_id},
            {"ALTERNERA-PROXY-TEST-CREATE", "true"}
          ]
        )

      assert seed_response.status == 200

      tests = await_tests_by_test_id_header(tenant.id, test_id)
      assert length(tests) == 1
      mock = hd(tests)
      assert mock.type == :mock
      mock_uuid = mock.id

      # 2) Serve it via the fully-mocked-SSL island: the CONNECT itself carries the
      #    test row's UUID, so route_connect_request -> handle_mocked_connect ->
      #    handle_mocked_ssl_request_with_id terminates TLS and replays the mock
      #    WITHOUT contacting any upstream.
      {sock, connect_resp} = open_mock_connect(mock_uuid)

      assert connect_resp =~ "HTTP/1.1 200",
             "CONNECT should return 200 Connection established"

      {:ok, ssl} =
        :ssl.connect(
          sock,
          [
            {:active, false},
            {:verify, :verify_none},
            {:server_name_indication, ~c"localhost"}
          ],
          5_000
        )

      :ok =
        :ssl.send(
          ssl,
          "GET /island-served HTTP/1.1\r\nHost: localhost\r\nConnection: close\r\n\r\n"
        )

      served = recv_http_response(ssl, "")
      :ssl.close(ssl)

      assert served =~ "HTTP/1.1 200", "mock island should serve a 200 over TLS"

      assert served =~ "ISLAND-MOCK-OK",
             "mock island should replay the mocked body without upstream"
    end
  end

  # Opens a raw CONNECT to the proxy with ALTERNERA-PROXY-TEST-ID on the CONNECT line
  # (auth is IP-based from @system_test_ip, mirroring connect_https_proxy). Returns the
  # still-plaintext socket (ready for :ssl.connect) plus the CONNECT response head.
  defp open_mock_connect(test_uuid) do
    {:ok, sock} =
      :gen_tcp.connect(
        String.to_charlist(@proxy_host),
        @proxy_port,
        [:binary, active: false, ip: @system_test_ip],
        5_000
      )

    connect_req =
      "CONNECT localhost:443 HTTP/1.1\r\n" <>
        "Host: localhost:443\r\n" <>
        "ALTERNERA-PROXY-TEST-ID: #{test_uuid}\r\n\r\n"

    :ok = :gen_tcp.send(sock, connect_req)
    {:ok, connect_resp} = recv_until_blank(sock, "")
    {sock, connect_resp}
  end

  defp recv_until_blank(sock, acc) do
    case :gen_tcp.recv(sock, 0, 5_000) do
      {:ok, data} ->
        acc = acc <> data
        if String.contains?(acc, "\r\n\r\n"), do: {:ok, acc}, else: recv_until_blank(sock, acc)

      err ->
        err
    end
  end

  # Reads exactly one HTTP/1.1 response. The mock-SSL island keeps the connection
  # alive (it ignores Connection: close), so reading until socket close would block
  # for the full recv timeout every run; instead stop as soon as the headers + the
  # Content-Length-many body bytes have arrived. Raises on a transport error rather
  # than silently returning a partial body (which could false-pass an `=~` assertion).
  defp recv_http_response(ssl, acc) do
    case header_end(acc) do
      nil ->
        recv_http_response(ssl, acc <> recv_chunk!(ssl))

      header_len ->
        <<head::binary-size(^header_len), body::binary>> = acc
        want = content_length(head)

        if byte_size(body) >= want do
          acc
        else
          recv_http_response(ssl, acc <> recv_chunk!(ssl))
        end
    end
  end

  defp recv_chunk!(ssl) do
    case :ssl.recv(ssl, 0, 5_000) do
      {:ok, data} -> data
      {:error, reason} -> raise "TLS recv failed before full response: #{inspect(reason)}"
    end
  end

  # Byte length of the response head including the terminating CRLFCRLF, or nil.
  defp header_end(buf) do
    case :binary.match(buf, "\r\n\r\n") do
      {pos, len} -> pos + len
      :nomatch -> nil
    end
  end

  defp content_length(head) do
    case Regex.run(~r/content-length:\s*(\d+)/i, head) do
      [_, n] -> String.to_integer(n)
      _ -> 0
    end
  end
end

ExUnit.run()
