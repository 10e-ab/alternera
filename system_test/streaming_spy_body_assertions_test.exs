# Bootstrap system test environment
Code.require_file("system_test/support/system_test_bootstrap.ex")
ReactiveProxy.SystemTest.Bootstrap.start()

Code.require_file("system_test/support/protocol_request_helper.ex")
Code.require_file("system_test/support/remote_telemetry.ex")

ExUnit.start(autorun: false)

defmodule ReactiveProxy.SystemTest.StreamingSpyBodyAssertionsTest do
  @moduledoc """
  Pins the spy-buffer overflow path in `H2HolderCodec`. When an h2c
  spy with a `response_body` assertion sees the upstream response
  exceed `BodyStorage.inline_threshold/0`, the codec must:

    1. Stop accumulating into the buffer,
    2. Emit `[:reactive_proxy, :streaming, :spy, :body_truncated]`
       with `tenant_id`, `inbound_stream_id`, `cap_bytes`, and
       `buffered_bytes` ≥ cap,
    3. Downgrade evaluation to the partial-eval (`<<>>` body) path
       so the request still completes with `reactive-proxy-test-*`
       headers,
    4. Pass the full upstream body through to the client (no bytes
       dropped just because the buffer overflowed).

  The passing/failing happy-path cases for body assertions live in
  `system_test/protocol_features_test.exs` (spy tests at :614 and
  :710). This file covers ONLY the overflow leg, which is otherwise
  unobservable from the spy-result headers alone.
  """

  use ExUnit.Case, async: false

  require Logger
  alias ReactiveProxy.SystemTest.ProtocolRequestHelper
  alias ReactiveProxy.SystemTest.RemoteTelemetry
  alias ReactiveProxy.SystemTest.SystemTestHelper

  @moduletag :system_test
  @moduletag :streaming
  # h2c prior-knowledge inbound has no credential path (see identity-inventory.md);
  # both tests in this module speak h2c to the proxy, so they are ip-auth-only.
  @moduletag :requires_ip_auth

  # Spy body cap is the tenant's `body_inspect_max_bytes` (default
  # 1 MiB; PathSelector uses the same knob for inspection_cap_bytes).
  # We pin the tenant to 65_536 so an 80 KB upstream body overflows
  # while keeping the test fast.
  @cap_bytes 65_536
  @body_size 80_000

  setup_all do
    {proxy_running, _} = SystemTestHelper.verify_services_running()
    unless proxy_running, do: raise("Proxy server must be running")

    tenant = SystemTestHelper.get_system_test_tenant()
    {:ok, _} = SystemTestHelper.update_tenant_inbound_protocol(tenant, :http2)
    {:ok, _} = SystemTestHelper.update_tenant_outbound_protocol(tenant, :http1)
    {:ok, _} =
      SystemTestHelper.update_tenant_via_api(tenant.id, %{
        body_inspect_max_bytes: @cap_bytes
      })

    on_exit(fn ->
      tenant = SystemTestHelper.get_system_test_tenant()
      SystemTestHelper.update_tenant_inbound_protocol(tenant, :http1)
      SystemTestHelper.update_tenant_outbound_protocol(tenant, :http2)
      # Restore default cap so other test files aren't affected.
      SystemTestHelper.update_tenant_via_api(tenant.id, %{
        body_inspect_max_bytes: 1_048_576
      })
    end)

    {:ok, tenant: tenant}
  end

  setup ctx do
    TestServer.start(scheme: :http)

    handler_id = "spy-body-truncated-#{:erlang.unique_integer([:positive])}"

    RemoteTelemetry.attach(
      handler_id,
      [[:reactive_proxy, :streaming, :spy, :body_truncated]]
    )

    on_exit(fn -> RemoteTelemetry.detach(handler_id) end)
    _ = RemoteTelemetry.drain(0)

    {:ok, Map.put(ctx, :handler_id, handler_id)}
  end

  test "h2c spy with response_body assertion downgrades + emits body_truncated when response exceeds cap",
       %{tenant: tenant} do
    spy =
      create_spy(tenant.id, %{
        name: "body-overflow-spy-h2c",
        conditions: %{
          "1" => %{"type" => "path", "operator" => "equals", "value" => "/spy-body-overflow"}
        },
        assertions: %{
          "enabled" => true,
          "combinator" => "and",
          "not" => false,
          "groups" => [],
          "assertions" => [
            %{
              "id" => "a-body-overflow",
              "type" => "response_body",
              "operator" => "contains",
              # The full upstream body contains this needle, but with
              # the buffer overflowing, eval sees `<<>>` and the
              # assertion against the empty body should NOT pass —
              # the downgrade is the whole point.
              "value" => "needle-in-the-big-body",
              "enabled" => true
            }
          ]
        }
      })

    on_exit(fn -> cleanup_spy(spy) end)

    big_body =
      :binary.copy("payload-payload-payload-", div(@body_size, 23)) <>
        "needle-in-the-big-body"

    assert byte_size(big_body) > @cap_bytes,
           "body must exceed the configured tenant cap (#{@cap_bytes}) for this test to be meaningful"

    TestServer.add("/spy-body-overflow",
      via: :get,
      to: fn conn -> Plug.Conn.send_resp(conn, 200, big_body) end
    )

    url = TestServer.url("/spy-body-overflow")

    {:ok, response, _test_id} =
      ProtocolRequestHelper.make_request(
        protocol: :h2c,
        method: :get,
        url: url
      )

    assert response.status == 200,
           "request should still complete despite overflow downgrade"

    assert response.body == big_body,
           "full upstream body must pass through to client; overflow path must not drop bytes"

    assert find_header(response.headers, "reactive-proxy-test-executed") == "true",
           "spy result headers must still inject after downgrade"

    # With the buffer overflowed, the eval runs against `<<>>` —
    # `response_body contains "needle"` against empty body fails, so
    # we expect `result=failure` here. That asymmetry is the
    # observable consequence of the downgrade; if T097's overflow
    # path silently kept buffering past the cap we'd get a
    # `result=success` instead.
    assert find_header(response.headers, "reactive-proxy-test-result") == "failure",
           "overflow downgrade evaluates against <<>>; assertion that wanted the needle must fail"

    events = drain_until_truncated(2_000)

    truncated =
      Enum.find(events, fn
        {[:reactive_proxy, :streaming, :spy, :body_truncated], _, _} -> true
        _ -> false
      end)

    assert truncated != nil,
           "expected [:reactive_proxy, :streaming, :spy, :body_truncated] event in: " <>
             inspect(events)

    {_event, measurements, metadata} = truncated

    assert metadata[:tenant_id] == tenant.id
    assert is_integer(metadata[:inbound_stream_id])
    assert metadata[:cap_bytes] == @cap_bytes,
           "telemetry's cap_bytes must reflect the tenant's body_inspect_max_bytes " <>
             "(set to #{@cap_bytes} in setup_all); got #{metadata[:cap_bytes]}"

    assert measurements[:buffered_bytes] > metadata[:cap_bytes],
           "buffered_bytes #{measurements[:buffered_bytes]} should exceed cap_bytes #{metadata[:cap_bytes]}"
  end

  test "raising tenant body_inspect_max_bytes expands the spy cap; same 80 KB body now fits",
       %{tenant: tenant} do
    # Temporarily raise the tenant's cap above the body size. The body
    # the previous test couldn't see (because cap_bytes=65_536 < 80_000)
    # should now be fully buffered, the assertion runs against the real
    # bytes, and the needle is found → result=success. This is the
    # observable proof that `spy_buffer_cap/1` reads the per-tenant
    # setting rather than the global `BodyStorage.inline_threshold/0`.
    raised_cap = 200_000

    {:ok, _} =
      SystemTestHelper.update_tenant_via_api(tenant.id, %{
        body_inspect_max_bytes: raised_cap
      })

    on_exit(fn ->
      SystemTestHelper.update_tenant_via_api(tenant.id, %{
        body_inspect_max_bytes: @cap_bytes
      })
    end)

    spy =
      create_spy(tenant.id, %{
        name: "body-fits-spy-h2c",
        conditions: %{
          "1" => %{"type" => "path", "operator" => "equals", "value" => "/spy-body-fits"}
        },
        assertions: %{
          "enabled" => true,
          "combinator" => "and",
          "not" => false,
          "groups" => [],
          "assertions" => [
            %{
              "id" => "a-body-fits",
              "type" => "response_body",
              "operator" => "contains",
              "value" => "needle-in-the-big-body",
              "enabled" => true
            }
          ]
        }
      })

    on_exit(fn -> cleanup_spy(spy) end)

    big_body =
      :binary.copy("payload-payload-payload-", div(@body_size, 23)) <>
        "needle-in-the-big-body"

    assert byte_size(big_body) < raised_cap,
           "body must fit under the raised cap for this test to be meaningful"

    assert byte_size(big_body) > @cap_bytes,
           "body must still exceed the previous tenant cap to prove the raise matters"

    TestServer.add("/spy-body-fits",
      via: :get,
      to: fn conn -> Plug.Conn.send_resp(conn, 200, big_body) end
    )

    url = TestServer.url("/spy-body-fits")

    {:ok, response, _test_id} =
      ProtocolRequestHelper.make_request(
        protocol: :h2c,
        method: :get,
        url: url
      )

    assert response.status == 200
    assert response.body == big_body

    assert find_header(response.headers, "reactive-proxy-test-executed") == "true"

    # The body fits under the raised cap → the needle assertion runs
    # against the real bytes → success. If `spy_buffer_cap/1` were
    # still wired to the global inline_threshold (65_536), the body
    # would overflow → eval against <<>> → failure (same as test 1).
    assert find_header(response.headers, "reactive-proxy-test-result") == "success",
           "with body_inspect_max_bytes raised, the assertion must see the real body and pass"

    # And: no body_truncated telemetry this time.
    events = RemoteTelemetry.drain(300)

    refute Enum.any?(events, fn
             {[:reactive_proxy, :streaming, :spy, :body_truncated], _, _} -> true
             _ -> false
           end),
           "no body_truncated event expected when body fits under raised cap; got: #{inspect(events)}"
  end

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

        if Enum.any?(events, fn
             {[:reactive_proxy, :streaming, :spy, :body_truncated], _, _} -> true
             _ -> false
           end) do
          Enum.reverse(acc)
        else
          drain_until_truncated(acc, deadline)
        end
    end
  end

  defp create_spy(tenant_id, attrs) do
    {:ok, spy} =
      ReactiveProxy.Testing.Test
      |> Ash.Changeset.for_create(
        :create,
        Map.merge(attrs, %{
          tenant_id: tenant_id,
          type: :spy,
          enabled: true,
          status_code: 200
        })
      )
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

    Enum.find_value(headers, fn {k, v} ->
      if String.downcase(k) == name, do: v, else: nil
    end)
  end
end

%{failures: failures} = ExUnit.run()
System.halt(min(failures, 1))
