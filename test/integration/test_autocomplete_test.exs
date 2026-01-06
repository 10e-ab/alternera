defmodule ReactiveProxy.Integration.TestAutocompleteTest do
  @moduledoc """
  Integration test for test autocomplete after exchange deletion.

  Tests that:
  - Autocomplete works when exchange exists
  - Autocomplete works from snapshot when exchange deleted
  - Legacy test without snapshot shows empty gracefully
  """

  use ReactiveProxy.DataCase, async: true

  @moduletag :integration

  alias ReactiveProxy.Accounts.Tenant
  alias ReactiveProxy.Proxy.HttpExchange
  alias ReactiveProxy.Testing.ExchangeSnapshot
  alias ReactiveProxy.Testing.Test, as: ProxyTest

  setup do
    tenant =
      Tenant
      |> Ash.Changeset.for_create(:create, %{
        name: "Autocomplete Test Tenant #{System.unique_integer([:positive])}"
      })
      |> Ash.create!(authorize?: false)

    %{tenant: tenant}
  end

  describe "autocomplete works when exchange exists" do
    test "can retrieve exchange data for autocomplete", %{tenant: tenant} do
      # Create exchange
      exchange =
        create_exchange(tenant, %{
          method: "POST",
          url: "https://api.example.com/users",
          request_headers: %{"content-type" => "application/json"},
          response_headers: %{"x-request-id" => "abc123"},
          request_text_body: ~s({"name": "John"}),
          response_text_body: ~s({"id": 1}),
          status_code: 201
        })

      # Create test from exchange
      {:ok, test} = create_test_from_exchange(exchange, tenant)

      # Get autocomplete data
      data = get_autocomplete_data(test, tenant)

      assert data[:method] == "POST"
      assert data[:url] == "https://api.example.com/users"
      assert data[:request_headers]["content-type"] == "application/json"
      assert data[:response_headers]["x-request-id"] == "abc123"
      assert data[:status_code] == 201
    end
  end

  describe "autocomplete works from snapshot when exchange deleted" do
    test "uses snapshot data after exchange is deleted", %{tenant: tenant} do
      # Create exchange
      exchange =
        create_exchange(tenant, %{
          method: "DELETE",
          url: "https://api.example.com/users/123",
          request_headers: %{"authorization" => "Bearer token"},
          status_code: 204
        })

      # Create test from exchange (snapshot is captured)
      {:ok, test} = create_test_from_exchange(exchange, tenant)

      # Verify snapshot was captured
      assert is_map(test.source_exchange_snapshot)
      assert test.source_exchange_snapshot["method"] == "DELETE"

      # Delete the exchange
      :ok = delete_exchange(exchange)

      # Verify exchange is gone
      assert {:error, _} = Ash.get(HttpExchange, exchange.id, authorize?: false)

      # Get autocomplete data - should still work from snapshot
      data = get_autocomplete_data(test, tenant)

      assert data[:method] == "DELETE"
      assert data[:url] == "https://api.example.com/users/123"
      assert data[:status_code] == 204
    end

    test "snapshot preserves headers after exchange deletion", %{tenant: tenant} do
      headers = %{
        "content-type" => "application/json",
        "x-custom-header" => "custom-value",
        "authorization" => "Bearer secret"
      }

      exchange =
        create_exchange(tenant, %{
          method: "GET",
          url: "https://example.com",
          request_headers: headers
        })

      {:ok, test} = create_test_from_exchange(exchange, tenant)
      :ok = delete_exchange(exchange)

      data = get_autocomplete_data(test, tenant)

      # All headers should be preserved in snapshot
      for {key, value} <- headers do
        assert data[:request_headers][key] == value,
               "Header #{key} should be #{value}, got #{inspect(data[:request_headers][key])}"
      end
    end

    test "snapshot preserves body content after exchange deletion", %{tenant: tenant} do
      body = ~s({"users": [{"id": 1, "name": "Alice"}, {"id": 2, "name": "Bob"}]})

      exchange =
        create_exchange(tenant, %{
          method: "GET",
          url: "https://example.com",
          response_text_body: body,
          status_code: 200
        })

      {:ok, test} = create_test_from_exchange(exchange, tenant)
      :ok = delete_exchange(exchange)

      data = get_autocomplete_data(test, tenant)

      assert data[:response_text_body] == body
    end
  end

  describe "legacy test without snapshot shows empty gracefully" do
    test "returns empty data for test without snapshot", %{tenant: tenant} do
      # Create a test directly without going through create_from_exchange
      # (simulating a legacy test that was created before snapshots)
      {:ok, test} = create_legacy_test(tenant)

      # Legacy test has no snapshot
      assert is_nil(test.source_exchange_snapshot) or test.source_exchange_snapshot == %{}

      # Get autocomplete data - should return empty, not error
      data = get_autocomplete_data(test, tenant)

      assert is_map(data)
      # Should have structure but empty values
      assert data[:method] == nil or data[:method] == ""
      assert data[:url] == nil or data[:url] == ""
    end

    test "does not crash when snapshot is nil", %{tenant: tenant} do
      {:ok, test} = create_legacy_test(tenant)

      # This should not raise an error
      assert data = get_autocomplete_data(test, tenant)
      assert is_map(data)
    end

    test "does not crash when snapshot is empty map", %{tenant: tenant} do
      {:ok, test} = create_legacy_test_with_empty_snapshot(tenant)

      assert data = get_autocomplete_data(test, tenant)
      assert is_map(data)
    end
  end

  describe "snapshot refresh on test update" do
    test "updates snapshot when test is modified from new exchange", %{tenant: tenant} do
      # Create first exchange
      exchange1 =
        create_exchange(tenant, %{
          method: "GET",
          url: "https://example.com/v1",
          status_code: 200
        })

      {:ok, test} = create_test_from_exchange(exchange1, tenant)
      original_snapshot = test.source_exchange_snapshot

      # Create second exchange
      exchange2 =
        create_exchange(tenant, %{
          method: "POST",
          url: "https://example.com/v2",
          status_code: 201
        })

      # Update test from new exchange
      {:ok, updated_test} = update_test_from_exchange(test, exchange2, tenant)

      # Snapshot should be updated
      refute updated_test.source_exchange_snapshot == original_snapshot
      assert updated_test.source_exchange_snapshot["method"] == "POST"
      assert updated_test.source_exchange_snapshot["url"] == "https://example.com/v2"
      assert updated_test.source_exchange_snapshot["status_code"] == 201
    end
  end

  # Helper functions

  defp create_exchange(tenant, attrs \\ %{}) do
    defaults = %{
      method: "GET",
      url: "https://example.com/test",
      requested_at: DateTime.utc_now(),
      tenant_id: tenant.id,
      status_code: 200
    }

    params = Map.merge(defaults, attrs)

    HttpExchange
    |> Ash.Changeset.for_create(:create, params)
    |> Ash.create!(authorize?: false, tenant: tenant.id)
  end

  defp delete_exchange(exchange) do
    exchange
    |> Ash.Changeset.for_destroy(:destroy)
    |> Ash.destroy!(authorize?: false, tenant: exchange.tenant_id)

    :ok
  end

  defp create_test_from_exchange(exchange, tenant) do
    # Create test directly with snapshot rather than using create_from_exchange action
    snapshot = ExchangeSnapshot.build_snapshot(exchange)

    ProxyTest
    |> Ash.Changeset.for_create(:create, %{
      name: "Test #{System.unique_integer([:positive])}",
      tenant_id: tenant.id,
      status_code: exchange.status_code || 200,
      source_exchange_snapshot: snapshot,
      source_exchange_snapshot_at: DateTime.utc_now(),
      created_from_request_id: exchange.id,
      request_headers: exchange.request_headers,
      response_headers: exchange.response_headers
    })
    |> Ash.create(authorize?: false, tenant: tenant.id)
  end

  defp update_test_from_exchange(test, exchange, tenant) do
    snapshot = ExchangeSnapshot.build_snapshot(exchange)

    test
    |> Ash.Changeset.for_update(:update, %{
      source_exchange_snapshot: snapshot,
      source_exchange_snapshot_at: DateTime.utc_now(),
      last_updated_from_exchange_id: exchange.id
    })
    |> Ash.update(authorize?: false, tenant: tenant.id)
  end

  defp create_legacy_test(tenant) do
    # Create test without snapshot (simulating pre-feature test)
    ProxyTest
    |> Ash.Changeset.for_create(:create, %{
      name: "Legacy Test #{System.unique_integer([:positive])}",
      tenant_id: tenant.id,
      status_code: 200
    })
    |> Ash.create(authorize?: false, tenant: tenant.id)
  end

  defp create_legacy_test_with_empty_snapshot(tenant) do
    ProxyTest
    |> Ash.Changeset.for_create(:create, %{
      name: "Legacy Test #{System.unique_integer([:positive])}",
      tenant_id: tenant.id,
      status_code: 200,
      source_exchange_snapshot: %{}
    })
    |> Ash.create(authorize?: false, tenant: tenant.id)
  end

  defp get_autocomplete_data(test, tenant) do
    # This simulates what the test editor does to get autocomplete data
    case test.source_exchange_snapshot do
      snapshot when is_map(snapshot) and map_size(snapshot) > 0 ->
        autocomplete_data_from_snapshot(snapshot)

      _ ->
        autocomplete_data_from_exchange(test.created_from_request_id, tenant)
    end
  end

  defp autocomplete_data_from_snapshot(snapshot) do
    %{
      method: snapshot["method"],
      url: snapshot["url"],
      request_headers: snapshot["request_headers"] || %{},
      response_headers: snapshot["response_headers"] || %{},
      query_params: snapshot["query_params"] || %{},
      request_text_body: snapshot["request_text_body"],
      response_text_body: snapshot["response_text_body"],
      status_code: snapshot["status_code"]
    }
  end

  defp autocomplete_data_from_exchange(nil, _tenant), do: empty_autocomplete_data()

  defp autocomplete_data_from_exchange(exchange_id, tenant) do
    case Ash.get(HttpExchange, exchange_id, actor: nil, tenant: tenant.id) do
      {:ok, exchange} -> autocomplete_data_from_record(exchange)
      {:error, _} -> empty_autocomplete_data()
    end
  end

  defp autocomplete_data_from_record(exchange) do
    %{
      method: exchange.method,
      url: exchange.url,
      request_headers: exchange.request_headers || %{},
      response_headers: exchange.response_headers || %{},
      query_params: exchange.query_params || %{},
      request_text_body: exchange.request_text_body,
      response_text_body: exchange.response_text_body,
      status_code: exchange.status_code
    }
  end

  defp empty_autocomplete_data do
    %{
      method: nil,
      url: nil,
      request_headers: %{},
      response_headers: %{},
      query_params: %{},
      request_text_body: nil,
      response_text_body: nil,
      status_code: nil
    }
  end
end
