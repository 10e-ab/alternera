defmodule AlterneraProxyWeb.RangeSteppingTest do
  @moduledoc """
  The time range's ‹ › on every page that has one — see
  `AlterneraProxyWeb.Periods`. Each steps This week back to the week before,
  carries it in the URL as `time_at`, and steps forward to the current week
  again. Search has its own test (`SearchPeriodRangeTest`).
  """
  use AlterneraProxyWeb.ConnCase, async: true

  import Phoenix.LiveViewTest
  import AlterneraProxy.TestHelpers

  alias AlterneraProxyWeb.Periods

  @tz "UTC"

  setup do
    tenant = create_tenant()

    user =
      create_user(%{
        name: "Range Stepping Test User",
        current_tenant_id: tenant.id,
        timezone: @tz,
        auto_pause_on_expand: false
      })

    {:ok, user: user}
  end

  # {page, path on This week, DOM id of the range select whose ‹ › to click}
  @pages [
    {"Monitor", "/monitor?monitor_tab=http&time_range=week", "#time-range-filter"},
    {"Tests executions", "/tests?tests_tab=executions&time_range=week",
     "#executions-time-range-filter"},
    {"Pipeline executions", "/pipelines?pipelines_tab=executions&time_range=week",
     "#pipeline-executions-time-range"},
    {"Observatory", "/observatory?time_range=week", "#observatory-time-range"}
  ]

  for {page, path, select} <- @pages do
    test "#{page}: ‹ steps This week to the week before and › back to this one", %{
      conn: conn,
      user: user
    } do
      last_monday = :week |> Periods.current_start(@tz) |> Date.add(-7)
      {:ok, view, _html} = live(log_in_user(conn, user), unquote(path))

      view |> step_button(unquote(select), "Previous period") |> render_click()
      assert_patch(view) =~ "time_at=#{Date.to_iso8601(last_monday)}"

      # The select names the week through its own option, whose value is "".
      assert has_element?(view, "#{unquote(select)} option[value=''][selected]")

      view |> step_button(unquote(select), "Next period") |> render_click()
      refute assert_patch(view) =~ "time_at="
      refute has_element?(view, "#{unquote(select)} option[value='']")
    end
  end

  test "Monitor: a custom range from the palette keeps the dates the tab already has", %{
    conn: conn,
    user: user
  } do
    {:ok, view, _html} =
      live(
        log_in_user(conn, user),
        "/monitor?monitor_tab=connections&time_range=custom" <>
          "&date_from=2026-10-01T08:00&date_to=2026-10-01T10:00"
      )

    render_async(view, 5_000)

    # A rolling range leaves the page's own dates empty; the tab keeps its.
    render_hook(view, "change_time_range", %{"time_range" => "60"})
    render_hook(view, "change_time_range", %{"time_range" => "custom"})

    assert has_element?(view, ~s|input[name="conn_date_from"][value="2026-10-01T08:00"]|)
  end

  defp step_button(view, select, label),
    do: element(view, "#{select} ~ div button[aria-label='#{label}']")
end
