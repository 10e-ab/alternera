defmodule AlterneraWeb.ProxyMonitor.HttpTabStatisticsTest do
  use Alternera.DataCase, async: true

  import Alternera.TestHelpers
  import Alternera.ListFixtures
  import AlterneraWeb.AlterneraStatCard, only: [alternera_stat_card: 1]
  import Phoenix.LiveViewTest, only: [render_component: 2]

  alias Alternera.Partition.UUIDv7
  alias Alternera.Proxy.HttpExchange
  alias AlterneraWeb.ProxyMonitor.HttpTabStatistics

  require Ash.Query

  setup do
    {:ok, tenant: create_tenant()}
  end

  # What load/2 answers for a window with no exchanges in it.
  defp no_traffic, do: %{requests: 0, errors: 0, avg_response_us: nil, bytes: 0}

  # The list query shape: a time bound on the id (the table is partitioned and
  # refuses an unbounded read) and the tenant context.
  defp list_query(tenant) do
    from_id = UUIDv7.from_datetime(DateTime.add(DateTime.utc_now(), -1, :hour))

    HttpExchange
    |> Ash.Query.filter(id >= ^from_id)
    |> Ash.Query.set_tenant(tenant.id)
  end

  test "no rows gives zeros and no average", %{tenant: tenant} do
    assert {:ok, stats} = HttpTabStatistics.load(list_query(tenant), authorize?: false)
    assert stats == no_traffic()
  end

  test "counts errors as 5xx or terminated, once each", %{tenant: tenant} do
    create_http_exchange(tenant, %{status_code: 200})
    create_http_exchange(tenant, %{status_code: 404})
    create_http_exchange(tenant, %{status_code: 503})
    create_http_exchange(tenant, %{status_code: 200, termination: :client_aborted})
    create_http_exchange(tenant, %{status_code: 502, termination: :proxy_error})

    assert {:ok, stats} = HttpTabStatistics.load(list_query(tenant), authorize?: false)
    assert stats.requests == 5
    assert stats.errors == 3
  end

  test "average ignores rows without a response time", %{tenant: tenant} do
    create_http_exchange(tenant, %{response_time_us: 1_000})
    create_http_exchange(tenant, %{response_time_us: 2_000})
    create_http_exchange(tenant, %{response_time_us: nil})

    assert {:ok, stats} = HttpTabStatistics.load(list_query(tenant), authorize?: false)
    assert stats.requests == 3
    assert stats.avg_response_us === 1_500.0
  end

  test "average is nil when no row has a response time", %{tenant: tenant} do
    create_http_exchange(tenant, %{response_time_us: nil})

    assert {:ok, stats} = HttpTabStatistics.load(list_query(tenant), authorize?: false)
    assert stats.requests == 1
    assert stats.avg_response_us == nil
  end

  test "bytes add both bodies and count missing sizes as 0", %{tenant: tenant} do
    create_http_exchange(tenant, %{request_body_size: 100, response_body_size: 400})
    create_http_exchange(tenant, %{request_body_size: nil, response_body_size: 50})
    create_http_exchange(tenant, %{request_body_size: 7, response_body_size: nil})
    create_http_exchange(tenant, %{request_body_size: nil, response_body_size: nil})

    assert {:ok, stats} = HttpTabStatistics.load(list_query(tenant), authorize?: false)
    assert stats.bytes == 557
    assert is_integer(stats.bytes)
    assert is_integer(stats.requests)
    assert is_integer(stats.errors)
  end

  test "another tenant's rows are not counted", %{tenant: tenant} do
    other = create_tenant()
    create_http_exchange(tenant, %{status_code: 200})
    create_http_exchange(other, %{status_code: 500, response_body_size: 999})

    assert {:ok, stats} = HttpTabStatistics.load(list_query(tenant), authorize?: false)
    assert stats.requests == 1
    assert stats.errors == 0
    assert stats.bytes == 0
  end

  test "a filter on the query narrows the figures", %{tenant: tenant} do
    create_http_exchange(tenant, %{method: "GET", status_code: 500, response_body_size: 10})
    create_http_exchange(tenant, %{method: "POST", status_code: 200, response_body_size: 20})

    query = Ash.Query.filter(list_query(tenant), method == "POST")

    assert {:ok, stats} = HttpTabStatistics.load(query, authorize?: false)
    assert stats.requests == 1
    assert stats.errors == 0
    assert stats.bytes == 20
  end

  # What the four cards say for a set of figures. Pure: no rows needed.
  describe "card helpers" do
    test "format_count/1 abbreviates thousands and millions" do
      assert HttpTabStatistics.format_count(0) == "0"
      assert HttpTabStatistics.format_count(999) == "999"
      assert HttpTabStatistics.format_count(1_000) == "1.0K"
      assert HttpTabStatistics.format_count(1_234) == "1.2K"
      assert HttpTabStatistics.format_count(1_000_000) == "1.0M"
      assert HttpTabStatistics.format_count(1_500_000) == "1.5M"
    end

    test "error_share/2 is a percentage with one decimal" do
      assert HttpTabStatistics.error_share(1_000, 21) == "2.1%"
      assert HttpTabStatistics.error_share(3, 1) == "33.3%"
      assert HttpTabStatistics.error_share(3, 2) == "66.7%"
      assert HttpTabStatistics.error_share(4, 4) == "100.0%"
    end

    test "error_share/2 with no requests has nothing to divide by" do
      assert HttpTabStatistics.error_share(0, 0) == "-"
    end

    test "error_share/2 reads 0% only when there are no errors" do
      assert HttpTabStatistics.error_share(10, 0) == "0%"
      assert HttpTabStatistics.error_share(10_000, 1) == "<0.1%"
      assert HttpTabStatistics.error_share(1_000, 1) == "0.1%"
    end

    test "requests_unit/1 names the row budget only when the window was capped" do
      assert HttpTabStatistics.requests_unit(nil) == "in the selected range"
      assert HttpTabStatistics.requests_unit(1_000_000) == "in the newest 1.0M rows"
      assert HttpTabStatistics.requests_unit(250_000) == "in the newest 250.0K rows"
    end

    test "requests_card/2" do
      stats = %{no_traffic() | requests: 1_234}

      assert HttpTabStatistics.requests_card(stats, nil) ==
               %{value: "1.2K", unit: "in the selected range", unit_on_line: false}

      assert HttpTabStatistics.requests_card(stats, 1_000) ==
               %{value: "1.2K", unit: "in the newest 1.0K rows", unit_on_line: true}
    end

    test "only a capped count keeps its unit on the collapsed line" do
      stats = %{no_traffic() | requests: 1_234}

      card = fn cap_limit ->
        render_component(
          &alternera_stat_card/1,
          Map.put(HttpTabStatistics.requests_card(stats, cap_limit), :label, "Requests")
        )
      end

      assert card.(1_000) =~ "data-on-line"
      refute card.(nil) =~ "data-on-line"
    end

    test "errors_card/1 turns amber once anything failed" do
      assert HttpTabStatistics.errors_card(%{no_traffic() | requests: 10}) ==
               %{value: "0%", unit: "0 5xx or terminated early", color: "default"}

      stats = %{no_traffic() | requests: 2_000, errors: 1_500}

      assert HttpTabStatistics.errors_card(stats) ==
               %{value: "75.0%", unit: "1.5K 5xx or terminated early", color: "amber"}
    end

    test "errors_card/1 with no requests" do
      assert HttpTabStatistics.errors_card(no_traffic()) ==
               %{value: "-", unit: "0 5xx or terminated early", color: "default"}
    end

    test "avg_response/1 formats the average as a row's response time" do
      stats = no_traffic()

      assert HttpTabStatistics.avg_response(stats) == "-"
      assert HttpTabStatistics.avg_response(%{stats | avg_response_us: 532.4}) == "532 µs"
      assert HttpTabStatistics.avg_response(%{stats | avg_response_us: 1_500.0}) == "1.5 ms"
      assert HttpTabStatistics.avg_response(%{stats | avg_response_us: 2_340_000.0}) == "2.34 s"
    end

    test "data_transferred/1 formats the bytes" do
      stats = no_traffic()

      assert HttpTabStatistics.data_transferred(stats) == "0 B"
      assert HttpTabStatistics.data_transferred(%{stats | bytes: 1_536}) == "1.5 KB"
    end

    test "figures that could not be loaded read as a dash on every card" do
      assert HttpTabStatistics.requests_card(nil, nil).value == "-"
      assert HttpTabStatistics.errors_card(nil).value == "-"
      assert HttpTabStatistics.errors_card(nil).color == "default"
      assert HttpTabStatistics.avg_response(nil) == "-"
      assert HttpTabStatistics.data_transferred(nil) == "-"
    end
  end
end
