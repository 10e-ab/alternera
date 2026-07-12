Code.require_file("system_test/support/system_test_bootstrap.ex")
Code.require_file("system_test/support/streaming_raw_upstream_helper.ex")
Code.require_file("system_test/support/remote_telemetry.ex")
ReactiveProxy.SystemTest.Bootstrap.start()

ExUnit.start(autorun: false)

defmodule ReactiveProxy.SystemTest.StreamingBodyMatcherUnderCapTest do
  @moduledoc """
  Spec § 023-streaming-proxy Acceptance Scenario 8a (T021).

  Tenant has a mock with a `request_body_json` matcher; the inspection
  cap (`body_inspect_max_bytes`) is set to 1 MiB. A client sends a
  ~50 KB JSON request that fits under the cap. The proxy:
    1. Buffers the request body up to the cap into the inspection buffer
    2. Decompresses if necessary (not necessary here — identity body)
    3. Evaluates the JSONPath matcher against the decoded view
    4. Either fires the mock (no upstream connection opened) — when the
       JSON matches — OR forwards the buffered body to upstream — when
       the JSON doesn't match
    5. URL/method rules continue to apply alongside the body matcher
    6. Telemetry `[:reactive_proxy, :streaming, :body_inspection,
       :buffered]` fires once for this request

  Tests:
    - 50 KB JSON request, mock matcher MATCHES → mock fires; no upstream
    - 50 KB JSON request, mock matcher does NOT match → request
      forwarded to upstream with body bytes intact at upstream
    - URL matcher still gates the body matcher
    - The `body_inspection: :buffered` telemetry event fires exactly once

  EXPECTED STATE: RED until T037 (compression decoders), T038
  (InspectionBuffer with telemetry), T039 (PathSelector reading
  body_inspection_required), T043 (Forwarder integrating inspection
  buffer + TestExecutor).

  TODO(T046): once the tenant settings API exposes `body_inspect_max_bytes`,
  this test should set it explicitly via SystemTestHelper.update_tenant_via_api.
  Until then it relies on the default (1 MiB per the migration default).
  """
  use ExUnit.Case, async: false
  require Ash.Query
  require Logger

  @moduletag :system_test
  @moduletag :streaming

  alias ReactiveProxy.Proxy.HttpExchange
  alias ReactiveProxy.SystemTest.RemoteTelemetry
  alias ReactiveProxy.SystemTest.StreamingRawUpstreamHelper, as: BF
  alias ReactiveProxy.SystemTest.SystemTestHelper

  @phoenix_base_url "http://localhost:#{System.get_env("PHOENIX_PORT", "4000")}/api"
  @tenant_id BF.system_test_tenant_id()

  setup_all do
    {proxy_running, phoenix_running} = SystemTestHelper.verify_services_running()
    unless proxy_running, do: raise("Proxy server must be running on port 8888")
    unless phoenix_running, do: raise("Phoenix server must be running on port 4000")

    api_key = SystemTestHelper.get_system_test_api_key()
    cleanup_all_tests(@tenant_id, api_key)
    on_exit(fn -> cleanup_all_tests(@tenant_id, api_key) end)
    {:ok, api_key: api_key}
  end

  setup do
    handler_id = "streaming-body-buffered-#{:erlang.unique_integer([:positive])}"

    RemoteTelemetry.attach(
      handler_id,
      [[:reactive_proxy, :streaming, :body_inspection, :buffered]]
    )

    on_exit(fn -> RemoteTelemetry.detach(handler_id) end)

    {:ok, handler_id: handler_id}
  end

  test "50KB JSON matching mock fires; no upstream contact; :buffered event recorded", %{
    api_key: api_key
  } do
    mock_path = "/api/orders-#{System.unique_integer([:positive])}"

    {:ok, mock} =
      create_mock(
        @tenant_id,
        %{
          name: "Body matcher mock #{mock_path}",
          conditions: %{
            "url" => %{"type" => "url", "operator" => "contains", "pattern" => mock_path},
            "request_body_json" => %{
              "type" => "request_body_json",
              "operator" => "json_path",
              "json_path" => "$.user.id",
              "expected_value" => "42"
            }
          },
          status_code: 200,
          response_text_body: "{\"mock\":\"fired\"}",
          response_headers: %{"content-type" => "application/json"}
        },
        api_key
      )

    on_exit(fn -> delete_test(@tenant_id, mock.id, api_key) end)
    Process.sleep(500)

    # Build a ~50 KB JSON body whose `$.user.id` is 42.
    padding = String.duplicate("x", 50_000)
    json_body = ~s({"user":{"id":42,"name":"alice"},"padding":"#{padding}"})

    assert byte_size(json_body) >= 50_000 and byte_size(json_body) < 1_048_576,
           "Test JSON not in expected size range: #{byte_size(json_body)}"

    # Sentinel listener — must never accept.
    {:ok, listen} =
      :gen_tcp.listen(0, [:binary, active: false, reuseaddr: true, ip: {127, 0, 0, 1}])

    {:ok, sentinel_port} = :inet.port(listen)
    parent = self()

    sentinel_task =
      Task.async(fn ->
        case :gen_tcp.accept(listen, 3_000) do
          {:ok, sock} ->
            send(parent, :upstream_connected)
            :gen_tcp.close(sock)
            :gen_tcp.close(listen)
            :connected

          {:error, :timeout} ->
            :gen_tcp.close(listen)
            :no_connection
        end
      end)

    request =
      [
        "POST #{mock_path} HTTP/1.1\r\n",
        "Host: 127.0.0.1:#{sentinel_port}\r\n",
        "Content-Type: application/json\r\n",
        "Content-Length: #{byte_size(json_body)}\r\n",
        "\r\n",
        json_body
      ]
      |> IO.iodata_to_binary()

    {:ok, sock} = BF.connect_proxy()
    :ok = :gen_tcp.send(sock, request)
    response = BF.recv_response(sock, 5_000)
    :gen_tcp.close(sock)

    assert response =~ "200" and response =~ "mock",
           "Expected mock fire on body match; got:\n#{response}"

    sentinel_result = Task.await(sentinel_task, 5_000)
    refute_receive :upstream_connected, 100

    assert sentinel_result == :no_connection,
           "Upstream sentinel observed connection — body-matcher mock did not short-circuit"

    Process.sleep(200)
    events = RemoteTelemetry.drain()

    assert events != [],
           """
           Expected `[:reactive_proxy, :streaming, :body_inspection,
           :buffered]` to fire once for the under-cap body. Captured: #{inspect(events)}
           """
  end

  test "50KB JSON NOT matching mock → forwarded to upstream with body intact", %{
    api_key: api_key
  } do
    mock_path = "/api/orders-no-match-#{System.unique_integer([:positive])}"

    {:ok, mock} =
      create_mock(
        @tenant_id,
        %{
          name: "Body matcher mock that won't match #{mock_path}",
          conditions: %{
            "url" => %{"type" => "url", "operator" => "contains", "pattern" => mock_path},
            "request_body_json" => %{
              "type" => "request_body_json",
              "operator" => "json_path",
              "json_path" => "$.user.id",
              "expected_value" => "999"
            }
          },
          status_code: 200,
          response_text_body: "{\"mock\":\"should_not_fire\"}",
          response_headers: %{"content-type" => "application/json"}
        },
        api_key
      )

    on_exit(fn -> delete_test(@tenant_id, mock.id, api_key) end)
    Process.sleep(500)

    padding = String.duplicate("y", 49_000)
    json_body = ~s({"user":{"id":42,"name":"alice"},"padding":"#{padding}"})

    {upstream_port, server_task} = BF.start_capture_upstream(body_bytes: byte_size(json_body))

    request =
      [
        "POST #{mock_path} HTTP/1.1\r\n",
        "Host: 127.0.0.1:#{upstream_port}\r\n",
        "Content-Type: application/json\r\n",
        "Content-Length: #{byte_size(json_body)}\r\n",
        "Connection: close\r\n",
        "\r\n",
        json_body
      ]
      |> IO.iodata_to_binary()

    {:ok, sock} = BF.connect_proxy()
    :ok = :gen_tcp.send(sock, request)
    response = BF.recv_response(sock, 5_000)
    :gen_tcp.close(sock)

    refute response =~ "should_not_fire",
           "Mock fired on non-matching JSON body: #{inspect(response)}"

    upstream_bytes = Task.await(server_task, 15_000)

    assert is_binary(upstream_bytes), "Upstream did not capture: #{inspect(upstream_bytes)}"

    assert String.contains?(upstream_bytes, json_body),
           """
           Body bytes did not reach upstream after non-matching body
           matcher — the inspection buffer must forward the buffered
           body unchanged when the matcher does not match.

           Sent #{byte_size(json_body)} bytes; upstream got #{byte_size(upstream_bytes)} bytes.
           """
  end

  test "URL matcher still gates the body matcher (mock does not fire on different URL)", %{
    api_key: api_key
  } do
    mock_path = "/api/orders-gated-#{System.unique_integer([:positive])}"
    other_path = "/api/other-#{System.unique_integer([:positive])}"

    {:ok, mock} =
      create_mock(
        @tenant_id,
        %{
          name: "URL+body gated mock #{mock_path}",
          conditions: %{
            "url" => %{"type" => "url", "operator" => "contains", "pattern" => mock_path},
            "request_body_json" => %{
              "type" => "request_body_json",
              "operator" => "json_path",
              "json_path" => "$.user.id",
              "expected_value" => "42"
            }
          },
          status_code: 200,
          response_text_body: "{\"mock\":\"fired\"}"
        },
        api_key
      )

    on_exit(fn -> delete_test(@tenant_id, mock.id, api_key) end)
    Process.sleep(500)

    json_body = ~s({"user":{"id":42}})

    {upstream_port, server_task} = BF.start_capture_upstream(body_bytes: byte_size(json_body))

    # Hits the OTHER path — URL matcher fails, mock must NOT fire even
    # though the body would match.
    request =
      [
        "POST #{other_path} HTTP/1.1\r\n",
        "Host: 127.0.0.1:#{upstream_port}\r\n",
        "Content-Type: application/json\r\n",
        "Content-Length: #{byte_size(json_body)}\r\n",
        "Connection: close\r\n",
        "\r\n",
        json_body
      ]
      |> IO.iodata_to_binary()

    {:ok, sock} = BF.connect_proxy()
    :ok = :gen_tcp.send(sock, request)
    response = BF.recv_response(sock, 5_000)
    :gen_tcp.close(sock)

    refute response =~ "fired",
           "Mock fired despite URL mismatch: #{inspect(response)}"

    upstream_bytes = Task.await(server_task, 10_000)
    assert String.contains?(upstream_bytes, json_body), "Body did not reach upstream"
  end

  test ":buffered telemetry fires exactly once per under-cap body", %{
    api_key: api_key
  } do
    mock_path = "/api/orders-once-#{System.unique_integer([:positive])}"

    {:ok, mock} =
      create_mock(
        @tenant_id,
        %{
          name: "Buffered-once mock #{mock_path}",
          conditions: %{
            "url" => %{"type" => "url", "operator" => "contains", "pattern" => mock_path},
            "request_body_json" => %{
              "type" => "request_body_json",
              "operator" => "json_path",
              "json_path" => "$.k",
              "expected_value" => "1"
            }
          },
          status_code: 200,
          response_text_body: "ok"
        },
        api_key
      )

    on_exit(fn -> delete_test(@tenant_id, mock.id, api_key) end)
    Process.sleep(500)

    json_body = ~s({"k":"1","padding":"#{String.duplicate("z", 30_000)}"})

    request =
      [
        "POST #{mock_path} HTTP/1.1\r\n",
        "Host: example.invalid:80\r\n",
        "Content-Type: application/json\r\n",
        "Content-Length: #{byte_size(json_body)}\r\n",
        "\r\n",
        json_body
      ]
      |> IO.iodata_to_binary()

    {:ok, sock} = BF.connect_proxy()
    :ok = :gen_tcp.send(sock, request)
    _ = BF.recv_response(sock, 5_000)
    :gen_tcp.close(sock)

    Process.sleep(300)
    events = RemoteTelemetry.drain()

    assert length(events) == 1,
           """
           Expected exactly one `:body_inspection, :buffered` event for
           a single under-cap request. Got #{length(events)}:

           #{inspect(events, pretty: true)}
           """
  end

  # ------------------------------------------------------------------
  # Helpers
  # ------------------------------------------------------------------

  defp create_mock(tenant_id, attrs, api_key) do
    url = "#{@phoenix_base_url}/tenants/#{tenant_id}/tests"

    attrs_with_defaults =
      Map.merge(
        %{tenant_id: tenant_id, type: "mock", enabled: true, priority: 1, status_code: 200},
        attrs
      )

    body = Jason.encode!(%{data: %{type: "test", attributes: attrs_with_defaults}})

    case Req.post(url, body: body, headers: auth_headers(api_key)) do
      {:ok, %{status: status, body: response_body}} when status in [200, 201] ->
        {:ok, %{id: get_in(response_body, ["data", "id"])}}

      {:ok, %{status: status, body: body}} ->
        Logger.error("Failed to create mock: status=#{status}, body=#{inspect(body)}")
        {:error, body}

      {:error, error} ->
        Logger.error("Failed to create mock: #{inspect(error)}")
        {:error, error}
    end
  end

  defp delete_test(tenant_id, test_id, api_key) do
    url = "#{@phoenix_base_url}/tenants/#{tenant_id}/tests/#{test_id}"
    Req.delete(url, headers: auth_headers(api_key))
    :ok
  end

  defp cleanup_all_tests(tenant_id, api_key) do
    url = "#{@phoenix_base_url}/tenants/#{tenant_id}/tests"

    case Req.get(url, headers: auth_headers(api_key)) do
      {:ok, %{status: 200, body: %{"data" => tests}}} ->
        Enum.each(tests, fn %{"id" => id} -> delete_test(tenant_id, id, api_key) end)

      _ ->
        :ok
    end
  end

  defp auth_headers(api_key) do
    [
      {"authorization", "Bearer #{api_key}"},
      {"content-type", "application/vnd.api+json"}
    ]
  end
end

ExUnit.run()
