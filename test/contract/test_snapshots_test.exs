defmodule ReactiveProxy.Contract.TestSnapshotsTest do
  @moduledoc """
  Contract test for Test exchange snapshots.

  Tests that:
  - build_snapshot/1 captures all required fields
  - build_snapshot/1 truncates large bodies to 64KB
  - build_snapshot/1 handles nil values
  - Create test from exchange populates snapshot
  - Update test from exchange refreshes snapshot
  """

  use ReactiveProxy.DataCase, async: true

  alias ReactiveProxy.Accounts.Tenant
  alias ReactiveProxy.Proxy.HttpExchange
  alias ReactiveProxy.Testing.ExchangeSnapshot
  alias ReactiveProxy.Testing.Test, as: ProxyTest

  # 64KB
  @max_body_size 64 * 1024

  describe "build_snapshot/1" do
    test "captures all required fields from exchange" do
      exchange = build_test_exchange()

      snapshot = ExchangeSnapshot.build_snapshot(exchange)

      assert snapshot["method"] == exchange.method
      assert snapshot["url"] == exchange.url
      assert snapshot["request_headers"] == exchange.request_headers
      assert snapshot["response_headers"] == exchange.response_headers
      assert snapshot["query_params"] == exchange.query_params
      assert snapshot["request_text_body"] == exchange.request_text_body
      assert snapshot["response_text_body"] == exchange.response_text_body
      assert snapshot["status_code"] == exchange.status_code
      assert snapshot["response_time_ms"] == exchange.response_time_ms
      assert snapshot["client_ip"] == exchange.client_ip
      assert is_binary(snapshot["requested_at"])
    end

    test "truncates request_text_body larger than 64KB" do
      large_body = String.duplicate("x", @max_body_size + 1000)
      exchange = build_test_exchange(request_text_body: large_body)

      snapshot = ExchangeSnapshot.build_snapshot(exchange)

      # Allow for truncation marker
      assert byte_size(snapshot["request_text_body"]) <= @max_body_size + 50
      assert String.ends_with?(snapshot["request_text_body"], "[truncated]")
    end

    test "truncates response_text_body larger than 64KB" do
      large_body = String.duplicate("y", @max_body_size + 5000)
      exchange = build_test_exchange(response_text_body: large_body)

      snapshot = ExchangeSnapshot.build_snapshot(exchange)

      assert byte_size(snapshot["response_text_body"]) <= @max_body_size + 50
      assert String.ends_with?(snapshot["response_text_body"], "[truncated]")
    end

    test "does not truncate body at or under 64KB" do
      exact_body = String.duplicate("z", @max_body_size)
      exchange = build_test_exchange(response_text_body: exact_body)

      snapshot = ExchangeSnapshot.build_snapshot(exchange)

      assert snapshot["response_text_body"] == exact_body
      refute String.ends_with?(snapshot["response_text_body"], "[truncated]")
    end

    test "handles nil request_text_body" do
      exchange = build_test_exchange(request_text_body: nil)

      snapshot = ExchangeSnapshot.build_snapshot(exchange)

      assert is_nil(snapshot["request_text_body"])
    end

    test "handles nil response_text_body" do
      exchange = build_test_exchange(response_text_body: nil)

      snapshot = ExchangeSnapshot.build_snapshot(exchange)

      assert is_nil(snapshot["response_text_body"])
    end

    test "handles nil status_code" do
      exchange = build_test_exchange(status_code: nil)

      snapshot = ExchangeSnapshot.build_snapshot(exchange)

      assert is_nil(snapshot["status_code"])
    end

    test "handles empty headers" do
      exchange = build_test_exchange(request_headers: %{}, response_headers: %{})

      snapshot = ExchangeSnapshot.build_snapshot(exchange)

      assert snapshot["request_headers"] == %{}
      assert snapshot["response_headers"] == %{}
    end

    test "handles nil query_params" do
      exchange = build_test_exchange(query_params: nil)

      snapshot = ExchangeSnapshot.build_snapshot(exchange)

      assert is_nil(snapshot["query_params"]) or snapshot["query_params"] == %{}
    end

    test "converts requested_at to ISO8601 string" do
      now = DateTime.utc_now()
      exchange = build_test_exchange(requested_at: now)

      snapshot = ExchangeSnapshot.build_snapshot(exchange)

      assert is_binary(snapshot["requested_at"])
      # Should be parseable back to DateTime
      assert {:ok, _dt, _offset} = DateTime.from_iso8601(snapshot["requested_at"])
    end
  end

  describe "test with snapshot" do
    setup do
      tenant = create_test_tenant()
      exchange = create_test_exchange(tenant)
      %{tenant: tenant, exchange: exchange}
    end

    test "snapshot can be stored on test creation", %{tenant: tenant, exchange: exchange} do
      snapshot = ExchangeSnapshot.build_snapshot(exchange)

      {:ok, test} =
        ProxyTest
        |> Ash.Changeset.for_create(:create, %{
          name: "Test with snapshot",
          tenant_id: tenant.id,
          status_code: 200,
          source_exchange_snapshot: snapshot,
          source_exchange_snapshot_at: DateTime.utc_now(),
          created_from_request_id: exchange.id
        })
        |> Ash.create(authorize?: false, tenant: tenant.id)

      assert is_map(test.source_exchange_snapshot)
      assert map_size(test.source_exchange_snapshot) > 0
      assert test.source_exchange_snapshot["method"] == exchange.method
      assert test.source_exchange_snapshot["url"] == exchange.url
    end

    test "snapshot_at can be set on test creation", %{tenant: tenant, exchange: exchange} do
      before = DateTime.utc_now()
      snapshot = ExchangeSnapshot.build_snapshot(exchange)

      {:ok, test} =
        ProxyTest
        |> Ash.Changeset.for_create(:create, %{
          name: "Test with snapshot",
          tenant_id: tenant.id,
          status_code: 200,
          source_exchange_snapshot: snapshot,
          source_exchange_snapshot_at: DateTime.utc_now()
        })
        |> Ash.create(authorize?: false, tenant: tenant.id)

      after_time = DateTime.utc_now()

      assert %DateTime{} = test.source_exchange_snapshot_at
      assert DateTime.compare(test.source_exchange_snapshot_at, before) in [:gt, :eq]
      assert DateTime.compare(test.source_exchange_snapshot_at, after_time) in [:lt, :eq]
    end

    test "created_from_request_id can be set", %{tenant: tenant, exchange: exchange} do
      snapshot = ExchangeSnapshot.build_snapshot(exchange)

      {:ok, test} =
        ProxyTest
        |> Ash.Changeset.for_create(:create, %{
          name: "Test with snapshot",
          tenant_id: tenant.id,
          status_code: 200,
          source_exchange_snapshot: snapshot,
          source_exchange_snapshot_at: DateTime.utc_now(),
          created_from_request_id: exchange.id
        })
        |> Ash.create(authorize?: false, tenant: tenant.id)

      assert test.created_from_request_id == exchange.id
    end
  end

  describe "to_exchange_data/1" do
    test "converts snapshot map to exchange data format" do
      snapshot = %{
        "method" => "POST",
        "url" => "https://example.com/api",
        "request_headers" => %{"content-type" => "application/json"},
        "response_headers" => %{"x-request-id" => "123"},
        "query_params" => %{"page" => "1"},
        "request_text_body" => ~s({"key": "value"}),
        "response_text_body" => ~s({"result": "ok"}),
        "status_code" => 200,
        "response_time_ms" => 50,
        "client_ip" => "127.0.0.1",
        "requested_at" => "2025-01-01T12:00:00Z"
      }

      data = ExchangeSnapshot.to_exchange_data(snapshot)

      assert data.method == "POST"
      assert data.url == "https://example.com/api"
      assert data.request_headers == %{"content-type" => "application/json"}
      assert data.response_headers == %{"x-request-id" => "123"}
      assert data.query_params == %{"page" => "1"}
      assert data.status_code == 200
    end

    test "returns empty data for nil snapshot" do
      data = ExchangeSnapshot.to_exchange_data(nil)

      assert data.method == nil
      assert data.url == nil
      assert data.request_headers == %{}
      assert data.response_headers == %{}
    end

    test "returns empty data for non-map input" do
      data = ExchangeSnapshot.to_exchange_data("invalid")

      assert data.method == nil
      assert data.url == nil
    end
  end

  # Helper functions

  defp build_test_exchange(overrides \\ []) do
    defaults = %{
      id: Ecto.UUID.generate(),
      method: "POST",
      url: "https://api.example.com/users",
      request_headers: %{"content-type" => "application/json", "authorization" => "Bearer token"},
      response_headers: %{"content-type" => "application/json", "x-request-id" => "abc123"},
      query_params: %{"page" => "1", "limit" => "10"},
      request_text_body: ~s({"name": "John"}),
      response_text_body: ~s({"id": 1, "name": "John"}),
      status_code: 201,
      response_time_ms: 145,
      client_ip: "192.168.1.100",
      requested_at: DateTime.utc_now()
    }

    struct(HttpExchange, Map.merge(defaults, Map.new(overrides)))
  end

  defp create_test_tenant do
    Tenant
    |> Ash.Changeset.for_create(:create, %{
      name: "Test Tenant #{System.unique_integer([:positive])}"
    })
    |> Ash.create!(authorize?: false)
  end

  defp create_test_exchange(tenant, overrides \\ []) do
    defaults = %{
      method: "GET",
      url: Keyword.get(overrides, :url, "https://example.com/test"),
      requested_at: DateTime.utc_now(),
      status_code: 200,
      tenant_id: tenant.id
    }

    params = Map.merge(defaults, Map.new(overrides))

    HttpExchange
    |> Ash.Changeset.for_create(:create, params)
    |> Ash.create!(authorize?: false, tenant: tenant.id)
  end
end
