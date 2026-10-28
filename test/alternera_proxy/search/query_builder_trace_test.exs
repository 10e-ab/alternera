defmodule AlterneraProxy.Search.QueryBuilderTraceTest do
  @moduledoc """
  The trace filter (`Proxy.TraceContext`): the exchanges whose `trace_id`
  is the trace, and the one whose own id is (it stores none). The value is
  32 hex digits, a dashed UUID or a whole `traceparent`; anything else
  matches no row.
  """

  use AlterneraProxy.DataCase, async: true

  import AlterneraProxy.TestHelpers

  alias AlterneraProxy.Proxy.HttpExchange
  alias AlterneraProxy.Proxy.TrafficQuery
  alias AlterneraProxy.Search.QueryBuilder

  @adopted "4bf92f35-77b3-4da6-a3ce-929d0e0e4736"
  @adopted_hex "4bf92f3577b34da6a3ce929d0e0e4736"

  setup do
    tenant = create_tenant()
    root = seed(tenant, "root", %{})
    seed(tenant, "call-1", %{trace_id: root.id, parent_exchange_id: root.id})
    seed(tenant, "call-2", %{trace_id: root.id, parent_exchange_id: root.id})
    seed(tenant, "adopted", %{trace_id: @adopted})
    seed(tenant, "untraced", %{})

    %{tenant: tenant, root: root}
  end

  @all ~w(adopted call-1 call-2 root untraced)

  defp seed(tenant, slug, extra) do
    HttpExchange
    |> Ash.Changeset.for_create(
      :create,
      Map.merge(
        %{
          tenant_id: tenant.id,
          method: "GET",
          url: "https://example.com/#{slug}",
          status_code: 200,
          requested_at: DateTime.utc_now(),
          response_time_us: 1_000,
          client_ip: "127.0.0.1"
        },
        extra
      )
    )
    |> Ash.create!(authorize?: false, tenant: tenant.id)
  end

  defp slugs(query, tenant) do
    query
    |> TrafficQuery.all_history("test assertion: every seeded row")
    |> Ash.read!(authorize?: false, tenant: tenant.id)
    |> Enum.map(&(&1.url |> String.split("/") |> List.last()))
    |> Enum.sort()
  end

  defp matching(tenant, operator, value, not_flag \\ false) do
    query = %{
      "combinator" => "and",
      "conditions" => [
        %{
          "field" => "trace_id",
          "operator" => operator,
          "value" => value,
          "enabled" => true,
          "not" => not_flag
        }
      ]
    }

    {:ok, built} =
      QueryBuilder.build_query(QueryBuilder.search_stored_values(HttpExchange), query)

    slugs(built, tenant)
  end

  describe "the trace_id search field" do
    test "eq finds the trace's root and its calls", %{tenant: tenant, root: root} do
      assert matching(tenant, "eq", root.id) == ~w(call-1 call-2 root)
    end

    test "eq takes 32 hex, a dashed uuid or a traceparent", %{tenant: tenant} do
      assert matching(tenant, "eq", @adopted_hex) == ["adopted"]
      assert matching(tenant, "eq", String.upcase(@adopted_hex)) == ["adopted"]
      assert matching(tenant, "eq", @adopted) == ["adopted"]

      assert matching(tenant, "eq", "00-#{@adopted_hex}-00f067aa0ba902b7-01") == ["adopted"]
    end

    test "not_eq, and a negated eq, find everything else", %{tenant: tenant, root: root} do
      assert matching(tenant, "not_eq", root.id) == ~w(adopted untraced)
      assert matching(tenant, "eq", root.id, true) == ~w(adopted untraced)
    end

    test "a value that is not a trace id matches nothing, and every row negated", %{
      tenant: tenant
    } do
      assert matching(tenant, "eq", "not-a-trace") == []
      assert matching(tenant, "not_eq", "not-a-trace") == @all
    end

    test "the field offers equality only" do
      assert %{operators: [:eq, :not_eq]} =
               AlterneraProxy.Search.Fields.HttpExchange.supported_fields()["trace_id"]
    end
  end

  describe "apply_trace_filter/2" do
    test "the trace's members", %{tenant: tenant, root: root} do
      assert HttpExchange
             |> Ash.Query.new()
             |> QueryBuilder.apply_trace_filter(root.id)
             |> slugs(tenant) ==
               ~w(call-1 call-2 root)

      assert HttpExchange
             |> Ash.Query.new()
             |> QueryBuilder.apply_trace_filter(@adopted_hex)
             |> slugs(tenant) == ["adopted"]
    end

    test "blank is no filter; an invalid value matches nothing", %{tenant: tenant} do
      assert HttpExchange
             |> Ash.Query.new()
             |> QueryBuilder.apply_trace_filter("")
             |> slugs(tenant) ==
               @all

      assert HttpExchange
             |> Ash.Query.new()
             |> QueryBuilder.apply_trace_filter(nil)
             |> slugs(tenant) ==
               @all

      assert HttpExchange
             |> Ash.Query.new()
             |> QueryBuilder.apply_trace_filter("nope")
             |> slugs(tenant) == []
    end
  end
end
