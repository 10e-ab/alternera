defmodule AlterneraWeb.WorkbenchTenantAccessTest do
  @moduledoc """
  The Workbench works only in tenants the user may work in.

  Items such as `ClientItem` and `TriggerItem` read their tenant out of the
  key the browser sends; a `new` key reads no record, so its tab used to
  open for any tenant id and answer tenant-scoped reads there. And the
  Workbench, rendered from the root layout outside the page's
  `live_session`, took the user's persisted `current_tenant_id` as its
  tenant even after the membership was revoked.
  """

  use AlterneraWeb.ConnCase, async: true
  import Phoenix.LiveViewTest
  import Alternera.TestHelpers

  alias Alternera.Accounts.UserTenantMembership
  alias AlterneraWeb.Workbench.{ClientItem, TriggerItem}
  alias AlterneraWeb.WorkbenchLive

  setup do
    set_feature_flag(:workbench_enabled, true)
    :ok
  end

  defp mount_workbench(conn) do
    {:ok, view, _html} = live_isolated(conn, WorkbenchLive, session: %{})
    render_hook(view, "init", %{"url" => "http://localhost/monitor", "stored" => nil})
    view
  end

  defp open(view, key), do: render_hook(view, "open", %{"item" => key})

  defp page_tenant_id(view), do: :sys.get_state(view.pid).socket.assigns.page_tenant_id

  test "a new item keyed to a tenant the user does not belong to does not open", %{conn: conn} do
    home = create_tenant()
    other = create_tenant()
    user = create_user(%{current_tenant_id: home.id})

    view = mount_workbench(log_in_user(conn, user))

    open(view, ClientItem.key(other.id, :new))
    refute has_element?(view, "#workbench-tab-0-select")

    open(view, TriggerItem.key(other.id, {:new, :source}))
    refute has_element?(view, "#workbench-tab-0-select")

    # Control: the same item in the user's own tenant opens.
    open(view, ClientItem.key(home.id, :new))
    assert has_element?(view, "#workbench-tab-0-select")
  end

  test "an item of a suspended tenant the user belongs to does not open", %{conn: conn} do
    home = create_tenant()
    suspended = create_tenant()
    user = create_user(%{current_tenant_id: home.id})
    create_membership(user, suspended, "tenant_admin")
    Ash.update!(suspended, %{disabled: true}, action: :update, authorize?: false)

    view = mount_workbench(log_in_user(conn, user))

    open(view, ClientItem.key(suspended.id, :new))
    refute has_element?(view, "#workbench-tab-0-select")
  end

  test "a user whose only membership is revoked gets a Workbench with no tenant", %{conn: conn} do
    revoked = create_tenant()
    user = create_user(%{current_tenant_id: revoked.id})
    conn = log_in_user(conn, user)

    # Control: while the membership holds, the Workbench is in that tenant.
    assert page_tenant_id(mount_workbench(conn)) == revoked.id

    {:ok, [membership]} =
      UserTenantMembership.by_user_and_tenant(user.id, revoked.id,
        authorize?: false,
        tenant: revoked.id
      )

    Ash.update!(membership, %{disabled: true}, authorize?: false, tenant: revoked.id)

    view = mount_workbench(conn)
    assert page_tenant_id(view) == nil

    open(view, ClientItem.key(revoked.id, :new))
    refute has_element?(view, "#workbench-tab-0-select")
  end
end
