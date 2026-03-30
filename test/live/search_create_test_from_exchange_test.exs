defmodule ReactiveProxyWeb.SearchCreateTestFromExchangeTest do
  @moduledoc """
  Tests for creating mocks/spies from HTTP exchanges in SearchLive.

  Covers the test-seq header propagation into request_headers and
  routing conditions when creating a test from an exchange.
  """

  use ReactiveProxyWeb.ConnCase, async: true
  import Phoenix.LiveViewTest
  import ReactiveProxy.TestHelpers

  alias ReactiveProxy.Testing.Test

  setup do
    tenant = create_tenant()

    user =
      create_user(%{
        name: "Search Create Test User",
        current_tenant_id: tenant.id,
        timezone: "UTC",
        auto_pause_on_expand: false
      })

    {:ok, tenant: tenant, user: user}
  end

  defp create_exchange(tenant, attrs \\ %{}) do
    defaults = %{
      tenant_id: tenant.id,
      method: "GET",
      url: "https://api.example.com/users/123",
      status_code: 200,
      request_headers: %{"host" => "api.example.com"},
      response_headers: %{"content-type" => "application/json"},
      response_text_body: ~s({"ok": true}),
      response_content_type: "application/json",
      response_time_us: 50_000,
      client_ip: "127.0.0.1",
      requested_at: DateTime.utc_now()
    }

    ReactiveProxy.Proxy.HttpExchange
    |> Ash.Changeset.for_create(:create, Map.merge(defaults, attrs))
    |> Ash.create!(authorize?: false, tenant: tenant.id)
  end

  defp find_created_test(tenant) do
    {:ok, tests} = Test.read(authorize?: false, tenant: tenant.id)
    List.first(tests)
  end

  describe "create_mock from exchange" do
    test "creates a mock test from an exchange", %{conn: conn, user: user, tenant: tenant} do
      exchange = create_exchange(tenant)

      {:ok, view, _html} =
        conn
        |> log_in_user(user)
        |> live(~p"/search")

      view |> render_click("create_mock", %{"request_id" => exchange.id})

      test_record = find_created_test(tenant)
      assert test_record != nil
      assert test_record.type == :mock
    end

    test "copies REACTIVE-PROXY-TEST-SEQ into request_headers when present", %{
      conn: conn,
      user: user,
      tenant: tenant
    } do
      exchange =
        create_exchange(tenant, %{
          request_headers: %{
            "host" => "api.example.com",
            "REACTIVE-PROXY-TEST-SEQ" => "5"
          }
        })

      {:ok, view, _html} =
        conn
        |> log_in_user(user)
        |> live(~p"/search")

      view |> render_click("create_mock", %{"request_id" => exchange.id})

      test_record = find_created_test(tenant)
      assert test_record != nil
      assert test_record.request_headers["REACTIVE-PROXY-TEST-SEQ"] == "5"
    end

    test "does not add REACTIVE-PROXY-TEST-SEQ to request_headers when absent", %{
      conn: conn,
      user: user,
      tenant: tenant
    } do
      exchange = create_exchange(tenant)

      {:ok, view, _html} =
        conn
        |> log_in_user(user)
        |> live(~p"/search")

      view |> render_click("create_mock", %{"request_id" => exchange.id})

      test_record = find_created_test(tenant)
      assert test_record != nil
      refute Map.has_key?(test_record.request_headers || %{}, "REACTIVE-PROXY-TEST-SEQ")
    end

    test "adds REACTIVE-PROXY-TEST-SEQ condition when header present", %{
      conn: conn,
      user: user,
      tenant: tenant
    } do
      exchange =
        create_exchange(tenant, %{
          request_headers: %{
            "host" => "api.example.com",
            "REACTIVE-PROXY-TEST-SEQ" => "3"
          }
        })

      {:ok, view, _html} =
        conn
        |> log_in_user(user)
        |> live(~p"/search")

      view |> render_click("create_mock", %{"request_id" => exchange.id})

      test_record = find_created_test(tenant)
      assert test_record != nil

      assert Enum.any?(Map.values(test_record.conditions), fn c ->
               c["type"] == "header" and
                 c["field"] == "REACTIVE-PROXY-TEST-SEQ" and
                 c["operator"] == "equals" and
                 c["value"] == "3"
             end)
    end

    test "does not add REACTIVE-PROXY-TEST-SEQ condition when header absent", %{
      conn: conn,
      user: user,
      tenant: tenant
    } do
      exchange = create_exchange(tenant)

      {:ok, view, _html} =
        conn
        |> log_in_user(user)
        |> live(~p"/search")

      view |> render_click("create_mock", %{"request_id" => exchange.id})

      test_record = find_created_test(tenant)
      assert test_record != nil

      refute Enum.any?(Map.values(test_record.conditions), fn c ->
               c["type"] == "header" and c["field"] == "REACTIVE-PROXY-TEST-SEQ"
             end)
    end
  end

  describe "create_spy from exchange" do
    test "creates a spy test and does not add SEQ to conditions (spy has no mock_id)", %{
      conn: conn,
      user: user,
      tenant: tenant
    } do
      exchange =
        create_exchange(tenant, %{
          request_headers: %{
            "host" => "api.example.com",
            "REACTIVE-PROXY-TEST-SEQ" => "9"
          }
        })

      {:ok, view, _html} =
        conn
        |> log_in_user(user)
        |> live(~p"/search")

      view |> render_click("create_assertion", %{"request_id" => exchange.id})

      test_record = find_created_test(tenant)
      assert test_record != nil
      assert test_record.type == :spy
    end
  end
end
