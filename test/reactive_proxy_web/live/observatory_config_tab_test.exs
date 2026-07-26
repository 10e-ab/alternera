defmodule ReactiveProxyWeb.ObservatoryConfigTabTest do
  @moduledoc """
  Basic mount tests for the Observatory `config` tab (027): runner status
  card, targets section, schedules section, and the target/schedule modals.

  async: false because the observatory feature flag lives in global
  Application env and is toggled for the duration of each test.
  """

  use ReactiveProxyWeb.ConnCase, async: false

  import Phoenix.LiveViewTest
  import ReactiveProxy.TestHelpers

  setup %{conn: conn} do
    features = Application.get_env(:reactive_proxy, :features, %{})

    Application.put_env(
      :reactive_proxy,
      :features,
      Map.put(features, :observatory_enabled, true)
    )

    on_exit(fn -> Application.put_env(:reactive_proxy, :features, features) end)

    tenant = create_tenant(%{name: "Obs Tenant #{System.unique_integer([:positive])}"})

    user =
      create_user(%{
        email: "obs_#{System.unique_integer([:positive])}@example.com",
        password: "Password123!",
        password_confirmation: "Password123!",
        current_tenant_id: tenant.id
      })

    {:ok, conn: log_in_user(conn, user)}
  end

  test "mounts the config tab with runner status, targets, and schedules sections", %{conn: conn} do
    {:ok, view, _html} = live(conn, "/observatory?tab=config")

    assert has_element?(view, "#runner-status-card")
    assert has_element?(view, "#observatory-targets")
    assert has_element?(view, "#observatory-schedules")
    assert has_element?(view, "#new-target-button")
    assert has_element?(view, "#new-schedule-button")

    # Run history surfaces are hidden on the config tab
    refute has_element?(view, "#observatory-filters")
    refute has_element?(view, "#observatory-runs")
  end

  test "opens the target creation modal", %{conn: conn} do
    {:ok, view, _html} = live(conn, "/observatory?tab=config")

    view |> element("#new-target-button") |> render_click()

    assert has_element?(view, "#target-form")
    assert has_element?(view, "#target-form-submit")
  end

  test "opens the schedule creation modal", %{conn: conn} do
    {:ok, view, _html} = live(conn, "/observatory?tab=config")

    view |> element("#new-schedule-button") |> render_click()

    assert has_element?(view, "#schedule-form")
    assert has_element?(view, "#schedule-form-submit")
  end
end
