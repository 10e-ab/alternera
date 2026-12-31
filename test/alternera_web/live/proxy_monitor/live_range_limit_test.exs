defmodule AlterneraWeb.ProxyMonitor.LiveRangeLimitTest do
  @moduledoc """
  Live shows at most 24 hours at a time to a tenant with hourly partitions and
  30 days to every other, on every tab and however the range got there: a
  preset, custom dates, a link or a switch of tenant.
  """

  use AlterneraWeb.ConnCase, async: true

  import Phoenix.LiveViewTest
  import Alternera.TestHelpers

  alias Alternera.UUIDv7TestHelper

  # Tab, its time range select and its From box.
  @tabs [
    {"http", "#time-range-filter", "date_from"},
    {"websocket", "#ws-time-range", "ws_date_from"},
    {"websocket_messages", "#ws-messages-time-range", "ws_message_filters[date_from]"},
    {"connections", "#conn-time-range-filter", "conn_date_from"},
    {"passthrough", "#time-range", "date_from"},
    {"ssl_errors", "#error-time-range-filter", "errors_date_from"},
    {"metrics", "#metrics-time-range-compact", "metrics_date_from"}
  ]
  @notice "#monitor-range-notice"

  setup %{conn: conn} do
    hourly = create_tenant(%{partition_interval: :hour})
    weekly = create_tenant()

    user =
      create_user(%{
        current_tenant_id: hourly.id,
        timezone: "UTC",
        auto_pause_on_expand: false
      })

    create_membership(user, weekly)

    {:ok, conn: log_in_user(conn, user), hourly: hourly, weekly: weekly, user: user}
  end

  defp open(conn, tenant, tab, params) do
    query = URI.encode_query(Map.merge(%{"monitor_tab" => tab, "tenant_id" => tenant.id}, params))
    {:ok, view, _html} = live(conn, "/monitor?" <> query)
    render_async(view, 5_000)
    view
  end

  # Counted from midnight, so that it is the same minute however long a test
  # takes.
  defp minute(days_ago) do
    Date.utc_today()
    |> DateTime.new!(~T[00:00:00])
    |> DateTime.add(-round(days_ago * 86_400), :second)
    |> Calendar.strftime("%Y-%m-%dT%H:%M")
  end

  defp custom(from_days, to_days),
    do: %{
      "time_range" => "custom",
      "date_from" => minute(from_days),
      "date_to" => minute(to_days)
    }

  for {tab, select, from_name} <- @tabs do
    describe "#{tab}" do
      @tab tab
      @select select
      @from from_name

      test "turns the longer presets off, with the reason", ctx do
        view = open(ctx.conn, ctx.hourly, @tab, %{})

        for value <- ~w(4320 week 10080 month 43200) do
          assert has_element?(
                   view,
                   "#{@select} option[value='#{value}'][disabled]",
                   "max 24 hours"
                 )
        end

        for value <- ~w(60 today 1440 custom) do
          assert has_element?(view, "#{@select} option[value='#{value}']:not([disabled])")
        end

        refute has_element?(view, @notice)
      end

      test "a link to seven days opens as 24 hours and says so", ctx do
        view = open(ctx.conn, ctx.hourly, @tab, %{"time_range" => "10080"})

        assert has_element?(view, "#{@select} option[value='1440'][selected]")
        assert has_element?(view, @notice, "24 hours")
      end

      test "a wide custom range keeps its end, and says so", ctx do
        view = open(ctx.conn, ctx.hourly, @tab, custom(10, 5))

        assert has_element?(view, "input[name='#{@from}'][value='#{minute(6)}']")
        assert has_element?(view, @notice)
      end

      test "a custom range without a To reads no further back", ctx do
        forward_reads(ctx.hourly)

        open(ctx.conn, ctx.hourly, @tab, %{"time_range" => "custom", "date_from" => minute(60)})

        # HTTP asks for the To and reads no rows until it is there.
        assert_received {:read, _sql, _params}
        too_old = DateTime.add(DateTime.utc_now(), -32, :day)
        assert too_wide_reads(too_old) == []
      end

      test "a weekly tenant keeps 30 days, custom too", ctx do
        view = open(ctx.conn, ctx.weekly, @tab, %{"time_range" => "43200"})
        refute has_element?(view, "#{@select} option[disabled]")
        assert has_element?(view, "#{@select} option[value='43200'][selected]")
        refute has_element?(view, @notice)

        view = open(ctx.conn, ctx.weekly, @tab, custom(50, 5))
        assert has_element?(view, "input[name='#{@from}'][value='#{minute(35)}']")
        assert has_element?(view, @notice, "30 days")
      end
    end
  end

  # Sends the test each read of the tenant's rows with its parameters: the
  # windows as the queries get them, ids or instants.
  defp forward_reads(tenant) do
    test = self()
    handler = "reads-#{inspect(test)}"
    tenant_id = Ecto.UUID.dump!(tenant.id)

    :telemetry.attach(
      handler,
      [:alternera, :repo, :query],
      fn _event, _measurements, %{query: sql, params: params}, _config ->
        if String.starts_with?(sql, "SELECT") and tenant_id in List.wrap(params),
          do: send(test, {:read, sql, params})
      end,
      nil
    )

    on_exit(fn -> :telemetry.detach(handler) end)
  end

  # Every bound older than `too_old` among the reads sent so far.
  defp too_wide_reads(too_old, found \\ []) do
    receive do
      {:read, sql, params} ->
        if Enum.any?(List.flatten(params || []), &older?(&1, too_old)),
          do: too_wide_reads(too_old, [sql | found]),
          else: too_wide_reads(too_old, found)
    after
      0 -> found
    end
  end

  defp older?(%DateTime{} = at, too_old), do: DateTime.before?(at, too_old)

  defp older?(%NaiveDateTime{} = at, too_old),
    do: at |> DateTime.from_naive!("Etc/UTC") |> older?(too_old)

  defp older?(<<ms::48, 7::4, _::12, 2::2, _::62>>, too_old),
    do: ms < DateTime.to_unix(too_old, :millisecond)

  defp older?(_other, _too_old), do: false

  test "a range that ends in the future shows what is there", ctx do
    now = DateTime.utc_now()
    box = &(now |> DateTime.add(&1, :day) |> Calendar.strftime("%Y-%m-%dT%H:%M"))

    Alternera.Proxy.HttpExchange
    |> Ash.Changeset.for_create(:create, %{
      tenant_id: ctx.hourly.id,
      method: "GET",
      url: "https://just-now.example.test/",
      status_code: 200,
      client_ip: "127.0.0.1",
      requested_at: now,
      responded_at: now
    })
    |> Ash.create!(authorize?: false, tenant: ctx.hourly.id)

    view =
      open(ctx.conn, ctx.hourly, "http", %{
        "time_range" => "custom",
        "date_from" => box.(-2),
        "date_to" => box.(5)
      })

    assert has_element?(view, @notice)
    assert render(view) =~ "just-now.example.test"
  end

  test "the notice's Search opens the tenant on show, not the user's default", ctx do
    hourly = create_tenant(%{partition_interval: :hour})
    create_membership(ctx.user, hourly)
    view = open(ctx.conn, hourly, "http", %{"time_range" => "10080"})

    assert has_element?(view, "#{@notice} a[href*='tenant_id=#{hourly.id}']")
  end

  test "a From picked too far back is moved, again and again", ctx do
    view = open(ctx.conn, ctx.hourly, "http", custom(5.5, 5))
    refute has_element?(view, @notice)
    moved = minute(6)

    for days <- [10, 9] do
      view |> element("input[name='date_from']") |> render_change(%{"date_from" => minute(days)})
      render_async(view, 5_000)
      assert has_element?(view, "input[name='date_from'][value='#{moved}']")
      assert has_element?(view, @notice)
    end

    # Within a day of the end: nothing to say.
    view |> element("input[name='date_from']") |> render_change(%{"date_from" => minute(5.2)})
    render_async(view, 5_000)
    refute has_element?(view, @notice)
  end

  test "the notice outlives a filter, and links to Search for what was asked", ctx do
    view = open(ctx.conn, ctx.hourly, "ssl_errors", %{"time_range" => "10080"})
    assert has_element?(view, "#{@notice} a[href*='time_range=10080'][href*='ssl_errors']")

    # What a filter, a page turn or an expanded row does: the URL again, with
    # the range already shortened.
    render_patch(
      view,
      "/monitor?monitor_tab=ssl_errors&time_range=1440&error_host=example.test" <>
        "&tenant_id=#{ctx.hourly.id}"
    )

    assert has_element?(view, @notice)
  end

  test "switching to an hourly tenant shortens the range on show", ctx do
    view = open(ctx.conn, ctx.weekly, "http", %{"time_range" => "10080"})
    refute has_element?(view, @notice)

    render_patch(view, "/monitor?tenant_id=#{ctx.hourly.id}")
    render_async(view, 5_000)
    assert has_element?(view, "#time-range-filter option[value='1440'][selected]")
    assert has_element?(view, @notice)

    render_patch(view, "/monitor?tenant_id=#{ctx.weekly.id}")
    refute has_element?(view, @notice)
  end

  # Closed at once: one still open is listed whenever it was opened.
  test "a connection outside the shortened range is not read", ctx do
    midnight = DateTime.new!(Date.utc_today(), ~T[00:00:00.000000])
    at = fn days -> DateTime.add(midnight, -round(days * 86_400), :second) end

    for {host, days} <- [{"inside.example.test", 5.5}, {"outside.example.test", 8}] do
      Alternera.Proxy.InboundConnection
      |> Ash.Changeset.for_create(:create, %{
        tenant_id: ctx.hourly.id,
        connection_id: "conn-#{System.unique_integer([:positive])}",
        connection_type: :https,
        client_ip: "127.0.0.1",
        client_port: 7777,
        target_host: host,
        target_port: 443,
        connected_at: at.(days)
      })
      |> Ash.Changeset.force_change_attribute(:disconnected_at, at.(days))
      |> Ash.Changeset.force_change_attribute(
        :id,
        UUIDv7TestHelper.uuid7_from_datetime(at.(days))
      )
      |> Ash.create!(authorize?: false, tenant: ctx.hourly.id)
    end

    html = render(open(ctx.conn, ctx.hourly, "connections", custom(10, 5)))
    assert html =~ "inside.example.test"
    refute html =~ "outside.example.test"
  end
end
