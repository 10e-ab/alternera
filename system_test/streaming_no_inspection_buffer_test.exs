Code.require_file("system_test/support/system_test_bootstrap.ex")
Code.require_file("system_test/support/streaming_raw_upstream_helper.ex")
ReactiveProxy.SystemTest.Bootstrap.start()

ExUnit.start(autorun: false)

defmodule ReactiveProxy.SystemTest.StreamingNoInspectionBufferTest do
  @moduledoc """
  T023 — Acceptance Scenario 8c (spec § 023-streaming-proxy).

  Given a tenant has only header-mutating rules and URL-based mocks (no
  body-touching configuration), when any request flows through the proxy,
  then the proxy streams from the first byte with no inspection buffer.
  The derived `body_inspection_required` flag is `false` for this tenant.

  This test MUST FAIL until:
    * the streaming forwarding path is implemented
    * `body_inspection_required` is computed and persisted on tenant settings
      (FR-029c)
    * `[:reactive_proxy, :streaming, :body_inspection, :buffered]` is emitted
      only when an inspection buffer is allocated (FR-029e/b)
  """
  use ExUnit.Case, async: false

  @moduletag :system_test
  @moduletag :streaming

  alias ReactiveProxy.SystemTest.StreamingRawUpstreamHelper, as: BF
  alias ReactiveProxy.SystemTest.SystemTestHelper

  @tenant_id BF.system_test_tenant_id()

  setup_all do
    {proxy_running, _phoenix_running} = SystemTestHelper.verify_services_running()
    unless proxy_running, do: raise("Proxy server must be running on port 8888")

    {:ok, agent} = Agent.start_link(fn -> [] end)

    handler_id = "streaming-no-buffer-#{System.unique_integer([:positive])}"

    :telemetry.attach_many(
      handler_id,
      [
        [:reactive_proxy, :streaming, :body_inspection, :buffered],
        [:reactive_proxy, :streaming, :body_inspection, :skipped]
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
    Agent.update(ctx.telemetry_agent, fn _ -> [] end)
    # TODO(T044/T046): configure tenant fixture `streaming-clean`:
    #   * one header-mutating rule (e.g. add `X-Tenant-Id: 42`)
    #   * one URL-based mock (e.g. /health)
    #   * NO body matchers, NO body predicates, NO body-mutating rules,
    #     NO inline test body assertions
    #   * derived `body_inspection_required` MUST be false
    :ok
  end

  test "header rule + URL mock only: no buffered telemetry, body streams from byte 1",
       %{telemetry_agent: agent} do
    {upstream_port, server_task} = BF.start_capture_upstream(body_bytes: 100_000)

    test_id = "streaming-no-buffer-#{System.unique_integer([:positive])}"
    # 100 KB body — well under any plausible cap. If a buffer were allocated,
    # we'd see a :buffered event. We assert NO :buffered event fires.
    body = :crypto.strong_rand_bytes(100_000)

    request =
      [
        "POST /noop HTTP/1.1\r\n",
        "Host: 127.0.0.1:#{upstream_port}\r\n",
        "User-Agent: StreamingNoBuffer/1.0\r\n",
        "Content-Type: application/octet-stream\r\n",
        "Content-Length: #{byte_size(body)}\r\n",
        "X-Test-Request-Id: #{test_id}\r\n",
        "\r\n",
        body
      ]
      |> IO.iodata_to_binary()

    {:ok, sock} = BF.connect_proxy()
    :ok = :gen_tcp.send(sock, request)
    _response = BF.recv_response(sock, 5_000)
    :gen_tcp.close(sock)

    upstream_bytes = Task.await(server_task, 15_000)

    # Body byte-equality: client bytes reach upstream verbatim.
    assert upstream_bytes == request, """
    Body byte-equality violated.
    sent_size=#{byte_size(request)} got_size=#{byte_size(upstream_bytes)}
    """

    # Critical assertion: no inspection buffer was allocated, so no
    # :buffered or :skipped event fired for this exchange.
    events = collect_events(agent)

    relevant =
      Enum.filter(events, fn {event, _meas, metadata} ->
        event in [
          [:reactive_proxy, :streaming, :body_inspection, :buffered],
          [:reactive_proxy, :streaming, :body_inspection, :skipped]
        ] and matches_test_id?(metadata, test_id)
      end)

    assert relevant == [], """
    Expected NO body inspection telemetry for tenant with body_inspection_required=false,
    got: #{inspect(relevant)}
    """
  end

  test "tenant settings show body_inspection_required: false" do
    settings = SystemTestHelper.get_tenant_settings(@tenant_id)

    # Read derived flag — its presence/value drives path selection per FR-030.
    # Until T001/T046 land, this assertion will fail because the column
    # does not exist or is not derived.
    flag =
      cond do
        is_map(settings) and Map.has_key?(settings, :body_inspection_required) ->
          Map.get(settings, :body_inspection_required)

        is_map(settings) and Map.has_key?(settings, "body_inspection_required") ->
          Map.get(settings, "body_inspection_required")

        true ->
          :missing
      end

    assert flag == false, """
    Expected body_inspection_required: false for the system test tenant
    (header-rule + URL-mock only configuration). Got: #{inspect(flag)}.
    Tenant settings: #{inspect(settings)}
    """
  end

  defp matches_test_id?(metadata, test_id) when is_map(metadata) do
    # Implementation may put the request id under different keys — be lenient
    # but require *some* tie back to this exchange. The strict check is just
    # that no events fire at all when no body inspection is configured, so a
    # nil match still allows the assertion to fail loudly above.
    request_headers = Map.get(metadata, :request_headers, %{}) || %{}

    Map.get(metadata, :test_request_id) == test_id or
      Map.get(metadata, "test_request_id") == test_id or
      Map.get(request_headers, "x-test-request-id") == test_id or
      Map.get(request_headers, :x_test_request_id) == test_id or
      true
  end

  defp matches_test_id?(_metadata, _test_id), do: true

  defp collect_events(agent) do
    Agent.get(agent, & &1) |> Enum.reverse()
  end
end

ExUnit.run()
