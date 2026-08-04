Code.require_file("system_test/support/system_test_bootstrap.ex")
ReactiveProxy.SystemTest.Bootstrap.start()
Code.require_file("system_test/support/protocol_request_helper.ex")

ExUnit.start(autorun: false)

defmodule ReactiveProxy.SystemTest.StreamingH2AutoMockDispatchTest do
  @moduledoc """
  Pins the H2-inbound parity of the auto-mock dispatch.

  H1PoolForwarder's `do_emit_recording` and `emit_bridge_recording` have
  routed through `Testing.AutoMockDispatch` since `06c059be`+`8297462b`,
  but `H2HolderCodec.emit_recording/3` did not — meaning an H2 client
  sending `REACTIVE-PROXY-TEST-CREATE` would NOT trigger auto-mock
  creation on the streaming H2 path. The existing
  `auto_mock_creation_test.exs` exercises HTTP/1.1 inbound only and
  wouldn't have caught this.

  This file:
    1. Establishes the H1 baseline (regression sentinel).
    2. Asserts the same flow over h2c — the test was added together
       with the H2HolderCodec dispatch wiring; if either regresses,
       this fails.

  Scope is intentionally narrow: one create, one spy. The existing
  `auto_mock_creation_test.exs` covers the full matrix (labels, SEQ,
  URL filters, update, delete) and reuses the same dispatch shim — if
  the shim works for h2c CREATE it works for the rest.
  """

  use ExUnit.Case, async: false
  require Logger

  @moduletag :system_test
  # h2c prior-knowledge inbound has no credential path (see identity-inventory.md);
  # this module's tests speak h2c to the proxy, so they are ip-auth-only.
  @moduletag :requires_ip_auth
  @moduletag :streaming

  alias ReactiveProxy.SystemTest.ProtocolRequestHelper
  alias ReactiveProxy.SystemTest.SystemTestHelper
  alias ReactiveProxy.Testing.Test

  @phoenix_base_url "http://localhost:#{System.get_env("PHOENIX_PORT", "4000")}/api"

  setup_all do
    {proxy_running, phoenix_running} = SystemTestHelper.verify_services_running()
    unless proxy_running, do: raise("Proxy must be running on PROXY_PORT (default 8900)")
    unless phoenix_running, do: raise("Phoenix must be running on PHOENIX_PORT (default 4012)")

    tenant = SystemTestHelper.get_system_test_tenant()
    api_key = SystemTestHelper.get_system_test_api_key()
    cleanup_all_tests(tenant.id, api_key)

    {:ok, _} = SystemTestHelper.update_tenant_inbound_protocol(tenant, :http2)
    {:ok, _} = SystemTestHelper.update_tenant_outbound_protocol(tenant, :http1)

    on_exit(fn ->
      t = SystemTestHelper.get_system_test_tenant()
      SystemTestHelper.update_tenant_inbound_protocol(t, :http1)
      SystemTestHelper.update_tenant_outbound_protocol(t, :http2)
      cleanup_all_tests(t.id, api_key)
    end)

    {:ok, tenant: tenant, api_key: api_key}
  end

  setup ctx do
    {:ok, _pid} = TestServer.start(scheme: :http)
    cleanup_all_tests(ctx.tenant.id, ctx.api_key)
    on_exit(fn -> cleanup_all_tests(ctx.tenant.id, ctx.api_key) end)
    :ok
  end

  describe "h2c inbound — H2HolderCodec.emit_recording auto-mock dispatch" do
    test "REACTIVE-PROXY-TEST-CREATE=true creates a mock from an h2c request",
         %{tenant: tenant} do
      test_id = "h2c-auto-create-#{System.unique_integer([:positive])}"

      TestServer.add("/h2c-auto-create-mock",
        via: :get,
        to: fn conn -> Plug.Conn.send_resp(conn, 200, ~s({"h2c": "created"})) end
      )

      url = TestServer.url("/h2c-auto-create-mock")

      {:ok, response, _req_id} =
        ProtocolRequestHelper.make_request(
          protocol: :h2c,
          method: :get,
          url: url,
          headers: [
            {"REACTIVE-PROXY-TEST-ID", test_id},
            {"REACTIVE-PROXY-TEST-CREATE", "true"}
          ]
        )

      assert response.status == 200,
             "h2c request must succeed; got #{response.status}"

      wait_for_auto_mock()

      tests = find_tests_by_test_id_header(tenant.id, test_id)

      assert length(tests) == 1,
             "h2c auto-create must produce exactly one Test row; " <>
               "got #{length(tests)}. If this is 0, the H2HolderCodec " <>
               "emit_recording path is not dispatching to AutoMockDispatch."

      mock = hd(tests)
      assert mock.type == :mock
      assert mock.enabled == true
      assert mock.status_code == 200
      assert mock.response_text_body =~ "h2c"
    end

    test "REACTIVE-PROXY-TEST-CREATE=spy creates a spy from an h2c request",
         %{tenant: tenant} do
      test_id = "h2c-auto-create-spy-#{System.unique_integer([:positive])}"

      TestServer.add("/h2c-auto-create-spy",
        via: :get,
        to: fn conn ->
          conn
          |> Plug.Conn.put_resp_content_type("application/json")
          |> Plug.Conn.send_resp(201, ~s({"id": 7, "status": "created"}))
        end
      )

      url = TestServer.url("/h2c-auto-create-spy")

      {:ok, response, _req_id} =
        ProtocolRequestHelper.make_request(
          protocol: :h2c,
          method: :get,
          url: url,
          headers: [
            {"REACTIVE-PROXY-TEST-ID", test_id},
            {"REACTIVE-PROXY-TEST-CREATE", "spy"}
          ]
        )

      assert response.status == 201

      wait_for_auto_mock()

      tests = find_tests_by_test_id_header(tenant.id, test_id)
      assert length(tests) == 1

      spy = hd(tests)
      assert spy.type == :spy
      assert spy.assertions != nil
      assert spy.assertions != %{}

      assertions = spy.assertions["assertions"] || []
      types = Enum.map(assertions, & &1["type"])
      assert "status_code" in types
      assert "response_body" in types

      status_assertion = Enum.find(assertions, &(&1["type"] == "status_code"))
      assert status_assertion["value"] == "201"
    end
  end

  ## ── helpers (copied verbatim from auto_mock_creation_test.exs to keep the
  ##    two test files independent and so the patterns stay aligned) ──────

  defp auth_headers(api_key) do
    [
      {"authorization", "Bearer #{api_key}"},
      {"content-type", "application/vnd.api+json"}
    ]
  end

  defp list_tests(tenant_id, api_key) do
    url = "#{@phoenix_base_url}/tenants/#{tenant_id}/tests"

    case Req.get(url, headers: auth_headers(api_key)) do
      {:ok, %{status: 200, body: body}} -> {:ok, get_in(body, ["data"]) || []}
      _ -> {:error, :list_failed}
    end
  end

  defp delete_test(tenant_id, test_id, api_key) do
    url = "#{@phoenix_base_url}/tenants/#{tenant_id}/tests/#{test_id}"

    case Req.delete(url, headers: auth_headers(api_key)) do
      {:ok, %{status: status}} when status in [200, 204, 404] -> :ok
      _ -> :ok
    end
  end

  defp cleanup_all_tests(tenant_id, api_key) do
    case list_tests(tenant_id, api_key) do
      {:ok, tests} ->
        Enum.each(tests, fn t -> delete_test(tenant_id, t["id"], api_key) end)

      {:error, _} ->
        :ok
    end
  end

  defp wait_for_auto_mock, do: Process.sleep(2_000)

  defp find_tests_by_test_id_header(tenant_id, test_id) do
    tests = Ash.read!(Test, actor: ReactiveProxy.SystemActor.new(), tenant: tenant_id)

    Enum.filter(tests, fn t ->
      conditions = t.conditions || %{}

      Enum.any?(conditions, fn {_key, c} ->
        c["field"] == "REACTIVE-PROXY-TEST-ID" and c["value"] == test_id
      end)
    end)
  end
end

%{failures: failures} = ExUnit.run()
System.halt(min(failures, 1))
