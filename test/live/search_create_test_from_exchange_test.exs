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
    test "creates a spy test", %{conn: conn, user: user, tenant: tenant} do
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

    test "indexes the test-id and SEQ conditions side by side", %{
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

      # Sequentially indexed, so neither condition overwrites the other.
      assert Enum.sort(Map.keys(test_record.conditions)) == ["0", "1", "2", "3"]
      assert test_id_condition(test_record)

      assert Enum.any?(Map.values(test_record.conditions), fn c ->
               c["field"] == "REACTIVE-PROXY-TEST-SEQ" and c["value"] == "9"
             end)
    end

    test "suggests a REACTIVE-PROXY-TEST-ID, like a mock", %{
      conn: conn,
      user: user,
      tenant: tenant
    } do
      exchange = create_exchange(tenant)

      {:ok, view, _html} =
        conn
        |> log_in_user(user)
        |> live(~p"/search")

      view |> render_click("create_assertion", %{"request_id" => exchange.id})

      test_record = find_created_test(tenant)

      assert id = test_id_condition(test_record)
      assert {:ok, _} = Ecto.UUID.cast(id)
      assert test_record.request_headers["REACTIVE-PROXY-TEST-ID"] == id
    end
  end

  describe "adopting the request's own REACTIVE-PROXY-TEST-ID" do
    for {type, event} <- [mock: "create_mock", spy: "create_assertion"] do
      test "a #{type} reuses the id the request sent, case-insensitively", %{
        conn: conn,
        user: user,
        tenant: tenant
      } do
        exchange =
          create_exchange(tenant, %{
            request_headers: %{
              "host" => "api.example.com",
              "Reactive-Proxy-Test-Id" => "checkout-7"
            }
          })

        {:ok, view, _html} =
          conn
          |> log_in_user(user)
          |> live(~p"/search")

        view |> render_click(unquote(event), %{"request_id" => exchange.id})

        test_record = find_created_test(tenant)

        assert test_id_condition(test_record) == "checkout-7"

        # Written back under the casing the client used, so the stored request
        # carries the header once rather than twice.
        assert test_record.request_headers["Reactive-Proxy-Test-Id"] == "checkout-7"
        refute Map.has_key?(test_record.request_headers, "REACTIVE-PROXY-TEST-ID")
      end
    end
  end

  describe "create_probe from exchange" do
    test "creates a runnable probe", %{conn: conn, user: user, tenant: tenant} do
      # Regression: Search never set target_url, which the resource requires for a
      # probe, so this button created nothing and reported "Failed to create".
      exchange = create_exchange(tenant)

      {:ok, view, _html} =
        conn
        |> log_in_user(user)
        |> live(~p"/search")

      view |> render_click("create_probe", %{"request_id" => exchange.id})

      probe = find_created_test(tenant)

      assert probe != nil
      assert probe.type == :probe
      assert probe.target_url == exchange.url
      assert probe.target_method == "GET"
      assert %{"0" => %{"type" => "status_code", "value" => 200}} = probe.assertions
    end
  end

  test "records the source snapshot every staleness check reads", %{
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

    mock = find_created_test(tenant)

    assert mock.source_exchange_snapshot
    assert mock.source_exchange_snapshot_at
  end

  defp test_id_condition(test_record) do
    Enum.find_value(Map.values(test_record.conditions || %{}), fn c ->
      if c["type"] == "header" and String.downcase(c["field"] || "") == "reactive-proxy-test-id",
        do: c["value"]
    end)
  end
end
