# Bootstrap system test environment
Code.require_file("system_test/support/system_test_bootstrap.ex")
AlterneraProxy.SystemTest.Bootstrap.start()

ExUnit.start(autorun: false)

defmodule AlterneraProxy.SystemTest.MockResponseScriptTest do
  @moduledoc """
  Mocks with a response script (`Testing.MockScript`), end to end through
  the proxy: the answer is built per request, so its body, status and
  headers follow the request and the clock rather than the stored bytes.

  The unit tests cover the script runner and the executor; what only the
  wire can show is pinned here: both doors (HTTP/1.1, and HTTP/2 through
  the CONNECT tunnel) serve what the script returned, framed from its
  bytes; a POST body reaches `req.body` though no condition reads it; a
  template path condition fills `req.path_params`; a table's
  `delay` is waited; a failing script answers instead of the stored
  response; and the recorded exchange holds the scripted body. See
  "Response scripts" in `docs/internals/chapters/interception.adoc`.

  Run with: ./system_test/run_system_test.sh system_test/mock_response_script_test.exs
  Requires: proxy on port 8888 and Phoenix on port 4000 (or PROXY_PORT /
  PHOENIX_PORT), both running code that has the `tests.response_script`
  column migrated.
  """

  use ExUnit.Case, async: false
  require Logger

  @moduletag :system_test
  @moduletag :mock_response_script

  alias AlterneraProxy.Proxy.Authenticator
  alias AlterneraProxy.SystemTest.SystemTestHelper
  alias AlterneraProxy.SystemTest.TestIdentity

  @phoenix_base_url "http://localhost:#{System.get_env("PHOENIX_PORT", "4000")}/api"
  @proxy_host System.get_env("PROXY_HOST", "127.0.0.1")
  @proxy_port String.to_integer(System.get_env("PROXY_PORT", "8888"))

  # The stored response a script starts from: what `res` reads, and what is
  # sent for any field its returned table leaves out.
  @stored_body ~s({"id":0,"status":"open"})

  # Dynamic in all three: the status from the query, headers from the path
  # and the clock, the body from the request and the stored response.
  @dynamic_script """
  local order = json.decode(res.body)
  order.id = tonumber(req.query.id)
  order.method = req.method
  order.served_at = now()
  order.request_uuid = uuid()

  local status = 200
  if req.query.id == "404" then status = 404 end
  if req.method == "POST" then status = 201 end

  return {
    status = status,
    headers = {
      ["x-order-id"] = req.query.id,
      ["x-served-at"] = order.served_at,
      ["x-request-path"] = req.path,
    },
    body = json.encode(order),
  }
  """

  setup_all do
    case SystemTestHelper.ResourceTracker.start_link() do
      {:ok, _pid} -> :ok
      {:error, {:already_started, _pid}} -> :ok
    end

    {proxy_running, phoenix_running} = SystemTestHelper.verify_services_running()
    unless proxy_running, do: raise("Proxy server must be running on port #{@proxy_port}")
    unless phoenix_running, do: raise("Phoenix server must be running")

    Authenticator.init_cache()

    tenant = SystemTestHelper.get_system_test_tenant()
    api_key = SystemTestHelper.get_system_test_api_key()
    cleanup_all_tests(tenant.id, api_key)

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
  # tenant accepting inbound HTTP/2, and localhost on the SSL skip list so
  # the MITM leg can be established — as in mock_compressed_response_test.exs.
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

  # A mock matched on a URL fragment, answering from `script`.
  defp create_mock(tenant_id, api_key, path, script, extra \\ %{}) do
    attributes =
      Map.merge(
        %{
          tenant_id: tenant_id,
          name: "Test: mock-script #{path}",
          type: "mock",
          enabled: true,
          priority: 1,
          status_code: 200,
          conditions: %{
            "url" => %{"type" => "url", "operator" => "contains", "pattern" => path}
          },
          response_headers: %{"content-type" => "application/json", "x-stored" => "kept"},
          response_text_body: @stored_body,
          response_script: script
        },
        extra
      )

    body = Jason.encode!(%{data: %{type: "test", attributes: attributes}})

    case Req.post("#{@phoenix_base_url}/tenants/#{tenant_id}/tests",
           body: body,
           headers: auth_headers(api_key)
         ) do
      {:ok, %{status: status, body: response}} when status in [200, 201] ->
        # Let the tests cache pick the new mock up.
        Process.sleep(500)
        {:ok, %{id: response["data"]["id"], attributes: response["data"]["attributes"]}}

      {:ok, %{status: status, body: response}} ->
        Logger.error("Failed to create test: status=#{status}, body=#{inspect(response)}")
        {:error, {status, response}}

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

  defp request(path, opts \\ []) do
    SystemTestHelper.make_proxy_request(
      to: TestServer.url(path),
      method: Keyword.get(opts, :method, :get),
      body: Keyword.get(opts, :body)
    )
  end

  # An HTTPS request through the proxy's CONNECT tunnel with ALPN h2, so the
  # inner request rides the H2 door.
  defp h2_request(path, opts \\ []) do
    uri = URI.parse(TestServer.url(path))
    test_id = "mock-script-h2-#{System.unique_integer([:positive])}"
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

    method = Keyword.get(opts, :method, "GET")
    body = Keyword.get(opts, :body)

    headers =
      [{"host", "#{uri.host}:#{uri.port}"}, {"x-test-request-id", test_id}] ++
        if(body, do: [{"content-length", Integer.to_string(byte_size(body))}], else: [])

    target = uri.path <> if(uri.query, do: "?" <> uri.query, else: "")
    {:ok, conn, ref} = Mint.HTTP.request(conn, method, target, headers, body)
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

  # The request was answered by the mock, its body framed from the bytes
  # the script returned.
  defp assert_mock_answered(response) do
    assert header_value(response.headers, "alternera-proxy-test-executed") == "true",
           "the request must have been answered by the mock, not the origin: " <>
             inspect(response.headers)

    case header_value(response.headers, "content-length") do
      nil -> :ok
      length -> assert length == Integer.to_string(byte_size(response.body))
    end
  end

  # Echoes what the client sent, transformed: no condition of the mock reads
  # the body, so it is read for the script alone (`MockScript.reads_request_body?/1`).
  @echo_script """
  local sent = json.decode(req.body)
  sent.total = sent.qty * sent.price
  return { status = 201, body = json.encode(sent) }
  """

  defp unique_path(name), do: "/mock-script-#{name}-#{System.unique_integer([:positive])}"

  # -- tests ------------------------------------------------------------------------

  describe "HTTP/1.1 door" do
    test "the body, status and headers follow each request", %{tenant: tenant, api_key: api_key} do
      path = unique_path("dynamic")
      {:ok, _mock} = create_mock(tenant.id, api_key, path, @dynamic_script)

      {first, _} = request(path <> "?id=7")
      assert_mock_answered(first)
      assert first.status == 200

      body = Jason.decode!(first.body)
      assert body["id"] == 7
      assert body["status"] == "open", "a value the script did not set comes from res.body"
      assert body["method"] == "GET"
      assert {:ok, served_at, 0} = DateTime.from_iso8601(body["served_at"])
      assert abs(DateTime.diff(served_at, DateTime.utc_now())) < 30

      assert header_value(first.headers, "x-order-id") == "7"
      assert header_value(first.headers, "x-served-at") == body["served_at"]
      assert header_value(first.headers, "x-request-path") == path
      assert header_value(first.headers, "x-stored") == "kept", "stored headers are kept"
      assert header_value(first.headers, "content-type") =~ "application/json"

      # Across a second boundary the clock moves on, and every answer has a
      # fresh uuid: nothing of the first answer is replayed.
      Process.sleep(1_100)
      {second, _} = request(path <> "?id=8")
      assert_mock_answered(second)
      second_body = Jason.decode!(second.body)
      assert second_body["id"] == 8
      assert header_value(second.headers, "x-order-id") == "8"
      assert second_body["served_at"] > body["served_at"]
      assert second_body["request_uuid"] != body["request_uuid"]

      {missing, _} = request(path <> "?id=404")
      assert_mock_answered(missing)
      assert missing.status == 404
      assert Jason.decode!(missing.body)["id"] == 404

      {created, _} = request(path <> "?id=9", method: :post, body: "{}")
      assert_mock_answered(created)
      assert created.status == 201
      assert Jason.decode!(created.body)["method"] == "POST"
    end

    test "a POST body reaches req.body and is echoed", %{tenant: tenant, api_key: api_key} do
      path = unique_path("echo")
      {:ok, _mock} = create_mock(tenant.id, api_key, path, @echo_script)

      {response, _} =
        request(path, method: :post, body: ~s({"sku":"A-1","qty":3,"price":5}))

      assert_mock_answered(response)
      assert response.status == 201
      assert Jason.decode!(response.body) == %{"sku" => "A-1", "qty" => 3, "price" => 5, "total" => 15}
    end

    test "a 204 or 304 goes out without a body, and the connection stays usable", %{
      tenant: tenant,
      api_key: api_key
    } do
      for status <- [204, 304] do
        path = unique_path("bodyless-#{status}")

        {:ok, _} =
          create_mock(tenant.id, api_key, path, ~s|return { status = #{status}, body = "x" }|)

        {response, _} = request(path)
        assert_mock_answered(response)
        assert response.status == status
        assert response.body == ""
      end
    end

    test "a template path condition fills req.path_params", %{tenant: tenant, api_key: api_key} do
      base = unique_path("params")

      script = """
      return {
        headers = { ["x-line"] = req.path_params.line },
        body = json.encode(obj("order", req.path_params.order, "line", tonumber(req.path_params.line))),
      }
      """

      {:ok, _mock} =
        create_mock(tenant.id, api_key, base, script, %{
          conditions: %{
            "path" => %{
              "type" => "path",
              "operator" => "template",
              "pattern" => "#{base}/orders/{order}/lines/{line}"
            }
          }
        })

      {response, _} = request("#{base}/orders/A-17/lines/3")
      assert_mock_answered(response)
      assert Jason.decode!(response.body) == %{"order" => "A-17", "line" => 3}
      assert header_value(response.headers, "x-line") == "3"
    end

    test "a table's delay is waited before the answer", %{tenant: tenant, api_key: api_key} do
      path = unique_path("delay")
      {:ok, _mock} = create_mock(tenant.id, api_key, path, "return { delay = 400 }")

      started = System.monotonic_time(:millisecond)
      {response, _} = request(path)
      elapsed = System.monotonic_time(:millisecond) - started

      assert_mock_answered(response)
      assert response.status == 200
      assert response.body == @stored_body, "no body in the table: the stored one is sent"
      assert elapsed >= 400, "answered after #{elapsed} ms, before the script's delay"
      assert header_value(response.headers, "alternera-proxy-test-delay-ms") == "400"
    end

    test "a failing script answers instead of the stored response", %{
      tenant: tenant,
      api_key: api_key
    } do
      failing = unique_path("fail")

      {:ok, _} =
        create_mock(tenant.id, api_key, failing, ~s|fail("not_found", "no such order", 404)|)

      {response, _} = request(failing)
      assert_mock_answered(response)
      assert response.status == 404
      assert response.body =~ "no such order"

      broken = unique_path("error")
      {:ok, _} = create_mock(tenant.id, api_key, broken, "local x = nil\nreturn x.y")

      {response, _} = request(broken)
      assert_mock_answered(response)
      assert response.status == 500
      assert response.body =~ "Mock response script failed"
      assert header_value(response.headers, "content-type") =~ "text/plain"
    end

    test "a script that does not parse is refused on save", %{tenant: tenant, api_key: api_key} do
      assert {:error, {status, _body}} =
               create_mock(tenant.id, api_key, unique_path("invalid"), "return (")

      assert status in 400..422
    end

    test "the recorded exchange holds the scripted body", %{tenant: tenant, api_key: api_key} do
      path = unique_path("recorded")
      {:ok, _mock} = create_mock(tenant.id, api_key, path, @dynamic_script)

      {response, test_id} = request(path <> "?id=21")
      assert_mock_answered(response)

      exchange = SystemTestHelper.wait_for_exchange_by_test_id(tenant.id, test_id, timeout: 5000)
      assert exchange != nil
      assert exchange.status_code == 200
      assert exchange.response_text_body == response.body
      assert Jason.decode!(exchange.response_text_body)["id"] == 21
    end
  end

  describe "HTTP/2 door" do
    @tag :h2
    test "the body, status and headers follow each request", %{tenant: tenant, api_key: api_key} do
      path = unique_path("h2")
      {:ok, _mock} = create_mock(tenant.id, api_key, path, @dynamic_script)

      {response, _} = h2_request(path <> "?id=5")
      assert_mock_answered(response)
      assert response.status == 200
      assert Jason.decode!(response.body)["id"] == 5
      assert header_value(response.headers, "x-order-id") == "5"
      assert header_value(response.headers, "x-request-path") == path

      {missing, _} = h2_request(path <> "?id=404")
      assert_mock_answered(missing)
      assert missing.status == 404
      assert header_value(missing.headers, "x-order-id") == "404"
    end

    @tag :h2
    test "a POST body reaches req.body and is echoed", %{tenant: tenant, api_key: api_key} do
      path = unique_path("h2-echo")
      {:ok, _mock} = create_mock(tenant.id, api_key, path, @echo_script)

      {response, _} =
        h2_request(path, method: "POST", body: ~s({"sku":"B-2","qty":2,"price":7}))

      assert_mock_answered(response)
      assert response.status == 201
      assert Jason.decode!(response.body) == %{"sku" => "B-2", "qty" => 2, "price" => 7, "total" => 14}
    end
  end
end

# Run the tests and exit with proper code
%{failures: failures} = ExUnit.run()
System.halt(min(failures, 1))
