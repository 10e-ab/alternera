defmodule AlterneraProxyWeb.ProxyMonitor.PassthroughRecordHostTest do
  @moduledoc """
  Record Host on a Passthrough tab row removes every Passthrough Hosts entry
  the host falls under. An exact entry goes at once; a `*.` entry also covers
  every other host below it, so removing it records those too, and the
  removal waits for a confirmation that says so.
  """

  use AlterneraProxyWeb.ConnCase, async: true

  import Phoenix.LiveViewTest
  import AlterneraProxy.TestHelpers

  alias AlterneraProxy.Accounts.Tenant
  alias AlterneraProxy.Proxy.PassthroughStatsCollector

  @tab "/monitor?monitor_tab=passthrough"
  @host "a.example.test"
  @modal "#passthrough-record-host-confirm"
  @record_host_button "#passthrough_actions_dropdown_passthrough_a_example_test " <>
                        "button[phx-click='stop_ignoring_host']"

  setup %{conn: conn} do
    tenant = create_tenant()

    user =
      create_user(%{
        name: "Passthrough Record Host User",
        current_tenant_id: tenant.id,
        timezone: "UTC",
        auto_pause_on_expand: false
      })

    PassthroughStatsCollector.record_passthrough_request(tenant.id, %{
      type: :https_passthrough,
      host: @host
    })

    # A call after the cast: the host is in before the tab reads it.
    PassthroughStatsCollector.get_current_stats(tenant.id)

    {:ok, conn: log_in_user(conn, user), tenant: tenant}
  end

  defp set_ignored_hosts(tenant, hosts) do
    tenant
    |> Ash.Changeset.for_update(:update, %{ignored_hosts: hosts})
    |> Ash.update!(authorize?: false)
  end

  defp ignored_hosts(tenant), do: Ash.get!(Tenant, tenant.id, authorize?: false).ignored_hosts

  defp click_record_host(view) do
    view
    |> element(@record_host_button)
    |> render_click()
  end

  test "an exact entry is removed at once, with no confirmation", %{conn: conn, tenant: tenant} do
    set_ignored_hosts(tenant, [@host])
    {:ok, view, _html} = live(conn, @tab)
    render_async(view, 5_000)

    click_record_host(view)

    refute has_element?(view, @modal)
    assert ignored_hosts(tenant) == []
  end

  test "a wildcard covering the host waits for the confirmation", %{conn: conn, tenant: tenant} do
    set_ignored_hosts(tenant, ["*.example.test", "other.test"])
    {:ok, view, _html} = live(conn, @tab)
    render_async(view, 5_000)

    click_record_host(view)

    assert has_element?(view, @modal)
    assert has_element?(view, "[id='passthrough-record-host-confirm-entry-*.example.test']")

    assert has_element?(
             view,
             "[id='passthrough-record-host-confirm-wildcard-*.example.test']",
             "also covers other hosts: they will be recorded too."
           )

    assert ignored_hosts(tenant) == ["*.example.test", "other.test"]

    view |> element("#passthrough-record-host-confirm-button") |> render_click()

    refute has_element?(view, @modal)
    assert ignored_hosts(tenant) == ["other.test"]
  end

  test "a wildcard added while the modal is open is named before it is removed",
       %{conn: conn, tenant: tenant} do
    set_ignored_hosts(tenant, ["*.example.test", "other.test"])
    {:ok, view, _html} = live(conn, @tab)
    render_async(view, 5_000)

    click_record_host(view)
    set_ignored_hosts(tenant, ["*.example.test", "*.test", "other.test"])

    view |> element("#passthrough-record-host-confirm-button") |> render_click()

    assert has_element?(view, "[id='passthrough-record-host-confirm-wildcard-*.test']")
    assert ignored_hosts(tenant) == ["*.example.test", "*.test", "other.test"]

    view |> element("#passthrough-record-host-confirm-button") |> render_click()

    refute has_element?(view, @modal)
    assert ignored_hosts(tenant) == ["other.test"]
  end

  test "cancel leaves the list unchanged and closes the modal", %{conn: conn, tenant: tenant} do
    set_ignored_hosts(tenant, ["*.example.test", "other.test"])
    {:ok, view, _html} = live(conn, @tab)
    render_async(view, 5_000)

    click_record_host(view)
    assert has_element?(view, @modal)

    view |> element("#passthrough-record-host-cancel-button") |> render_click()

    refute has_element?(view, @modal)
    assert ignored_hosts(tenant) == ["*.example.test", "other.test"]
  end
end
