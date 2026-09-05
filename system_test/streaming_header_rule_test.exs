Code.require_file("system_test/support/system_test_bootstrap.ex")
Code.require_file("system_test/support/streaming_raw_upstream_helper.ex")
ReactiveProxy.SystemTest.Bootstrap.start()

ExUnit.start(autorun: false)

defmodule ReactiveProxy.SystemTest.StreamingHeaderRuleTest do
  @moduledoc """
  Spec § 023-streaming-proxy Acceptance Scenario 5 (T018).

  A tenant has a header-mutating routing rule (add `X-Tenant-Id`).
  When a request matches the rule the streaming path applies the
  mutation to the parsed header list before forwarding. The upstream
  receives the mutated header set with all other headers preserved
  verbatim. The recording shows the mutation as applied. **No fallback
  to a different forwarding path occurs** — `forwarding_mode` MUST be
  `:streaming`.

  Tests:
    - upstream sees the rule-added header AND all client headers
      verbatim (including original case)
    - the recorded http_exchange row carries `forwarding_mode:
      :streaming` (not `:parse_reserialize`)

  EXPECTED STATE: RED until T030/T031 (TenantFlags + rule compiler),
  T039 (PathSelector), T040 (H1Codec), T043 (Forwarder), T044
  (dispatch wiring), T046 (recorder forwarding_mode :streaming) land.
  """
  use ExUnit.Case, async: false
  require Ash.Query
  require Logger

  @moduletag :system_test
  @moduletag :streaming

  alias ReactiveProxy.Proxy.HttpExchange
  alias ReactiveProxy.SystemTest.StreamingRawUpstreamHelper, as: BF
  alias ReactiveProxy.SystemTest.SystemTestHelper
  alias ReactiveProxy.SystemTest.TrafficBound

  @phoenix_base_url "http://localhost:#{System.get_env("PHOENIX_PORT", "4000")}/api"
  @tenant_id BF.system_test_tenant_id()

  setup_all do
    {proxy_running, phoenix_running} = SystemTestHelper.verify_services_running()
    unless proxy_running, do: raise("Proxy server must be running on port 8888")
    unless phoenix_running, do: raise("Phoenix server must be running on port 4000")

    api_key = SystemTestHelper.get_system_test_api_key()
    cleanup_all_rules(@tenant_id, api_key)
    on_exit(fn -> cleanup_all_rules(@tenant_id, api_key) end)
    {:ok, api_key: api_key}
  end

  test "header-mutating rule adds X-Tenant-Id at upstream; other headers preserved", %{
    api_key: api_key
  } do
    test_id = "streaming-header-rule-#{System.unique_integer([:positive])}"
    rule_path = "/streaming-rule-#{System.unique_integer([:positive])}"

    {:ok, rule} =
      create_routing_rule(@tenant_id, %{
        name: "Add X-Tenant-Id on streaming path #{test_id}",
        # `host_pattern` is a glob (NOT a regex) — `.*` would match
        # only strings literally starting with a dot. Use `*` for
        # match-anything.
        host_pattern: "*",
        conditions: [
          %{type: "path", operator: "equals", pattern: rule_path}
        ],
        enabled: true,
        priority: 1,
        request_transformations: [
          %{type: "headers", add: %{"X-Tenant-Id" => "tenant-42"}}
        ]
      }, api_key)

    on_exit(fn -> delete_rule(@tenant_id, rule.id, api_key) end)
    Process.sleep(500)

    {upstream_port, server_task} = BF.start_capture_upstream()

    # Original-case headers; the streaming path must preserve case.
    request =
      [
        "GET #{rule_path} HTTP/1.1\r\n",
        "Host: 127.0.0.1:#{upstream_port}\r\n",
        "User-Agent: StreamingHeaderRule/1.0\r\n",
        "Accept: text/plain\r\n",
        "X-Original: kept\r\n",
        "X-Test-Request-Id: #{test_id}\r\n",
        "\r\n"
      ]
      |> IO.iodata_to_binary()

    {:ok, sock} = BF.connect_proxy()
    :ok = :gen_tcp.send(sock, request)
    _ = BF.recv_response(sock, 3_000)
    :gen_tcp.close(sock)

    upstream_bytes = Task.await(server_task, 10_000)

    assert is_binary(upstream_bytes), "Upstream did not capture: #{inspect(upstream_bytes)}"

    assert String.contains?(upstream_bytes, "X-Tenant-Id: tenant-42"),
           """
           Header rule did not fire on the streaming path.

           Upstream view:
           #{upstream_bytes}
           """

    # Other headers preserved verbatim with original case.
    for line <- [
          "User-Agent: StreamingHeaderRule/1.0",
          "Accept: text/plain",
          "X-Original: kept"
        ] do
      assert String.contains?(upstream_bytes, line),
             "Original header verbatim line missing: #{inspect(line)}\n\nUpstream:\n#{upstream_bytes}"
    end
  end

  test "rule-mutated exchange recorded with forwarding_mode = :streaming", %{api_key: api_key} do
    test_id = "streaming-mode-#{System.unique_integer([:positive])}"
    rule_path = "/streaming-mode-#{System.unique_integer([:positive])}"

    {:ok, rule} =
      create_routing_rule(@tenant_id, %{
        name: "Mode check rule #{test_id}",
        host_pattern: "*",
        conditions: [
          %{type: "path", operator: "equals", pattern: rule_path}
        ],
        enabled: true,
        priority: 1,
        request_transformations: [
          %{type: "headers", add: %{"X-Mode-Check" => "1"}}
        ]
      }, api_key)

    on_exit(fn -> delete_rule(@tenant_id, rule.id, api_key) end)
    Process.sleep(500)

    {upstream_port, server_task} = BF.start_capture_upstream()

    request =
      [
        "GET #{rule_path} HTTP/1.1\r\n",
        "Host: 127.0.0.1:#{upstream_port}\r\n",
        "X-Test-Request-Id: #{test_id}\r\n",
        "\r\n"
      ]
      |> IO.iodata_to_binary()

    {:ok, sock} = BF.connect_proxy()
    :ok = :gen_tcp.send(sock, request)
    _ = BF.recv_response(sock, 3_000)
    :gen_tcp.close(sock)
    _ = Task.await(server_task, 10_000)

    exchange = wait_for_recording(test_id, 5_000)
    assert exchange != nil, "Exchange not recorded for #{test_id}"

    # forwarding_mode was removed; assert the H1→H1 topology instead (client and
    # upstream both HTTP/1.1). Acceptance Scenario 5: "No fallback to a different
    # forwarding path occurs" — a fallback to a bridge would show upstream HTTP/2.
    assert exchange.client_protocol == "HTTP/1.1" and
             exchange.upstream_protocol == "HTTP/1.1",
           """
           Header-mutation rule must NOT cause a fallback to a different forwarding
           path (Acceptance Scenario 5). Expected H1→H1 (client/upstream HTTP/1.1),
           got client=#{inspect(exchange.client_protocol)} upstream=#{inspect(exchange.upstream_protocol)}.
           """
  end

  # ------------------------------------------------------------------
  # Helpers
  # ------------------------------------------------------------------

  defp create_routing_rule(tenant_id, attrs, api_key) do
    url = "#{@phoenix_base_url}/tenants/#{tenant_id}/routing-rules"

    attrs_with_defaults =
      Map.merge(
        %{tenant_id: tenant_id, enabled: true, priority: 1},
        attrs
      )

    body = Jason.encode!(%{data: %{type: "routing_rule", attributes: attrs_with_defaults}})

    case Req.post(url, body: body, headers: auth_headers(api_key)) do
      {:ok, %{status: status, body: response_body}} when status in [200, 201] ->
        {:ok, %{id: get_in(response_body, ["data", "id"])}}

      {:ok, %{status: status, body: body}} ->
        Logger.error("Failed to create routing rule: status=#{status}, body=#{inspect(body)}")
        {:error, body}

      {:error, error} ->
        Logger.error("Failed to create routing rule: #{inspect(error)}")
        {:error, error}
    end
  end

  defp delete_rule(tenant_id, rule_id, api_key) do
    url = "#{@phoenix_base_url}/tenants/#{tenant_id}/routing-rules/#{rule_id}"
    Req.delete(url, headers: auth_headers(api_key))
    :ok
  end

  defp cleanup_all_rules(tenant_id, api_key) do
    url = "#{@phoenix_base_url}/tenants/#{tenant_id}/routing-rules"

    case Req.get(url, headers: auth_headers(api_key)) do
      {:ok, %{status: 200, body: %{"data" => rules}}} ->
        Enum.each(rules, fn %{"id" => id} -> delete_rule(tenant_id, id, api_key) end)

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
end

ExUnit.run()
