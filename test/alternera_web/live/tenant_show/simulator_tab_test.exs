defmodule AlterneraWeb.TenantShow.SimulatorTabTest do
  @moduledoc """
  The Simulator page of the tenant settings: which hosts simulations may call,
  what a host may be, and that only a tenant admin, with the switch on, writes.
  """
  use AlterneraWeb.ConnCase, async: true

  import Alternera.SimulatorFixtures
  import Phoenix.LiveViewTest

  alias Alternera.MaskingFixtures
  alias Alternera.TestHelpers
  alias Alternera.Testing.SimulatorHost

  @notify_timeout 5_000

  setup %{conn: conn} do
    tenant = switch_simulator(TestHelpers.create_tenant(), true)
    admin = MaskingFixtures.member(tenant, "tenant_admin", %{timezone: "Asia/Tokyo"})
    %{conn: TestHelpers.log_in_user(conn, admin), tenant: tenant, admin: admin}
  end

  defp open_page(ctx) do
    {:ok, view, _html} = live(ctx.conn, "/tenants/#{ctx.tenant.id}?tenants_tab=simulator")
    view
  end

  defp stored(tenant), do: SimulatorHost.list!(actor: %{system: true}, tenant: tenant.id)

  defp type(view, params),
    do: view |> form("#simulator-host-form", %{"host" => params}) |> render_change()

  defp save(view, params),
    do: view |> form("#simulator-host-form", %{"host" => params}) |> render_submit()

  # An event as a client would push it by hand, whatever the page shows.
  defp forge(view, event, params),
    do: view |> with_target("#simulator-hosts-tab") |> render_click(event, params)

  defp assert_error(view, message),
    do:
      assert_push_event(
        view,
        "notification",
        %{type: "error", message: ^message},
        @notify_timeout
      )

  test "lists each host, its rate and when it was added in the viewer's timezone", ctx do
    limited = allow_host(ctx, "integration.example.com", 1200)
    free = allow_host(ctx, "*.qa.example.com")
    _another_tenants = allow_host(%{tenant: TestHelpers.create_tenant()}, "other.example.com")
    view = open_page(ctx)

    assert has_element?(view, "#simulator-host-#{limited.id}", "integration.example.com")
    assert has_element?(view, "#simulator-host-rate-#{limited.id}", "1,200 a second")
    assert has_element?(view, "#simulator-host-rate-#{free.id}", "None")

    added =
      limited.inserted_at
      |> DateTime.shift_zone!("Asia/Tokyo")
      |> Calendar.strftime("%Y-%m-%d %H:%M")

    assert has_element?(view, "#simulator-hosts-list", added)
    refute has_element?(view, "#simulator-hosts-list", "other.example.com")
  end

  test "says what a typed host covers, and adds it", ctx do
    view = open_page(ctx)
    assert has_element?(view, "#simulator-hosts-list", "No allowed hosts")
    view |> element("#new-simulator-host") |> render_click()

    type(view, %{"host_pattern" => "api.example.com"})
    assert has_element?(view, "#simulator-host-hint", "This host alone.")

    type(view, %{"host_pattern" => "*.example.com"})

    assert has_element?(
             view,
             "#simulator-host-hint",
             "Every host below example.com, not example.com itself."
           )

    save(view, %{"host_pattern" => " *.QA.example.com ", "max_per_second" => "6"})
    refute has_element?(view, "#simulator-host-form")
    assert [%{host_pattern: "*.qa.example.com", max_per_second: 6} = host] = stored(ctx.tenant)
    assert has_element?(view, "#simulator-host-rate-#{host.id}", "6 a second")
  end

  test "refuses any host, a port and a rate out of range", ctx do
    view = open_page(ctx)
    view |> element("#new-simulator-host") |> render_click()

    for typed <- ["*", ".*", "api.example.com:8443", "api.*.example.com"] do
      type(view, %{"host_pattern" => typed})
      assert has_element?(view, "#simulator-host-hint", "Write one host")
      save(view, %{"host_pattern" => typed})
      assert has_element?(view, "#simulator-host-form-error", "Write one host")
    end

    save(view, %{"host_pattern" => "  "})
    assert has_element?(view, "#simulator-host-form-error", "Write a host.")

    for rate <- ["0", "100001", "1.5"] do
      save(view, %{"host_pattern" => "api.example.com", "max_per_second" => rate})
      assert has_element?(view, "#simulator-host-form-error", "from 1 to 100,000")
    end

    assert stored(ctx.tenant) == []
  end

  test "says that a host is already there, when added and when renamed", ctx do
    allow_host(ctx, "api.example.com")
    other = allow_host(ctx, "orders.example.com")
    view = open_page(ctx)

    view |> element("#new-simulator-host") |> render_click()
    save(view, %{"host_pattern" => "API.example.com"})
    assert has_element?(view, "#simulator-host-form-error", "That host is already in the list.")

    view |> element("#edit-simulator-host-#{other.id}") |> render_click()
    save(view, %{"host_pattern" => "api.example.com"})
    assert has_element?(view, "#simulator-host-form-error", "That host is already in the list.")
    assert length(stored(ctx.tenant)) == 2
  end

  test "edits and deletes one", ctx do
    host = allow_host(ctx, "api.example.com", 6)
    view = open_page(ctx)

    view |> element("#edit-simulator-host-#{host.id}") |> render_click()
    assert has_element?(view, "#simulator-host-rate[value='6']")
    save(view, %{"host_pattern" => "api.example.com", "max_per_second" => ""})
    assert has_element?(view, "#simulator-host-rate-#{host.id}", "None")
    assert [%{max_per_second: nil}] = stored(ctx.tenant)

    view |> element("#delete-simulator-host-#{host.id}[data-confirm]") |> render_click()
    refute has_element?(view, "#simulator-host-#{host.id}")
    assert stored(ctx.tenant) == []
  end

  test "another tenant's host is neither edited nor deleted", ctx do
    other = TestHelpers.create_tenant()
    foreign = allow_host(%{tenant: other}, "api.example.com")
    view = open_page(ctx)

    for id <- [foreign.id, "not-an-id"], event <- ["edit_host", "delete_host"] do
      forge(view, event, %{"id" => id})
      assert_error(view, "That host is gone.")
    end

    refute has_element?(view, "#simulator-host-form")
    assert [_kept] = stored(other)
  end

  test "with the simulator turned off under the open page nothing is written", ctx do
    host = allow_host(ctx, "api.example.com")
    view = open_page(ctx)
    view |> element("#new-simulator-host") |> render_click()
    switch_simulator(ctx.tenant, false)

    forge(view, "save_host", %{"host" => %{"host_pattern" => "orders.example.com"}})
    assert has_element?(view, "#simulator-host-form-error", "turned off for this tenant")
    forge(view, "delete_host", %{"id" => host.id})
    assert_error(view, "The simulator is turned off for this tenant.")
    assert [%{host_pattern: "api.example.com"}] = stored(ctx.tenant)
  end

  test "who is no longer a tenant admin writes nothing", ctx do
    host = allow_host(ctx, "api.example.com")
    view = open_page(ctx)
    view |> element("#new-simulator-host") |> render_click()
    MaskingFixtures.set_role_unannounced(ctx.admin, ctx.tenant, "developer")

    forge(view, "save_host", %{"host" => %{"host_pattern" => "orders.example.com"}})
    assert has_element?(view, "#simulator-host-form-error", "You don't have permission to save")
    forge(view, "delete_host", %{"id" => host.id})
    assert_error(view, "You don't have permission to delete an allowed host.")
    assert [%{host_pattern: "api.example.com"}] = stored(ctx.tenant)
  end
end
