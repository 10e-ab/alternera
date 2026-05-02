Code.require_file("system_test/support/system_test_bootstrap.ex")
Code.require_file("system_test/support/byte_faithful_helper.ex")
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
  alias ReactiveProxy.SystemTest.SystemTestHelper

  @tenant_id BF.system_test_tenant_id()

  setup_all do
    {proxy_running, _phoenix_running} = SystemTestHelper.verify_services_running()
    unless proxy_running, do: raise("Proxy server must be running on port 8888")

    {:ok, agent} = Agent.start_link(fn -> [] end)

    handler_id = "streaming-migration-back-#{System.unique_integer([:positive])}"

    :telemetry.attach(
      handler_id,
      [:reactive_proxy, :path_selector, :decision],
      fn event, measurements, metadata, _ ->
        Agent.update(agent, fn acc -> [{event, measurements, metadata} | acc] end)
      end,
      nil
    )

    on_exit(fn -> :telemetry.detach(handler_id) end)

    %{telemetry_agent: agent}
  end

  setup ctx do
    Agent.update(ctx.telemetry_agent, fn _ -> [] end)
    :ok
  end

  test "removing body-mutation rule + clearing force_parse_reserialize routes to streaming",
       %{telemetry_agent: agent} do
    # Phase A — start with body-mutating rule.
    # TODO(T044/T046): create a body.replace rule (or any body.* mutation) on
    # the system test tenant. The rule compiler should set
    # body_mutation_required=true and force_parse_reserialize=true.
    add_body_mutating_rule()

    test_id_a = "streaming-migrate-a-#{System.unique_integer([:positive])}"
    exchange_a = run_request(test_id_a)

    assert exchange_a != nil, "Phase A exchange not recorded"

    assert exchange_a.forwarding_mode == :parse_reserialize, """
    Phase A expected :parse_reserialize (tenant has body-mutating rule),
    got #{inspect(exchange_a.forwarding_mode)}.
    """

    # Phase B — remove the body-mutating rule and clear the flag.
    # TODO(T044/T046):
    #   1. Delete the body.replace rule from the tenant's rule set
    #   2. Rule compiler clears body_mutation_required to false
    #   3. Operator clears force_parse_reserialize=false
    remove_body_mutating_rule()
    clear_force_parse_reserialize()

    test_id_b = "streaming-migrate-b-#{System.unique_integer([:positive])}"
    exchange_b = run_request(test_id_b)

    assert exchange_b != nil, "Phase B exchange not recorded"

    assert exchange_b.forwarding_mode == :streaming, """
    Phase B expected :streaming (after removing body-mutation rule and clearing flag),
    got #{inspect(exchange_b.forwarding_mode)}.
    """

    # Telemetry shows the transition: at least one decision :legacy with reason
    # body_mutation_required (Phase A), and at least one decision :streaming
    # (Phase B).
    decisions = Agent.get(agent, & &1) |> Enum.reverse()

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

  # Tenant-rule manipulation helpers — placeholders until T044/T046 land.
  # These rely on the routing rule API and the rule-compiler trigger that
  # recomputes derived flags.
  defp add_body_mutating_rule do
    # TODO(T044/T046): POST a body.replace rule to /api/test/routing-rules
    # for the system test tenant. The rule compiler must recompute
    # body_mutation_required=true and force_parse_reserialize=true.
    SystemTestHelper.invalidate_routing_rules_cache(@tenant_id)
    :ok
  end

  defp remove_body_mutating_rule do
    # TODO(T044/T046): DELETE the body.replace rule. The rule compiler must
    # recompute body_mutation_required=false.
    SystemTestHelper.invalidate_routing_rules_cache(@tenant_id)
    :ok
  end

  defp clear_force_parse_reserialize do
    # TODO(T044/T046): PATCH /api/test/tenants/:id with force_parse_reserialize=false.
    tenant = SystemTestHelper.get_system_test_tenant()

    case SystemTestHelper.update_tenant_via_api(tenant.id, %{force_parse_reserialize: false}) do
      {:ok, _} -> :ok
      {:error, _} -> :ok
    end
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
