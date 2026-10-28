# Bootstrap system test environment
Code.require_file("system_test/support/system_test_bootstrap.ex")
AlterneraProxy.SystemTest.Bootstrap.start()

ExUnit.start(autorun: false)

defmodule AlterneraProxy.SystemTest.MockCompressedResponseTest do
  @moduledoc """
  Serve-time re-compression of mock responses, end to end through the proxy.

  A mock built from a response the recorder decompressed stores plaintext and
  remembers the origin's coding in `response_content_encoding`. The executor
  re-compresses on the way out only when the client's `Accept-Encoding`
  accepts that coding; `negotiate` picks the client's preferred coding
  instead. See "Serving a compressed mock" in
  `docs/internals/chapters/interception.adoc`.

  The unit tests cover the executor; what only the wire can show is pinned
  here: the H1 door frames the COMPRESSED bytes (`content-length` is the
  compressed size), the client can decode what it gets, the recorded exchange
  of the mock-served response is stored decompressed like any other, and a
  mock created from a real decompressed exchange comes back prefilled and
  replays compressed.

  Run with: ./system_test/run_system_test.sh system_test/mock_compressed_response_test.exs
  Requires: proxy on port 8888 and Phoenix on port 4000, both running code
  that has the `tests.response_content_encoding` column migrated.
  """

  use ExUnit.Case, async: false
  require Logger

  @moduletag :system_test
  @moduletag :mock_compression

  alias AlterneraProxy.Compression
  alias AlterneraProxy.Proxy.Authenticator
  alias AlterneraProxy.SystemTest.SystemTestHelper
  alias AlterneraProxy.SystemTest.TestIdentity

  @phoenix_base_url "http://localhost:#{System.get_env("PHOENIX_PORT", "4000")}/api"
  @proxy_host System.get_env("PROXY_HOST", "127.0.0.1")
  @proxy_port String.to_integer(System.get_env("PROXY_PORT", "8888"))

  # Large and repetitive so every coding produces something smaller than the
  # plaintext — a few dozen bytes gzip LARGER because of the framing.
  @plaintext ~s({"message":"compressed-mock","items":[) <>
               Enum.map_join(1..300, ",", fn i -> ~s({"id":#{i},"v":"repeat-repeat-repeat"}) end) <>
               "]}"

  setup_all do
    case SystemTestHelper.ResourceTracker.start_link() do
      {:ok, _pid} -> :ok
      {:error, {:already_started, _pid}} -> :ok
    end

    {proxy_running, phoenix_running} = SystemTestHelper.verify_services_running()
    unless proxy_running, do: raise("Proxy server must be running on port 8888")
    unless phoenix_running, do: raise("Phoenix server must be running on port 4000")

    Authenticator.init_cache()

    tenant = SystemTestHelper.get_system_test_tenant()
    api_key = SystemTestHelper.get_system_test_api_key()
    cleanup_all_tests(tenant.id, api_key)

    assert byte_size(:zlib.gzip(@plaintext)) < byte_size(@plaintext),
           "fixture must actually compress smaller"

    :ok
  end

  setup ctx do
    tenant = SystemTestHelper.get_system_test_tenant()
    api_key = SystemTestHelper.get_system_test_api_key()
    cleanup_all_tests(tenant.id, api_key)

    on_exit(fn -> cleanup_all_tests(tenant.id, api_key) end)

    if ctx[:h2] do
      start_h2_door(tenant)
    else
      {:ok, _pid} = TestServer.start()
    end

    %{tenant: tenant, api_key: api_key}
  end

  # The H2 door: an HTTPS upstream behind the proxy's CONNECT tunnel, the
  # tenant accepting inbound HTTP/2, and localhost on the SSL skip list so the
  # MITM leg can be established — the same setup as http2_inbound_test.exs.
  defp start_h2_door(tenant) do
    {:ok, _} = SystemTestHelper.update_tenant_inbound_protocol(tenant, :http2)
    {:ok, _} = SystemTestHelper.update_tenant_ssl_skip_hosts(tenant, ["localhost"])
    Process.sleep(500)

    on_exit(fn ->
      tenant = SystemTestHelper.get_system_test_tenant()
      SystemTestHelper.update_tenant_inbound_protocol(tenant, :http1)
      SystemTestHelper.update_tenant_ssl_skip_hosts(tenant, [])
    end)

    TestServer.start(scheme: :https, http_server: {TestServer.HTTPServer.Bandit, []})
  end

  # -- JSON:API helpers ----------------------------------------------------------

  defp auth_headers(api_key) do
    [
      {"authorization", "Bearer #{api_key}"},
      {"content-type", "application/vnd.api+json"}
    ]
  end

  # A mock matched on a URL fragment, with the given serve-time coding.
  defp create_mock(tenant_id, api_key, path, encoding, extra \\ %{}) do
    attributes =
      Map.merge(
        %{
          tenant_id: tenant_id,
          name: "Test: compressed-mock #{path}",
          type: "mock",
          enabled: true,
          priority: 1,
          status_code: 200,
          conditions: %{
            "url" => %{"type" => "url", "operator" => "contains", "pattern" => path}
          },
          response_headers: %{"content-type" => "application/json"},
          response_text_body: @plaintext,
          response_content_encoding: encoding
        },
        extra
      )

    post_test(tenant_id, api_key, "/tenants/#{tenant_id}/tests", attributes)
  end

  defp create_mock_from_exchange(tenant_id, api_key, exchange_id) do
    post_test(tenant_id, api_key, "/tenants/#{tenant_id}/tests/from-exchange", %{
      exchange_id: exchange_id,
      type: "mock",
      name: "Test: compressed-mock from exchange"
    })
  end

  defp post_test(_tenant_id, api_key, route, attributes) do
    body = Jason.encode!(%{data: %{type: "test", attributes: attributes}})

    case Req.post("#{@phoenix_base_url}#{route}", body: body, headers: auth_headers(api_key)) do
      {:ok, %{status: status, body: response}} when status in [200, 201] ->
        # Let the tests cache pick the new mock up.
        Process.sleep(500)
        {:ok, %{id: response["data"]["id"], attributes: response["data"]["attributes"]}}

      {:ok, %{status: status, body: response}} ->
        Logger.error("Failed to create test: status=#{status}, body=#{inspect(response)}")
        {:error, response}

      {:error, error} ->
        Logger.error("Failed to create test: #{inspect(error)}")
        {:error, error}
    end
  end

  defp delete_test(tenant_id, test_id, api_key) do
    url = "#{@phoenix_base_url}/tenants/#{tenant_id}/tests/#{test_id}"

    case Req.delete(url, headers: auth_headers(api_key)) do
      {:ok, %{status: status}} when status in [200, 204, 404] -> :ok
      other -> Logger.warning("Failed to delete test #{test_id}: #{inspect(other)}")
    end
  end

  defp cleanup_all_tests(tenant_id, api_key) do
    url = "#{@phoenix_base_url}/tenants/#{tenant_id}/tests"

    case Req.get(url, headers: auth_headers(api_key)) do
      {:ok, %{status: 200, body: body}} ->
        Enum.each(body["data"] || [], &delete_test(tenant_id, &1["id"], api_key))

      other ->
        Logger.warning("Failed to list tests for cleanup: #{inspect(other)}")
    end
  end

  # -- wire helpers ----------------------------------------------------------------

  defp header_value(headers, name) do
    name = String.downcase(name)

    Enum.find_value(headers, fn {k, v} -> if String.downcase(k) == name, do: v end)
  end

  defp request(path, accept_encoding, extra_headers \\ []) do
    headers =
      if accept_encoding, do: [{"accept-encoding", accept_encoding}], else: []

    SystemTestHelper.make_proxy_request(
      to: TestServer.url(path),
      headers: headers ++ extra_headers
    )
  end

  # An HTTPS request through the proxy's CONNECT tunnel with ALPN h2, so the
  # inner request rides the H2 door. Returns `{response, test_id}` like
  # `make_proxy_request/1`.
  defp h2_request(path, accept_encoding, extra_headers \\ []) do
    uri = URI.parse(TestServer.url(path))
    test_id = "mock-compressed-h2-#{System.unique_integer([:positive])}"
    proxy = {:http, @proxy_host, @proxy_port, [transport_opts: TestIdentity.bind_opts(:primary)]}

    {:ok, conn} =
      Mint.HTTP.connect(:https, uri.host, uri.port,
        proxy: proxy,
        proxy_headers: TestIdentity.proxy_auth_headers(:primary),
        protocols: [:http2, :http1],
        transport_opts: [
          verify: :verify_none,
          verify_fun: {fn _, _, state -> {:valid, state} end, []},
          alpn_advertised_protocols: ["h2", "http/1.1"]
        ]
      )

    assert conn.__struct__ == Mint.HTTP2, "expected ALPN to negotiate h2 with the proxy"

    headers =
      [{"host", "#{uri.host}:#{uri.port}"}, {"x-test-request-id", test_id}] ++
        if(accept_encoding, do: [{"accept-encoding", accept_encoding}], else: []) ++
        extra_headers

    {:ok, conn, ref} = Mint.HTTP.request(conn, "GET", uri.path, headers, nil)
    response = receive_h2_response(conn, ref)
    Mint.HTTP.close(conn)
    {response, test_id}
  end

  defp receive_h2_response(conn, ref) do
    deadline = System.monotonic_time(:millisecond) + 10_000
    receive_h2_loop(conn, ref, %{status: nil, headers: [], body: [], done: false}, deadline)
  end

  defp receive_h2_loop(_conn, _ref, %{done: true} = acc, _deadline) do
    %{status: acc.status, headers: acc.headers, body: IO.iodata_to_binary(Enum.reverse(acc.body))}
  end

  defp receive_h2_loop(conn, ref, acc, deadline) do
    remaining = max(deadline - System.monotonic_time(:millisecond), 0)
    if remaining <= 0, do: raise("HTTP/2 receive timeout")

    receive do
      msg ->
        case Mint.HTTP.stream(conn, msg) do
          {:ok, conn, responses} ->
            acc =
              Enum.reduce(responses, acc, fn
                {:status, ^ref, status}, acc -> %{acc | status: status}
                {:headers, ^ref, headers}, acc -> %{acc | headers: acc.headers ++ headers}
                {:data, ^ref, data}, acc -> %{acc | body: [data | acc.body]}
                {:done, ^ref}, acc -> %{acc | done: true}
                _, acc -> acc
              end)

            receive_h2_loop(conn, ref, acc, deadline)

          {:error, _conn, reason, _responses} ->
            raise "HTTP/2 stream error: #{inspect(reason)}"

          :unknown ->
            receive_h2_loop(conn, ref, acc, deadline)
        end
    after
      remaining -> raise "HTTP/2 receive timeout"
    end
  end

  defp assert_compressed(response, coding) do
    assert response.status == 200

    assert header_value(response.headers, "content-encoding") == coding,
           "expected content-encoding: #{coding}, got headers #{inspect(response.headers)}"

    assert byte_size(response.body) < byte_size(@plaintext),
           "body on the wire must be the compressed bytes"

    # Both doors frame from the final bytes: when a content-length is sent
    # (always on H1, optional on H2) it is the compressed size, not the
    # stored plaintext's.
    case header_value(response.headers, "content-length") do
      nil -> :ok
      length -> assert length == Integer.to_string(byte_size(response.body))
    end

    assert {:ok, @plaintext} = Compression.decompress_capped(response.body, coding, 10_000_000)
  end

  defp assert_identity(response) do
    assert response.status == 200
    assert header_value(response.headers, "content-encoding") == nil
    assert response.body == @plaintext
  end

  # -- tests ------------------------------------------------------------------------

  describe "a mock remembering the origin's coding" do
    test "answers an accepting client with the compressed body and honest framing", %{
      tenant: tenant,
      api_key: api_key
    } do
      path = "/mock-gzip-#{System.unique_integer([:positive])}"
      {:ok, _mock} = create_mock(tenant.id, api_key, path, "gzip")

      {response, test_id} = request(path, "gzip, deflate, br")
      assert_compressed(response, "gzip")

      # The mock-served exchange goes through the normal recorder: stored
      # decompressed, like an upstream gzip response would be.
      exchange = SystemTestHelper.wait_for_exchange_by_test_id(tenant.id, test_id, timeout: 5000)
      assert exchange != nil
      assert exchange.response_text_body == @plaintext
    end

    test "answers a client that accepts only another coding with plaintext", %{
      tenant: tenant,
      api_key: api_key
    } do
      path = "/mock-gzip-other-#{System.unique_integer([:positive])}"
      {:ok, _mock} = create_mock(tenant.id, api_key, path, "gzip")

      {response, _} = request(path, "br")
      assert_identity(response)
    end

    test "answers a client sending no Accept-Encoding with plaintext", %{
      tenant: tenant,
      api_key: api_key
    } do
      path = "/mock-gzip-none-#{System.unique_integer([:positive])}"
      {:ok, _mock} = create_mock(tenant.id, api_key, path, "gzip")

      {response, _} = request(path, nil)
      assert_identity(response)
    end

    test "every serve-time coding decodes on the client side", %{
      tenant: tenant,
      api_key: api_key
    } do
      for coding <- ~w(gzip deflate br zstd) do
        path = "/mock-#{coding}-#{System.unique_integer([:positive])}"
        {:ok, _mock} = create_mock(tenant.id, api_key, path, coding)

        {response, _} = request(path, coding)
        assert_compressed(response, coding)
      end
    end
  end

  describe "a mock set to negotiate" do
    test "serves the client's preferred coding, ties to gzip", %{
      tenant: tenant,
      api_key: api_key
    } do
      path = "/mock-negotiate-#{System.unique_integer([:positive])}"
      {:ok, _mock} = create_mock(tenant.id, api_key, path, "negotiate")

      {response, _} = request(path, "br")
      assert_compressed(response, "br")

      {response, _} = request(path, "gzip;q=0.5, zstd")
      assert_compressed(response, "zstd")

      {response, _} = request(path, "br, zstd, gzip, deflate")
      assert_compressed(response, "gzip")

      {response, _} = request(path, "identity")
      assert_identity(response)
    end
  end

  describe "over HTTP/2" do
    @describetag :h2

    test "an accepting client gets the compressed body in DATA frames", %{
      tenant: tenant,
      api_key: api_key
    } do
      path = "/h2-mock-gzip-#{System.unique_integer([:positive])}"
      {:ok, _mock} = create_mock(tenant.id, api_key, path, "gzip")

      {response, test_id} = h2_request(path, "gzip, deflate, br")

      assert header_value(response.headers, "alternera-proxy-test-executed") == "true",
             "the request must have been answered by the mock"

      assert_compressed(response, "gzip")

      exchange = SystemTestHelper.wait_for_exchange_by_test_id(tenant.id, test_id, timeout: 5000)
      assert exchange != nil
      assert exchange.client_protocol == "HTTP/2"
      assert exchange.response_text_body == @plaintext
    end

    test "a client accepting only another coding, or none, gets plaintext", %{
      tenant: tenant,
      api_key: api_key
    } do
      path = "/h2-mock-gzip-identity-#{System.unique_integer([:positive])}"
      {:ok, _mock} = create_mock(tenant.id, api_key, path, "gzip")

      {response, _} = h2_request(path, "br")
      assert_identity(response)

      {response, _} = h2_request(path, nil)
      assert_identity(response)
    end

    test "negotiate serves the client's preferred coding", %{tenant: tenant, api_key: api_key} do
      path = "/h2-mock-negotiate-#{System.unique_integer([:positive])}"
      {:ok, _mock} = create_mock(tenant.id, api_key, path, "negotiate")

      {response, _} = h2_request(path, "br")
      assert_compressed(response, "br")

      {response, _} = h2_request(path, "gzip;q=0.5, zstd")
      assert_compressed(response, "zstd")
    end
  end

  describe "a mock created from a decompressed exchange" do
    test "is prefilled with the origin's coding and replays compressed", %{
      tenant: tenant,
      api_key: api_key
    } do
      path = "/origin-gzip-#{System.unique_integer([:positive])}"
      gz = :zlib.gzip(@plaintext)

      TestServer.add(path,
        via: :get,
        to: fn conn ->
          conn
          |> Plug.Conn.put_resp_header("content-encoding", "gzip")
          |> Plug.Conn.put_resp_header("content-type", "application/json")
          |> Plug.Conn.send_resp(200, gz)
        end
      )

      # Record the origin's compressed response; the recorder stores plaintext.
      {response, test_id} = request(path, "gzip")
      assert response.status == 200
      assert response.body == gz

      exchange = SystemTestHelper.wait_for_exchange_by_test_id(tenant.id, test_id, timeout: 5000)
      assert exchange != nil
      assert exchange.response_body_decompressed == true
      assert exchange.response_text_body == @plaintext

      {:ok, mock} = create_mock_from_exchange(tenant.id, api_key, exchange.id)

      assert mock.attributes["response_content_encoding"] == "gzip"

      refute Map.has_key?(mock.attributes["response_headers"] || %{}, "content-encoding"),
             "creation drops the stale header; the coding lives in the field"

      # The request sent no test id, so creation minted one: the mock is
      # addressed by that header. Read it off the stored request.
      test_id_header =
        Enum.find_value(mock.attributes["request_headers"] || %{}, fn {k, v} ->
          if String.downcase(k) == "alternera-proxy-test-id", do: v
        end)

      assert is_binary(test_id_header)

      {response, _} = request(path, "gzip", [{"alternera-proxy-test-id", test_id_header}])

      assert header_value(response.headers, "alternera-proxy-test-executed") == "true",
             "the request must have been answered by the mock, not the origin"

      assert_compressed(response, "gzip")

      {response, _} = request(path, "br", [{"alternera-proxy-test-id", test_id_header}])
      assert header_value(response.headers, "alternera-proxy-test-executed") == "true"
      assert_identity(response)
    end
  end
end

# Run the tests and exit with proper code
%{failures: failures} = ExUnit.run()
System.halt(min(failures, 1))
