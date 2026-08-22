# Bootstrap system test environment
Code.require_file("system_test/support/system_test_bootstrap.ex")
ReactiveProxy.SystemTest.Bootstrap.start()

ExUnit.start(autorun: false)

defmodule ReactiveProxy.SystemTest.BridgeH1ToH2BodyRecordingTest do
  @moduledoc """
  Post-T095 audit follow-up: close the last H1→H1 parity gap on the
  H1→H2 bridge — response-body content was missing from
  `http_exchanges.response_text_body` / `response_body_file_path` for
  bridged exchanges.

  The H1→H1 path captures upstream response bytes via a `BodyTee`
  attached to `H1Connection.recv_body_to/3` (`response_body_tee/0`).
  The bridge translator forwarded H2 DATA frames directly to the
  inbound socket without capturing — only `response_body_size` was set,
  body fields were always NULL.

  Confirmed via SQL probe:
    SELECT response_body_size, octet_length(response_text_body) FROM
    http_exchanges WHERE client_protocol = 'HTTP/1.1' AND upstream_protocol = 'HTTP/2' …
  → `body_len` was always `nil`; H1→H1 (`h1_pool`) populated it
  matching `response_body_size`.

  This file pins the fixed behavior: bridged exchanges now record the
  body content up to the per-tenant `body_inspect_max_bytes` cap.
  Bodies exceeding the cap are forwarded to the inbound client in
  full but truncated in the recording prefix; `response_body_size`
  still reflects the FULL upstream size so size-based filtering /
  metrics keep working.
  """

  use ExUnit.Case, async: false

  require Ash.Query
  require Logger

  alias ReactiveProxy.Proxy.Authenticator
  alias ReactiveProxy.SystemTest.SystemTestHelper

  @moduletag :system_test
  @moduletag :streaming
  @moduletag :bridge_h1_to_h2_body_recording

  setup_all do
    case SystemTestHelper.ResourceTracker.start_link() do
      {:ok, _pid} -> :ok
      {:error, {:already_started, _pid}} -> :ok
    end

    {proxy_running, _} = SystemTestHelper.verify_services_running()
    unless proxy_running, do: raise("Proxy server must be running on PROXY_PORT")

    Authenticator.init_cache()

    tenant = SystemTestHelper.get_system_test_tenant()
    {:ok, _} = SystemTestHelper.update_tenant_inbound_protocol(tenant, :http1)
    {:ok, _} = SystemTestHelper.update_tenant_outbound_protocol(tenant, :http2)

    on_exit(fn ->
      tenant = SystemTestHelper.get_system_test_tenant()
      SystemTestHelper.update_tenant_inbound_protocol(tenant, :http1)
      SystemTestHelper.update_tenant_outbound_protocol(tenant, :http1)
    end)

    {:ok, tenant: tenant}
  end

  setup ctx do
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
    {:ok, ctx}
  end

  describe "response body content recorded on bridged exchanges" do
    test "small body is recorded in full on the http_exchange row", %{tenant: tenant} do
      body = "hello-from-the-bridge"

      TestServer.add("/bridge-body-small",
        via: :get,
        to: fn conn -> Plug.Conn.send_resp(conn, 200, body) end
      )

      {response, test_id} =
        SystemTestHelper.make_proxy_request(to: TestServer.url("/bridge-body-small"))

      assert response.status == 200
      assert response.body == body

      exchange = SystemTestHelper.wait_for_exchange_by_test_id(tenant.id, test_id, timeout: 5000)
      assert exchange != nil
      assert exchange.upstream_protocol == "HTTP/2"

      assert exchange.response_body_size == byte_size(body),
             "response_body_size must reflect the full upstream body"

      # Body content is recorded on the row (string body).
      assert exchange.response_text_body == body,
             "small bridged body must be recorded as response_text_body, got: " <>
               inspect(exchange.response_text_body)
    end

    test "body within cap is recorded in full", %{tenant: tenant} do
      # 16 KB — comfortably under the default 1 MiB body_inspect_max_bytes.
      body = String.duplicate("x", 16_384)

      TestServer.add("/bridge-body-medium",
        via: :get,
        to: fn conn -> Plug.Conn.send_resp(conn, 200, body) end
      )

      {response, test_id} =
        SystemTestHelper.make_proxy_request(to: TestServer.url("/bridge-body-medium"))

      assert response.status == 200
      assert byte_size(response.body) == byte_size(body)

      exchange = SystemTestHelper.wait_for_exchange_by_test_id(tenant.id, test_id, timeout: 5000)
      assert exchange != nil
      assert exchange.response_body_size == byte_size(body)

      recorded_len = octet_length(exchange)

      assert recorded_len == byte_size(body),
             "body within cap must record full content; got #{recorded_len}/#{byte_size(body)}"
    end

    test "body exceeding cap is truncated in recording but forwarded in full",
         %{tenant: tenant} do
      # Pin a small cap so we can trigger truncation cheaply.
      cap = 1_024

      {:ok, _} =
        SystemTestHelper.update_tenant_via_api(tenant.id, %{body_inspect_max_bytes: cap})

      on_exit(fn ->
        SystemTestHelper.update_tenant_via_api(tenant.id, %{body_inspect_max_bytes: 1_048_576})
      end)

      Process.sleep(150)

      body = String.duplicate("y", 8_192)
      assert byte_size(body) > cap

      TestServer.add("/bridge-body-overflow",
        via: :get,
        to: fn conn -> Plug.Conn.send_resp(conn, 200, body) end
      )

      {response, test_id} =
        SystemTestHelper.make_proxy_request(to: TestServer.url("/bridge-body-overflow"))

      assert response.status == 200

      assert byte_size(response.body) == byte_size(body),
             "client must still receive the full body even when recording is truncated"

      exchange = SystemTestHelper.wait_for_exchange_by_test_id(tenant.id, test_id, timeout: 5000)
      assert exchange != nil

      assert exchange.response_body_size == byte_size(body),
             "size column must reflect full upstream body, not the truncated capture"

      recorded_len = octet_length(exchange)

      assert recorded_len == cap,
             "recorded body must be capped at body_inspect_max_bytes (#{cap}), got #{recorded_len}"
    end

    test "HEAD response (no body) records empty body content", %{tenant: tenant} do
      TestServer.add("/bridge-head",
        via: :head,
        to: fn conn -> Plug.Conn.send_resp(conn, 200, "") end
      )

      {response, test_id} =
        SystemTestHelper.make_proxy_request(
          to: TestServer.url("/bridge-head"),
          method: :head
        )

      assert response.status == 200

      exchange = SystemTestHelper.wait_for_exchange_by_test_id(tenant.id, test_id, timeout: 5000)
      assert exchange != nil

      # No body → response_body_size 0; body fields empty.
      assert exchange.response_body_size in [0, nil]
      assert exchange.response_text_body in [nil, ""]
      assert exchange.response_body_file_path == nil
    end
  end

  defp octet_length(exchange) do
    cond do
      is_binary(exchange.response_text_body) -> byte_size(exchange.response_text_body)
      is_binary(exchange.response_binary_body) -> byte_size(exchange.response_binary_body)
      is_binary(exchange.response_body_file_path) -> file_size(exchange.response_body_file_path)
      true -> 0
    end
  end

  defp file_size(path) do
    case File.stat(path) do
      {:ok, %{size: size}} -> size
      _ -> 0
    end
  end
end

%{failures: failures} = ExUnit.run()
System.halt(min(failures, 1))
