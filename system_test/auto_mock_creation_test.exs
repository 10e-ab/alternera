# Bootstrap system test environment
Code.require_file("system_test/support/system_test_bootstrap.ex")
AlterneraProxy.SystemTest.Bootstrap.start()

# Start ExUnit before loading test modules
ExUnit.start(autorun: false)

defmodule AlterneraProxy.SystemTest.AutoMockCreationTest do
  @moduledoc """
  System tests for auto-mock creation, update, and delete via proxy headers.

  Tests that the ALTERNERA-PROXY-TEST-CREATE, UPDATE, and DELETE headers
  trigger the correct auto-mock operations when requests pass through the proxy.

  Covers:
  - Auto-create mock from proxied exchange
  - Auto-create spy with assertions
  - URL include/exclude filters
  - Auto-update existing mock response data
  - Auto-delete mocks by test ID
  - Labels auto-creation from proxy headers
  - SEQ header condition handling

  Run with: ./system_test/run_system_test.sh system_test/auto_mock_creation_test.exs
  Requires: Proxy server running on port 8888, Phoenix server on port 4000
  """

  use ExUnit.Case, async: false

  @moduletag :system_test

  alias AlterneraProxy.Proxy.Authenticator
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

  defp find_tests_by_condition_value(tenant_id, field, value) do
    tests = Ash.read!(Test, actor: AlterneraProxy.SystemActor.new(), tenant: tenant_id)

    Enum.filter(tests, fn test ->
      conditions = test.conditions || %{}

      Enum.any?(conditions, fn {_key, c} ->
        c["field"] == field and c["value"] == value
      end)
    end)
  end

  defp find_tests_by_test_id_header(tenant_id, test_id) do
    find_tests_by_condition_value(tenant_id, "ALTERNERA-PROXY-TEST-ID", test_id)
  end

  # ── Auto-Create Tests ────────────────────────────────────────────────

  describe "auto-create mock via proxy headers" do
    test "creates a mock when ALTERNERA-PROXY-TEST-CREATE=true header is sent", %{
      tenant: tenant
    } do
      test_id = "auto-create-#{System.unique_integer([:positive])}"

      TestServer.add("/auto-create-basic",
        via: :get,
        to: fn conn ->
          Plug.Conn.send_resp(conn, 200, ~s({"created": true}))
        end
      )

      url = TestServer.url("/auto-create-basic")

      {_response, _req_id} =
        SystemTestHelper.make_proxy_request(
          to: url,
          headers: [
            {"ALTERNERA-PROXY-TEST-ID", test_id},
            {"ALTERNERA-PROXY-TEST-CREATE", "true"}
          ]
        )

      wait_for_auto_mock()

      tests = find_tests_by_test_id_header(tenant.id, test_id)

      assert length(tests) == 1

      mock = hd(tests)
      assert mock.type == :mock
      assert mock.enabled == true
      assert mock.status_code == 200
      assert mock.response_text_body =~ "created"
    end

    test "creates a spy when ALTERNERA-PROXY-TEST-CREATE=spy header is sent", %{
      tenant: tenant
    } do
      test_id = "auto-create-spy-#{System.unique_integer([:positive])}"

      TestServer.add("/auto-create-spy",
        via: :get,
        to: fn conn ->
          conn
          |> Plug.Conn.put_resp_content_type("application/json")
          |> Plug.Conn.send_resp(201, ~s({"id": 42, "status": "created"}))
        end
      )

      url = TestServer.url("/auto-create-spy")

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
      assert spy.assertions != nil
      assert spy.assertions != %{}

      # Should have auto-generated assertions
      assertions = spy.assertions["assertions"] || []
      types = Enum.map(assertions, & &1["type"])
      assert "status_code" in types
      assert "response_body" in types

      # Status code assertion should match the 201 response
      status_assertion = Enum.find(assertions, &(&1["type"] == "status_code"))
      assert status_assertion["value"] == "201"
    end

    test "creates mock with auto-generated labels (host, method)", %{tenant: tenant} do
      test_id = "auto-create-labels-#{System.unique_integer([:positive])}"

      TestServer.add("/auto-create-labels",
        via: :post,
        to: fn conn ->
          Plug.Conn.send_resp(conn, 200, "ok")
        end
      )

      url = TestServer.url("/auto-create-labels")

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
      assert mock.labels["method"] == "POST"
      # Host label should be set to the TestServer host
      assert mock.labels["host"] != nil
    end

    test "creates mock with custom labels from ALTERNERA-PROXY-TEST-LABELS header", %{
      tenant: tenant
    } do
      test_id = "auto-create-custom-labels-#{System.unique_integer([:positive])}"

      TestServer.add("/auto-create-custom-labels",
        via: :get,
        to: fn conn ->
          Plug.Conn.send_resp(conn, 200, "ok")
        end
      )

      url = TestServer.url("/auto-create-custom-labels")

      SystemTestHelper.make_proxy_request(
        to: url,
        headers: [
          {"ALTERNERA-PROXY-TEST-ID", test_id},
          {"ALTERNERA-PROXY-TEST-CREATE", "true"},
          {"ALTERNERA-PROXY-TEST-LABELS", "env:staging,suite:smoke"}
        ]
      )

      wait_for_auto_mock()

      tests = find_tests_by_test_id_header(tenant.id, test_id)
      assert length(tests) == 1

      mock = hd(tests)
      assert mock.labels["env"] == "staging"
      assert mock.labels["suite"] == "smoke"
    end

    test "adds SEQ condition when ALTERNERA-PROXY-TEST-SEQ header is present", %{
      tenant: tenant
    } do
      test_id = "auto-create-seq-#{System.unique_integer([:positive])}"

      TestServer.add("/auto-create-seq",
        via: :get,
        to: fn conn ->
          Plug.Conn.send_resp(conn, 200, "response 1")
        end
      )

      url = TestServer.url("/auto-create-seq")

      SystemTestHelper.make_proxy_request(
        to: url,
        headers: [
          {"ALTERNERA-PROXY-TEST-ID", test_id},
          {"ALTERNERA-PROXY-TEST-CREATE", "true"},
          {"ALTERNERA-PROXY-TEST-SEQ", "1"}
        ]
      )

      wait_for_auto_mock()

      tests = find_tests_by_test_id_header(tenant.id, test_id)
      assert length(tests) == 1

      mock = hd(tests)
      conditions = Map.values(mock.conditions)

      assert Enum.any?(conditions, fn c ->
               c["type"] == "header" and
                 c["field"] == "ALTERNERA-PROXY-TEST-SEQ" and
                 c["value"] == "1"
             end)
    end

    test "filters illegal response headers (transfer-encoding, content-length)", %{
      tenant: tenant
    } do
      test_id = "auto-create-headers-#{System.unique_integer([:positive])}"

      TestServer.add("/auto-create-headers",
        via: :get,
        to: fn conn ->
          conn
          |> Plug.Conn.put_resp_header("x-custom", "keep-me")
          |> Plug.Conn.send_resp(200, "response")
        end
      )

      url = TestServer.url("/auto-create-headers")

      SystemTestHelper.make_proxy_request(
        to: url,
        headers: [
          {"ALTERNERA-PROXY-TEST-ID", test_id},
          {"ALTERNERA-PROXY-TEST-CREATE", "true"}
        ]
      )

      wait_for_auto_mock()

      tests = find_tests_by_test_id_header(tenant.id, test_id)
      assert length(tests) == 1

      mock = hd(tests)
      # transfer-encoding and content-length should be filtered out
      refute Map.has_key?(mock.response_headers, "transfer-encoding")
      refute Map.has_key?(mock.response_headers, "content-length")
    end
  end

  # ── Mock + Spy Combined Creation Tests ────────────────────────────────

  describe "auto-create mock and spy via spy_url filter" do
    test "creates both mock and spy when ALTERNERA-PROXY-TEST-CREATE=mock,spy with SPY-URL filter",
         %{tenant: tenant} do
      test_id = "auto-create-both-#{System.unique_integer([:positive])}"

      # Two different paths: one should become a spy (matches spy_url), one a mock (doesn't match)
      TestServer.add("/api/data",
        via: :get,
        to: fn conn ->
          conn
          |> Plug.Conn.put_resp_content_type("application/json")
          |> Plug.Conn.send_resp(200, ~s({"type": "data"}))
        end
      )

      TestServer.add("/internal/metrics",
        via: :get,
        to: fn conn ->
          conn
          |> Plug.Conn.put_resp_content_type("application/json")
          |> Plug.Conn.send_resp(200, ~s({"type": "metrics"}))
        end
      )

      spy_url = TestServer.url("/api/data")
      mock_url = TestServer.url("/internal/metrics")

      # Request 1: URL matches spy_url filter → should create a spy
      SystemTestHelper.make_proxy_request(
        to: spy_url,
        headers: [
          {"ALTERNERA-PROXY-TEST-ID", test_id},
          {"ALTERNERA-PROXY-TEST-CREATE", "mock,spy"},
          {"ALTERNERA-PROXY-TEST-SPY-URL", "/api/"}
        ]
      )

      wait_for_auto_mock()

      # Request 2: URL does NOT match spy_url filter → should create a mock
      SystemTestHelper.make_proxy_request(
        to: mock_url,
        headers: [
          {"ALTERNERA-PROXY-TEST-ID", test_id},
          {"ALTERNERA-PROXY-TEST-CREATE", "mock,spy"},
          {"ALTERNERA-PROXY-TEST-SPY-URL", "/api/"}
        ]
      )

      wait_for_auto_mock()

      tests = find_tests_by_test_id_header(tenant.id, test_id)
      assert length(tests) == 2, "Expected both mock and spy to be created, got #{length(tests)}"

      types = Enum.map(tests, & &1.type) |> Enum.sort()
      assert types == [:mock, :spy]

      spy = Enum.find(tests, &(&1.type == :spy))
      assert spy.assertions != nil
      assert spy.assertions != %{}

      mock = Enum.find(tests, &(&1.type == :mock))
      assert mock.status_code == 200
    end

    test "idempotent: does not duplicate mock or spy on repeated create with mock,spy", %{
      tenant: tenant
    } do
      test_id = "auto-create-both-idempotent-#{System.unique_integer([:positive])}"

      TestServer.add("/api/idempotent",
        via: :get,
        to: fn conn ->
          conn
          |> Plug.Conn.put_resp_content_type("application/json")
          |> Plug.Conn.send_resp(200, ~s({"ok": true}))
        end
      )

      url = TestServer.url("/api/idempotent")

      # First request → creates spy (matches spy_url)
      SystemTestHelper.make_proxy_request(
        to: url,
        headers: [
          {"ALTERNERA-PROXY-TEST-ID", test_id},
          {"ALTERNERA-PROXY-TEST-CREATE", "mock,spy"},
          {"ALTERNERA-PROXY-TEST-SPY-URL", "/api/"}
        ]
      )

      wait_for_auto_mock()

      tests = find_tests_by_test_id_header(tenant.id, test_id)
      assert length(tests) == 1
      assert hd(tests).type == :spy

      # Second request with same URL → should NOT create a duplicate spy
      TestServer.add("/api/idempotent",
        via: :get,
        to: fn conn ->
          conn
          |> Plug.Conn.put_resp_content_type("application/json")
          |> Plug.Conn.send_resp(200, ~s({"ok": true}))
        end
      )

      url2 = TestServer.url("/api/idempotent")

      SystemTestHelper.make_proxy_request(
        to: url2,
        headers: [
          {"ALTERNERA-PROXY-TEST-ID", test_id},
          {"ALTERNERA-PROXY-TEST-CREATE", "mock,spy"},
          {"ALTERNERA-PROXY-TEST-SPY-URL", "/api/"}
        ]
      )

      wait_for_auto_mock()

      tests = find_tests_by_test_id_header(tenant.id, test_id)
      assert length(tests) == 1, "Expected no duplicate, got #{length(tests)} tests"
    end
  end

  # ── URL Filter Tests ─────────────────────────────────────────────────

  describe "auto-create with URL filters" do
    test "skips creation when URL matches exclude filter", %{tenant: tenant} do
      test_id = "auto-exclude-#{System.unique_integer([:positive])}"

      TestServer.add("/auto-exclude-health",
        via: :get,
        to: fn conn ->
          Plug.Conn.send_resp(conn, 200, "healthy")
        end
      )

      url = TestServer.url("/auto-exclude-health")

      SystemTestHelper.make_proxy_request(
        to: url,
        headers: [
          {"ALTERNERA-PROXY-TEST-ID", test_id},
          {"ALTERNERA-PROXY-TEST-CREATE", "true"},
          {"ALTERNERA-PROXY-TEST-CREATE-EXCLUDE-URL", "health"}
        ]
      )

      wait_for_auto_mock()

      tests = find_tests_by_test_id_header(tenant.id, test_id)
      assert tests == []
    end

    test "skips creation when URL doesn't match include filter", %{tenant: tenant} do
      test_id = "auto-include-#{System.unique_integer([:positive])}"

      TestServer.add("/auto-include-other",
        via: :get,
        to: fn conn ->
          Plug.Conn.send_resp(conn, 200, "other")
        end
      )

      url = TestServer.url("/auto-include-other")

      SystemTestHelper.make_proxy_request(
        to: url,
        headers: [
          {"ALTERNERA-PROXY-TEST-ID", test_id},
          {"ALTERNERA-PROXY-TEST-CREATE", "true"},
          {"ALTERNERA-PROXY-TEST-CREATE-INCLUDE-URL", "/api/users"}
        ]
      )

      wait_for_auto_mock()

      tests = find_tests_by_test_id_header(tenant.id, test_id)
      assert tests == []
    end
  end

  # ── Auto-Delete Tests ────────────────────────────────────────────────

  describe "auto-delete via proxy headers" do
    test "deletes mocks matching the test ID when ALTERNERA-PROXY-TEST-DELETE header is sent", %{
      tenant: tenant
    } do
      test_id = "auto-delete-#{System.unique_integer([:positive])}"

      # First create a mock
      TestServer.add("/auto-delete-target",
        via: :get,
        to: fn conn ->
          Plug.Conn.send_resp(conn, 200, "to be deleted")
        end
      )

      url = TestServer.url("/auto-delete-target")

      SystemTestHelper.make_proxy_request(
        to: url,
        headers: [
          {"ALTERNERA-PROXY-TEST-ID", test_id},
          {"ALTERNERA-PROXY-TEST-CREATE", "true"}
        ]
      )

      wait_for_auto_mock()

      # Verify it was created
      tests = find_tests_by_test_id_header(tenant.id, test_id)
      assert length(tests) == 1

      # Now delete it via header - need a fresh route for the delete request
      TestServer.add("/auto-delete-trigger",
        via: :get,
        to: fn conn ->
          Plug.Conn.send_resp(conn, 200, "trigger delete")
        end
      )

      delete_url = TestServer.url("/auto-delete-trigger")

      SystemTestHelper.make_proxy_request(
        to: delete_url,
        headers: [
          {"ALTERNERA-PROXY-TEST-ID", test_id},
          {"ALTERNERA-PROXY-TEST-DELETE", "true"}
        ]
      )

      wait_for_auto_mock()

      # Verify it was deleted
      tests = find_tests_by_test_id_header(tenant.id, test_id)
      assert tests == []
    end
  end

  # ── Auto-Update Tests ───────────────────────────────────────────────

  describe "auto-update via proxy headers" do
    test "updates mock response data when ALTERNERA-PROXY-TEST-UPDATE header is sent", %{
      tenant: tenant
    } do
      test_id = "auto-update-#{System.unique_integer([:positive])}"

      # Create the initial mock
      TestServer.add("/auto-update-target",
        via: :get,
        to: fn conn ->
          conn
          |> Plug.Conn.put_resp_content_type("application/json")
          |> Plug.Conn.send_resp(200, ~s({"version": 1}))
        end
      )

      url = TestServer.url("/auto-update-target")

      SystemTestHelper.make_proxy_request(
        to: url,
        headers: [
          {"ALTERNERA-PROXY-TEST-ID", test_id},
          {"ALTERNERA-PROXY-TEST-CREATE", "true"}
        ]
      )

      wait_for_auto_mock()

      # Verify initial creation
      tests = find_tests_by_test_id_header(tenant.id, test_id)
      assert length(tests) == 1
      original = hd(tests)
      assert original.response_text_body =~ "version"

      # Now update the response via a new TestServer route with updated response
      TestServer.add("/auto-update-target",
        via: :get,
        to: fn conn ->
          conn
          |> Plug.Conn.put_resp_content_type("application/json")
          |> Plug.Conn.send_resp(200, ~s({"version": 2, "updated": true}))
        end
      )

      url2 = TestServer.url("/auto-update-target")

      SystemTestHelper.make_proxy_request(
        to: url2,
        headers: [
          {"ALTERNERA-PROXY-TEST-ID", test_id},
          {"ALTERNERA-PROXY-TEST-UPDATE", "true"}
        ]
      )

      wait_for_auto_mock()

      # Verify the response was updated
      tests = find_tests_by_test_id_header(tenant.id, test_id)
      assert length(tests) == 1
      updated = hd(tests)
      assert updated.response_text_body =~ "version"
      assert updated.response_text_body =~ "updated"
    end
  end

  # ── Idempotency Tests ───────────────────────────────────────────────

  describe "idempotent create" do
    test "does not create duplicate mocks for the same request pattern", %{tenant: tenant} do
      test_id = "auto-idempotent-#{System.unique_integer([:positive])}"

      TestServer.add("/auto-idempotent",
        via: :get,
        to: fn conn ->
          Plug.Conn.send_resp(conn, 200, "idempotent response")
        end
      )

      url = TestServer.url("/auto-idempotent")

      # First create
      SystemTestHelper.make_proxy_request(
        to: url,
        headers: [
          {"ALTERNERA-PROXY-TEST-ID", test_id},
          {"ALTERNERA-PROXY-TEST-CREATE", "true"}
        ]
      )

      wait_for_auto_mock()

      tests_after_first = find_tests_by_test_id_header(tenant.id, test_id)
      assert length(tests_after_first) == 1

      # Second create (should be idempotent — same endpoint, same test ID)
      TestServer.add("/auto-idempotent",
        via: :get,
        to: fn conn ->
          Plug.Conn.send_resp(conn, 200, "idempotent response")
        end
      )

      url2 = TestServer.url("/auto-idempotent")

      SystemTestHelper.make_proxy_request(
        to: url2,
        headers: [
          {"ALTERNERA-PROXY-TEST-ID", test_id},
          {"ALTERNERA-PROXY-TEST-CREATE", "true"}
        ]
      )

      wait_for_auto_mock()

      tests_after_second = find_tests_by_test_id_header(tenant.id, test_id)
      assert length(tests_after_second) == 1
    end
  end

  # ── Disabled Settings Tests ─────────────────────────────────────────

  describe "disabled auto-mock settings" do
    setup %{tenant: tenant} do
      on_exit(fn ->
        # Re-enable all auto-mock settings after each test
        update_tenant_auto_mock_settings(tenant.id, %{
          auto_mock_create_enabled: true,
          auto_mock_update_enabled: true,
          auto_mock_delete_enabled: true
        })
      end)

      :ok
    end

    test "does not create mock when auto_mock_create_enabled is false", %{tenant: tenant} do
      update_tenant_auto_mock_settings(tenant.id, %{auto_mock_create_enabled: false})

      test_id = "disabled-create-#{System.unique_integer([:positive])}"

      TestServer.add("/disabled-create",
        via: :get,
        to: fn conn ->
          Plug.Conn.send_resp(conn, 200, ~s({"should_not": "create"}))
        end
      )

      url = TestServer.url("/disabled-create")

      {response, _req_id} =
        SystemTestHelper.make_proxy_request(
          to: url,
          headers: [
            {"ALTERNERA-PROXY-TEST-ID", test_id},
            {"ALTERNERA-PROXY-TEST-CREATE", "true"}
          ]
        )

      # Proxy should still forward the request
      assert response.status == 200

      wait_for_auto_mock()

      # No mock should be created
      tests = find_tests_by_test_id_header(tenant.id, test_id)
      assert tests == []
    end

    test "does not update mock when auto_mock_update_enabled is false", %{tenant: tenant} do
      test_id = "disabled-update-#{System.unique_integer([:positive])}"

      # First, create a mock (with create enabled)
      TestServer.add("/disabled-update",
        via: :get,
        to: fn conn ->
          conn
          |> Plug.Conn.put_resp_content_type("application/json")
          |> Plug.Conn.send_resp(200, ~s({"version": 1}))
        end
      )

      url = TestServer.url("/disabled-update")

      SystemTestHelper.make_proxy_request(
        to: url,
        headers: [
          {"ALTERNERA-PROXY-TEST-ID", test_id},
          {"ALTERNERA-PROXY-TEST-CREATE", "true"}
        ]
      )

      wait_for_auto_mock()

      tests = find_tests_by_test_id_header(tenant.id, test_id)
      assert length(tests) == 1
      original = hd(tests)
      assert original.response_text_body =~ "version"

      # Disable updates
      update_tenant_auto_mock_settings(tenant.id, %{auto_mock_update_enabled: false})

      # Try to update with new response
      TestServer.add("/disabled-update",
        via: :get,
        to: fn conn ->
          conn
          |> Plug.Conn.put_resp_content_type("application/json")
          |> Plug.Conn.send_resp(200, ~s({"version": 2, "updated": true}))
        end
      )

      url2 = TestServer.url("/disabled-update")

      SystemTestHelper.make_proxy_request(
        to: url2,
        headers: [
          {"ALTERNERA-PROXY-TEST-ID", test_id},
          {"ALTERNERA-PROXY-TEST-UPDATE", "true"}
        ]
      )

      wait_for_auto_mock()

      # Mock should NOT have been updated
      tests = find_tests_by_test_id_header(tenant.id, test_id)
      assert length(tests) == 1
      unchanged = hd(tests)
      assert unchanged.response_text_body =~ "version"
      refute unchanged.response_text_body =~ "updated"
    end

    test "does not delete mock when auto_mock_delete_enabled is false", %{tenant: tenant} do
      test_id = "disabled-delete-#{System.unique_integer([:positive])}"

      # First, create a mock
      TestServer.add("/disabled-delete",
        via: :get,
        to: fn conn ->
          Plug.Conn.send_resp(conn, 200, ~s({"deletable": true}))
        end
      )

      url = TestServer.url("/disabled-delete")

      SystemTestHelper.make_proxy_request(
        to: url,
        headers: [
          {"ALTERNERA-PROXY-TEST-ID", test_id},
          {"ALTERNERA-PROXY-TEST-CREATE", "true"}
        ]
      )

      wait_for_auto_mock()

      tests = find_tests_by_test_id_header(tenant.id, test_id)
      assert length(tests) == 1

      # Disable deletes
      update_tenant_auto_mock_settings(tenant.id, %{auto_mock_delete_enabled: false})

      # Try to delete
      TestServer.add("/disabled-delete-trigger",
        via: :get,
        to: fn conn ->
          Plug.Conn.send_resp(conn, 200, "ok")
        end
      )

      url2 = TestServer.url("/disabled-delete-trigger")

      SystemTestHelper.make_proxy_request(
        to: url2,
        headers: [
          {"ALTERNERA-PROXY-TEST-ID", test_id},
          {"ALTERNERA-PROXY-TEST-DELETE", "true"}
        ]
      )

      wait_for_auto_mock()

      # Mock should NOT have been deleted
      tests = find_tests_by_test_id_header(tenant.id, test_id)
      assert length(tests) == 1
    end
  end

  # ── Private Helpers ─────────────────────────────────────────────────

  defp update_tenant_auto_mock_settings(tenant_id, settings) do
    api_key = SystemTestHelper.get_system_test_api_key()
    url = "http://localhost:#{System.get_env("PHOENIX_PORT", "4000")}/api/system/tenants/#{tenant_id}"

    body = Map.new(settings, fn {k, v} -> {to_string(k), v} end)

    headers = [
      {"authorization", "Bearer #{api_key}"},
      {"content-type", "application/json"}
    ]

    case Req.patch(url, json: body, headers: headers) do
      {:ok, %{status: 200}} ->
        # Give the server time to propagate cache update
        Process.sleep(300)
        :ok

      {:ok, %{status: status, body: resp_body}} ->
        raise "Failed to update tenant settings: status=#{status}, body=#{inspect(resp_body)}"

      {:error, error} ->
        raise "Failed to update tenant settings: #{inspect(error)}"
    end
  end
end

ExUnit.run()
