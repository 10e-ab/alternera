# Bootstrap system test environment
Code.require_file("system_test/support/system_test_bootstrap.ex")
Code.require_file("system_test/support/protocol_request_helper.ex")
AlterneraProxy.SystemTest.Bootstrap.start()

# Start ExUnit before loading test modules
ExUnit.start(autorun: false)

defmodule AlterneraProxy.SystemTest.ProxyHeaderPassthroughTest do
  @moduledoc """
  System tests verifying that ALTERNERA-PROXY-* headers are passed through
  to upstream backends and that auto_labels are correctly created/updated
  on Tests.

  Run with: ./system_test/run_system_test.sh system_test/proxy_header_passthrough_test.exs
  Requires: Proxy server running on port 8888, Phoenix server on port 4000
  """

  use ExUnit.Case, async: false
  require Logger

  @moduletag :system_test

  alias AlterneraProxy.Proxy.Authenticator
  alias AlterneraProxy.SystemTest.ProtocolRequestHelper
  alias AlterneraProxy.SystemTest.SystemTestHelper
  alias AlterneraProxy.Testing.Test

  @phoenix_base_url "http://localhost:#{System.get_env("PHOENIX_PORT", "4000")}/api"

  setup_all do
    case SystemTestHelper.ResourceTracker.start_link() do
      {:ok, _pid} -> :ok
      {:error, {:already_started, _pid}} -> :ok
    end

    {proxy_running, phoenix_running} = SystemTestHelper.verify_services_running()

    unless proxy_running do
      raise "Proxy server must be running on port 8888 for system tests"
    end

    unless phoenix_running do
      raise "Phoenix server must be running on port 4000 for system tests"
    end

    Authenticator.init_cache()

    tenant = SystemTestHelper.get_system_test_tenant()
    api_key = SystemTestHelper.get_system_test_api_key()
    cleanup_all_tests(tenant.id, api_key)

    :ok
  end

  setup do
    {:ok, _pid} = TestServer.start()

    tenant = SystemTestHelper.get_system_test_tenant()
    api_key = SystemTestHelper.get_system_test_api_key()
    cleanup_all_tests(tenant.id, api_key)

    on_exit(fn ->
      cleanup_all_tests(tenant.id, api_key)
    end)

    %{tenant: tenant, api_key: api_key}
  end

  # ── Helpers ──────────────────────────────────────────────────────────

  defp auth_headers(api_key) do
    [
      {"authorization", "Bearer #{api_key}"},
      {"content-type", "application/vnd.api+json"}
    ]
  end

  defp list_tests(tenant_id, api_key) do
    url = "#{@phoenix_base_url}/tenants/#{tenant_id}/tests"

    case Req.get(url, headers: auth_headers(api_key)) do
      {:ok, %{status: 200, body: body}} ->
        {:ok, get_in(body, ["data"]) || []}

      {:ok, %{status: status, body: body}} ->
        {:error, %{status: status, body: body}}

      {:error, error} ->
        {:error, error}
    end
  end

  defp delete_test(tenant_id, test_id, api_key) do
    url = "#{@phoenix_base_url}/tenants/#{tenant_id}/tests/#{test_id}"

    case Req.delete(url, headers: auth_headers(api_key)) do
      {:ok, %{status: status}} when status in [200, 204] -> :ok
      {:ok, %{status: 404}} -> :ok
      _ -> :ok
    end
  end

  defp cleanup_all_tests(tenant_id, api_key) do
    case list_tests(tenant_id, api_key) do
      {:ok, tests} ->
        Enum.each(tests, fn test ->
          delete_test(tenant_id, test["id"], api_key)
        end)

      {:error, _} ->
        :ok
    end
  end

  defp wait_for_auto_mock, do: Process.sleep(2000)

  defp find_tests_by_test_id_header(tenant_id, test_id) do
    tests = Ash.read!(Test, actor: AlterneraProxy.SystemActor.new(), tenant: tenant_id)

    Enum.filter(tests, fn test ->
      conditions = test.conditions || %{}

      Enum.any?(conditions, fn {_key, c} ->
        c["field"] == "ALTERNERA-PROXY-TEST-ID" and c["value"] == test_id
      end)
    end)
  end

  # ── Header Passthrough Tests ─────────────────────────────────────────

  describe "ALTERNERA-PROXY-* headers are passed through to upstream" do
    test "ALTERNERA-PROXY-TEST-ID header reaches the backend", %{tenant: _tenant} do
      test_id = "passthrough-test-id-#{System.unique_integer([:positive])}"

      TestServer.add("/header-passthrough-test-id",
        via: :get,
        to: fn conn ->
          test_id_header =
            Enum.find_value(conn.req_headers, fn
              {"alternera-proxy-test-id", value} -> value
              _ -> nil
            end)

          Plug.Conn.send_resp(
            conn,
            200,
            Jason.encode!(%{"received_test_id" => test_id_header})
          )
        end
      )

      url = TestServer.url("/header-passthrough-test-id")

      {response, _req_id} =
        SystemTestHelper.make_proxy_request(
          to: url,
          headers: [
            {"ALTERNERA-PROXY-TEST-ID", test_id}
          ]
        )

      assert response.status == 200
      body = Jason.decode!(response.body)
      assert body["received_test_id"] == test_id
    end

    test "ALTERNERA-PROXY-TEST-CREATE header reaches the backend", %{tenant: _tenant} do
      test_id = "passthrough-create-#{System.unique_integer([:positive])}"

      TestServer.add("/header-passthrough-create",
        via: :get,
        to: fn conn ->
          create_header =
            Enum.find_value(conn.req_headers, fn
              {"alternera-proxy-test-create", value} -> value
              _ -> nil
            end)

          Plug.Conn.send_resp(
            conn,
            200,
            Jason.encode!(%{"received_create" => create_header})
          )
        end
      )

      url = TestServer.url("/header-passthrough-create")

      {response, _req_id} =
        SystemTestHelper.make_proxy_request(
          to: url,
          headers: [
            {"ALTERNERA-PROXY-TEST-ID", test_id},
            {"ALTERNERA-PROXY-TEST-CREATE", "true"}
          ]
        )

      assert response.status == 200
      body = Jason.decode!(response.body)
      assert body["received_create"] == "true"
    end

    test "ALTERNERA-PROXY-TEST-LABELS header reaches the backend", %{tenant: _tenant} do
      test_id = "passthrough-labels-#{System.unique_integer([:positive])}"

      TestServer.add("/header-passthrough-labels",
        via: :get,
        to: fn conn ->
          labels_header =
            Enum.find_value(conn.req_headers, fn
              {"alternera-proxy-test-labels", value} -> value
              _ -> nil
            end)

          Plug.Conn.send_resp(
            conn,
            200,
            Jason.encode!(%{"received_labels" => labels_header})
          )
        end
      )

      url = TestServer.url("/header-passthrough-labels")

      {response, _req_id} =
        SystemTestHelper.make_proxy_request(
          to: url,
          headers: [
            {"ALTERNERA-PROXY-TEST-ID", test_id},
            {"ALTERNERA-PROXY-TEST-CREATE", "true"},
            {"ALTERNERA-PROXY-TEST-LABELS", "env:prod,team:backend"}
          ]
        )

      assert response.status == 200
      body = Jason.decode!(response.body)
      assert body["received_labels"] == "env:prod,team:backend"
    end

    test "ALTERNERA-PROXY-TEST-SEQ header reaches the backend", %{tenant: _tenant} do
      test_id = "passthrough-seq-#{System.unique_integer([:positive])}"

      TestServer.add("/header-passthrough-seq",
        via: :get,
        to: fn conn ->
          seq_header =
            Enum.find_value(conn.req_headers, fn
              {"alternera-proxy-test-seq", value} -> value
              _ -> nil
            end)

          Plug.Conn.send_resp(
            conn,
            200,
            Jason.encode!(%{"received_seq" => seq_header})
          )
        end
      )

      url = TestServer.url("/header-passthrough-seq")

      {response, _req_id} =
        SystemTestHelper.make_proxy_request(
          to: url,
          headers: [
            {"ALTERNERA-PROXY-TEST-ID", test_id},
            {"ALTERNERA-PROXY-TEST-CREATE", "true"},
            {"ALTERNERA-PROXY-TEST-SEQ", "42"}
          ]
        )

      assert response.status == 200
      body = Jason.decode!(response.body)
      assert body["received_seq"] == "42"
    end

    test "multiple ALTERNERA-PROXY-* headers all reach the backend simultaneously", %{
      tenant: _tenant
    } do
      test_id = "passthrough-multi-#{System.unique_integer([:positive])}"

      TestServer.add("/header-passthrough-multi",
        via: :post,
        to: fn conn ->
          received =
            conn.req_headers
            |> Enum.filter(fn {k, _v} -> String.starts_with?(k, "alternera-proxy-") end)
            |> Map.new()

          Plug.Conn.send_resp(conn, 200, Jason.encode!(received))
        end
      )

      url = TestServer.url("/header-passthrough-multi")

      {response, _req_id} =
        SystemTestHelper.make_proxy_request(
          to: url,
          method: :post,
          body: "test",
          headers: [
            {"ALTERNERA-PROXY-TEST-ID", test_id},
            {"ALTERNERA-PROXY-TEST-CREATE", "true"},
            {"ALTERNERA-PROXY-TEST-LABELS", "env:staging"},
            {"ALTERNERA-PROXY-TEST-SEQ", "1"}
          ]
        )

      assert response.status == 200
      body = Jason.decode!(response.body)

      assert body["alternera-proxy-test-id"] == test_id
      assert body["alternera-proxy-test-create"] == "true"
      assert body["alternera-proxy-test-labels"] == "env:staging"
      assert body["alternera-proxy-test-seq"] == "1"
    end
  end

  # ── Auto Labels Tests ────────────────────────────────────────────────

  describe "auto_labels on created tests" do
    test "auto-creates host, method, and test-id labels on new mock", %{tenant: tenant} do
      test_id = "auto-labels-create-#{System.unique_integer([:positive])}"

      TestServer.add("/auto-labels-create",
        via: :post,
        to: fn conn ->
          Plug.Conn.send_resp(conn, 201, ~s({"ok": true}))
        end
      )

      url = TestServer.url("/auto-labels-create")

      SystemTestHelper.make_proxy_request(
        to: url,
        method: :post,
        body: "test body",
        headers: [
          {"ALTERNERA-PROXY-TEST-ID", test_id},
          {"ALTERNERA-PROXY-TEST-CREATE", "true"}
        ]
      )

      wait_for_auto_mock()

      tests = find_tests_by_test_id_header(tenant.id, test_id)
      assert length(tests) == 1

      mock = hd(tests)
      assert mock.labels["test-id"] == test_id
      assert mock.labels["method"] == "POST"
      assert mock.labels["host"] != nil
      assert mock.labels["host"] != ""
    end

    test "custom labels from ALTERNERA-PROXY-TEST-LABELS are merged with auto_labels", %{
      tenant: tenant
    } do
      test_id = "auto-labels-merge-#{System.unique_integer([:positive])}"

      TestServer.add("/auto-labels-merge",
        via: :get,
        to: fn conn ->
          Plug.Conn.send_resp(conn, 200, "ok")
        end
      )

      url = TestServer.url("/auto-labels-merge")

      SystemTestHelper.make_proxy_request(
        to: url,
        headers: [
          {"ALTERNERA-PROXY-TEST-ID", test_id},
          {"ALTERNERA-PROXY-TEST-CREATE", "true"},
          {"ALTERNERA-PROXY-TEST-LABELS", "env:staging,team:backend"}
        ]
      )

      wait_for_auto_mock()

      tests = find_tests_by_test_id_header(tenant.id, test_id)
      assert length(tests) == 1

      mock = hd(tests)
      # Auto labels
      assert mock.labels["test-id"] == test_id
      assert mock.labels["method"] == "GET"
      assert mock.labels["host"] != nil
      # Custom labels
      assert mock.labels["env"] == "staging"
      assert mock.labels["team"] == "backend"
    end

    test "auto_labels are preserved when updating a test", %{tenant: tenant} do
      test_id = "auto-labels-update-#{System.unique_integer([:positive])}"

      # Create the initial mock
      TestServer.add("/auto-labels-update",
        via: :get,
        to: fn conn ->
          Plug.Conn.send_resp(conn, 200, ~s({"version": 1}))
        end
      )

      url = TestServer.url("/auto-labels-update")

      SystemTestHelper.make_proxy_request(
        to: url,
        headers: [
          {"ALTERNERA-PROXY-TEST-ID", test_id},
          {"ALTERNERA-PROXY-TEST-CREATE", "true"},
          {"ALTERNERA-PROXY-TEST-LABELS", "env:dev"}
        ]
      )

      wait_for_auto_mock()

      tests = find_tests_by_test_id_header(tenant.id, test_id)
      assert length(tests) == 1

      original = hd(tests)
      assert original.labels["test-id"] == test_id
      assert original.labels["env"] == "dev"

      # Update the mock with new labels
      TestServer.add("/auto-labels-update",
        via: :get,
        to: fn conn ->
          Plug.Conn.send_resp(conn, 200, ~s({"version": 2}))
        end
      )

      url2 = TestServer.url("/auto-labels-update")

      SystemTestHelper.make_proxy_request(
        to: url2,
        headers: [
          {"ALTERNERA-PROXY-TEST-ID", test_id},
          {"ALTERNERA-PROXY-TEST-UPDATE", "true"},
          {"ALTERNERA-PROXY-TEST-LABELS", "env:staging,release:v2"}
        ]
      )

      wait_for_auto_mock()

      tests = find_tests_by_test_id_header(tenant.id, test_id)
      assert length(tests) == 1

      updated = hd(tests)
      # Auto labels should still be present
      assert updated.labels["test-id"] == test_id
      assert updated.labels["method"] == "GET"
      assert updated.labels["host"] != nil
      # Original label should be updated
      assert updated.labels["env"] == "staging"
      # New label should be added
      assert updated.labels["release"] == "v2"
    end

    test "auto_labels are created for spy tests too", %{tenant: tenant} do
      test_id = "auto-labels-spy-#{System.unique_integer([:positive])}"

      TestServer.add("/auto-labels-spy",
        via: :get,
        to: fn conn ->
          Plug.Conn.send_resp(conn, 200, "spy response")
        end
      )

      url = TestServer.url("/auto-labels-spy")

      SystemTestHelper.make_proxy_request(
        to: url,
        headers: [
          {"ALTERNERA-PROXY-TEST-ID", test_id},
          {"ALTERNERA-PROXY-TEST-CREATE", "spy"}
        ]
      )

      wait_for_auto_mock()

      tests = find_tests_by_test_id_header(tenant.id, test_id)
      assert length(tests) == 1

      spy = hd(tests)
      assert spy.type == :spy
      assert spy.labels["test-id"] == test_id
      assert spy.labels["method"] == "GET"
      assert spy.labels["host"] != nil
    end
  end

  # ── Seq Header in Response Tests ─────────────────────────────────────

  defp create_mock_via_api(tenant_id, attrs, api_key) do
    url = "#{@phoenix_base_url}/tenants/#{tenant_id}/tests"

    attrs_with_defaults =
      Map.merge(
        %{tenant_id: tenant_id, type: "mock", enabled: true, priority: 1, status_code: 200},
        attrs
      )

    body =
      Jason.encode!(%{data: %{type: "test", attributes: attrs_with_defaults}})

    case Req.post(url, body: body, headers: auth_headers(api_key)) do
      {:ok, %{status: status, body: response_body}} when status in [200, 201] ->
        test_id = get_in(response_body, ["data", "id"])
        Process.sleep(500)
        {:ok, %{id: test_id}}

      {:ok, %{status: status, body: resp_body}} ->
        Logger.error("Failed to create mock: status=#{status}, body=#{inspect(resp_body)}")
        {:error, resp_body}
    end
  end

  defp create_spy_via_api(tenant_id, attrs, api_key) do
    url = "#{@phoenix_base_url}/tenants/#{tenant_id}/tests"

    attrs_with_defaults =
      Map.merge(
        %{tenant_id: tenant_id, type: "spy", enabled: true, priority: 1, status_code: 200},
        attrs
      )

    body =
      Jason.encode!(%{data: %{type: "test", attributes: attrs_with_defaults}})

    case Req.post(url, body: body, headers: auth_headers(api_key)) do
      {:ok, %{status: status, body: response_body}} when status in [200, 201] ->
        test_id = get_in(response_body, ["data", "id"])
        Process.sleep(500)
        {:ok, %{id: test_id}}

      {:ok, %{status: status, body: resp_body}} ->
        Logger.error("Failed to create spy: status=#{status}, body=#{inspect(resp_body)}")
        {:error, resp_body}
    end
  end

  describe "ALTERNERA-PROXY-TEST-SEQ header is echoed in mock/spy responses" do
    test "mock response includes seq header when request has ALTERNERA-PROXY-TEST-SEQ", %{
      tenant: tenant,
      api_key: api_key
    } do
      {:ok, mock} =
        create_mock_via_api(
          tenant.id,
          %{
            name: "Test: Seq Mock",
            conditions: %{
              "url" => %{"type" => "url", "operator" => "contains", "pattern" => "/seq-mock-test"}
            },
            response_text_body: ~s({"mocked": true})
          },
          api_key
        )

      {response, _req_id} =
        SystemTestHelper.make_proxy_request(
          to: TestServer.url("/seq-mock-test"),
          headers: [
            {"ALTERNERA-PROXY-TEST-SEQ", "7"}
          ]
        )

      assert response.status == 200
      assert find_header(response.headers, "alternera-proxy-test-executed") == "true"
      assert find_header(response.headers, "alternera-proxy-test-seq") == "7"
      assert find_header(response.headers, "alternera-proxy-test-id") == mock.id

      delete_test(tenant.id, mock.id, api_key)
    end

    test "spy response includes seq header when request has ALTERNERA-PROXY-TEST-SEQ", %{
      tenant: tenant,
      api_key: api_key
    } do
      TestServer.add("/seq-spy-test",
        via: :get,
        to: fn conn ->
          Plug.Conn.send_resp(conn, 200, "spy target")
        end
      )

      {:ok, spy} =
        create_spy_via_api(
          tenant.id,
          %{
            name: "Test: Seq Spy",
            conditions: %{
              "url" => %{"type" => "url", "operator" => "contains", "pattern" => "/seq-spy-test"}
            }
          },
          api_key
        )

      {response, _req_id} =
        SystemTestHelper.make_proxy_request(
          to: TestServer.url("/seq-spy-test"),
          headers: [
            {"ALTERNERA-PROXY-TEST-SEQ", "3"}
          ]
        )

      assert response.status == 200
      assert find_header(response.headers, "alternera-proxy-test-executed") == "true"
      assert find_header(response.headers, "alternera-proxy-test-seq") == "3"
      assert find_header(response.headers, "alternera-proxy-test-id") == spy.id
      assert find_header(response.headers, "alternera-proxy-test-result") != nil

      delete_test(tenant.id, spy.id, api_key)
    end

    test "mock response does NOT include seq header when request has no seq", %{
      tenant: tenant,
      api_key: api_key
    } do
      {:ok, mock} =
        create_mock_via_api(
          tenant.id,
          %{
            name: "Test: No Seq Mock",
            conditions: %{
              "url" => %{
                "type" => "url",
                "operator" => "contains",
                "pattern" => "/no-seq-mock-test"
              }
            },
            response_text_body: ~s({"mocked": true})
          },
          api_key
        )

      {response, _req_id} =
        SystemTestHelper.make_proxy_request(to: TestServer.url("/no-seq-mock-test"))

      assert response.status == 200
      assert find_header(response.headers, "alternera-proxy-test-executed") == "true"
      assert find_header(response.headers, "alternera-proxy-test-seq") == nil
      assert find_header(response.headers, "alternera-proxy-test-id") == mock.id

      delete_test(tenant.id, mock.id, api_key)
    end
  end

  # ── HTTPS Header Passthrough Tests ───────────────────────────────────

  describe "ALTERNERA-PROXY-* headers are passed through via HTTPS" do
    setup do
      {:ok, https_instance} = TestServer.start(scheme: :https)
      tenant = SystemTestHelper.get_system_test_tenant()
      {:ok, _} = SystemTestHelper.update_tenant_ssl_skip_hosts(tenant, ["localhost"])

      on_exit(fn ->
        t = SystemTestHelper.get_system_test_tenant()
        SystemTestHelper.update_tenant_ssl_skip_hosts(t, [])
      end)

      %{https_instance: https_instance}
    end

    test "ALTERNERA-PROXY-TEST-ID header reaches the backend via HTTPS", %{
      https_instance: https_instance
    } do
      test_id = "https-passthrough-id-#{System.unique_integer([:positive])}"

      TestServer.add(https_instance, "/https-header-passthrough-id",
        via: :get,
        to: fn conn ->
          value =
            Enum.find_value(conn.req_headers, fn
              {"alternera-proxy-test-id", v} -> v
              _ -> nil
            end)

          Plug.Conn.send_resp(conn, 200, Jason.encode!(%{"received" => value}))
        end
      )

      url = TestServer.url(https_instance, "/https-header-passthrough-id")

      {response, _req_id} =
        SystemTestHelper.make_proxy_request(
          to: url,
          headers: [{"alternera-proxy-test-id", test_id}]
        )

      assert response.status == 200
      body = Jason.decode!(response.body)
      assert body["received"] == test_id
    end

    test "multiple ALTERNERA-PROXY-* headers all reach the backend via HTTPS", %{
      https_instance: https_instance
    } do
      test_id = "https-passthrough-multi-#{System.unique_integer([:positive])}"

      TestServer.add(https_instance, "/https-header-passthrough-multi",
        via: :get,
        to: fn conn ->
          received =
            conn.req_headers
            |> Enum.filter(fn {k, _v} -> String.starts_with?(k, "alternera-proxy-") end)
            |> Map.new()

          Plug.Conn.send_resp(conn, 200, Jason.encode!(received))
        end
      )

      url = TestServer.url(https_instance, "/https-header-passthrough-multi")

      {response, _req_id} =
        SystemTestHelper.make_proxy_request(
          to: url,
          headers: [
            {"alternera-proxy-test-id", test_id},
            {"alternera-proxy-test-create", "true"},
            {"alternera-proxy-test-labels", "env:prod"},
            {"alternera-proxy-test-seq", "99"}
          ]
        )

      assert response.status == 200
      body = Jason.decode!(response.body)

      assert body["alternera-proxy-test-id"] == test_id
      assert body["alternera-proxy-test-create"] == "true"
      assert body["alternera-proxy-test-labels"] == "env:prod"
      assert body["alternera-proxy-test-seq"] == "99"
    end
  end

  # ── HTTP/2 (h2c) Header Passthrough Tests ────────────────────────────

  describe "ALTERNERA-PROXY-* headers are passed through via HTTP/2 (h2c)" do
    # h2c prior-knowledge has no credential path (see identity-inventory.md)
    @describetag :requires_ip_auth

    setup do
      tenant = SystemTestHelper.get_system_test_tenant()
      {:ok, _} = SystemTestHelper.update_tenant_inbound_protocol(tenant, :http2)
      {:ok, _} = SystemTestHelper.update_tenant_outbound_protocol(tenant, :http1)
      Process.sleep(200)

      on_exit(fn ->
        t = SystemTestHelper.get_system_test_tenant()
        SystemTestHelper.update_tenant_inbound_protocol(t, :http1)
        # Reset outbound to :http1 (the default), NOT :http2. Leaving the
        # tenant on :http2 outbound makes every subsequent test's H1 request
        # auto-engage the H1→H2 bridge (`forward/2`'s `h2_outbound_preferred?`),
        # which bypasses the H1→H1 spy-header injection — the spy-seq test
        # then flakes depending on ExUnit's random describe-block ordering.
        SystemTestHelper.update_tenant_outbound_protocol(t, :http1)
      end)

      %{tenant: tenant}
    end

    test "ALTERNERA-PROXY-TEST-ID header reaches the backend via HTTP/2", %{tenant: tenant} do
      proxy_test_id = "h2c-passthrough-id-#{System.unique_integer([:positive])}"

      TestServer.add("/h2c-header-passthrough-id",
        via: :get,
        to: fn conn ->
          value =
            Enum.find_value(conn.req_headers, fn
              {"alternera-proxy-test-id", v} -> v
              _ -> nil
            end)

          Plug.Conn.send_resp(conn, 200, Jason.encode!(%{"received" => value}))
        end
      )

      url = TestServer.url("/h2c-header-passthrough-id")
      uri = URI.parse(url)

      {:ok, response, req_id} =
        ProtocolRequestHelper.make_request(
          protocol: :h2c,
          url: "http://#{uri.host}:#{uri.port}/h2c-header-passthrough-id",
          headers: [{"alternera-proxy-test-id", proxy_test_id}]
        )

      assert response.status == 200
      body = Jason.decode!(response.body)
      assert body["received"] == proxy_test_id

      exchange = SystemTestHelper.wait_for_exchange_by_test_id(tenant.id, req_id)
      assert exchange != nil
      assert exchange.client_protocol == "HTTP/2"
    end

    test "multiple ALTERNERA-PROXY-* headers all reach the backend via HTTP/2", %{tenant: tenant} do
      proxy_test_id = "h2c-passthrough-multi-#{System.unique_integer([:positive])}"

      TestServer.add("/h2c-header-passthrough-multi",
        via: :get,
        to: fn conn ->
          received =
            conn.req_headers
            |> Enum.filter(fn {k, _v} -> String.starts_with?(k, "alternera-proxy-") end)
            |> Map.new()

          Plug.Conn.send_resp(conn, 200, Jason.encode!(received))
        end
      )

      url = TestServer.url("/h2c-header-passthrough-multi")
      uri = URI.parse(url)

      {:ok, response, req_id} =
        ProtocolRequestHelper.make_request(
          protocol: :h2c,
          url: "http://#{uri.host}:#{uri.port}/h2c-header-passthrough-multi",
          headers: [
            {"alternera-proxy-test-id", proxy_test_id},
            {"alternera-proxy-test-create", "true"},
            {"alternera-proxy-test-labels", "env:prod"},
            {"alternera-proxy-test-seq", "99"}
          ]
        )

      assert response.status == 200
      body = Jason.decode!(response.body)

      assert body["alternera-proxy-test-id"] == proxy_test_id
      assert body["alternera-proxy-test-create"] == "true"
      assert body["alternera-proxy-test-labels"] == "env:prod"
      assert body["alternera-proxy-test-seq"] == "99"

      exchange = SystemTestHelper.wait_for_exchange_by_test_id(tenant.id, req_id)
      assert exchange != nil
      assert exchange.client_protocol == "HTTP/2"
    end
  end

  defp find_header(headers, name) do
    downcased = String.downcase(name)

    Enum.find_value(headers, fn {k, v} ->
      if String.downcase(k) == downcased, do: v
    end)
  end
end

ExUnit.run()
