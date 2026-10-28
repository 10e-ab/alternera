# Bootstrap system test environment
Code.require_file("system_test/support/system_test_bootstrap.ex")
Code.require_file("system_test/support/remote_telemetry.ex")
AlterneraProxy.SystemTest.Bootstrap.start()

ExUnit.start(autorun: false)

defmodule AlterneraProxy.SystemTest.BridgeH1ToH2SpyTest do
  @moduledoc """
  T103 follow-up: spy result-header injection on the H1→H2 bridge path.

  The H1→H1 path (`H1PoolForwarder.maybe_inject_spy_headers/6` →
  `Streaming.SpyInjection`) has always injected `alternera-proxy-test-*`
  headers when a spy matched. The bridge path
  (`Streaming.Bridge.H1ToH2Translator.handle_outbound_event({:headers, …})`)
  did NOT until this task — meaning a spy matched on an H1 inbound request
  that got bridged to an H2 upstream returned without execution headers and
  with no `test_executions` persistence.

  This test pins the bridge spy injection: same `SpyInjection.build_header_lines/4`
  output, same `test_executions` shape via `summary.spy_result` →
  `emit_bridge_recording/4`. URL/header AND response-body assertions are
  supported via in-translator buffering up to the per-tenant
  `body_inspect_max_bytes` cap (mirrors `H1PoolForwarder.recv_spy_buffered_body/6`).
  Over-cap bodies fall back to evaluating against `<<>>` and emit the
  shared `[:alternera_proxy, :streaming, :spy, :body_truncated]` telemetry
  event — same name the H1→H1 path uses.

  Setup: H1 inbound client → tenant `outbound_protocol_preference: :http2`
  → h2c-only Bandit upstream so the bridge actually engages (instead of the
  auto-fallback to the H1 pool path that an H1-only TestServer would
  produce).
  """

  use ExUnit.Case, async: false

  require Ash.Query
  require Logger

  alias AlterneraProxy.Proxy.Authenticator
  alias AlterneraProxy.Settings
  alias AlterneraProxy.SystemTest.{Bootstrap, RemoteTelemetry, SystemTestHelper, TrafficBound}

  @moduletag :system_test
  @moduletag :streaming
  @moduletag :bridge_h1_to_h2_spy

  @proxy_node System.get_env("PROXY_NODE", "alternera_proxy@127.0.0.1") |> String.to_atom()

  setup_all do
    case SystemTestHelper.ResourceTracker.start_link() do
      {:ok, _pid} -> :ok
      {:error, {:already_started, _pid}} -> :ok
    end

    {proxy_running, _} = SystemTestHelper.verify_services_running()
    unless proxy_running, do: raise("Proxy server must be running on PROXY_PORT")

    Authenticator.init_cache()
    Bootstrap.start_distributed()
    Node.connect(@proxy_node)

    tenant = SystemTestHelper.get_system_test_tenant()
    {:ok, _} = SystemTestHelper.update_tenant_inbound_protocol(tenant, :http1)
    {:ok, _} = SystemTestHelper.update_tenant_outbound_protocol(tenant, :http2)

    on_exit(fn ->
      tenant = SystemTestHelper.get_system_test_tenant()
      SystemTestHelper.update_tenant_inbound_protocol(tenant, :http1)
      SystemTestHelper.update_tenant_outbound_protocol(tenant, :http1)
      cleanup_artifacts(tenant.id)
    end)

    {:ok, tenant: tenant}
  end

  setup ctx do
    # h2c-only upstream — forces the H1→H2 bridge to engage on outbound
    # connect (an H1 TestServer would auto-fall-back to the H1 pool path
    # via the `h1_outbound_allowed?` check in `do_forward_via_bridge`).
    TestServer.start(
      scheme: :http,
      http_server: {
        TestServer.HTTPServer.Bandit,
        [
          http_1_options: [enabled: false],
          http_2_options: [enabled: true]
        ]
      }
    )

    Process.sleep(100)

    handler_id = "bridge-h1-h2-spy-#{:erlang.unique_integer([:positive])}"

    RemoteTelemetry.attach(handler_id, [
      [:alternera_proxy, :streaming, :bridge, :spy, :evaluated],
      [:alternera_proxy, :streaming, :spy, :body_truncated]
    ])

    on_exit(fn -> RemoteTelemetry.detach(handler_id) end)
    _ = RemoteTelemetry.drain(0)

    cleanup_artifacts(ctx.tenant.id)
    {:ok, Map.put(ctx, :handler_id, handler_id)}
  end

  describe "URL/header-only spies on the H1→H2 bridge" do
    test "spy with passing status_code assertion injects result=success header",
         %{tenant: tenant} do
      spy =
        create_spy(tenant.id, %{
          name: "bridge-spy-status-pass",
          conditions: %{
            "1" => %{"type" => "path", "operator" => "equals", "value" => "/bridge-spy-pass"}
          },
          assertions: %{
            "enabled" => true,
            "combinator" => "and",
            "not" => false,
            "groups" => [],
            "assertions" => [
              %{
                "id" => "a-status-pass",
                "type" => "status_code",
                "operator" => "equals",
                "value" => 200,
                "enabled" => true
              }
            ]
          }
        })

      on_exit(fn -> cleanup_spy(spy) end)

      TestServer.add("/bridge-spy-pass",
        via: :get,
        to: fn conn -> Plug.Conn.send_resp(conn, 200, "h2-body") end
      )

      {response, test_id} =
        SystemTestHelper.make_proxy_request(to: TestServer.url("/bridge-spy-pass"))

      assert response.status == 200, "bridge request should succeed"
      assert response.body == "h2-body", "upstream body must pass through"

      assert find_header(response.headers, "alternera-proxy-test-executed") == "true",
             "bridge spy must inject alternera-proxy-test-executed header"

      assert find_header(response.headers, "alternera-proxy-test-type") == "spy",
             "bridge spy must inject alternera-proxy-test-type=spy"

      assert find_header(response.headers, "alternera-proxy-test-id") == to_string(spy.id)

      assert find_header(response.headers, "alternera-proxy-test-result") == "success",
             "passing status_code assertion should produce result=success"

      assert find_header(response.headers, "alternera-proxy-test-failure-reason") == nil,
             "success path should not emit failure-reason"

      # Telemetry: bridge spy evaluated event must fire.
      events = RemoteTelemetry.drain(500)

      assert Enum.any?(events, fn
               {[:alternera_proxy, :streaming, :bridge, :spy, :evaluated], _meas, md} ->
                 md[:tenant_id] == tenant.id and md[:test_id] == spy.id

               _ ->
                 false
             end),
             "expected bridge :spy :evaluated telemetry; got: #{inspect(events)}"

      # Exchange row must record the bridged forwarding mode.
      exchange = SystemTestHelper.wait_for_exchange_by_test_id(tenant.id, test_id, timeout: 5000)
      assert exchange != nil, "bridge spy exchange must be recorded"

      assert exchange.upstream_protocol == "HTTP/2",
             "upstream side must record as HTTP/2, got #{exchange.upstream_protocol}"

      assert exchange.client_protocol == "HTTP/1.1",
             "inbound side must record as HTTP/1.1, got #{exchange.client_protocol}"
    end

    test "spy with failing status_code assertion injects result=failure + failure-reason",
         %{tenant: tenant} do
      spy =
        create_spy(tenant.id, %{
          name: "bridge-spy-status-fail",
          conditions: %{
            "1" => %{"type" => "path", "operator" => "equals", "value" => "/bridge-spy-fail"}
          },
          assertions: %{
            "enabled" => true,
            "combinator" => "and",
            "not" => false,
            "groups" => [],
            "assertions" => [
              %{
                "id" => "a-status-fail",
                "type" => "status_code",
                "operator" => "equals",
                "value" => 999,
                "enabled" => true
              }
            ]
          }
        })

      on_exit(fn -> cleanup_spy(spy) end)

      TestServer.add("/bridge-spy-fail",
        via: :get,
        to: fn conn -> Plug.Conn.send_resp(conn, 200, "h2-body") end
      )

      {response, _test_id} =
        SystemTestHelper.make_proxy_request(to: TestServer.url("/bridge-spy-fail"))

      assert response.status == 200

      assert find_header(response.headers, "alternera-proxy-test-result") == "failure",
             "status assertion expecting 999 against actual 200 must yield failure"

      failure_reason = find_header(response.headers, "alternera-proxy-test-failure-reason")

      assert is_binary(failure_reason) and failure_reason != "",
             "bridged spy failure must emit a non-empty failure-reason header"
    end

    test "spy echoes ALTERNERA-PROXY-TEST-SEQ on the response when request carries one",
         %{tenant: tenant} do
      spy =
        create_spy(tenant.id, %{
          name: "bridge-spy-seq",
          conditions: %{
            "1" => %{"type" => "path", "operator" => "equals", "value" => "/bridge-spy-seq"}
          },
          assertions: %{
            "enabled" => true,
            "combinator" => "and",
            "not" => false,
            "groups" => [],
            "assertions" => [
              %{
                "id" => "a-seq",
                "type" => "status_code",
                "operator" => "equals",
                "value" => 200,
                "enabled" => true
              }
            ]
          }
        })

      on_exit(fn -> cleanup_spy(spy) end)

      TestServer.add("/bridge-spy-seq",
        via: :get,
        to: fn conn -> Plug.Conn.send_resp(conn, 200, "seq-body") end
      )

      seq_value = "bridge-seq-#{:erlang.unique_integer([:positive])}"

      {response, _test_id} =
        SystemTestHelper.make_proxy_request(
          to: TestServer.url("/bridge-spy-seq"),
          headers: [{"alternera-proxy-test-seq", seq_value}]
        )

      assert response.status == 200

      assert find_header(response.headers, "alternera-proxy-test-seq") == seq_value,
             "bridge spy must echo the request's ALTERNERA-PROXY-TEST-SEQ on the response"
    end

    test "test_executions row is persisted for bridged spies (T098 parity)",
         %{tenant: tenant} do
      spy =
        create_spy(tenant.id, %{
          name: "bridge-spy-test-exec-persist",
          conditions: %{
            "1" => %{
              "type" => "path",
              "operator" => "equals",
              "value" => "/bridge-spy-exec-persist"
            }
          },
          assertions: %{
            "enabled" => true,
            "combinator" => "and",
            "not" => false,
            "groups" => [],
            "assertions" => [
              %{
                "id" => "a-persist",
                "type" => "status_code",
                "operator" => "equals",
                "value" => 200,
                "enabled" => true
              }
            ]
          }
        })

      on_exit(fn -> cleanup_spy(spy) end)

      TestServer.add("/bridge-spy-exec-persist",
        via: :get,
        to: fn conn -> Plug.Conn.send_resp(conn, 200, "persist-body") end
      )

      {response, test_id} =
        SystemTestHelper.make_proxy_request(to: TestServer.url("/bridge-spy-exec-persist"))

      assert response.status == 200

      exchange = SystemTestHelper.wait_for_exchange_by_test_id(tenant.id, test_id, timeout: 5000)
      assert exchange != nil

      execution =
        wait_for_test_execution_by_exchange(exchange.id, tenant.id, timeout: 3000)

      assert execution != nil, "test_executions row must be persisted on the bridge spy path"
      assert execution.test_id == spy.id
      assert execution.execution_type == :spy
    end
  end

  describe "Response-body assertions on the bridge (translator buffering)" do
    test "body assertion against full upstream body within cap → result=success",
         %{tenant: tenant} do
      spy =
        create_spy(tenant.id, %{
          name: "bridge-spy-body-pass",
          conditions: %{
            "1" => %{
              "type" => "path",
              "operator" => "equals",
              "value" => "/bridge-spy-body-pass"
            }
          },
          assertions: %{
            "enabled" => true,
            "combinator" => "and",
            "not" => false,
            "groups" => [],
            "assertions" => [
              %{
                "id" => "a-body-pass",
                "type" => "response_body",
                "operator" => "equals",
                "value" => "the-real-body",
                "enabled" => true
              }
            ]
          }
        })

      on_exit(fn -> cleanup_spy(spy) end)

      TestServer.add("/bridge-spy-body-pass",
        via: :get,
        to: fn conn -> Plug.Conn.send_resp(conn, 200, "the-real-body") end
      )

      {response, test_id} =
        SystemTestHelper.make_proxy_request(to: TestServer.url("/bridge-spy-body-pass"))

      assert response.status == 200

      assert response.body == "the-real-body",
             "upstream body must pass through unchanged after translator buffering"

      assert find_header(response.headers, "alternera-proxy-test-executed") == "true"

      assert find_header(response.headers, "alternera-proxy-test-result") == "success",
             "body assertion matching the real body must yield result=success"

      assert find_header(response.headers, "alternera-proxy-test-failure-reason") == nil,
             "success path should not emit failure-reason"

      # Recording accounting: `summary.response_body_size` is set on the
      # buffering path's end_stream leg from the full buffered body byte
      # count. The recorder's `append_response_size/2` bumps the tee
      # total_size from there. Pinning this prevents silent regression
      # of the accounting fix in the translator.
      exchange = SystemTestHelper.wait_for_exchange_by_test_id(tenant.id, test_id, timeout: 5000)
      assert exchange != nil

      assert exchange.response_body_size == byte_size("the-real-body"),
             "buffered-body bridge spy must record the full body size on http_exchange"
    end

    test "body assertion against full upstream body where assertion fails → result=failure",
         %{tenant: tenant} do
      spy =
        create_spy(tenant.id, %{
          name: "bridge-spy-body-fail",
          conditions: %{
            "1" => %{
              "type" => "path",
              "operator" => "equals",
              "value" => "/bridge-spy-body-fail"
            }
          },
          assertions: %{
            "enabled" => true,
            "combinator" => "and",
            "not" => false,
            "groups" => [],
            "assertions" => [
              %{
                "id" => "a-body-fail",
                "type" => "response_body",
                "operator" => "equals",
                "value" => "expected-body",
                "enabled" => true
              }
            ]
          }
        })

      on_exit(fn -> cleanup_spy(spy) end)

      TestServer.add("/bridge-spy-body-fail",
        via: :get,
        to: fn conn -> Plug.Conn.send_resp(conn, 200, "actual-body") end
      )

      {response, _test_id} =
        SystemTestHelper.make_proxy_request(to: TestServer.url("/bridge-spy-body-fail"))

      assert response.status == 200
      assert response.body == "actual-body", "upstream body must pass through unchanged"

      assert find_header(response.headers, "alternera-proxy-test-result") == "failure",
             "body assertion that doesn't match the real body must yield result=failure"

      assert is_binary(find_header(response.headers, "alternera-proxy-test-failure-reason"))
    end

    test "over-cap body downgrades to <<>> eval + emits :body_truncated telemetry",
         %{tenant: tenant} do
      # Cap the inspection buffer well below the upstream body size so the
      # over-cap leg fires. Restore the default afterwards.
      cap = 4_096
      large_body = String.duplicate("x", 32_000)

      {:ok, _} =
        SystemTestHelper.update_tenant_via_api(tenant.id, %{body_inspect_max_bytes: cap})

      on_exit(fn ->
        SystemTestHelper.update_tenant_via_api(tenant.id, %{body_inspect_max_bytes: 1_048_576})
      end)

      Process.sleep(150)

      spy =
        create_spy(tenant.id, %{
          name: "bridge-spy-body-overflow",
          conditions: %{
            "1" => %{
              "type" => "path",
              "operator" => "equals",
              "value" => "/bridge-spy-body-overflow"
            }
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
                "value" => "needle-not-in-empty",
                "enabled" => true
              }
            ]
          }
        })

      on_exit(fn -> cleanup_spy(spy) end)

      TestServer.add("/bridge-spy-body-overflow",
        via: :get,
        to: fn conn -> Plug.Conn.send_resp(conn, 200, large_body) end
      )

      {response, _test_id} =
        SystemTestHelper.make_proxy_request(to: TestServer.url("/bridge-spy-body-overflow"))

      assert response.status == 200

      assert byte_size(response.body) == byte_size(large_body),
             "over-cap path must still forward every upstream body byte to inbound"

      assert find_header(response.headers, "alternera-proxy-test-executed") == "true"

      # Eval against `<<>>` — the `contains "needle-..."` assertion fails.
      assert find_header(response.headers, "alternera-proxy-test-result") == "failure",
             "over-cap downgrade evaluates against <<>> → contains assertion must fail"

      events = RemoteTelemetry.drain(500)

      assert Enum.any?(events, fn
               {[:alternera_proxy, :streaming, :spy, :body_truncated], meas, md} ->
                 md[:tenant_id] == tenant.id and md[:cap_bytes] == cap and
                   meas[:buffered_bytes] > cap

               _ ->
                 false
             end),
             "expected :body_truncated telemetry with cap_bytes=#{cap}; got: #{inspect(events)}"
    end
  end

  ## ── helpers ────────────────────────────────────────────────────────────

  defp create_spy(tenant_id, attrs) do
    {:ok, spy} =
      AlterneraProxy.Testing.Test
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
    Settings.refresh()
  end

  defp cleanup_artifacts(tenant_id) do
    tests =
      AlterneraProxy.Testing.Test
      |> Ash.Query.filter(tenant_id: tenant_id)
      |> Ash.read!(authorize?: false, tenant: tenant_id)
      |> Enum.filter(fn t -> String.starts_with?(t.name || "", "bridge-spy-") end)

    Enum.each(tests, &Ash.destroy!(&1, authorize?: false, tenant: tenant_id))
    if tests != [], do: SystemTestHelper.invalidate_tests_cache(tenant_id)
    Process.sleep(100)
  rescue
    e ->
      Logger.warning("cleanup failed: #{inspect(e)}")
      :ok
  end

  defp wait_for_test_execution_by_exchange(exchange_id, tenant_id, opts) do
    timeout = Keyword.get(opts, :timeout, 3000)
    interval = 100
    deadline = System.monotonic_time(:millisecond) + timeout
    do_wait(exchange_id, tenant_id, deadline, interval)
  end

  defp do_wait(exchange_id, tenant_id, deadline, interval) do
    case AlterneraProxy.Testing.TestExecution
         |> Ash.Query.filter(http_exchange_id == ^exchange_id)
         |> Ash.Query.filter(id >= ^TrafficBound.id_floor_for(exchange_id))
         |> Ash.read(authorize?: false, tenant: tenant_id) do
      {:ok, [exec | _]} ->
        exec

      _ ->
        if System.monotonic_time(:millisecond) >= deadline do
          nil
        else
          Process.sleep(interval)
          do_wait(exchange_id, tenant_id, deadline, interval)
        end
    end
  end

  defp find_header(headers, name) do
    name = String.downcase(name)
    Enum.find_value(headers, fn {k, v} -> if String.downcase(k) == name, do: v, else: nil end)
  end
end

%{failures: failures} = ExUnit.run()
System.halt(min(failures, 1))
