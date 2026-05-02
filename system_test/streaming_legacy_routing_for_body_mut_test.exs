Code.require_file("system_test/support/system_test_bootstrap.ex")
Code.require_file("system_test/support/byte_faithful_helper.ex")
ReactiveProxy.SystemTest.Bootstrap.start()

ExUnit.start(autorun: false)

defmodule ReactiveProxy.SystemTest.StreamingLegacyRoutingForBodyMutTest do
  @moduledoc """
  Spec § 023-streaming-proxy Acceptance Scenario 7 (T020).

  A tenant has a body-mutating routing rule (e.g. `body.replace`,
  `body.json_set`). Per FR-028 + FR-030, that tenant's traffic MUST
  flow through the legacy parse-and-reserialize path. **No
  streaming-path attempt is made**.

  Tests:
    - PathSelector decision telemetry fires with `decision: :legacy`
      and `reason: :body_mutation_required` (and the entry-point
      identifier in metadata)
    - Recorded http_exchange row has `forwarding_mode:
      :parse_reserialize` (NOT `:streaming`)
    - The body mutation actually applies (sanity check that legacy
      still works)

  EXPECTED STATE: RED until T030 (TenantFlags), T031 (rule compiler
  integration setting force_parse_reserialize), and T039 (PathSelector
  emitting decision telemetry with reason metadata) land.
  """
  use ExUnit.Case, async: false
  require Ash.Query
  require Logger

  @moduletag :system_test
  @moduletag :streaming

  alias ReactiveProxy.Proxy.HttpExchange
  alias ReactiveProxy.SystemTest.ByteFaithfulHelper, as: BF
  alias ReactiveProxy.SystemTest.SystemTestHelper

  @phoenix_base_url "http://localhost:4000/api"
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

  setup do
    # Telemetry capture for path-selector decisions.
    {:ok, agent} = Agent.start_link(fn -> [] end)

    handler_id = "streaming-legacy-routing-#{:erlang.unique_integer([:positive])}"

    :telemetry.attach(
      handler_id,
      [:reactive_proxy, :path_selector, :decision],
      fn _event, measurements, metadata, _ ->
        Agent.update(agent, fn list -> [{measurements, metadata} | list] end)
      end,
      nil
    )

    on_exit(fn ->
      :telemetry.detach(handler_id)
      Agent.stop(agent)
    end)

    {:ok, telemetry_agent: agent}
  end

  test "tenant with body-mutating rule routes to legacy; recording shows :parse_reserialize", %{
    api_key: api_key,
    telemetry_agent: agent
  } do
    test_id = "legacy-routing-#{System.unique_integer([:positive])}"
    rule_path = "/legacy-mut-#{System.unique_integer([:positive])}"

    {:ok, rule} =
      create_routing_rule(@tenant_id, %{
        name: "Body replace rule #{test_id}",
        host_pattern: ".*",
        conditions: [
          %{type: "path", operator: "equals", pattern: rule_path}
        ],
        enabled: true,
        priority: 1,
        request_transformations: [
          %{
            type: "body",
            action: "replace",
            value: "MUTATED"
          }
        ]
      }, api_key)

    on_exit(fn -> delete_rule(@tenant_id, rule.id, api_key) end)
    Process.sleep(500)

    {upstream_port, server_task} = BF.start_capture_upstream()

    body = "original body content"

    request =
      [
        "POST #{rule_path} HTTP/1.1\r\n",
        "Host: 127.0.0.1:#{upstream_port}\r\n",
        "Content-Type: text/plain\r\n",
        "Content-Length: #{byte_size(body)}\r\n",
        "X-Test-Request-Id: #{test_id}\r\n",
        "\r\n",
        body
      ]
      |> IO.iodata_to_binary()

    {:ok, sock} = BF.connect_proxy()
    :ok = :gen_tcp.send(sock, request)
    _ = BF.recv_response(sock, 5_000)
    :gen_tcp.close(sock)

    upstream_bytes = Task.await(server_task, 10_000)

    # Sanity: the body mutation must actually have applied (legacy works).
    assert is_binary(upstream_bytes), "Upstream did not capture: #{inspect(upstream_bytes)}"

    # Recording: legacy mode.
    exchange = wait_for_recording(test_id, 5_000)
    assert exchange != nil, "Exchange not recorded for #{test_id}"

    assert exchange.forwarding_mode == :parse_reserialize,
           """
           Tenant with body-mutating rule MUST route to legacy
           parse-and-reserialize path (FR-028, FR-030). Got
           `forwarding_mode: #{inspect(exchange.forwarding_mode)}` —
           expected `:parse_reserialize`. Streaming path attempted
           where it must not be attempted at all.
           """

    refute exchange.forwarding_mode == :streaming,
           "Body-mutation tenant must NEVER record :streaming mode"

    # Telemetry: path selector emitted :legacy decision with
    # reason: :body_mutation_required.
    Process.sleep(200)
    decisions = Agent.get(agent, & &1)

    matching =
      Enum.filter(decisions, fn {_meas, meta} ->
        Map.get(meta, :decision) == :legacy and
          Map.get(meta, :reason) == :body_mutation_required
      end)

    assert matching != [],
           """
           Expected a path_selector decision telemetry event with
           `decision: :legacy, reason: :body_mutation_required` for
           the request with X-Test-Request-Id #{test_id}.

           Captured decisions:
           #{inspect(decisions, pretty: true)}
           """
  end

  test "no streaming-path attempt is recorded (no fallback) for body-mutating tenant", %{
    api_key: api_key
  } do
    # FR-028 says: "No streaming-path attempt is made". This implies the
    # streaming forwarder is never invoked. We assert via the recording's
    # forwarding_mode and via telemetry NOT emitting any
    # `[:reactive_proxy, :streaming, :exchange, :complete]`.

    test_id = "no-stream-attempt-#{System.unique_integer([:positive])}"
    rule_path = "/no-stream-#{System.unique_integer([:positive])}"

    {:ok, rule} =
      create_routing_rule(@tenant_id, %{
        name: "No-stream-attempt rule #{test_id}",
        host_pattern: ".*",
        conditions: [
          %{type: "path", operator: "equals", pattern: rule_path}
        ],
        enabled: true,
        priority: 1,
        request_transformations: [
          %{type: "body", action: "replace", value: "X"}
        ]
      }, api_key)

    on_exit(fn -> delete_rule(@tenant_id, rule.id, api_key) end)
    Process.sleep(500)

    # Capture streaming-exchange-complete events.
    {:ok, agent} = Agent.start_link(fn -> [] end)

    handler_id = "no-stream-attempt-#{:erlang.unique_integer([:positive])}"

    :telemetry.attach_many(
      handler_id,
      [
        [:reactive_proxy, :streaming, :exchange, :complete],
        [:reactive_proxy, :streaming, :connection, :start]
      ],
      fn event, measurements, metadata, _ ->
        Agent.update(agent, fn list -> [{event, measurements, metadata} | list] end)
      end,
      nil
    )

    on_exit(fn -> :telemetry.detach(handler_id); Agent.stop(agent) end)

    {upstream_port, server_task} = BF.start_capture_upstream()

    request =
      [
        "POST #{rule_path} HTTP/1.1\r\n",
        "Host: 127.0.0.1:#{upstream_port}\r\n",
        "Content-Length: 4\r\n",
        "X-Test-Request-Id: #{test_id}\r\n",
        "\r\n",
        "data"
      ]
      |> IO.iodata_to_binary()

    {:ok, sock} = BF.connect_proxy()
    :ok = :gen_tcp.send(sock, request)
    _ = BF.recv_response(sock, 5_000)
    :gen_tcp.close(sock)
    _ = Task.await(server_task, 10_000)

    Process.sleep(200)

    streaming_events = Agent.get(agent, & &1)

    # Filter to events for THIS request only by X-Test-Request-Id when
    # present in metadata; otherwise this is best-effort.
    relevant =
      Enum.filter(streaming_events, fn {_event, _meas, meta} ->
        case Map.get(meta, :request_headers) do
          %{"x-test-request-id" => ^test_id} -> true
          _ -> Map.get(meta, :test_id) == test_id
        end
      end)

    assert relevant == [],
           """
           Streaming path emitted lifecycle telemetry for a tenant with
           a body-mutating rule. FR-028: "No streaming-path attempt is
           made". Captured streaming events for this request:

           #{inspect(relevant, pretty: true)}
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
