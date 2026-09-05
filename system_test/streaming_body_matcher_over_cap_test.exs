Code.require_file("system_test/support/system_test_bootstrap.ex")
Code.require_file("system_test/support/streaming_raw_upstream_helper.ex")
Code.require_file("system_test/support/remote_telemetry.ex")
ReactiveProxy.SystemTest.Bootstrap.start()

ExUnit.start(autorun: false)

defmodule ReactiveProxy.SystemTest.StreamingBodyMatcherOverCapTest do
  @moduledoc """
  T022 — Acceptance Scenario 8b (spec § 023-streaming-proxy).

  Given a tenant has a mock with a `request_body_json` matcher and the
  inspection cap is set to 1 MB, when a client sends a 5 MB JSON request
  that exceeds the inspection cap, then:
    * body buffering aborts mid-stream
    * the body matcher is skipped (telemetry "body inspection over cap")
    * forwarding proceeds streaming
    * URL/method/header-based mocks/rules still apply
    * the exchange is recorded with the skip annotated

  This test MUST FAIL until the streaming forwarding path with inspection
  buffer (FR-029a, FR-029e) is implemented.
  """
  use ExUnit.Case, async: false
  require Ash.Query

  @moduletag :system_test
  @moduletag :streaming

  alias ReactiveProxy.Proxy.HttpExchange
  alias ReactiveProxy.Settings.TenantFlags
  alias ReactiveProxy.SystemTest.Bootstrap
  alias ReactiveProxy.SystemTest.RemoteTelemetry
  alias ReactiveProxy.SystemTest.StreamingRawUpstreamHelper, as: BF
  alias ReactiveProxy.SystemTest.SystemTestHelper
  alias ReactiveProxy.SystemTest.TrafficBound

  @tenant_id BF.system_test_tenant_id()
  @cap_bytes 1_048_576
  # 5 MB JSON: a single key whose value is a large filler string. JSON-valid,
  # decompressed size > cap, ensures matcher would be evaluated against decoded
  # view but aborts when buffer hits the cap.
  @over_cap_size 5 * 1_048_576

  @phoenix_base_url "http://localhost:#{System.get_env("PHOENIX_PORT", "4000")}/api"

  setup_all do
    {proxy_running, _phoenix_running} = SystemTestHelper.verify_services_running()
    unless proxy_running, do: raise("Proxy server must be running on port 8888")

    api_key = SystemTestHelper.get_system_test_api_key()
    cleanup_all_tests(@tenant_id, api_key)

    # Body-matcher mock active for the whole file: makes
    # body_inspection_required: true on the tenant so the inspection
    # buffer is allocated for every request. The matcher itself is
    # designed to never fire (the body never has $.action == "never"),
    # so the over-cap path uniformly skips and forwards to upstream.
    {:ok, mock} =
      create_mock(
        @tenant_id,
        %{
          name: "Over-cap inspection driver",
          conditions: %{
            "url" => %{"type" => "url", "operator" => "contains", "pattern" => "/api/orders"},
            "request_body_json" => %{
              "type" => "request_body_json",
              "operator" => "json_path",
              "json_path" => "$.action",
              "expected_value" => "__never_match__"
            }
          },
          status_code: 200,
          response_text_body: "{\"mock\":\"fired\"}"
        },
        api_key
      )

    on_exit(fn ->
      delete_test(@tenant_id, mock.id, api_key)
    end)

    # Force a synchronous TenantFlags refresh on the proxy node so the derived
    # flag deterministically reflects our fixture (body_inspection_required:
    # true). A prior test file's cleanup destroys skip the after-transaction
    # refresh, so the flag can be stale; recompute it from the current DB and
    # write the proxy-node ETS the buffer-allocation path reads.
    flags = force_refresh_flags()

    unless Map.get(flags, :body_inspection_required) == true do
      raise "over-cap fixture: expected body_inspection_required=true, got #{inspect(flags)}"
    end

    {:ok, api_key: api_key}
  end

  # Recompute + persist the tenant's derived streaming flags on the proxy node,
  # returning the fresh flags map. Bypasses the async/CRUD-triggered refresh so
  # setup is deterministic regardless of prior-file cleanup.
  defp force_refresh_flags do
    Bootstrap.start_distributed()

    case :rpc.call(proxy_node(), TenantFlags, :refresh_for_tenant, [@tenant_id]) do
      {:ok, flags} -> flags
      other -> raise "TenantFlags.refresh_for_tenant failed: #{inspect(other)}"
    end
  end

  defp proxy_node do
    case System.get_env("PROXY_NODE") do
      nil -> :"reactive_proxy@127.0.0.1"
      val -> String.to_atom(val)
    end
  end

  setup do
    # Per-test handler id keeps events scoped to the calling process. The
    # relay runs on the proxy node and forwards events here as messages.
    handler_id = "streaming-body-matcher-over-cap-#{System.unique_integer([:positive])}"

    RemoteTelemetry.attach(
      handler_id,
      [
        [:reactive_proxy, :streaming, :body_inspection, :skipped],
        [:reactive_proxy, :streaming, :body_inspection, :buffered]
      ]
    )

    on_exit(fn -> RemoteTelemetry.detach(handler_id) end)

    # Drain any messages already queued so each test starts clean.
    _ = RemoteTelemetry.drain(0)

    :ok
  end

  test "5 MB JSON over 1 MB cap: matcher skipped, forwarding proceeds streaming" do
    {upstream_port, server_task} = BF.start_capture_upstream(body_bytes: @over_cap_size)

    test_id = "streaming-over-cap-#{System.unique_integer([:positive])}"
    body = build_large_json(@over_cap_size)

    request =
      [
        "POST /api/orders HTTP/1.1\r\n",
        "Host: 127.0.0.1:#{upstream_port}\r\n",
        "User-Agent: StreamingOverCap/1.0\r\n",
        "Content-Type: application/json\r\n",
        "Content-Length: #{byte_size(body)}\r\n",
        "X-Test-Request-Id: #{test_id}\r\n",
        "\r\n",
        body
      ]
      |> IO.iodata_to_binary()

    {:ok, sock} = BF.connect_proxy()
    :ok = :gen_tcp.send(sock, request)
    response = BF.recv_response(sock, 15_000)
    :gen_tcp.close(sock)

    upstream_bytes = Task.await(server_task, 30_000)

    # Forwarding proceeded: upstream actually saw the request and the body
    # bytes match what the client sent (the over-cap skip must NOT prevent
    # forwarding — that is the whole point of FR-029a).
    assert is_binary(upstream_bytes), "Upstream did not receive the request"

    assert byte_size(upstream_bytes) >= byte_size(request),
           "Upstream did not receive the full request body — forwarding broke under over-cap skip"

    assert upstream_bytes == request,
           "Body bytes diverged from client send — streaming path did not preserve body bytes"

    # The mock did NOT fire (matcher was skipped) — client got the upstream's
    # 200 OK, not a synthesized mock response.
    assert response =~ "200", "Expected 200 from upstream, got:\n#{response}"

    events = RemoteTelemetry.drain(500)

    skipped =
      Enum.filter(events, fn
        {[:reactive_proxy, :streaming, :body_inspection, :skipped], _, _} -> true
        _ -> false
      end)

    assert skipped != [],
           "Expected at least one [:reactive_proxy, :streaming, :body_inspection, :skipped] " <>
             "event for this exchange, got events: #{inspect(events)}"

    {_event, _measurements, metadata} = hd(skipped)

    assert metadata[:reason] == :over_cap,
           "Expected skip reason :over_cap, got #{inspect(metadata[:reason])}"

    # Recording: forwarding_mode is :streaming (NOT :mock) and the skip
    # appears in the recorded exchange (per FR-029e + Scenario 8b).
    exchange = wait_for_recording(test_id, 10_000)

    assert exchange != nil, "Exchange not recorded for test_id #{test_id}"

    # forwarding_mode removed; mock was skipped over cap, so the request forwarded
    # via the H1 pool → H1→H1 topology (a mock would have a nil upstream).
    assert exchange.client_protocol == "HTTP/1.1" and
             exchange.upstream_protocol == "HTTP/1.1",
           "Expected H1→H1 topology (mock skipped over cap), got " <>
             "client=#{inspect(exchange.client_protocol)} upstream=#{inspect(exchange.upstream_protocol)}"
  end

  test "URL-only mock still fires when the body matcher is skipped over cap", %{api_key: api_key} do
    # Scenario 8b bullet: URL/method/header-based mocks/rules are independent
    # of body inspection. With the body matcher skipped over-cap, a URL-only
    # mock must still fire and serve its response to the client.
    #
    # The mock path deliberately does NOT contain "/api/orders" so the
    # setup_all body-matcher mock's URL condition can't also match — that
    # keeps mock precedence unambiguous (only this URL mock is a candidate).
    mock_path = "/api/forced-url-mock-#{System.unique_integer([:positive])}"
    mock_body = ~s({"mock":"url-forced-fired"})

    {:ok, mock} =
      create_mock(
        @tenant_id,
        %{
          name: "URL-only forced mock #{mock_path}",
          conditions: %{
            "url" => %{"type" => "url", "operator" => "contains", "pattern" => mock_path}
          },
          status_code: 200,
          response_text_body: mock_body,
          response_headers: %{"content-type" => "application/json"}
        },
        api_key
      )

    on_exit(fn -> delete_test(@tenant_id, mock.id, api_key) end)
    # Let the mock create + TenantFlags refresh land before sending.
    Process.sleep(500)

    {upstream_port, _server_task} = BF.start_capture_upstream()

    test_id = "streaming-over-cap-url-#{System.unique_integer([:positive])}"
    body = build_large_json(@over_cap_size)

    request =
      [
        "POST #{mock_path} HTTP/1.1\r\n",
        "Host: 127.0.0.1:#{upstream_port}\r\n",
        "User-Agent: StreamingOverCapUrl/1.0\r\n",
        "Content-Type: application/json\r\n",
        "Content-Length: #{byte_size(body)}\r\n",
        "X-Test-Request-Id: #{test_id}\r\n",
        "\r\n",
        body
      ]
      |> IO.iodata_to_binary()

    {:ok, sock} = BF.connect_proxy()
    :ok = :gen_tcp.send(sock, request)
    response = BF.recv_response(sock, 15_000)
    :gen_tcp.close(sock)

    # The URL-only mock fired despite the over-cap body-inspection skip: the
    # client received the synthesized mock response (unique body), proving the
    # URL-match path is independent of body inspection.
    assert response =~ "200", "Expected 200 from the URL mock, got:\n#{response}"

    assert String.contains?(response, mock_body),
           "URL mock did not fire alongside the skipped body matcher:\n#{response}"

    # The over-cap skip still fired for this exchange — the inspection buffer
    # was allocated (tenant has body_inspection_required: true) then aborted.
    events = RemoteTelemetry.drain(500)

    skipped =
      Enum.filter(events, fn
        {[:reactive_proxy, :streaming, :body_inspection, :skipped], _, _} -> true
        _ -> false
      end)

    assert skipped != [],
           "Expected a body_inspection :skipped event for the over-cap request, got: #{inspect(events)}"

    # The exchange is still recorded for the mocked request.
    exchange = wait_for_recording(test_id, 10_000)
    assert exchange != nil, "Exchange not recorded for test_id #{test_id}"
  end

  defp build_large_json(target_size) do
    # Rough JSON body of approximately target_size bytes. The JSON shape
    # `{"action":"approve","data":"<filler>"}` matches the matcher on
    # `$.action == "approve"` so the matcher would otherwise fire.
    prefix = ~s({"action":"approve","data":")
    suffix = ~s("})
    filler_size = target_size - byte_size(prefix) - byte_size(suffix)
    filler = :binary.copy("a", max(filler_size, 0))
    prefix <> filler <> suffix
  end

  defp wait_for_recording(test_id, timeout) do
    deadline = System.monotonic_time(:millisecond) + timeout
    do_wait(test_id, deadline)
  end

  defp do_wait(test_id, deadline) do
    case query_by_test_id(test_id) do
      nil ->
        if System.monotonic_time(:millisecond) < deadline do
          Process.sleep(100)
          do_wait(test_id, deadline)
        else
          nil
        end

      ex ->
        ex
    end
  end

  defp query_by_test_id(test_id) do
    case HttpExchange
         |> Ash.Query.filter(tenant_id == ^@tenant_id)
         |> Ash.Query.filter(id >= ^TrafficBound.id_floor())
         |> Ash.Query.filter(
           fragment("? @> ?", request_headers, ^%{"x-test-request-id" => test_id})
         )
         |> Ash.Query.sort(requested_at: :desc)
         |> Ash.Query.limit(1)
         |> Ash.read(authorize?: false, tenant: @tenant_id) do
      {:ok, [ex]} -> ex
      _ -> nil
    end
  end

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
        {:error, {status, body}}

      {:error, error} ->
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
        for %{"id" => id} <- tests do
          delete_test(tenant_id, id, api_key)
        end

      _ ->
        :ok
    end

    :ok
  end

  defp auth_headers(api_key) do
    [
      {"authorization", "Bearer #{api_key}"},
      {"content-type", "application/vnd.api+json"},
      {"accept", "application/vnd.api+json"}
    ]
  end
end

ExUnit.run()
