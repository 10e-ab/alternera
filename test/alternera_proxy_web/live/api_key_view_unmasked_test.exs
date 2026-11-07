defmodule AlterneraProxyWeb.ApiKeyViewUnmaskedTest do
  @moduledoc """
  "May see masked values" on the API key dialogs: the `view_unmasked` flag
  of a key, on Settings → API & Integration (create and edit) and on the
  tenant page's API & Integration tab (edit).

  It is offered only while the `:masking_access` gate is on AND the user may
  see the recorded values of the tenant the form has selected, since a key
  cannot be granted more than its owner holds. `AlterneraProxy.Accounts.ApiKey`
  is what refuses; the dialog shows the refusal and stays open.
  """

  use AlterneraProxyWeb.ConnCase, async: true
  import Phoenix.LiveViewTest
  import AlterneraProxy.TestHelpers
  import Ecto.Query

  alias AlterneraProxy.Accounts.ApiKey
  alias AlterneraProxy.Accounts.UserTenantMembership
  alias AlterneraProxy.Licensing
  alias AlterneraProxy.MaskingFixtures

  @settings_path "/settings?settings_tab=api"

  defp gate(on?), do: Licensing.put_test_override(:features, %{masking_access: on?})

  defp reload(key), do: Ash.get!(ApiKey, key.id, authorize?: false)

  defp keys_of(user) do
    ApiKey
    |> Ash.Query.for_read(:read)
    |> Ash.Query.do_filter(user_id: user.id)
    |> Ash.read!(authorize?: false)
  end

  # A flag stored while the gate was on and the owner could grant it. The
  # key's validation judges the writer, so the row is written directly.
  defp store_key_flag!(key) do
    {1, _} =
      from(k in "api_keys", where: k.id == type(^key.id, Ecto.UUID))
      |> AlterneraProxy.Repo.update_all(set: [view_unmasked: true])

    :ok
  end

  defp store_membership_flag!(user, tenant) do
    {:ok, [membership]} =
      UserTenantMembership.by_user_and_tenant(user.id, tenant.id, authorize?: false)

    membership
    |> Ash.Changeset.for_update(:update, %{view_unmasked: true},
      actor: AlterneraProxy.SystemActor.new()
    )
    |> Ash.update!()
  end

  defp open_create(view) do
    view |> element("button[phx-click='show_create_modal']") |> render_click()
  end

  defp open_edit(view, key) do
    view
    |> element("button[phx-click='edit_api_key'][phx-value-api-key-id='#{key.id}']")
    |> render_click()
  end

  @create_box "input[type='checkbox']#create-api-key-view-unmasked"
  @edit_box "input[type='checkbox']#edit-api-key-view-unmasked"

  describe "Settings, a tenant admin, gate on" do
    setup %{conn: conn} do
      gate(true)
      tenant = create_tenant()
      user = create_user(%{current_tenant_id: tenant.id})
      %{conn: log_in_user(conn, user), tenant: tenant, user: user}
    end

    test "creates a key with the flag and the list marks it", %{conn: conn, user: user} do
      {:ok, view, _html} = live(conn, @settings_path)
      open_create(view)

      assert has_element?(view, "#create-api-key-form label", "May see masked values")

      assert has_element?(
               view,
               "#create-api-key-view-unmasked-help",
               "Recorded values are shown unmasked to this key. " <>
                 "Administrator and Super Admin keys always may."
             )

      view
      |> form("#create-api-key-form", %{
        "create_api_key" => %{
          "name" => "Unmasked reader",
          "role" => "log_viewer",
          "view_unmasked" => "true"
        }
      })
      |> render_submit()

      assert [key] = keys_of(user)
      assert key.role == :log_viewer
      assert key.view_unmasked

      assert has_element?(
               view,
               "#user-api-key-view-unmasked-#{key.id}[title='May see masked values']"
             )
    end

    test "a key created without ticking the box does not carry it", %{conn: conn, user: user} do
      {:ok, view, _html} = live(conn, @settings_path)
      open_create(view)

      view
      |> form("#create-api-key-form", %{
        "create_api_key" => %{"name" => "Plain", "role" => "log_viewer"}
      })
      |> render_submit()

      assert [key] = keys_of(user)
      refute key.view_unmasked
      refute has_element?(view, "#user-api-key-view-unmasked-#{key.id}")
    end

    test "an Administrator key shows the box checked and disabled, and carries no mark", %{
      conn: conn,
      user: user
    } do
      {:ok, view, _html} = live(conn, @settings_path)
      open_create(view)

      view
      |> form("#create-api-key-form", %{
        "create_api_key" => %{"name" => "Admin key", "role" => "tenant_admin"}
      })
      |> render_change()

      assert has_element?(view, @create_box <> "[checked][disabled]")

      # The name typed so far survives the re-render.
      assert has_element?(view, "#create_api_key_name[value='Admin key']")

      view
      |> form("#create-api-key-form", %{
        "create_api_key" => %{"name" => "Admin key", "role" => "tenant_admin"}
      })
      |> render_submit()

      assert [key] = keys_of(user)
      assert key.role == :tenant_admin
      refute key.view_unmasked
      refute has_element?(view, "#user-api-key-view-unmasked-#{key.id}")
    end

    test "the edit dialog sets and clears the flag", %{conn: conn, user: user, tenant: tenant} do
      key = create_api_key(user, tenant, %{name: "Editable", role: :log_viewer})
      {:ok, view, _html} = live(conn, @settings_path)

      open_edit(view, key)
      assert has_element?(view, @edit_box)
      refute has_element?(view, @edit_box <> "[checked]")

      view
      |> form("#edit-api-key-form", %{"edit_api_key" => %{"view_unmasked" => "true"}})
      |> render_submit()

      refute has_element?(view, "#edit-api-key-form")
      assert reload(key).view_unmasked
      assert has_element?(view, "#user-api-key-view-unmasked-#{key.id}")

      open_edit(view, key)
      assert has_element?(view, @edit_box <> "[checked]")

      view
      |> form("#edit-api-key-form", %{"edit_api_key" => %{"view_unmasked" => "false"}})
      |> render_submit()

      refute reload(key).view_unmasked
      refute has_element?(view, "#user-api-key-view-unmasked-#{key.id}")
    end

    test "the edit dialog shows an Administrator key as implied and keeps its stored flag", %{
      conn: conn,
      user: user,
      tenant: tenant
    } do
      key = create_api_key(user, tenant, %{name: "Flagged", role: :log_viewer})
      store_key_flag!(key)
      {:ok, view, _html} = live(conn, @settings_path)

      open_edit(view, key)

      view
      |> form("#edit-api-key-form", %{"edit_api_key" => %{"role" => "tenant_admin"}})
      |> render_change()

      assert has_element?(view, @edit_box <> "[checked][disabled]")

      view
      |> form("#edit-api-key-form", %{"edit_api_key" => %{"role" => "tenant_admin"}})
      |> render_submit()

      saved = reload(key)
      assert saved.role == :tenant_admin
      assert saved.view_unmasked
      refute has_element?(view, "#user-api-key-view-unmasked-#{key.id}")
    end

    test "a refusal is shown on the checkbox and the dialog stays usable", %{
      conn: conn,
      user: user,
      tenant: tenant
    } do
      {:ok, view, _html} = live(conn, @settings_path)
      open_create(view)
      assert has_element?(view, @create_box)

      # Demoted between opening the dialog and saving.
      MaskingFixtures.set_role_unannounced(user, tenant, "log_viewer")

      view
      |> form("#create-api-key-form", %{
        "create_api_key" => %{
          "name" => "Too much",
          "role" => "log_viewer",
          "view_unmasked" => "true"
        }
      })
      |> render_submit()

      assert keys_of(user) == []

      assert has_element?(
               view,
               "#create-api-key-view-unmasked-field",
               "you may not grant unmasked viewing beyond your own access"
             )

      # Open on what was submitted; the same key without the flag is created.
      assert has_element?(view, "#create_api_key_name[value='Too much']")
      assert has_element?(view, @create_box <> "[checked]")

      view
      |> form("#create-api-key-form", %{
        "create_api_key" => %{
          "name" => "Too much",
          "role" => "log_viewer",
          "view_unmasked" => "false"
        }
      })
      |> render_submit()

      assert [key] = keys_of(user)
      refute key.view_unmasked
    end
  end

  describe "Settings, who is offered the box" do
    setup do
      gate(true)
      %{tenant: create_tenant()}
    end

    test "not a log viewer creating their own key", %{conn: conn, tenant: tenant} do
      viewer = MaskingFixtures.member(tenant, "log_viewer")
      key = create_api_key(viewer, tenant, %{name: "Mine", role: :log_viewer})

      {:ok, view, _html} = live(log_in_user(conn, viewer), @settings_path)

      open_create(view)
      assert has_element?(view, "#create-api-key-form")
      refute has_element?(view, @create_box)
      refute render(view) =~ "May see masked values"

      view
      |> element(
        "#create-api-key-modal button[phx-click='hide_create_modal']:not([id$='-close-x'])"
      )
      |> render_click()

      open_edit(view, key)
      assert has_element?(view, "#edit-api-key-form")
      refute has_element?(view, @edit_box)
    end

    test "a log viewer's hand-made grant is refused and named in the dialog", %{
      conn: conn,
      tenant: tenant
    } do
      viewer = MaskingFixtures.member(tenant, "log_viewer")
      {:ok, view, _html} = live(log_in_user(conn, viewer), @settings_path)
      open_create(view)

      view
      |> with_target("[data-palette-section='Your API keys']")
      |> render_submit("create_api_key", %{
        "create_api_key" => %{
          "name" => "Forged",
          "tenant_id" => tenant.id,
          "role" => "log_viewer",
          "expires_in_days" => "30",
          "view_unmasked" => "true"
        }
      })

      assert keys_of(viewer) == []

      assert has_element?(
               view,
               "#create-api-key-form",
               "May see masked values: you may not grant unmasked viewing beyond your own access"
             )
    end

    test "a log viewer whose membership carries the flag", %{conn: conn, tenant: tenant} do
      viewer = MaskingFixtures.member(tenant, "log_viewer")
      store_membership_flag!(viewer, tenant)

      {:ok, view, _html} = live(log_in_user(conn, viewer), @settings_path)
      open_create(view)
      assert has_element?(view, @create_box)

      view
      |> form("#create-api-key-form", %{
        "create_api_key" => %{"role" => "log_viewer", "view_unmasked" => "true"}
      })
      |> render_submit()

      assert [key] = keys_of(viewer)
      assert key.view_unmasked
    end

    test "it follows the tenant selected in the form", %{conn: conn, tenant: tenant} do
      user = create_user(%{current_tenant_id: tenant.id})
      other = create_tenant()
      create_membership(user, other, "log_viewer")

      {:ok, view, _html} = live(log_in_user(conn, user), @settings_path)
      open_create(view)

      change = fn tenant_id ->
        view
        |> form("#create-api-key-form", %{"create_api_key" => %{"tenant_id" => tenant_id}})
        |> render_change()
      end

      change.(tenant.id)
      assert has_element?(view, @create_box)

      change.(other.id)
      refute has_element?(view, @create_box)

      change.(tenant.id)
      assert has_element?(view, @create_box)
    end
  end

  describe "Settings, gate off" do
    test "no checkbox and no mark, and the dialogs work as before", %{conn: conn} do
      gate(false)
      tenant = create_tenant()
      user = create_user(%{current_tenant_id: tenant.id})
      flagged = create_api_key(user, tenant, %{name: "Flagged", role: :log_viewer})
      store_key_flag!(flagged)

      {:ok, view, html} = live(log_in_user(conn, user), @settings_path)

      refute html =~ "May see masked values"
      refute has_element?(view, "#user-api-key-view-unmasked-#{flagged.id}")

      open_edit(view, flagged)
      refute has_element?(view, @edit_box)

      view
      |> form("#edit-api-key-form", %{"edit_api_key" => %{"name" => "Renamed"}})
      |> render_submit()

      saved = reload(flagged)
      assert saved.name == "Renamed"
      assert saved.view_unmasked

      open_create(view)
      refute has_element?(view, @create_box)
      refute render(view) =~ "May see masked values"
    end
  end

  describe "regenerating a key that carries the flag" do
    setup %{conn: conn} do
      # The test env runs at `level: :none`; a module-scoped level keeps the
      # file async.
      Logger.put_module_level(AlterneraProxyWeb.TenantShow.UserApiTab, :warning)
      on_exit(fn -> Logger.delete_module_level(AlterneraProxyWeb.TenantShow.UserApiTab) end)

      tenant = create_tenant()
      user = create_user(%{current_tenant_id: tenant.id})
      key = create_api_key(user, tenant, %{name: "Regenerated", role: :log_viewer})
      store_key_flag!(key)
      %{conn: log_in_user(conn, user), user: user, key: key}
    end

    defp regenerate(view, key) do
      view
      |> element("button[phx-click='show_regenerate_modal'][phx-value-api-key-id='#{key.id}']")
      |> render_click()

      view
      |> form("#regenerate-user-api-key-form", %{"expires_in_days" => "30"})
      |> render_submit()
    end

    test "the replacement carries it while the user may grant it", %{
      conn: conn,
      user: user,
      key: key
    } do
      gate(true)
      {:ok, view, _html} = live(conn, @settings_path)
      regenerate(view, key)

      assert [new_key] = keys_of(user)
      assert new_key.id != key.id
      assert new_key.view_unmasked
    end

    test "with the gate off the key is regenerated without it, and that is logged", %{
      conn: conn,
      user: user,
      key: key
    } do
      gate(false)
      {:ok, view, _html} = live(conn, @settings_path)

      log = ExUnit.CaptureLog.capture_log(fn -> regenerate(view, key) end)

      assert log =~ "regenerated without view_unmasked"
      assert [new_key] = keys_of(user)
      assert new_key.id != key.id
      refute new_key.view_unmasked
    end
  end

  describe "the tenant page" do
    @edit_tenant_box "input[type='checkbox']#edit-tenant-api-key-view-unmasked"

    setup %{conn: conn} do
      tenant = create_tenant()
      admin = create_user(%{current_tenant_id: tenant.id})
      key = create_api_key(admin, tenant, %{name: "Tenant key", role: :log_viewer})

      %{
        conn: log_in_user(conn, admin),
        path: "/tenants/#{tenant.id}?tenants_tab=api",
        tenant: tenant,
        admin: admin,
        key: key
      }
    end

    defp open_tenant_edit(view, key) do
      view
      |> element("button[phx-click='edit_api_key_role'][phx-value-api-key-id='#{key.id}']")
      |> render_click()
    end

    test "the edit dialog sets the flag and the list marks it", %{
      conn: conn,
      path: path,
      key: key
    } do
      gate(true)
      {:ok, view, _html} = live(conn, path)
      refute has_element?(view, "#api-key-view-unmasked-#{key.id}")

      open_tenant_edit(view, key)
      assert has_element?(view, "#edit-tenant-api-key-form label", "May see masked values")
      refute has_element?(view, @edit_tenant_box <> "[checked]")

      view
      |> form("#edit-tenant-api-key-form", %{"view_unmasked" => "true"})
      |> render_submit()

      assert reload(key).view_unmasked
      assert reload(key).role == :log_viewer

      assert has_element?(
               view,
               "#api-key-view-unmasked-#{key.id}[title='May see masked values']"
             )
    end

    test "an Administrator key is shown checked and disabled", %{
      conn: conn,
      path: path,
      key: key
    } do
      gate(true)
      {:ok, view, _html} = live(conn, path)
      open_tenant_edit(view, key)

      view
      |> form("#edit-tenant-api-key-form", %{"role" => "tenant_admin"})
      |> render_change()

      assert has_element?(view, @edit_tenant_box <> "[checked][disabled]")

      view
      |> form("#edit-tenant-api-key-form", %{"role" => "tenant_admin"})
      |> render_submit()

      assert reload(key).role == :tenant_admin
      refute reload(key).view_unmasked
      refute has_element?(view, "#api-key-view-unmasked-#{key.id}")
    end

    test "a refusal is shown on the checkbox and the dialog stays open", %{
      conn: conn,
      path: path,
      key: key
    } do
      gate(true)
      {:ok, view, _html} = live(conn, path)
      open_tenant_edit(view, key)

      # Licensing stops covering it between opening the dialog and saving.
      gate(false)

      view
      |> form("#edit-tenant-api-key-form", %{"view_unmasked" => "true"})
      |> render_submit()

      refute reload(key).view_unmasked

      assert has_element?(
               view,
               "#edit-tenant-api-key-view-unmasked-field",
               "requires a license"
             )

      assert has_element?(view, @edit_tenant_box <> "[checked]")

      view
      |> form("#edit-tenant-api-key-form", %{"role" => "test_admin", "view_unmasked" => "false"})
      |> render_submit()

      assert reload(key).role == :test_admin
    end

    test "gate off: no checkbox and no mark", %{conn: conn, path: path, key: key} do
      gate(false)
      store_key_flag!(key)

      {:ok, view, html} = live(conn, path)
      refute html =~ "May see masked values"
      refute has_element?(view, "#api-key-view-unmasked-#{key.id}")

      open_tenant_edit(view, key)
      assert has_element?(view, "#edit-tenant-api-key-form")
      refute has_element?(view, @edit_tenant_box)

      view
      |> form("#edit-tenant-api-key-form", %{"role" => "test_admin"})
      |> render_submit()

      assert reload(key).role == :test_admin
      assert reload(key).view_unmasked
    end
  end
end
