defmodule AlterneraProxyWeb.AccessChangedReloadTest do
  @moduledoc """
  A LiveView decides at mount what the user may do and never asks again, so a
  demoted admin, a removed or disabled member or a member of a disabled tenant
  kept every control an open page offered. A change to any of those now
  reloads the user's open pages (`Changes.BroadcastAccessChanged`), and the
  reload runs the checks again.
  """

  use AlterneraProxyWeb.ConnCase, async: true

  import Phoenix.LiveViewTest
  import AlterneraProxy.TestHelpers

  alias AlterneraProxy.Accounts.UserTenantMembership

  setup %{conn: conn} do
    tenant = create_tenant()
    admin = create_user(%{current_tenant_id: tenant.id})

    {:ok, [membership]} =
      UserTenantMembership.by_user_and_tenant(admin.id, tenant.id,
        authorize?: false,
        tenant: tenant.id
      )

    {:ok, conn: log_in_user(conn, admin), tenant: tenant, admin: admin, membership: membership}
  end

  defp update_membership!(membership, attrs),
    do: Ash.update!(membership, attrs, authorize?: false, tenant: membership.tenant_id)

  test "demoting a tenant admin reloads their open tenant page", ctx do
    {:ok, view, _html} = live(ctx.conn, "/tenants/#{ctx.tenant.id}")
    render_async(view, 5_000)

    update_membership!(ctx.membership, %{role: :log_viewer})

    assert_redirect(view, "/")
  end

  test "disabling the membership reloads the page", ctx do
    {:ok, view, _html} = live(ctx.conn, "/tenants/#{ctx.tenant.id}")
    render_async(view, 5_000)

    update_membership!(ctx.membership, %{disabled: true})

    assert_redirect(view, "/")
  end

  test "removing the membership reloads the page", ctx do
    {:ok, view, _html} = live(ctx.conn, "/tests")
    render_async(view, 5_000)

    Ash.destroy!(ctx.membership, authorize?: false, tenant: ctx.tenant.id)

    assert_redirect(view, "/")
  end

  test "disabling the tenant reloads its members' pages", ctx do
    {:ok, view, _html} = live(ctx.conn, "/tests")
    render_async(view, 5_000)

    Ash.update!(ctx.tenant, %{disabled: true}, action: :update, authorize?: false)

    assert_redirect(view, "/")
  end

  test "a change to super-admin status reaches the user's pages", ctx do
    Phoenix.PubSub.subscribe(AlterneraProxy.PubSub, "user_status:#{ctx.admin.id}")

    promoted =
      Ash.update!(ctx.admin, %{is_super_admin: true},
        action: :update_admin_status,
        authorize?: false
      )

    assert_receive :access_changed

    Ash.update!(promoted, %{is_super_admin: false},
      action: :update_admin_status,
      authorize?: false
    )

    assert_receive :access_changed
  end

  test "a change to what the tenant masks reloads its members' pages", ctx do
    {:ok, view, _html} = live(ctx.conn, "/monitor")
    render_async(view, 5_000)

    Ash.update!(ctx.tenant, %{mask_headers: ["x-secret"]}, action: :update, authorize?: false)

    assert_redirect(view, "/")
  end

  test "the member who made the change is not reloaded", ctx do
    {:ok, view, _html} = live(ctx.conn, "/tests")
    render_async(view, 5_000)

    Ash.update!(ctx.tenant, %{mask_headers: ["x-secret"]}, action: :update, actor: ctx.admin)

    refute_redirected(view, "/")
  end

  test "an unrelated change to the tenant does not", ctx do
    {:ok, view, _html} = live(ctx.conn, "/tests")
    render_async(view, 5_000)

    Ash.update!(ctx.tenant, %{name: "renamed"}, action: :update, authorize?: false)

    refute_redirected(view, "/")
  end
end
