defmodule AlterneraProxyWeb.SearchPeriodRangeTest do
  @moduledoc """
  Today, This week and This month as Search's time range: each is a window
  from the viewer's midnight, Monday or first up to now, so the search is
  bounded and the timeline drawn — not read as "no date filter", which left
  the timeline empty and the results unbounded.
  """
  use AlterneraProxyWeb.ConnCase, async: true

  import Phoenix.LiveViewTest
  import AlterneraProxy.TestHelpers

  alias AlterneraProxyWeb.Periods

  @marker "period-range.example.test"

  setup do
    tenant = create_tenant()

    user =
      create_user(%{
        email: "search-period-#{System.unique_integer([:positive])}@test.com",
        current_tenant_id: tenant.id
      })

    AlterneraProxy.Proxy.HttpExchange
    |> Ash.Changeset.for_create(:create, %{
      tenant_id: tenant.id,
      method: "GET",
      url: "https://#{@marker}/now",
      status_code: 200,
      response_time_us: 1_000,
      client_ip: "127.0.0.1",
      requested_at: DateTime.utc_now(),
      responded_at: DateTime.utc_now()
    })
    |> Ash.create!(authorize?: false, tenant: tenant.id)

    {:ok, user: user}
  end

  for period <- ["today", "week", "month"] do
    test "#{period} bounds the search and draws the timeline", %{conn: conn, user: user} do
      {:ok, view, _html} =
        live(log_in_user(conn, user), "/search?url=#{@marker}&time_range=#{unquote(period)}")

      wait_until(view, &(&1.total_count == 1 and not &1.timeline_loading))
      assert assigns(view).timeline_has_data
    end
  end

  test "‹ steps This week to the week before and searches it, › comes back", %{
    conn: conn,
    user: user
  } do
    last_monday = :week |> Periods.current_start(user.timezone) |> Date.add(-7)

    {:ok, view, _html} = live(log_in_user(conn, user), "/search?url=#{@marker}&time_range=week")
    wait_until(view, &(&1.total_count == 1 and not &1.timeline_loading))

    render_click(view, "step_range", %{"dir" => "-1"})
    assert assigns(view).filters["time_at"] == Date.to_iso8601(last_monday)
    assert assigns(view).current_uri =~ "time_at=#{Date.to_iso8601(last_monday)}"
    # The exchange is from now: the week before holds none of it.
    wait_until(view, &(&1.total_count == 0 and not &1.timeline_loading))

    # The select now names that week through an option whose value is "": a
    # change of its form keeps the week.
    view
    |> element("#simple-search-time-range")
    |> render_change(%{"filters" => %{"time_range" => ""}})

    assert %{"time_range" => "week", "time_at" => at} = assigns(view).filters
    assert at == Date.to_iso8601(last_monday)

    render_click(view, "step_range", %{"dir" => "1"})
    assert assigns(view).filters["time_at"] == ""
    wait_until(view, &(&1.total_count == 1 and not &1.timeline_loading))
  end

  defp assigns(view), do: :sys.get_state(view.pid).socket.assigns

  defp wait_until(view, pred, tries \\ 250) do
    assigns = assigns(view)

    cond do
      pred.(assigns) ->
        :ok

      tries == 0 ->
        flunk(
          "condition never held; last assigns: " <>
            inspect(Map.take(assigns, [:search_loading, :timeline_loading, :total_count]))
        )

      true ->
        Process.sleep(20)
        wait_until(view, pred, tries - 1)
    end
  end
end
