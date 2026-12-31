defmodule AlterneraWeb.AdminTenantsPartitionIntervalGateTest do
  @moduledoc """
  New Tenant offered a Partition Interval that is forced to weekly without
  the advanced_retention feature and cannot be changed later. The field now
  follows the feature; without it a note says traffic is partitioned weekly.
  """
  use AlterneraWeb.ConnCase, async: true

  import Phoenix.LiveViewTest
  import Alternera.TestHelpers

  require Ash.Query
  alias Alternera.Accounts.Tenant

  setup %{conn: conn} do
    Alternera.Licensing.put_test_override(:pro, true)
    home = create_tenant()
    admin = create_user(%{is_super_admin: true, current_tenant_id: home.id})
    %{conn: log_in_user(conn, admin)}
  end

  test "without advanced retention the field is replaced by a note and a choice is not stored",
       %{conn: conn} do
    Alternera.Licensing.put_test_override(:features, %{
      super_admin_bypass: true,
      advanced_retention: false
    })

    {:ok, view, _html} = live(conn, "/admin?admin_tab=tenants")
    view |> element("button[phx-click='show_create_tenant_modal']") |> render_click()

    refute has_element?(view, "#tenant_partition_interval")
    assert has_element?(view, "#tenant-partition-interval-note")

    name = "Weekly only #{System.unique_integer([:positive])}"

    # The select is gone from the DOM, so the interval rides along as extra
    # submit data, the way a crafted request would send it.
    view
    |> form("#create-tenant-form", %{"tenant" => %{"name" => name}})
    |> render_submit(%{"tenant" => %{"partition_interval" => "day"}})

    assert %Tenant{partition_interval: :week} =
             Tenant |> Ash.Query.filter(name == ^name) |> Ash.read_one!(authorize?: false)
  end

  test "with advanced retention the field is offered", %{conn: conn} do
    Alternera.Licensing.put_test_override(:features, %{
      super_admin_bypass: true,
      advanced_retention: true
    })

    {:ok, view, _html} = live(conn, "/admin?admin_tab=tenants")
    view |> element("button[phx-click='show_create_tenant_modal']") |> render_click()

    assert has_element?(view, "#tenant_partition_interval")
    refute has_element?(view, "#tenant-partition-interval-note")
  end

  test "an hourly tenant can be created, with its retention in hours", %{conn: conn} do
    Alternera.Licensing.put_test_override(:features, %{
      super_admin_bypass: true,
      advanced_retention: true
    })

    {:ok, view, _html} = live(conn, "/admin?admin_tab=tenants")
    view |> element("button[phx-click='show_create_tenant_modal']") |> render_click()

    name = "Hourly #{System.unique_integer([:positive])}"

    view
    |> form("#create-tenant-form", %{
      "tenant" => %{"name" => name, "partition_interval" => "hour"}
    })
    |> render_submit()

    assert %Tenant{partition_interval: :hour, http_exchanges_retention: 168} =
             Tenant |> Ash.Query.filter(name == ^name) |> Ash.read_one!(authorize?: false)
  end
end
