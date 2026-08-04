defmodule ReactiveProxyWeb.ObservatoryConfigTabTest do
  @moduledoc """
  Basic mount tests for the Observatory `config` tab (027): runner status
  card, targets section, schedules section, and the target/schedule modals.

  Also covers the 027 option-B admin gating: the config tab and non-local
  target selection are admin-only, and target/schedule mutation events are
  refused server-side for non-admins.

  async: false because the observatory feature flag lives in global
  Application env and is toggled for the duration of each test.
  """

  use ReactiveProxyWeb.ConnCase, async: false

  import Phoenix.LiveViewTest
  import ReactiveProxy.TestHelpers

  alias ReactiveProxy.Observatory.Target
  alias ReactiveProxy.Observatory.TestRun

  setup %{conn: conn} do
    features = Application.get_env(:reactive_proxy, :features, %{})

    Application.put_env(
      :reactive_proxy,
      :features,
      Map.put(features, :observatory_enabled, true)
    )

    on_exit(fn -> Application.put_env(:reactive_proxy, :features, features) end)

    tenant = create_tenant(%{name: "Obs Tenant #{System.unique_integer([:positive])}"})

    admin =
      create_user(%{
        email: "obs_admin_#{System.unique_integer([:positive])}@example.com",
        password: "Password123!",
        password_confirmation: "Password123!",
        current_tenant_id: tenant.id,
        is_super_admin: true
      })

    non_admin =
      create_user(%{
        email: "obs_user_#{System.unique_integer([:positive])}@example.com",
        password: "Password123!",
        password_confirmation: "Password123!",
        current_tenant_id: tenant.id
      })

    {:ok, conn: log_in_user(conn, admin), non_admin_conn: log_in_user(build_conn(), non_admin)}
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

  test "non-admin requesting ?tab=config lands on the default tab without a Configuration tab button",
       %{non_admin_conn: conn} do
    {:ok, view, _html} = live(conn, "/observatory?tab=config")

    # Fell back to the default tab: run history is visible, config tab is not
    assert has_element?(view, "#observatory-runs")
    refute has_element?(view, "#runner-status-card")
    refute has_element?(view, "#observatory-targets")
    refute has_element?(view, "#observatory-schedules")

    # The Configuration tab button is not rendered at all
    refute has_element?(view, "#observatory-tabs button[phx-value-tab=config]")
  end

  test "non-admin does not see the target dropdown in the load trigger selector", %{
    conn: admin_conn,
    non_admin_conn: conn
  } do
    {:ok, view, _html} = live(conn, "/observatory")

    view |> element("button[phx-click=toggle_load_selector]") |> render_click()
    refute has_element?(view, "#load-target-picker")

    # Admins keep the target picker
    {:ok, admin_view, _html} = live(admin_conn, "/observatory")

    admin_view |> element("button[phx-click=toggle_load_selector]") |> render_click()
    assert has_element?(admin_view, "#load-target-picker")
  end

  test "admin can select a non-local target via the picker", %{conn: conn} do
    _local = create_target!(%{name: "Local", is_local: true})
    remote = create_target!(%{name: "Remote EU", is_local: false})

    {:ok, view, _html} = live(conn, "/observatory")

    view |> element("button[phx-click=toggle_load_selector]") |> render_click()

    view
    |> element("#load-target-picker button[phx-value-target_id='#{remote.id}']")
    |> render_click()

    assert :sys.get_state(view.pid).socket.assigns.selected_load_target_id == remote.id
  end

  test "target mutation events are refused server-side for non-admins", %{non_admin_conn: conn} do
    {:ok, view, _html} = live(conn, "/observatory")

    targets_before = Target |> Ash.read!(authorize?: false) |> length()

    # Open-modal event is refused with a flash and no modal. Flash messages
    # are not rendered into the page HTML in this app (flash_group is an
    # empty container), so assert the flash on the LiveView socket directly.
    render_click(view, "new_target", %{})
    assert flash_error(view) == "Administrator access required"

    # notify_error also pushes a visible toast notification
    assert_push_event(view, "notification", %{
      type: "error",
      message: "Administrator access required"
    })

    refute has_element?(view, "#target-form")

    # Direct submit is refused and creates nothing
    render_submit(view, "save_target", %{
      "target" => %{
        "name" => "Forged Target",
        "proxy_host" => "example.com",
        "proxy_port" => "8888",
        "phoenix_scheme" => "http",
        "phoenix_host" => "example.com",
        "phoenix_port" => "4000",
        "enabled" => "true"
      }
    })

    assert flash_error(view) == "Administrator access required"
    assert Target |> Ash.read!(authorize?: false) |> length() == targets_before
    refute Target |> Ash.read!(authorize?: false) |> Enum.any?(&(&1.name == "Forged Target"))
  end

  test "target column shows snapshot names and the target filter narrows the run list", %{
    conn: conn
  } do
    alpha = create_run!("Target Alpha")
    beta = create_run!("Target Beta")

    {:ok, view, _html} = live(conn, "/observatory")

    # Both runs visible; the Target column renders the snapshot name
    assert has_element?(view, "#run-#{alpha.id}")
    assert has_element?(view, "#run-#{beta.id}")
    assert has_element?(view, "#run-#{alpha.id}", "Target Alpha")
    assert has_element?(view, "#run-#{beta.id}", "Target Beta")

    # Setting the target filter narrows the list to matching snapshot names
    view
    |> element("#observatory-filters")
    |> render_change(%{"filters" => %{"target" => "Target Alpha"}})

    assert has_element?(view, "#run-#{alpha.id}")
    refute has_element?(view, "#run-#{beta.id}")

    # "(no target)" matches only runs without a snapshot (none here)
    view
    |> element("#observatory-filters")
    |> render_change(%{"filters" => %{"target" => "__none__"}})

    refute has_element?(view, "#run-#{alpha.id}")
    refute has_element?(view, "#run-#{beta.id}")
  end

  defp create_run!(target_name) do
    TestRun
    |> Ash.Changeset.for_create(
      :create,
      %{
        type: :load,
        trigger: "manual",
        protocol: "http",
        payload: "small",
        config: %{"target_snapshot" => %{"name" => target_name}}
      },
      actor: ReactiveProxy.SystemActor.new()
    )
    |> Ash.create!()
  end

  defp flash_error(view) do
    view.pid
    |> :sys.get_state()
    |> then(& &1.socket.assigns.flash)
    |> Phoenix.Flash.get(:error)
  end

  defp create_target!(attrs) do
    defaults = %{
      proxy_host: "127.0.0.1",
      proxy_port: 8888,
      phoenix_scheme: :http,
      phoenix_host: "127.0.0.1",
      phoenix_port: 4000,
      enabled: true
    }

    Target
    |> Ash.Changeset.for_create(:create, Map.merge(defaults, attrs), authorize?: false)
    |> Ash.create!()
  end
end
