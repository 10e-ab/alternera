defmodule AlterneraProxyWeb.WorkbenchResourceUiItemTest do
  @moduledoc """
  A resource package's own Workbench item (`Workbench.ResourceUiItem`), on
  the finance package's Unit converter: the tab opens on the unit it was
  asked for, keeps what the reader picks in its state and in the key a
  reload opens, toasts what the surface flashes, and refuses a key whose
  tenant the user has no role in.
  """

  use AlterneraProxyWeb.ConnCase, async: true
  import Phoenix.LiveViewTest
  import AlterneraProxy.TestHelpers

  alias AlterneraProxy.Resources.Records
  alias AlterneraProxy.Resources.Registry
  alias AlterneraProxy.Resources.UIHost
  alias AlterneraProxyWeb.Workbench
  alias AlterneraProxyWeb.Workbench.ResourceUiItem
  alias AlterneraProxyWeb.WorkbenchLive

  setup %{conn: conn} do
    set_feature_flag(:workbench_enabled, true)
    tenant = create_tenant()
    admin = create_user(%{current_tenant_id: tenant.id})
    ctx = %{tenant_id: tenant.id, actor: admin}
    unit = Registry.get("finance.unit_of_measure")
    {:ok, g} = Records.create(unit, ctx, %{code: "G", name: "Gram"})

    {:ok, _kg} =
      Records.create(unit, ctx, %{code: "KG", name: "Kilogram", base_unit_id: g.id, factor: 1000})

    {:ok, conn: log_in_user(conn, admin), tenant: tenant, admin: admin}
  end

  defp mount_workbench(conn, key) do
    {:ok, view, _html} = live_isolated(conn, WorkbenchLive, session: %{})
    render_hook(view, "init", %{"url" => "http://localhost/resources", "stored" => nil})
    render_hook(view, "open", %{"item" => key})
    view
  end

  defp last_persisted(%{proxy: {ref, _topic, _pid}} = view, last \\ nil) do
    receive do
      {^ref, {:push_event, "workbench:persist", payload}} -> last_persisted(view, payload)
    after
      0 -> last || flunk("the Workbench stored nothing")
    end
  end

  test "keys name the tenant, the owner, the item and what it was opened on", %{tenant: tenant} do
    key = ResourceUiItem.key(tenant.id, "finance", :converter, "KG")
    assert key == "resource-ui:#{tenant.id}:finance:converter?arg=KG"
    assert {:ok, {ResourceUiItem, _id}} = Workbench.parse_key(key)
    assert :error = Workbench.parse_key("resource-ui:not-a-tenant:finance:converter")
  end

  test "the converter opens on its unit and keeps what the reader picks", %{
    conn: conn,
    tenant: tenant
  } do
    key = ResourceUiItem.key(tenant.id, "finance", :converter, "KG")
    view = mount_workbench(conn, key)

    assert has_element?(view, "#workbench-tab-0-select", "Convert · KG")
    assert has_element?(view, "#p0-rui-converter-results [data-unit=G]", "1000")

    view
    |> element("#p0-rui-converter-form")
    |> render_change(%{"from" => "G", "amount" => "500"})

    assert has_element?(view, "#p0-rui-converter-results [data-unit=KG]", "0.5")

    # The key a reload opens carries the params (the last of the stored states).
    assert [%{key: stored} | _] = last_persisted(view).items
    assert stored =~ "p_from=G"
    assert stored =~ "p_amount=500"

    view |> element("#p0-rui-converter-reload") |> render_click()
    assert_push_event(view, "notification", %{type: "info", message: "Units read again: 2"})
  end

  test "a tenant the user has no role in opens nothing", %{conn: conn} do
    other = create_tenant()
    view = mount_workbench(conn, ResourceUiItem.key(other.id, "finance", :converter))
    refute has_element?(view, "#workbench-tab-0-select")
  end

  test "an item no package declares opens nothing", %{conn: conn, tenant: tenant} do
    view = mount_workbench(conn, ResourceUiItem.key(tenant.id, "finance", :nope))
    refute has_element?(view, "#workbench-tab-0-select")
  end

  test "a broadcast reaches each tab's own subscribers once", %{tenant: tenant, admin: admin} do
    {:ok, state} =
      ResourceUiItem.load("#{tenant.id}:finance:converter", %{
        current_user: admin,
        tenant_id: tenant.id
      })

    key = ResourceUiItem.key(tenant.id, "finance", :converter)
    tab = %{key: key, state: state}
    topic = "resource_ui:finance:#{tenant.id}:rates"
    cid = %Phoenix.LiveComponent.CID{cid: 1}

    assert {:ok, state, []} =
             ResourceUiItem.handle_info(
               {:alternera_resource_ui, {:workbench, key}, {:subscribe, topic, cid}},
               tab,
               %{}
             )

    assert MapSet.member?(state.subscriptions[topic], cid)
    # Not this tab's: the item leaves it to the others.
    assert :unhandled =
             ResourceUiItem.handle_info(
               {:alternera_resource_ui, {:workbench, "other"}, :records_changed},
               tab,
               %{}
             )

    assert :unhandled =
             ResourceUiItem.handle_info(
               {:alternera_resource_ui_broadcast, topic, {"rates", 1}},
               %{tab | state: state},
               %{}
             )

    assert {:ok, _state, [{:notify, :warning, "Careful"}]} =
             ResourceUiItem.handle_info(
               {:alternera_resource_ui, {:workbench, key}, {:notify, :warning, "Careful"}},
               tab,
               %{}
             )

    assert ResourceUiItem.deactivate(%{tab | state: state}, []).subscriptions == %{}
  end

  test "a tab a reload restored, its params in its key, still answers its components",
       %{conn: conn, tenant: tenant} do
    key = ResourceUiItem.key(tenant.id, "finance", :converter, "KG") <> "&p_from=G&p_amount=500"
    view = mount_workbench(conn, key)
    assert has_element?(view, "#p0-rui-converter-results [data-unit=KG]", "0.5")

    view
    |> element("#p0-rui-converter-form")
    |> render_change(%{"from" => "G", "amount" => "2000"})

    assert has_element?(view, "#p0-rui-converter-results [data-unit=KG]", "2")

    # Enter in Amount submits the form: the same change, not a page reload.
    view
    |> element("#p0-rui-converter-form")
    |> render_submit(%{"from" => "G", "amount" => "3000"})

    assert has_element?(view, "#p0-rui-converter-results [data-unit=KG]", "3")
  end

  test "opening the same unit again selects the restored tab rather than a second one",
       %{conn: conn, tenant: tenant} do
    base = ResourceUiItem.key(tenant.id, "finance", :converter, "KG")
    view = mount_workbench(conn, base <> "&p_from=G")
    render_hook(view, "open", %{"item" => base})

    assert [_one] =
             view
             |> render()
             |> LazyHTML.from_fragment()
             |> LazyHTML.query("[id^=workbench-tab-][id$=-select]")
             |> Enum.to_list()

    # Another unit is another tab.
    render_hook(view, "open", %{
      "item" => ResourceUiItem.key(tenant.id, "finance", :converter, "G")
    })

    assert has_element?(view, "#workbench-tab-1-select")
  end

  test "a topic is left only when no other open tab's components hear it",
       %{tenant: tenant, admin: admin} do
    topic = "resource_ui:finance:#{tenant.id}:rates"
    cid = %Phoenix.LiveComponent.CID{cid: 1}

    tab = fn arg ->
      {:ok, state} =
        ResourceUiItem.load("#{tenant.id}:finance:converter?arg=#{arg}", %{
          current_user: admin,
          tenant_id: tenant.id
        })

      key = ResourceUiItem.key(tenant.id, "finance", :converter, arg)

      {:ok, state, []} =
        ResourceUiItem.handle_info(
          {:alternera_resource_ui, {:workbench, key}, {:subscribe, topic, cid}},
          %{key: key, state: state},
          %{}
        )

      %{type: ResourceUiItem, key: key, state: state}
    end

    a = tab.("KG")
    b = tab.("G")

    # B still hears the topic: A leaving keeps the subscription.
    ResourceUiItem.deactivate(a, [b])
    UIHost.broadcast(topic, :still)
    assert_receive {:alternera_resource_ui_broadcast, ^topic, :still}

    # The last tab leaving drops it.
    ResourceUiItem.deactivate(b, [])
    UIHost.broadcast(topic, :gone)
    refute_receive {:alternera_resource_ui_broadcast, ^topic, :gone}, 50
  end

  test "a tab opens a resource in its own tenant", %{tenant: tenant, admin: admin} do
    {:ok, state} =
      ResourceUiItem.load("#{tenant.id}:finance:converter", %{
        current_user: admin,
        tenant_id: tenant.id
      })

    key = ResourceUiItem.key(tenant.id, "finance", :converter)
    request = {:open, {:resource, AlterneraProxy.Resources.Finance.UnitOfMeasure}}

    assert {:ok, _state, [{:push_event, "workbench:navigate", %{href: href}}]} =
             ResourceUiItem.handle_info(
               {:alternera_resource_ui, {:workbench, key}, request},
               %{key: key, state: state},
               %{}
             )

    assert href == "/resources/finance.unit_of_measure?tenant_id=#{tenant.id}"
  end
end
