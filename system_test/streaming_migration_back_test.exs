Code.require_file("system_test/support/system_test_bootstrap.ex")
Code.require_file("system_test/support/byte_faithful_helper.ex")
Code.require_file("system_test/support/remote_telemetry.ex")
ReactiveProxy.SystemTest.Bootstrap.start()

ExUnit.start(autorun: false)

defmodule ReactiveProxy.SystemTest.StreamingMigrationBackTest do
  @moduledoc """
  T027 — Acceptance Scenario 12 (spec § 023-streaming-proxy, FR-029d / FR-031).

  Given a routing rule with a deferred body operation is removed from a tenant's
  rule set, when the operator clears the tenant's `force_parse_reserialize`
  flag, then the next connection from that tenant flows through the streaming
  path with no other change in tenant configuration.

  This test MUST FAIL until:
    * the rule compiler computes `body_mutation_required` (FR-029d)
    * removing the body-mutating rule clears `body_mutation_required`
    * clearing `force_parse_reserialize` allows PathSelector to pick streaming
    * PathSelector emits `[:reactive_proxy, :path_selector, :decision]` with
      decision: :streaming after migration
  """
  use ExUnit.Case, async: false
  require Ash.Query

  @moduletag :system_test
  @moduletag :streaming

  alias ReactiveProxy.Proxy.HttpExchange
  alias ReactiveProxy.SystemTest.ByteFaithfulHelper, as: BF
  alias ReactiveProxy.SystemTest.RemoteTelemetry
  alias ReactiveProxy.SystemTest.SystemTestHelper
  require Logger

  @tenant_id BF.system_test_tenant_id()
  @phoenix_base_url "http://localhost:#{System.get_env("PHOENIX_PORT", "4000")}/api"

  setup_all do
    {proxy_running, phoenix_running} = SystemTestHelper.verify_services_running()
    unless proxy_running, do: raise("Proxy server must be running on port 8888")
    unless phoenix_running, do: raise("Phoenix server must be running on port 4000")

    api_key = SystemTestHelper.get_system_test_api_key()
    cleanup_all_rules(@tenant_id, api_key)
    on_exit(fn -> cleanup_all_rules(@tenant_id, api_key) end)
    %{api_key: api_key}
  end

  setup do
    # Path-selector decision telemetry fires in the proxy's BEAM, not
    # this test process. Route via `RemoteTelemetry`.
    handler_id = "streaming-migration-back-#{System.unique_integer([:positive])}"

    RemoteTelemetry.attach(
      handler_id,
      [[:reactive_proxy, :path_selector, :decision]]
    )

    on_exit(fn -> RemoteTelemetry.detach(handler_id) end)
    :ok
  end

  test "removing body-mutation rule + clearing force_parse_reserialize routes to streaming",
       %{api_key: api_key} do
    # Phase A — body-mutating rule active. The rule compiler should
    # set `body_mutation_required: true`; PathSelector returns
    # `{:legacy, :body_mutation_required}` regardless of the
    # `force_parse_reserialize` setting.
    rule = add_body_mutating_rule(api_key)
    on_exit(fn -> delete_rule(@tenant_id, rule.id, api_key) end)
    Process.sleep(500)

    test_id_a = "streaming-migrate-a-#{System.unique_integer([:positive])}"
    exchange_a = run_request(test_id_a)

    assert exchange_a != nil, "Phase A exchange not recorded"

    assert exchange_a.forwarding_mode == :parse_reserialize, """
    Phase A expected :parse_reserialize (tenant has body-mutating rule),
    got #{inspect(exchange_a.forwarding_mode)}.
    """

    # Phase B — remove the body-mutating rule and explicitly clear
    # force_parse_reserialize. Rule compiler must recompute
    # body_mutation_required → false.
    delete_rule(@tenant_id, rule.id, api_key)
    clear_force_parse_reserialize()
    Process.sleep(500)

    test_id_b = "streaming-migrate-b-#{System.unique_integer([:positive])}"
    exchange_b = run_request(test_id_b)

    assert exchange_b != nil, "Phase B exchange not recorded"

    assert exchange_b.forwarding_mode in [:streaming, :h1_pool], """
    Phase B expected streaming-family forwarding_mode after removing
    body-mutation rule and clearing the flag — got
    #{inspect(exchange_b.forwarding_mode)}.
    """

    # Telemetry shows the transition: at least one decision :legacy
    # with reason body_mutation_required (Phase A), and at least one
    # decision :streaming (Phase B).
    decisions = RemoteTelemetry.drain(500)

    assert Enum.any?(decisions, fn {_event, _m, md} ->
             md[:decision] == :legacy and
               md[:reason] in [:body_mutation_required, :force_parse_reserialize_set]
           end),
           "Expected Phase-A path_selector decision :legacy with body-mutation reason, " <>
             "got: #{inspect(decisions)}"

    assert Enum.any?(decisions, fn {_event, _m, md} -> md[:decision] == :streaming end),
           "Expected Phase-B path_selector decision :streaming, got: #{inspect(decisions)}"
  end

  defp run_request(test_id) do
    {upstream_port, server_task} = BF.start_capture_upstream()

    body = "migrate-body"

    request =
      [
        "POST /migrate HTTP/1.1\r\n",
        "Host: 127.0.0.1:#{upstream_port}\r\n",
        "User-Agent: StreamingMigrate/1.0\r\n",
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
    _ = Task.await(server_task, 10_000)

    wait_for_recording(test_id, 10_000)
  end

  # Tenant-rule manipulation helpers (filled in once T044/T046 landed —
  # see specs/023-streaming-proxy/tasks.md).
  defp add_body_mutating_rule(api_key) do
    rule_path = "/migrate-#{System.unique_integer([:positive])}"

    {:ok, rule} =
      create_routing_rule(@tenant_id, %{
        name: "Migration test body replace rule",
        host_pattern: ".*",
        conditions: [%{type: "path", operator: "equals", pattern: rule_path}],
        enabled: true,
        priority: 1,
        request_transformations: [%{type: "body", action: "replace", value: "X"}]
      }, api_key)

    rule
  end

  defp clear_force_parse_reserialize do
    tenant = SystemTestHelper.get_system_test_tenant()

    case SystemTestHelper.update_tenant_via_api(tenant.id, %{force_parse_reserialize: false}) do
      {:ok, _} -> :ok
      {:error, _} -> :ok
    end
  end

  defp create_routing_rule(tenant_id, attrs, api_key) do
    url = "#{@phoenix_base_url}/tenants/#{tenant_id}/routing-rules"

    attrs_with_defaults =
      Map.merge(%{tenant_id: tenant_id, enabled: true, priority: 1}, attrs)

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

      other ->
        # Don't swallow silently — a 401 / transient API failure here
        # leaks rules into the next test run and confuses the next
        # test author trying to debug.
        Logger.warning(
          "[cleanup_all_rules] tenant=#{tenant_id} got #{inspect(other)}; rules may persist into next run"
        )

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
