defmodule AlterneraWeb.ProxyMonitor.HttpTabSimulationTest do
  @moduledoc """
  The exchanges of a simulation run in the monitor's HTTP tab: the
  "Simulated" pill on their rows, the "Simulation" field expanded, and the
  Simulation filter (`simulation`: "", "only", "without" or a run's id), whose
  query and live match agree for every value and which is gone while the
  tenant's simulator is off.
  """
  use AlterneraWeb.ConnCase, async: true

  import Alternera.ListFixtures
  import Alternera.SimulatorFixtures, only: [switch_simulator: 2]
  import Alternera.TestHelpers
  import AlterneraWeb.ListHelpers
  import Phoenix.LiveViewTest

  alias Alternera.Proxy.HttpExchange
  alias Alternera.Proxy.TrafficQuery
  alias Alternera.Search.Fields
  alias Alternera.Search.QueryBuilder
  alias Alternera.Search.QueryEncoder
  alias AlterneraWeb.Components.HttpExchangeComponents
  alias AlterneraWeb.ProxyMonitor.FilterHelpers
  alias AlterneraWeb.ProxyMonitor.HttpTab

  @run "019ff1b3-d09b-791e-86d1-4f9145fd58c1"
  @other_run "019ff1b3-d09b-791e-86d1-4f9145fd58c2"

  setup %{conn: conn} do
    tenant = switch_simulator(create_tenant(), true)

    user =
      create_user(%{
        name: "Simulation User",
        current_tenant_id: tenant.id,
        timezone: "UTC",
        auto_pause_on_expand: false
      })

    rows = %{
      sent: seed(tenant, "sent", @run, true),
      led_to: seed(tenant, "led-to", @run, false),
      other: seed(tenant, "other", @other_run, true),
      plain: seed(tenant, "plain", nil, nil)
    }

    {:ok, conn: log_in_user(conn, user), tenant: tenant, rows: rows}
  end

  defp seed(tenant, slug, run, sent?) do
    fact = if run, do: %{"simulation" => %{"row" => "s1", "sent" => sent?, "rule" => nil}}

    create_http_exchange(tenant, %{
      url: "https://#{slug}.example.test/path",
      simulation_run_id: run,
      metadata: fact || %{}
    })
  end

  defp monitor(conn, query \\ "") do
    {:ok, view, _html} = live(conn, "/monitor?monitor_tab=http" <> query)
    render_async(view, 5_000)
    view
  end

  defp names(rows, ids),
    do: for({name, row} <- rows, row.id in ids, do: name) |> Enum.sort()

  defp shown(view, rows), do: names(rows, visible_row_ids(view, "#http-exchanges-stream"))

  describe "a run's exchange" do
    test "has the pill on its row, which says how it belongs to the run", ctx do
      view = monitor(ctx.conn)

      assert has_element?(
               view,
               "#simulated-pill-#{ctx.rows.sent.id}[title='Sent by a simulation run']",
               "Simulated"
             )

      assert has_element?(
               view,
               ~s|#simulated-pill-#{ctx.rows.led_to.id}[title="A call that a simulation run's request led to"]|,
               "Simulated"
             )

      refute has_element?(view, "#simulated-pill-#{ctx.rows.plain.id}")
    end

    test "has the field expanded, which opens the run", ctx do
      view = monitor(ctx.conn)

      for name <- [:sent, :plain] do
        view
        |> element("[data-row-id='#{ctx.rows[name].id}'] .main-row-content")
        |> render_click()
      end

      field = "#exchange-simulation-#{ctx.rows.sent.id}"
      assert has_element?(view, field, "Sent by a simulation run")

      assert has_element?(
               view,
               ~s|#{field} a[href*="/tests/simulations/find/runs/#{@run}?tenant_id="]|
             )

      refute has_element?(view, "#exchange-simulation-#{ctx.rows.plain.id}")
    end

    test "has the pill while it waits for its answer, and counts as a pill of its cell" do
      assert HttpExchangeComponents.simulated_words(nil, @run) == "Part of a simulation run"
      assert HttpExchangeComponents.simulated_words(nil, nil) == nil
      assert HttpExchangeComponents.simulated_words(nil, %Ash.NotLoaded{}) == nil

      cell = %{pipelines_applied: true, upstream: "failed"}
      refute HttpExchangeComponents.pipelines_cell_compact?(cell)

      assert cell
             |> Map.put(:simulation_run_id, @run)
             |> HttpExchangeComponents.pipelines_cell_compact?()
    end
  end

  describe "the filter" do
    @cases [
      {"", [:led_to, :other, :plain, :sent]},
      {"only", [:led_to, :other, :sent]},
      {"without", [:plain]},
      {@run, [:led_to, :sent]},
      {String.upcase(@run), [:led_to, :sent]},
      {"019ff1b3-d09b-791e-86d1-4f9145fd58ff", []},
      # None of its values: ignored.
      {"sometimes", [:led_to, :other, :plain, :sent]},
      {"019ff1b3", [:led_to, :other, :plain, :sent]},
      {"zzzzzzzz-d09b-791e-86d1-4f9145fd58c1", [:led_to, :other, :plain, :sent]},
      # Sixteen bytes, which `Ecto.UUID.cast/1` takes for a raw uuid.
      {"sixteen-bytes-ab", [:led_to, :other, :plain, :sent]}
    ]

    test "the query and the live match agree for every value", ctx do
      for {value, expected} <- @cases do
        queried =
          HttpExchange
          |> QueryBuilder.apply_simulation_filter(value)
          |> TrafficQuery.all_history("test assertion: every seeded row")
          |> Ash.read!(authorize?: false, tenant: ctx.tenant.id)
          |> Enum.map(& &1.id)

        filters = Map.put(FilterHelpers.default_http_filters(), "simulation", value)
        lowercase = HttpTab.precompute_lowercase_filters(filters)

        live =
          for {_name, row} <- ctx.rows,
              HttpTab.exchange_passes_filters?(broadcast_shape(row), filters, lowercase, nil),
              do: row.id

        assert names(ctx.rows, queried) == expected, "query, simulation=#{value}"
        assert names(ctx.rows, live) == expected, "live, simulation=#{value}"
      end
    end

    test "in the URL narrows the loaded rows and the live ones", ctx do
      for {value, expected} <- @cases do
        view = monitor(ctx.conn, "&simulation=#{value}")
        assert shown(view, ctx.rows) == expected, "loaded, simulation=#{value}"
      end

      delete_http_exchanges(ctx.tenant)
      messages = for {_name, row} <- ctx.rows, do: {:new_exchange, broadcast_shape(row)}

      for {value, expected} <- @cases do
        view = monitor(ctx.conn, "&simulation=#{value}")
        push_live(view, :http_exchanges, messages)
        # The page hands the rows on to its tab in a message of its own.
        render(view)
        assert shown(view, ctx.rows) == expected, "live, simulation=#{value}"
      end
    end

    test "holds for a request still waiting for its answer", ctx do
      view = monitor(ctx.conn, "&simulation=#{@run}")

      for {slug, run} <- [{"waiting-run", @run}, {"waiting-plain", nil}] do
        row = %{ctx.rows.plain | id: Uniq.UUID.uuid7(), url: "https://#{slug}.example.test/"}
        request = %{broadcast_shape(row) | simulation_run_id: run, status_code: nil}
        push_live(view, :http_exchanges, [{:new_request, request}])
      end

      assert_eventually(fn -> assert render(view) =~ "waiting-run" end)
      assert render(view) =~ "Part of a simulation run"
      refute render(view) =~ "waiting-plain"
    end

    test "is a select, written to the URL", ctx do
      view = monitor(ctx.conn)

      for {value, label} <- [
            {"", "All"},
            {"only", "Simulated only"},
            {"without", "Without simulated"}
          ] do
        assert has_element?(view, "#simulation-filter option[value='#{value}']", label)
      end

      view
      |> form("#filter-form", %{"filters" => %{"simulation" => "without"}})
      |> render_change()

      assert assert_patch(view) =~ "simulation=without"
      assert shown(view, ctx.rows) == [:plain]
    end

    test "holding a run shows it in the select and as one chip, through another change", ctx do
      view = monitor(ctx.conn, "&simulation=#{@run}")
      selected = "#simulation-filter option[value='#{@run}'][selected]"
      chip = ".alternera-filter-chip"

      assert has_element?(view, chip, "Run 019ff1b3")
      # One chip for it, not a second from the page.
      assert view |> render() |> LazyHTML.from_fragment() |> LazyHTML.query(chip) |> Enum.count() ==
               1

      assert has_element?(view, selected, "Run 019ff1b3")

      view
      |> form("#filter-form", %{"filters" => %{"termination" => "completed"}})
      |> render_change()

      assert has_element?(view, selected)
      assert shown(view, ctx.rows) == [:led_to, :sent]

      view
      |> form("#filter-form", %{"filters" => %{"simulation" => "", "termination" => ""}})
      |> render_change()

      refute has_element?(view, chip)
      refute has_element?(view, "#simulation-filter option[value='#{@run}']")
      assert has_element?(view, "#simulation-filter option[value=''][selected]")
      assert shown(view, ctx.rows) == [:led_to, :other, :plain, :sent]
    end

    test "is hidden and ignored while the simulator is off", ctx do
      switch_simulator(ctx.tenant, false)

      for value <- ["", "only", @run] do
        view = monitor(ctx.conn, "&simulation=#{value}")
        refute has_element?(view, "#simulation-filter")
        refute has_element?(view, ".alternera-filter-chip")
        assert shown(view, ctx.rows) == [:led_to, :other, :plain, :sent]
      end
    end

    test "goes when the simulator is turned off under an open page", ctx do
      view = monitor(ctx.conn, "&simulation=#{@run}")
      assert shown(view, ctx.rows) == [:led_to, :sent]

      switch_simulator(ctx.tenant, false)

      assert_eventually(fn -> refute has_element?(view, "#simulation-filter") end)
      refute has_element?(view, ".alternera-filter-chip")
      assert shown(view, ctx.rows) == [:led_to, :other, :plain, :sent]
    end
  end

  describe "the simulation_run_id search field" do
    defp matching(ctx, operator, value) do
      {:ok, query} =
        QueryBuilder.build_query(HttpExchange, %{
          "combinator" => "and",
          "conditions" => [
            %{
              "field" => "simulation_run_id",
              "operator" => operator,
              "value" => value,
              "enabled" => true
            }
          ]
        })

      ids =
        query
        |> TrafficQuery.all_history("test assertion: every seeded row")
        |> Ash.read!(authorize?: false, tenant: ctx.tenant.id)
        |> Enum.map(& &1.id)

      names(ctx.rows, ids)
    end

    test "is offered while the simulator is on, not while it is off", ctx do
      query =
        QueryEncoder.encode(%{
          "combinator" => "and",
          "not" => false,
          "enabled" => true,
          "conditions" => [
            %{"field" => "url", "operator" => "contains", "value" => "x", "enabled" => true}
          ],
          "groups" => []
        })

      offered? = fn ->
        {:ok, view, _html} =
          live(
            ctx.conn,
            "/search?" <> URI.encode_query(search_tab: "advanced", advanced_query: query)
          )

        render(view) =~ "Simulation Run ID"
      end

      assert offered?.()
      switch_simulator(ctx.tenant, false)
      refute offered?.()
    end

    test "finds a run's exchanges, by equality only", ctx do
      assert matching(ctx, "eq", @run) == [:led_to, :sent]
      assert matching(ctx, "not_eq", @run) == [:other, :plain]
      assert matching(ctx, "eq", "not-a-uuid") == []

      assert %{operators: [:eq, :not_eq]} =
               Fields.HttpExchange.supported_fields()["simulation_run_id"]
    end
  end
end
