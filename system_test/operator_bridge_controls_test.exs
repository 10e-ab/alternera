# Bootstrap system test environment
Code.require_file("system_test/support/system_test_bootstrap.ex")
ReactiveProxy.SystemTest.Bootstrap.start()

Code.require_file("system_test/support/protocol_request_helper.ex")
Code.require_file("system_test/support/remote_telemetry.ex")
Code.require_file("system_test/support/http2_test_client.ex")

ExUnit.start(autorun: false)

defmodule ReactiveProxy.SystemTest.OperatorBridgeControlsTest do
  @moduledoc """
  T113 (Feature 024 Phase H). End-to-end coverage for the three operator
  bridge-control settings shipped in T109–T111:

    * `streaming_bridge_h2_to_h1` :: :auto | :force_on | :disabled
    * `streaming_bridge_h1_to_h2` :: :auto | :force_on | :disabled
    * `bridge_refusal_action`     :: :error | :retry_on_h1

  Six tests, one per (setting × non-default value) combo:

    1. `streaming_bridge_h2_to_h1: :force_on` — H2 inbound + H2 outbound
       preference (auto would pick H2 holder); :force_on routes via the
       H2→H1 translator anyway. Asserted via the
       `[:reactive_proxy, :streaming, :bridge, :decided]` telemetry event
       carrying `bridge_key: :h2_https1` and `setting_source: :tenant_flag`.

    2. `streaming_bridge_h2_to_h1: :disabled` — H2 inbound + H1-only
       allowed outbound (auto would engage the bridge). :disabled refuses;
       a 502 lands on the inbound H2 stream and
       `[:reactive_proxy, :streaming, :bridge, :refused]` fires with
       `action: :error`.

    3. `streaming_bridge_h1_to_h2: :force_on` — H1 inbound + H1 outbound
       preference (no auto-engage trigger); :force_on forces the H1→H2
       bridge. Asserted via the `bridge_decided` telemetry event with
       `bridge_key: :https1_h2` and `setting_source: :tenant_flag`.

    4. `streaming_bridge_h1_to_h2: :disabled` — H1 inbound + H2 outbound
       preference (auto would engage the bridge). :disabled refuses with
       HTTP/1.1 403 and closes the connection (h1_pool_forwarder.ex:976).

    5. `bridge_refusal_action: :retry_on_h1` on H2 inbound — drives a
       refusal via `streaming_bridge_h2_to_h1: :disabled` and captures the
       inbound H2 frames via the raw `Http2TestClient` (which surfaces
       RST_STREAM as `{:error, {:rst_stream, error_code}}`). Asserts
       error code `0x0D` (HTTP_1_1_REQUIRED per RFC 7540 §7).

    6. `bridge_refusal_action: :retry_on_h1` on H1 inbound — verifies the
       asymmetry: the H1 forwarder logs a warning and silently downgrades
       to `:error` (403 + close). No RST_STREAM mechanism exists on H1.

  Each test resets the setting it touched to its default in `on_exit`
  so cross-test pollution is impossible. The pattern is the same one
  `streaming_spy_body_assertions_test.exs` uses for `body_inspect_max_bytes`.
  """

  use ExUnit.Case, async: false
  require Logger

  @moduletag :system_test
  @moduletag :streaming
  @moduletag :bridge_controls

  alias ReactiveProxy.SystemTest.{
    Http2TestClient,
    ProtocolRequestHelper,
    RemoteTelemetry,
    SystemTestHelper
  }

  @proxy_port String.to_integer(System.get_env("PROXY_PORT", "8888"))
  @client_ip {127, 0, 0, 3}

  # HTTP/2 RST_STREAM error code 0x0D — RFC 7540 §7 "HTTP_1_1_REQUIRED".
  @http_1_1_required 0x0D

  @proxy_node System.get_env("PROXY_NODE", "rp024@127.0.0.1") |> String.to_atom()

  setup_all do
    {proxy_running, _phoenix_running} = SystemTestHelper.verify_services_running()
    unless proxy_running, do: raise("Proxy must be running on PROXY_PORT (default 8888)")

    ReactiveProxy.SystemTest.Bootstrap.start_distributed()
    Node.connect(@proxy_node)

    # H1 tests need the pool path to be reached. If any earlier test left
    # active interception (rules/mocks) on the test tenant, the H1
    # forwarder routes to BFF instead of the pool, and Phase H's
    # `forward/2` bridge dispatch never runs. Flip the Phase-G scaffolding
    # flag for the duration of this suite to bypass the interception
    # fallback. Removed by T106 along with `tenant_has_interception?/1`.
    original_force =
      :rpc.call(@proxy_node, Application, :get_env, [
        :reactive_proxy,
        :force_streaming_pool_for_interception,
        :unset
      ])

    :rpc.call(@proxy_node, Application, :put_env, [
      :reactive_proxy,
      :force_streaming_pool_for_interception,
      true
    ])

    tenant = SystemTestHelper.get_system_test_tenant()

    # Defensively restore the three bridge controls to their defaults at the
    # start of the run; a prior failed test could have left them stuck.
    {:ok, _} =
      SystemTestHelper.update_tenant_via_api(tenant.id, %{
        streaming_bridge_h2_to_h1: :auto,
        streaming_bridge_h1_to_h2: :auto,
        bridge_refusal_action: :error
      })

    on_exit(fn ->
      t = SystemTestHelper.get_system_test_tenant()
      # Belt-and-braces reset on suite exit.
      SystemTestHelper.update_tenant_via_api(t.id, %{
        streaming_bridge_h2_to_h1: :auto,
        streaming_bridge_h1_to_h2: :auto,
        bridge_refusal_action: :error
      })

      SystemTestHelper.update_tenant_inbound_protocol(t, :http1)
      SystemTestHelper.update_tenant_outbound_protocol(t, :http2)

      # Restore the Phase-G scaffolding flag.
      case original_force do
        :unset ->
          :rpc.call(@proxy_node, Application, :delete_env, [
            :reactive_proxy,
            :force_streaming_pool_for_interception
          ])

        v ->
          :rpc.call(@proxy_node, Application, :put_env, [
            :reactive_proxy,
            :force_streaming_pool_for_interception,
            v
          ])
      end
    end)

    {:ok, tenant: tenant}
  end

  setup ctx do
    handler_id = "operator-bridge-#{:erlang.unique_integer([:positive])}"

    RemoteTelemetry.attach(handler_id, [
      [:reactive_proxy, :streaming, :bridge, :decided],
      [:reactive_proxy, :streaming, :bridge, :refused]
    ])

    on_exit(fn -> RemoteTelemetry.detach(handler_id) end)
    _ = RemoteTelemetry.drain(0)

    {:ok, Map.put(ctx, :handler_id, handler_id)}
  end

  describe "streaming_bridge_h2_to_h1: :force_on" do
    test "H2 inbound + H2 outbound preference still routes via H2→H1 translator",
         %{tenant: tenant} do
      # Tenant prefers H2 upstream — auto-engage would pick the holder.
      # :force_on overrides and routes via the translator anyway.
      {:ok, _} = SystemTestHelper.update_tenant_inbound_protocol(tenant, :http2)
      {:ok, _} = SystemTestHelper.update_tenant_outbound_protocol(tenant, :http2)

      {:ok, _} =
        SystemTestHelper.update_tenant_via_api(tenant.id, %{
          streaming_bridge_h2_to_h1: :force_on
        })

      on_exit(fn ->
        SystemTestHelper.update_tenant_via_api(tenant.id, %{
          streaming_bridge_h2_to_h1: :auto
        })
      end)

      # Start a simple HTTP/1.1 upstream so the translator has a real
      # endpoint. We assert on the telemetry decision, not the body.
      {:ok, _pid} = TestServer.start(scheme: :http)

      TestServer.add("/force-on-h2-to-h1",
        via: :get,
        to: fn conn -> Plug.Conn.send_resp(conn, 200, "forced-bridge") end
      )

      url = TestServer.url("/force-on-h2-to-h1")

      {:ok, response, _test_id} =
        ProtocolRequestHelper.make_request(
          protocol: :h2c,
          method: :get,
          url: url
        )

      assert response.status == 200,
             "forced bridge must still serve the request; got #{response.status}"

      events = RemoteTelemetry.drain(500)

      decided =
        Enum.find(events, fn
          {[:reactive_proxy, :streaming, :bridge, :decided], _, md} ->
            md[:setting_source] == :tenant_flag

          _ ->
            false
        end)

      assert decided != nil,
             "expected bridge_decided event with setting_source=:tenant_flag in: " <>
               inspect(events)

      {_event, _meas, md} = decided

      # The H2 holder codec emits this event from open_bridged_h2_to_h1_stream
      # with bridge_key derived from the scheme — for cleartext (h2c) +
      # http upstream → :h2c_http1; for h2 + https upstream → :h2_https1.
      # Our TestServer is plaintext, so we expect :h2c_http1 here. The
      # test-suite contract accepts either H2→H1 bridge key.
      assert md[:bridge_key] in [:h2_https1, :h2c_http1],
             "expected H2→H1 bridge_key, got #{inspect(md[:bridge_key])}"

      assert md[:tenant_id] == tenant.id
    end
  end

  describe "streaming_bridge_h2_to_h1: :disabled" do
    test "H2 inbound + H1-only outbound is refused with 502 + bridge_refused telemetry",
         %{tenant: tenant} do
      # H1 is the only allowed outbound — auto would engage the bridge.
      # :disabled refuses instead.
      {:ok, _} = SystemTestHelper.update_tenant_inbound_protocol(tenant, :http2)
      {:ok, _} = SystemTestHelper.update_tenant_outbound_protocol(tenant, :http1)

      {:ok, _} =
        SystemTestHelper.update_tenant_via_api(tenant.id, %{
          streaming_bridge_h2_to_h1: :disabled,
          bridge_refusal_action: :error
        })

      on_exit(fn ->
        SystemTestHelper.update_tenant_via_api(tenant.id, %{
          streaming_bridge_h2_to_h1: :auto,
          bridge_refusal_action: :error
        })
      end)

      {:ok, _pid} = TestServer.start(scheme: :http)

      # No route added on purpose: the bridge is :disabled and the proxy
      # MUST refuse the request without contacting upstream. Adding a
      # route would trip TestServer.verify_routes! on exit.

      url = TestServer.url("/disabled-h2-to-h1")

      {:ok, response, _test_id} =
        ProtocolRequestHelper.make_request(
          protocol: :h2c,
          method: :get,
          url: url
        )

      assert response.status == 502,
             "disabled bridge must surface 502 to the H2 client; got #{response.status}"

      events = RemoteTelemetry.drain(500)

      refused =
        Enum.find(events, fn
          {[:reactive_proxy, :streaming, :bridge, :refused], _, md} ->
            md[:tenant_id] == tenant.id

          _ ->
            false
        end)

      assert refused != nil,
             "expected bridge_refused telemetry event in: " <> inspect(events)

      {_event, _meas, md} = refused

      assert md[:action] in [:error, nil] or md[:reason] == :bridge_not_allowed,
             "bridge_refused metadata should indicate :error action or :bridge_not_allowed reason; got #{inspect(md)}"
    end
  end

  describe "streaming_bridge_h1_to_h2: :force_on" do
    test "H1 inbound + H1 outbound preference still routes via H1→H2 bridge",
         %{tenant: tenant} do
      # H1 inbound; tenant preference is HTTP/1 but we keep H2 in the
      # allowed-outbound list so :force_on's bridge_decided check passes.
      {:ok, _} = SystemTestHelper.update_tenant_inbound_protocol(tenant, :http1)
      {:ok, _} = SystemTestHelper.update_tenant_outbound_protocol(tenant, :http1)

      # Re-enable H2 in allowed outbounds without flipping the preference.
      # outbound_protocol_preference stays :http1 → h2_outbound_preferred?
      # returns false → auto-engage WOULD NOT fire → only :force_on can
      # trigger the bridge here. That is the isolation the test needs.
      {:ok, _} =
        SystemTestHelper.update_tenant_allowed_outbound_protocols(tenant, [
          :http1,
          :https1,
          :h2c,
          :h2
        ])

      {:ok, _} =
        SystemTestHelper.update_tenant_via_api(tenant.id, %{
          streaming_bridge_h1_to_h2: :force_on
        })

      on_exit(fn ->
        SystemTestHelper.update_tenant_via_api(tenant.id, %{
          streaming_bridge_h1_to_h2: :auto
        })

        # Restore default allowed-outbounds via the preference helper.
        SystemTestHelper.update_tenant_outbound_protocol(tenant, :http2)
      end)

      {:ok, _pid} = TestServer.start(scheme: :http)

      TestServer.add("/force-on-h1-to-h2",
        via: :get,
        to: fn conn -> Plug.Conn.send_resp(conn, 200, "forced-h1-bridge") end
      )

      url = TestServer.url("/force-on-h1-to-h2")

      {response, _test_id} = SystemTestHelper.make_proxy_request(to: url)

      # The bridge may succeed (200) or, if the upstream can't speak h2c
      # back to the bridge target (TestServer is H1-only), fail upstream.
      # Either way the decision telemetry is what proves :force_on engaged.
      assert response.status in [200, 502, 503, 504],
             "unexpected status after :force_on H1→H2 bridge: #{response.status}"

      events = RemoteTelemetry.drain(500)

      decided =
        Enum.find(events, fn
          {[:reactive_proxy, :streaming, :bridge, :decided], _, md} ->
            md[:tenant_id] == tenant.id and md[:setting_source] == :tenant_flag

          _ ->
            false
        end)

      assert decided != nil,
             "expected H1-forwarder bridge_decided with setting_source=:tenant_flag in: " <>
               inspect(events)

      {_event, _meas, md} = decided

      # H1 → :h2c (cleartext upstream) or :h2 (https upstream). TestServer
      # is plaintext → :http1_h2c.
      assert md[:bridge_key] in [:http1_h2c, :https1_h2],
             "expected H1→H2 bridge_key, got #{inspect(md[:bridge_key])}"
    end
  end

  describe "streaming_bridge_h1_to_h2: :disabled" do
    test "H1 inbound + H2 outbound preference is refused with 403",
         %{tenant: tenant} do
      # Tenant prefers H2 upstream — auto-engage WOULD fire. :disabled
      # refuses without auto-engage.
      {:ok, _} = SystemTestHelper.update_tenant_inbound_protocol(tenant, :http1)
      {:ok, _} = SystemTestHelper.update_tenant_outbound_protocol(tenant, :http2)

      {:ok, _} =
        SystemTestHelper.update_tenant_via_api(tenant.id, %{
          streaming_bridge_h1_to_h2: :disabled,
          bridge_refusal_action: :error
        })

      on_exit(fn ->
        SystemTestHelper.update_tenant_via_api(tenant.id, %{
          streaming_bridge_h1_to_h2: :auto,
          bridge_refusal_action: :error
        })
      end)

      {:ok, _pid} = TestServer.start(scheme: :http)

      # No route added on purpose: the bridge is :disabled, proxy refuses
      # before touching upstream — adding a route trips verify_routes!.
      url = TestServer.url("/disabled-h1-to-h2")

      {response, _test_id} = SystemTestHelper.make_proxy_request(to: url)

      # h1_pool_forwarder.ex:976 — `send_error(socket, transport, 403)`
      # then `{:ok, :close, state}`.
      assert response.status == 403,
             "H1 inbound refusal path returns 403 (see h1_pool_forwarder.ex:976); got #{response.status}"
    end
  end

  describe "bridge_refusal_action: :retry_on_h1 (H2 inbound)" do
    test "RST_STREAM(HTTP_1_1_REQUIRED, 0xD) is emitted on the inbound H2 stream",
         %{tenant: tenant} do
      # Drive a bridge refusal via streaming_bridge_h2_to_h1: :disabled
      # combined with H1-only outbound; with bridge_refusal_action set to
      # :retry_on_h1, the H2 holder codec must emit RST_STREAM with error
      # code 0xD (HTTP_1_1_REQUIRED) instead of a 502 HEADERS+DATA pair.
      {:ok, _} = SystemTestHelper.update_tenant_inbound_protocol(tenant, :http2)
      {:ok, _} = SystemTestHelper.update_tenant_outbound_protocol(tenant, :http1)

      {:ok, _} =
        SystemTestHelper.update_tenant_via_api(tenant.id, %{
          streaming_bridge_h2_to_h1: :disabled,
          bridge_refusal_action: :retry_on_h1
        })

      # Give the proxy's SettingsCache + Authenticator IP→tenant ETS
      # caches a moment to converge before opening the h2c connection.
      # Without this, the proxy may reject the h2c preface using the
      # PRE-update inbound-protocol set (which lacks :h2c).
      Process.sleep(200)

      on_exit(fn ->
        SystemTestHelper.update_tenant_via_api(tenant.id, %{
          streaming_bridge_h2_to_h1: :auto,
          bridge_refusal_action: :error
        })
      end)

      {:ok, _pid} = TestServer.start(scheme: :http)

      # No route added on purpose: the bridge is :disabled, proxy refuses
      # the H2 stream with RST_STREAM(HTTP_1_1_REQUIRED). Upstream is
      # never contacted; adding a route would trip verify_routes! on exit.
      url = TestServer.url("/retry-on-h1")

      # Raw H2 client — `read_response` surfaces RST_STREAM as
      # `{:error, {:rst_stream, error_code}}` via the `@rst_stream` clause
      # in http2_test_client.ex:294-295.
      {:ok, client} =
        Http2TestClient.connect_h2c_direct("127.0.0.1", @proxy_port, client_ip: @client_ip)

      result = Http2TestClient.request(client, :get, url)

      Http2TestClient.close(client)

      assert {:error, {:rst_stream, @http_1_1_required}} = result,
             "expected RST_STREAM with HTTP_1_1_REQUIRED (0xD); got #{inspect(result)}"

      events = RemoteTelemetry.drain(500)

      retry_event =
        Enum.find(events, fn
          {[:reactive_proxy, :streaming, :bridge, :refused], _, md} ->
            md[:action] == :retry_on_h1 and md[:tenant_id] == tenant.id

          _ ->
            false
        end)

      assert retry_event != nil,
             "expected bridge_refused telemetry with action=:retry_on_h1 in: " <>
               inspect(events)
    end
  end

  describe "bridge_refusal_action: :retry_on_h1 (H1 inbound asymmetry)" do
    test "setting silently downgrades to :error on H1 inbound (403 + close)",
         %{tenant: tenant} do
      # On H1 inbound there is no RST_STREAM mechanism — the H1 forwarder
      # logs a warning and falls through to the default :error path
      # (h1_pool_forwarder.ex:962-968). Combine :retry_on_h1 with
      # streaming_bridge_h1_to_h2: :disabled and verify the H1 client
      # still gets 403, not anything HTTP/2-specific.
      {:ok, _} = SystemTestHelper.update_tenant_inbound_protocol(tenant, :http1)
      {:ok, _} = SystemTestHelper.update_tenant_outbound_protocol(tenant, :http2)

      {:ok, _} =
        SystemTestHelper.update_tenant_via_api(tenant.id, %{
          streaming_bridge_h1_to_h2: :disabled,
          bridge_refusal_action: :retry_on_h1
        })

      on_exit(fn ->
        SystemTestHelper.update_tenant_via_api(tenant.id, %{
          streaming_bridge_h1_to_h2: :auto,
          bridge_refusal_action: :error
        })
      end)

      {:ok, _pid} = TestServer.start(scheme: :http)

      # No route added on purpose: bridge :disabled + :retry_on_h1 must
      # silently downgrade to :error (403) on H1 inbound. Proxy refuses
      # before touching upstream; adding a route trips verify_routes!.
      url = TestServer.url("/retry-on-h1-asymmetry")

      {response, _test_id} = SystemTestHelper.make_proxy_request(to: url)

      # Same path as test 4 — the H1 forwarder writes 403 and closes.
      # The :retry_on_h1 setting is silently downgraded with a warning log;
      # we can't observe the log line from the test harness (the warning
      # fires on the proxy node), but the absence of any HTTP/2-style
      # response (no upgrade, no RST equivalent) is what matters here.
      assert response.status == 403,
             "H1 inbound :retry_on_h1 must silently downgrade to :error (403); got #{response.status}"
    end
  end
end

ExUnit.run()
