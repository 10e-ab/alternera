defmodule AlterneraProxy.Testing.TestIdStalenessGateTest do
  @moduledoc """
  The staleness relevance gate (`RequestIdentity`) reads a mock's
  `ALTERNERA-PROXY-TEST-ID` condition the same way however the mock came to
  be: live traffic without a test id passes it, traffic addressed to another
  id does not. Nothing a mock goes through later — a header-driven UPDATE,
  an MCP `update_test` that rewrites the conditions, an export/import round
  trip — changes that verdict.

  Earlier versions stamped a minted id's condition `"generated" => true` and
  enforced an adopted id as written, which left header-created mocks without
  live samples and let the stamp be lost or kept by accident.
  """
  use AlterneraProxy.DataCase, async: true

  import AlterneraProxy.TestHelpers

  alias AlterneraProxy.ExportImport.{Exporter, Importer}
  alias AlterneraProxy.Mcp.TestingTools
  alias AlterneraProxy.Testing.{AutoMockCreator, RequestIdentity, TestFromExchange, TestIdHeader}
  alias AlterneraProxy.Testing.Test, as: TestResource

  @url "https://api.example.com/users/123"
  @test_id "cart-42"
  @id_less %{"host" => "api.example.com"}
  @with_id Map.put(@id_less, "ALTERNERA-PROXY-TEST-ID", @test_id)

  setup do
    {:ok, tenant: create_tenant()}
  end

  defp create_exchange(tenant, request_headers) do
    AlterneraProxy.Proxy.HttpExchange
    |> Ash.Changeset.for_create(:create, %{
      tenant_id: tenant.id,
      method: "GET",
      url: @url,
      status_code: 200,
      request_headers: request_headers,
      response_headers: %{"content-type" => "application/json"},
      response_text_body: ~s({"name":"Alice"}),
      response_content_type: "application/json",
      response_time_us: 50_000,
      client_ip: "127.0.0.1",
      requested_at: DateTime.utc_now()
    })
    |> Ash.create!(authorize?: false, tenant: tenant.id)
  end

  defp reload(test, tenant),
    do: Ash.get!(TestResource, test.id, tenant: tenant.id, authorize?: false)

  defp test_id_condition(test) do
    test.conditions
    |> Map.values()
    |> Enum.find(&TestIdHeader.test_id_header?(&1["field"] || ""))
  end

  # The gate's verdict on live traffic for the mock's URL.
  defp gate(test, request_headers) do
    request =
      RequestIdentity.build_request(
        %{method: "GET", url: @url, request_headers: request_headers, query_params: %{}},
        fn -> nil end
      )

    RequestIdentity.evaluate(test, request, test_body_loader: fn -> nil end)
  end

  # Built the way the create-from-exchange modal and MCP tool build a mock.
  defp mock_from_exchange(tenant, request_headers) do
    params =
      tenant
      |> create_exchange(request_headers)
      |> TestFromExchange.params(:mock, tenant.id, test_id: @test_id)

    TestResource
    |> Ash.Changeset.for_create(:create, params, authorize?: false, tenant: tenant.id)
    |> Ash.create!(authorize?: false, tenant: tenant.id)
    |> reload(tenant)
  end

  defp update_from_header(tenant) do
    exchange = create_exchange(tenant, @with_id)

    AutoMockCreator.update_mock(exchange.id, @test_id, tenant.id,
      request_data: %{
        method: "GET",
        scheme: "https",
        host: "api.example.com",
        path: "/users/123",
        headers: @with_id
      }
    )
  end

  describe "however the id was obtained" do
    test "a minted id: id-less traffic passes, another id does not", %{tenant: tenant} do
      mock = mock_from_exchange(tenant, @id_less)

      assert test_id_condition(mock) == TestIdHeader.condition(@test_id)
      assert {:adoptable, _} = gate(mock, @id_less)
      assert {:adoptable, _} = gate(mock, @with_id)
      assert {:drift, :conditions} = gate(mock, Map.put(@id_less, "alternera-proxy-test-id", "x"))
    end

    test "an adopted id (the source request carried it): the same", %{tenant: tenant} do
      mock = mock_from_exchange(tenant, @with_id)

      assert TestIdHeader.adopted?(mock.source_exchange_snapshot["request_headers"])
      assert test_id_condition(mock) == TestIdHeader.condition(@test_id)
      assert {:adoptable, _} = gate(mock, @id_less)
      assert {:drift, :conditions} = gate(mock, Map.put(@id_less, "alternera-proxy-test-id", "x"))
    end

    test "a header-created mock (ALTERNERA-PROXY-TEST-CREATE, no snapshot): the same",
         %{tenant: tenant} do
      exchange = create_exchange(tenant, @with_id)
      {:ok, mock} = AutoMockCreator.create_test(exchange.id, @test_id, tenant.id)
      mock = reload(mock, tenant)

      assert is_nil(mock.source_exchange_snapshot)
      assert {:adoptable, _} = gate(mock, @id_less)
    end
  end

  describe "nothing later changes the verdict" do
    test "a header-driven UPDATE that carries the id", %{tenant: tenant} do
      mock = mock_from_exchange(tenant, @id_less)

      assert {:ok, _} = update_from_header(tenant)

      updated = reload(mock, tenant)
      assert TestIdHeader.adopted?(updated.source_exchange_snapshot["request_headers"])
      assert {:adoptable, _} = gate(updated, @id_less)
    end

    test "an MCP update_test that rewrites the conditions, stamp or no stamp",
         %{tenant: tenant} do
      mock = mock_from_exchange(tenant, @id_less)

      run_update = fn conditions ->
        TestingTools
        |> Ash.ActionInput.for_action(:update_test, %{test_id: mock.id, conditions: conditions},
          actor: AlterneraProxy.SystemActor.new(),
          tenant: tenant.id
        )
        |> Ash.run_action()
      end

      # A caller that still writes the retired stamp ...
      key =
        mock.conditions |> Enum.find(fn {_k, c} -> c == test_id_condition(mock) end) |> elem(0)

      stamped = put_in(mock.conditions, [key, "generated"], true)
      assert {:ok, _} = run_update.(stamped)
      assert {:adoptable, _} = gate(reload(mock, tenant), @id_less)

      # ... and one that rebuilds the conditions without it.
      assert {:ok, _} = run_update.(mock.conditions)
      assert {:adoptable, _} = gate(reload(mock, tenant), @id_less)
    end

    test "an export/import round trip, which drops the snapshot", %{tenant: tenant} do
      yaml =
        tenant |> mock_from_exchange(@with_id) |> Exporter.export_test() |> Exporter.to_yaml()

      target = create_tenant()

      assert {:ok, %{tests: %{created: 1}}} = Importer.apply_import(yaml, target.id, :create_only)
      assert {:ok, [imported]} = Ash.read(TestResource, authorize?: false, tenant: target.id)

      assert is_nil(imported.source_exchange_snapshot)
      assert {:adoptable, _} = gate(imported, @id_less)
    end
  end
end
