defmodule Alternera.Search.CorrelationIdSearchTest do
  @moduledoc """
  The value of the tenant's correlation header (`Proxy.CorrelationHeader`)
  found and shown outside the monitor: the `correlation_id` search field, the
  MCP `search_http_proxy_logs` tool and the JSON:API index. Where the header
  is masked for the reader, a search for it matches nothing and the value is
  shown masked.
  """
  use AlterneraWeb.ConnCase, async: true

  import Alternera.ListFixtures, only: [create_http_exchange: 2]
  import Alternera.TestHelpers, only: [create_tenant: 1, member_with_key: 2]

  alias Alternera.Accounts.ApiKey
  alias Alternera.MaskedSearch
  alias Alternera.MaskingFixtures
  alias Alternera.Mcp.ProxyTools
  alias Alternera.Proxy.ExchangeTrace
  alias Alternera.Proxy.HttpExchange
  alias Alternera.Proxy.TrafficQuery
  alias Alternera.Search.Fields
  alias Alternera.Search.QueryBuilder
  alias Alternera.SettingsCache

  @id "order-4711"

  setup do
    tenant = tenant_masking([])
    %{tenant: tenant, rows: seed(tenant)}
  end

  defp tenant_masking(headers) do
    tenant =
      create_tenant(%{
        correlation_header: "x-correlation-id",
        mask_headers: headers,
        allow_filter_on_masked_data: false
      })

    SettingsCache.update_tenant_settings_sync(tenant.id, tenant)
    tenant
  end

  # The inbound request, the call made for it, another request's, and one
  # that came without the header.
  defp seed(tenant) do
    for {slug, value} <- [inbound: @id, call: @id, other: "order-4712", none: nil], into: %{} do
      headers = if value, do: %{"x-correlation-id" => value}, else: %{}

      {slug,
       create_http_exchange(tenant, %{
         url: "https://api.example.com/#{slug}",
         request_headers: headers,
         correlation_id: value
       })}
    end
  end

  defp slugs(rows),
    do: rows |> Enum.map(&(&1.url |> String.split("/") |> List.last())) |> Enum.sort()

  defp read(query, tenant) do
    query
    |> TrafficQuery.all_history("test assertion: every seeded row")
    |> Ash.read!(authorize?: false, tenant: tenant.id)
    |> slugs()
  end

  defp matching(tenant, base, operator, value, negate \\ false) do
    {:ok, query} =
      QueryBuilder.build_query(base, %{
        "combinator" => "and",
        "conditions" => [
          %{
            "field" => "correlation_id",
            "operator" => operator,
            "value" => value,
            "enabled" => true,
            "not" => negate
          }
        ]
      })

    read(query, tenant)
  end

  describe "the correlation_id search field" do
    test "finds the whole value, and only that", %{tenant: tenant} do
      stored = QueryBuilder.search_stored_values(HttpExchange)

      assert matching(tenant, stored, "eq", @id) == ~w(call inbound)
      assert matching(tenant, stored, "eq", "order") == []
      assert matching(tenant, stored, "not_eq", @id) == ~w(none other)
      assert matching(tenant, stored, "eq", @id, true) == ~w(none other)
    end

    test "offers equality only" do
      assert %{operators: [:eq, :not_eq]} =
               Fields.HttpExchange.supported_fields()["correlation_id"]
    end
  end

  describe "the masking configuration" do
    test "is masked with the header the tenant names" do
      assert MaskedSearch.correlation_masked?(
               MaskedSearch.config(tenant_masking(["X-Correlation-ID"]).id)
             )

      refute MaskedSearch.correlation_masked?(
               MaskedSearch.config(tenant_masking(["authorization"]).id)
             )

      refute MaskedSearch.correlation_masked?(nil)
    end

    # The rows' ids came from "x-correlation-id", which is masked; the
    # setting names another header now, or none.
    test "a row of a masked header the tenant named before matches nothing" do
      for now <- ["x-request-id", nil] do
        tenant = tenant_masking(["X-Correlation-ID"])
        rows = seed(tenant)

        renamed =
          tenant
          |> Ash.Changeset.for_update(:update_recording, %{correlation_header: now})
          |> Ash.update!(authorize?: false)

        SettingsCache.update_tenant_settings_sync(renamed.id, renamed)

        plain =
          create_http_exchange(tenant, %{
            url: "https://api.example.com/plain",
            request_headers: %{"x-request-id" => @id},
            correlation_id: @id
          })

        assert [%{id: id}] = search(tenant, :log_viewer, %{correlation_id: @id})
        assert id == plain.id

        masked = QueryBuilder.gate_masked_search(HttpExchange, tenant.id)
        assert matching(tenant, masked, "eq", @id) == ["plain"]
        assert matching(tenant, masked, "not_eq", @id) == ["none"]

        config = MaskedSearch.config(tenant.id)
        assert MaskedSearch.mask_for_matching(rows.call, config).correlation_id == ""
        assert MaskedSearch.mask_for_matching(plain, config).correlation_id == @id
      end
    end
  end

  describe "MCP search_http_proxy_logs" do
    defp search(tenant, role, args) do
      {:ok, %{logs: logs}} =
        ProxyTools
        |> Ash.ActionInput.for_action(:search_http_proxy_logs, Map.put(args, :hours, 1),
          actor: member_with_key(tenant, role),
          tenant: tenant.id
        )
        |> Ash.run_action()

      logs
    end

    test "finds and returns the value", %{tenant: tenant} do
      logs = search(tenant, :log_viewer, %{correlation_id: @id})
      assert length(logs) == 2
      assert Enum.all?(logs, &(&1.correlation_id == @id))
    end

    test "a row without one has no such key", %{tenant: tenant, rows: rows} do
      log = tenant |> search(:log_viewer, %{}) |> Enum.find(&(&1.id == rows.none.id))
      refute Map.has_key?(log, :correlation_id)
    end

    test "a masked header matches nothing and shows masked" do
      tenant = tenant_masking(["x-correlation-id"])
      seed(tenant)

      assert search(tenant, :log_viewer, %{correlation_id: @id}) == []

      logs = search(tenant, :log_viewer, %{})
      assert length(logs) == 4
      refute inspect(logs) =~ "order-47"
    end
  end

  describe "the JSON:API index" do
    defp index(conn, tenant, role, params) do
      user = MaskingFixtures.member(tenant, to_string(role))

      key =
        ApiKey
        |> Ash.Changeset.for_create(
          :create,
          %{
            user_id: user.id,
            name: "test key #{System.unique_integer([:positive])}",
            role: role,
            expires_at: DateTime.add(DateTime.utc_now(), 365, :day)
          },
          authorize?: false
        )
        |> Ash.create!()

      conn
      |> put_req_header("authorization", "Bearer #{key.__metadata__.plaintext_api_key}")
      |> put_req_header("content-type", "application/vnd.api+json")
      |> get("/api/json/tenants/#{tenant.id}/http-exchanges?#{params}")
      |> json_response(200)
      |> Map.fetch!("data")
    end

    test "filters by correlation_id and returns it", %{conn: conn, tenant: tenant, rows: rows} do
      data = index(conn, tenant, :log_viewer, "correlation_id=#{@id}")

      assert data |> Enum.map(& &1["id"]) |> Enum.sort() ==
               Enum.sort([rows.inbound.id, rows.call.id])

      assert Enum.all?(data, &(&1["attributes"]["correlation_id"] == @id))
    end

    test "a masked header matches nothing and shows masked", %{conn: conn} do
      tenant = tenant_masking(["x-correlation-id"])
      seed(tenant)

      assert index(conn, tenant, :log_viewer, "correlation_id=#{@id}") == []

      data = index(conn, tenant, :log_viewer, "")
      assert length(data) == 4
      refute inspect(data) =~ "order-47"
    end
  end

  describe "ExchangeTrace with a correlation id" do
    test "takes the exchanges that share it into the trace", %{tenant: tenant, rows: rows} do
      opts = [around: rows.inbound.id, correlation_id: @id]

      assert {:ok, %{rows: members}} =
               ExchangeTrace.members(tenant.id, rows.inbound.id, opts)

      assert slugs(members) == ~w(call inbound)
      assert ExchangeTrace.count(tenant.id, rows.inbound.id, opts) == 2
      assert ExchangeTrace.count(tenant.id, rows.inbound.id, around: rows.inbound.id) == 1
    end
  end
end
