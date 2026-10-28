defmodule AlterneraProxyWeb.TenantShow.MembersViewUnmaskedTest do
  @moduledoc """
  "May see masked values" on the Tenant Members tab: the `view_unmasked` flag
  of a membership, offered in the Add Member dialog and the row editor while
  the `:masking_access` gate is on, and marked in the list.

  The checkbox only reflects the rule. The membership's own validation
  refuses a grant, and the last test is about that refusal reaching the
  person who asked.
  """

  use AlterneraProxyWeb.ConnCase, async: true
  import Phoenix.LiveViewTest
  import AlterneraProxy.TestHelpers

  alias AlterneraProxy.Accounts.UserTenantMembership
  alias AlterneraProxy.Licensing

  setup %{conn: conn} do
    unique = System.unique_integer([:positive])
    tenant = create_tenant()
    admin = create_user(%{email: "vu-admin-#{unique}@test.com", current_tenant_id: tenant.id})

    viewer = create_user(%{email: "vu-viewer-#{unique}@test.com"})
    membership = create_membership(viewer, tenant, "log_viewer")

    %{
      conn: log_in_user(conn, admin),
      path: "/tenants/#{tenant.id}?tenants_tab=members",
      tenant: tenant,
      membership: membership,
      unique: unique
    }
  end

  defp gate(on?), do: Licensing.put_test_override(:features, %{masking_access: on?})

  defp reload(membership), do: Ash.get!(UserTenantMembership, membership.id, authorize?: false)

  defp store_flag!(membership) do
    membership
    |> Ash.Changeset.for_update(:update, %{view_unmasked: true},
      actor: AlterneraProxy.SystemActor.new()
    )
    |> Ash.update!()
  end

  defp open_editor(view, membership) do
    view
    |> element("button[phx-click='edit_member_role'][phx-value-member-id='#{membership.id}']")
    |> render_click()
  end

  defp editor(membership), do: "#edit-member-form-#{membership.id}"

  defp checkbox(membership),
    do: "input[type='checkbox']#edit-member-view-unmasked-#{membership.id}"

  defp mark(membership), do: "#member-view-unmasked-#{membership.id}"

  describe "with the gate on" do
    setup do
      gate(true)
    end

    test "the Add Member dialog adds a member with the flag", %{
      conn: conn,
      tenant: tenant,
      unique: unique
    } do
      # Looking an account up by address is a super admin's read.
      super_admin =
        create_user(%{
          email: "vu-super-#{unique}@test.com",
          is_super_admin: true,
          current_tenant_id: tenant.id
        })

      existing = create_user(%{email: "vu-new-#{unique}@test.com"})

      {:ok, view, _html} =
        live(log_in_user(conn, super_admin), "/tenants/#{tenant.id}?tenants_tab=members")

      view |> element("button[phx-click='show_add_member_modal']") |> render_click()

      assert has_element?(view, "label", "May see masked values")

      assert has_element?(
               view,
               "#add-member-view-unmasked-help",
               "Recorded values are shown unmasked to this member. Administrators always may."
             )

      refute has_element?(view, "input[type='checkbox']#add-member-view-unmasked[checked]")

      view
      |> form("#add-member-form", %{
        "email" => to_string(existing.email),
        "role" => "log_viewer",
        "view_unmasked" => "true"
      })
      |> render_submit()

      refute has_element?(view, "#add-member-error")

      assert {:ok, [added]} =
               UserTenantMembership.by_user_and_tenant(existing.id, tenant.id, authorize?: false)

      assert added.role == :log_viewer
      assert added.view_unmasked
      assert has_element?(view, mark(added))
    end

    test "the Add Member dialog shows the box checked and disabled for an Administrator", %{
      conn: conn,
      path: path
    } do
      {:ok, view, _html} = live(conn, path)
      view |> element("button[phx-click='show_add_member_modal']") |> render_click()

      view
      |> form("#add-member-form", %{"email" => "someone@test.com", "role" => "tenant_admin"})
      |> render_change()

      assert has_element?(
               view,
               "input[type='checkbox']#add-member-view-unmasked[checked][disabled]"
             )

      # The address typed so far survives the re-render.
      assert has_element?(view, "#add-member-form input[name='email'][value='someone@test.com']")

      view
      |> form("#add-member-form", %{"role" => "test_admin"})
      |> render_change()

      refute has_element?(view, "input[type='checkbox']#add-member-view-unmasked[disabled]")
      refute has_element?(view, "input[type='checkbox']#add-member-view-unmasked[checked]")
    end

    test "the row editor sets and clears the flag, and the list marks it", %{
      conn: conn,
      path: path,
      membership: membership
    } do
      {:ok, view, _html} = live(conn, path)
      refute has_element?(view, mark(membership))

      open_editor(view, membership)
      assert has_element?(view, checkbox(membership))
      refute has_element?(view, checkbox(membership) <> "[checked]")

      view
      |> form(editor(membership), %{"view_unmasked" => "true"})
      |> render_submit()

      refute has_element?(view, editor(membership))
      assert reload(membership).view_unmasked
      assert reload(membership).role == :log_viewer
      assert has_element?(view, mark(membership) <> "[title='May see masked values']")

      open_editor(view, membership)
      assert has_element?(view, checkbox(membership) <> "[checked]")

      view
      |> form(editor(membership), %{"view_unmasked" => "false"})
      |> render_submit()

      refute reload(membership).view_unmasked
      refute has_element?(view, mark(membership))
    end

    test "an Administrator is shown as implied and keeps the stored flag", %{
      conn: conn,
      path: path,
      membership: membership
    } do
      store_flag!(membership)
      {:ok, view, _html} = live(conn, path)

      open_editor(view, membership)

      view
      |> form(editor(membership), %{"role" => "tenant_admin"})
      |> render_change()

      assert has_element?(view, checkbox(membership) <> "[checked][disabled]")

      view
      |> form(editor(membership), %{"role" => "tenant_admin"})
      |> render_submit()

      promoted = reload(membership)
      assert promoted.role == :tenant_admin
      assert promoted.view_unmasked

      # The role says it: an Administrator carries no mark.
      refute has_element?(view, mark(membership))

      open_editor(view, membership)
      assert has_element?(view, checkbox(membership) <> "[checked][disabled]")
    end

    test "an Administrator without the stored flag is shown checked, and stays without it", %{
      conn: conn,
      path: path,
      tenant: tenant,
      unique: unique
    } do
      other = create_user(%{email: "vu-other-admin-#{unique}@test.com"})
      other_membership = create_membership(other, tenant, "tenant_admin")

      {:ok, view, _html} = live(conn, path)
      open_editor(view, other_membership)

      assert has_element?(view, checkbox(other_membership) <> "[checked][disabled]")

      view |> form(editor(other_membership)) |> render_submit()

      refute reload(other_membership).view_unmasked
      refute has_element?(view, mark(other_membership))
    end

    test "a refusal is shown on the checkbox and the editor stays usable", %{
      conn: conn,
      path: path,
      membership: membership
    } do
      {:ok, view, _html} = live(conn, path)
      open_editor(view, membership)

      # Licensing stops covering it between opening the editor and saving.
      gate(false)

      view
      |> form(editor(membership), %{"view_unmasked" => "true"})
      |> render_submit()

      refute reload(membership).view_unmasked

      assert has_element?(
               view,
               "#edit-member-view-unmasked-#{membership.id}-field",
               "requires a license"
             )

      # Still open, on what was submitted, and a save without the flag works.
      assert has_element?(view, checkbox(membership) <> "[checked]")

      view
      |> form(editor(membership), %{"role" => "test_admin", "view_unmasked" => "false"})
      |> render_submit()

      refute has_element?(view, editor(membership))
      assert reload(membership).role == :test_admin
      refute reload(membership).view_unmasked
    end
  end

  describe "with the gate off" do
    setup do
      # The test env runs at `level: :none`; a module-scoped level keeps the
      # file async.
      Logger.put_module_level(AlterneraProxyWeb.TenantShow.MembersTab, :error)
      on_exit(fn -> Logger.delete_module_level(AlterneraProxyWeb.TenantShow.MembersTab) end)

      gate(false)
    end

    test "neither dialog nor row editor nor list shows anything of it", %{
      conn: conn,
      path: path,
      membership: membership
    } do
      store_flag!(membership)
      {:ok, view, html} = live(conn, path)

      refute html =~ "May see masked values"
      refute has_element?(view, mark(membership))

      view |> element("button[phx-click='show_add_member_modal']") |> render_click()
      refute has_element?(view, "#add-member-view-unmasked")

      open_editor(view, membership)
      refute has_element?(view, checkbox(membership))
      refute render(view) =~ "May see masked values"

      # The role editor works as before and leaves the stored flag alone.
      view
      |> form(editor(membership), %{"role" => "test_admin"})
      |> render_submit()

      saved = reload(membership)
      assert saved.role == :test_admin
      assert saved.view_unmasked
    end

    test "a hand-made grant is refused, logged and told", %{
      conn: conn,
      path: path,
      membership: membership
    } do
      {:ok, view, _html} = live(conn, path)
      open_editor(view, membership)

      log =
        ExUnit.CaptureLog.capture_log(fn ->
          view
          |> with_target("[data-palette-section='Tenant Members']")
          |> render_submit("update_member_role", %{
            "member-id" => membership.id,
            "role" => "log_viewer",
            "view_unmasked" => "true"
          })
        end)

      assert log =~ "Failed to update member role"
      refute reload(membership).view_unmasked

      assert_push_event(view, "notification", %{type: "error", message: message})
      assert message =~ "May see masked values: requires a license"
      assert has_element?(view, editor(membership))
    end
  end
end
