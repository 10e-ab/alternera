# Bootstrap system test environment
Code.require_file("system_test/support/system_test_bootstrap.ex")
ReactiveProxy.SystemTest.Bootstrap.start()

Code.require_file("system_test/support/protocol_request_helper.ex")
Code.require_file("system_test/support/remote_telemetry.ex")

ExUnit.start(autorun: false)

defmodule ReactiveProxy.SystemTest.H1PoolSpyBodyAssertionsTest do
  @moduledoc """
  T103 — the H1 pool analogue of `streaming_spy_body_assertions_test.exs`.

  Exercises `H1PoolForwarder.recv_spy_buffered_body/6` (the response-body
  spy buffering ported from `H2HolderCodec`) on the H1-inbound →
  H1-outbound streaming pool path. A spy whose assertion touches the
  response body must:

    1. Hold the response head, buffer the decoded upstream body up to the
       tenant's `body_inspect_max_bytes`, and evaluate against the REAL
       bytes when the body fits — `result=success` when the needle is
       present.
    2. On overflow: emit
       `[:reactive_proxy, :streaming, :spy, :body_truncated]` with
       `tenant_id`, `cap_bytes`, `buffered_bytes` ≥ cap; downgrade eval to
       the `<<>>` partial path (`result=failure` for a needle assertion);
       and still pass the full upstream body through (no bytes dropped —
       the proxy re-frames the response as chunked).

  Post-T106 the H1 pool path handles interception (rules/mocks/spies)
  inline with no `ByteFaithfulForward` fallback, so a spy request takes the
  pool path by default (`streaming_h1_via_pool: true`).
  """

  use ExUnit.Case, async: false

  require Ash.Query
  require Logger

  alias ReactiveProxy.SystemTest.ProtocolRequestHelper
  alias ReactiveProxy.SystemTest.RemoteTelemetry
  alias ReactiveProxy.SystemTest.SystemTestHelper

  @moduletag :system_test
  @moduletag :streaming

  @proxy_node System.get_env("PROXY_NODE", "reactive_proxy@127.0.0.1") |> String.to_atom()

  # Pin the tenant cap to 65_536 so an 80 KB body overflows while keeping
  # the test fast (mirrors the H2 file).
  @cap_bytes 65_536
  @body_size 80_000

  setup_all do
    {proxy_running, _} = SystemTestHelper.verify_services_running()
    unless proxy_running, do: raise("Proxy server must be running")

    ReactiveProxy.SystemTest.Bootstrap.start_distributed()

    unless Node.alive?() and Node.connect(@proxy_node) do
      raise """
      Test requires distributed Erlang to set the proxy node's
      `streaming_h1_via_pool` flag.
      """
    end

    tenant = SystemTestHelper.get_system_test_tenant()
    # H1 inbound → H1 outbound pool path: this is where
    # `recv_spy_buffered_body/6` lives.
    {:ok, _} = SystemTestHelper.update_tenant_inbound_protocol(tenant, :http1)
    {:ok, _} = SystemTestHelper.update_tenant_outbound_protocol(tenant, :http1)
    {:ok, _} = SystemTestHelper.update_tenant_via_api(tenant.id, %{body_inspect_max_bytes: @cap_bytes})

    original_via_pool = get_env(:streaming_h1_via_pool)
    put_env(:streaming_h1_via_pool, true)

    on_exit(fn ->
      tenant = SystemTestHelper.get_system_test_tenant()
      SystemTestHelper.update_tenant_outbound_protocol(tenant, :http2)
      SystemTestHelper.update_tenant_via_api(tenant.id, %{body_inspect_max_bytes: 1_048_576})
      restore_env(:streaming_h1_via_pool, original_via_pool)
    end)

    {:ok, tenant: tenant}
  end

  setup ctx do
    TestServer.start(scheme: :http)

    handler_id = "h1-pool-spy-body-#{:erlang.unique_integer([:positive])}"
    RemoteTelemetry.attach(handler_id, [[:reactive_proxy, :streaming, :spy, :body_truncated]])
    on_exit(fn -> RemoteTelemetry.detach(handler_id) end)
    _ = RemoteTelemetry.drain(0)

    {:ok, Map.put(ctx, :handler_id, handler_id)}
  end

  test "H1 pool spy with response_body assertion sees the real body when it fits under the cap",
       %{tenant: tenant} do
    raised_cap = 200_000
    {:ok, _} = SystemTestHelper.update_tenant_via_api(tenant.id, %{body_inspect_max_bytes: raised_cap})
    on_exit(fn -> SystemTestHelper.update_tenant_via_api(tenant.id, %{body_inspect_max_bytes: @cap_bytes}) end)

    spy = create_body_spy(tenant.id, "h1-pool-body-fits", "/h1-pool-spy-fits")
    on_exit(fn -> cleanup_spy(spy) end)

    big_body = body_with_needle()
    assert byte_size(big_body) < raised_cap
    assert byte_size(big_body) > @cap_bytes

    TestServer.add("/h1-pool-spy-fits",
      via: :get,
      to: fn conn -> Plug.Conn.send_resp(conn, 200, big_body) end
    )

    url = TestServer.url("/h1-pool-spy-fits")
    {:ok, response, _test_id} = ProtocolRequestHelper.make_request(protocol: :http1, method: :get, url: url)

    assert response.status == 200
    assert response.body == big_body, "full body must pass through after buffering"
    assert find_header(response.headers, "reactive-proxy-test-executed") == "true"

    assert find_header(response.headers, "reactive-proxy-test-result") == "success",
           "body fits under cap → assertion sees real bytes → needle found → success"

    events = RemoteTelemetry.drain(300)

    refute Enum.any?(events, &truncated?/1),
           "no body_truncated event expected when body fits; got: #{inspect(events)}"
  end

  test "H1 pool spy overflows the cap: downgrades to <<>>, emits body_truncated, drops no bytes",
       %{tenant: tenant} do
    spy = create_body_spy(tenant.id, "h1-pool-body-overflow", "/h1-pool-spy-overflow")
    on_exit(fn -> cleanup_spy(spy) end)

    big_body = body_with_needle()
    assert byte_size(big_body) > @cap_bytes

    TestServer.add("/h1-pool-spy-overflow",
      via: :get,
      to: fn conn -> Plug.Conn.send_resp(conn, 200, big_body) end
    )

    url = TestServer.url("/h1-pool-spy-overflow")
    {:ok, response, _test_id} = ProtocolRequestHelper.make_request(protocol: :http1, method: :get, url: url)

    assert response.status == 200
    assert response.body == big_body, "overflow must not drop bytes — full body passes through"
    assert find_header(response.headers, "reactive-proxy-test-executed") == "true"

    assert find_header(response.headers, "reactive-proxy-test-result") == "failure",
           "overflow downgrades eval to <<>>; needle assertion against empty body must fail"

    events = drain_until_truncated(2_000)
    truncated = Enum.find(events, &truncated?/1)

    assert truncated != nil,
           "expected body_truncated event in: #{inspect(events)}"

    {_event, measurements, metadata} = truncated
    assert metadata[:tenant_id] == tenant.id
    assert metadata[:cap_bytes] == @cap_bytes
    assert measurements[:buffered_bytes] > metadata[:cap_bytes]
  end

  ## ── helpers ──────────────────────────────────────────────────────────

  defp body_with_needle do
    :binary.copy("payload-payload-payload-", div(@body_size, 23)) <> "needle-in-the-big-body"
  end

  defp truncated?({[:reactive_proxy, :streaming, :spy, :body_truncated], _, _}), do: true
  defp truncated?(_), do: false

  defp create_body_spy(tenant_id, name, path) do
    {:ok, spy} =
      ReactiveProxy.Testing.Test
      |> Ash.Changeset.for_create(:create, %{
        name: name,
        tenant_id: tenant_id,
        type: :spy,
        enabled: true,
        status_code: 200,
        conditions: %{
          "1" => %{"type" => "path", "operator" => "equals", "value" => path}
        },
        assertions: %{
          "enabled" => true,
          "combinator" => "and",
          "not" => false,
          "groups" => [],
          "assertions" => [
            %{
              "id" => "a-body",
              "type" => "response_body",
              "operator" => "contains",
              "value" => "needle-in-the-big-body",
              "enabled" => true
            }
          ]
        }
      })
      |> Ash.create(authorize?: false, tenant: tenant_id)

    SystemTestHelper.invalidate_tests_cache(tenant_id)
    Process.sleep(100)
    spy
  end

  defp cleanup_spy(spy) do
    Ash.destroy!(spy, authorize?: false, tenant: spy.tenant_id)
    ReactiveProxy.Settings.refresh()
  end

  defp find_header(headers, name) do
    name = String.downcase(name)
    Enum.find_value(headers, fn {k, v} -> if String.downcase(k) == name, do: v, else: nil end)
  end

  defp get_env(key), do: :rpc.call(@proxy_node, Application, :get_env, [:reactive_proxy, key, :unset])
  defp put_env(key, value), do: :rpc.call(@proxy_node, Application, :put_env, [:reactive_proxy, key, value])
  defp restore_env(key, :unset), do: :rpc.call(@proxy_node, Application, :delete_env, [:reactive_proxy, key])
  defp restore_env(key, value), do: put_env(key, value)

  defp drain_until_truncated(timeout_ms) do
    deadline = System.monotonic_time(:millisecond) + timeout_ms
    drain_until_truncated([], deadline)
  end

  defp drain_until_truncated(acc, deadline) do
    remaining = max(deadline - System.monotonic_time(:millisecond), 0)

    case RemoteTelemetry.drain(min(remaining, 200)) do
      [] when remaining <= 0 ->
        Enum.reverse(acc)

      [] ->
        drain_until_truncated(acc, deadline)

      events ->
        acc = Enum.reverse(events) ++ acc
        if Enum.any?(events, &truncated?/1), do: Enum.reverse(acc), else: drain_until_truncated(acc, deadline)
    end
  end
end

%{failures: failures} = ExUnit.run()
System.halt(min(failures, 1))
