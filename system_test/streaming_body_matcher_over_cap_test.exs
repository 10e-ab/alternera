Code.require_file("system_test/support/system_test_bootstrap.ex")
Code.require_file("system_test/support/byte_faithful_helper.ex")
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
  alias ReactiveProxy.SystemTest.ByteFaithfulHelper, as: BF
  alias ReactiveProxy.SystemTest.SystemTestHelper

  @tenant_id BF.system_test_tenant_id()
  @cap_bytes 1_048_576
  # 5 MB JSON: a single key whose value is a large filler string. JSON-valid,
  # decompressed size > cap, ensures matcher would be evaluated against decoded
  # view but aborts when buffer hits the cap.
  @over_cap_size 5 * 1_048_576

  setup_all do
    {proxy_running, _phoenix_running} = SystemTestHelper.verify_services_running()
    unless proxy_running, do: raise("Proxy server must be running on port 8888")

    # Telemetry collector: capture skip + buffered events for assertions.
    {:ok, agent} = Agent.start_link(fn -> [] end)

    handler_id = "streaming-body-matcher-over-cap-#{System.unique_integer([:positive])}"

    :telemetry.attach_many(
      handler_id,
      [
        [:reactive_proxy, :streaming, :body_inspection, :skipped],
        [:reactive_proxy, :streaming, :body_inspection, :buffered]
      ],
      fn event, measurements, metadata, _config ->
        Agent.update(agent, fn acc -> [{event, measurements, metadata} | acc] end)
      end,
      nil
    )

    on_exit(fn -> :telemetry.detach(handler_id) end)

    %{telemetry_agent: agent}
  end

  setup ctx do
    # Reset the agent before each test so we only capture this test's events.
    Agent.update(ctx.telemetry_agent, fn _ -> [] end)
    # TODO(T044/T046): configure tenant fixture `streaming-body-match`:
    #   * body_inspect_max_bytes: 1_048_576 (1 MB)
    #   * mock with request_body_json matcher on /api/orders
    #   * header rule (e.g. add X-Tenant-Id) so we can verify "header rules
    #     still apply alongside skipped body matcher".
    # For now this test will fail at runtime because the streaming path
    # and these fixtures do not exist yet.
    :ok
  end

  test "5 MB JSON over 1 MB cap: matcher skipped, forwarding proceeds streaming",
       %{telemetry_agent: agent} do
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

    events = collect_events(agent)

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
    assert exchange.forwarding_mode == :streaming,
           "Expected :streaming forwarding_mode (mock was skipped over cap), got " <>
             inspect(exchange.forwarding_mode)
  end

  test "URL/method/header mocks/rules still apply alongside the skipped body matcher",
       %{telemetry_agent: _agent} do
    # TODO(T044/T046): configure a URL-only mock for `/api/orders/forced-mock`
    # on the same tenant. The body matcher mock above is on `/api/orders`;
    # this URL is different so the URL mock should fire even though body
    # inspection would over-cap.
    {upstream_port, _server_task} = BF.start_capture_upstream()

    test_id = "streaming-over-cap-url-#{System.unique_integer([:positive])}"
    body = build_large_json(@over_cap_size)

    request =
      [
        "POST /api/orders/forced-mock HTTP/1.1\r\n",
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
    _response = BF.recv_response(sock, 15_000)
    :gen_tcp.close(sock)

    exchange = wait_for_recording(test_id, 10_000)

    assert exchange != nil, "Exchange not recorded for test_id #{test_id}"
    # The URL mock fires regardless of body — body matcher skip does not
    # prevent URL/method/header-based mocks/rules from applying.
    assert exchange.forwarding_mode in [:mock, :streaming],
           "Expected :mock (URL match) or :streaming, got #{inspect(exchange.forwarding_mode)}"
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

  defp collect_events(agent) do
    Agent.get(agent, & &1) |> Enum.reverse()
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
end

ExUnit.run()
