defmodule AlterneraWeb.TenantShow.SettingsTabDatabaseOutagePolicyTest do
  @moduledoc """
  The "Database outage" radio group on the Settings page's Resilience card
  (`database_outage_policy`, recording group): hold by default, each of the
  four values saved through the form, and the stored value checked. With
  Spool to disk chosen, "If the disk fills" (`spool_full_policy`). The
  installation's offline mode is off here, as it is unless a test turns it on.
  """

  use AlterneraWeb.ConnCase, async: true
  import Phoenix.LiveViewTest
  import Alternera.TestHelpers

  alias Alternera.Accounts.Tenant

  @radio "#tenant-settings-form input[name='form[database_outage_policy]']"

  @full "#tenant-settings-form input[name='form[spool_full_policy]']"
  @note "#tenant-settings-database-outage-policy-offline-note"

  setup %{conn: conn} do
    tenant = create_tenant()
    user = create_user(%{current_tenant_id: tenant.id})
    {:ok, conn: log_in_user(conn, user), tenant: tenant}
  end

  defp open_proxy_form(conn, tenant) do
    {:ok, view, _html} = live(conn, ~p"/tenants/#{tenant.id}?tenants_tab=settings")
    view
  end

  defp stored(tenant), do: Ash.get!(Tenant, tenant.id, authorize?: false)

  defp set!(tenant, policy) do
    tenant
    |> Ash.Changeset.for_update(:update_recording, %{database_outage_policy: policy},
      authorize?: false
    )
    |> Ash.update!(authorize?: false)
  end

  test "the form has the four radios with hold checked by default", %{
    conn: conn,
    tenant: tenant
  } do
    view = open_proxy_form(conn, tenant)

    for value <- ~w(hold pass refuse spool) do
      assert has_element?(view, @radio <> "[value='#{value}'].alternera-radio")
    end

    assert has_element?(view, @radio <> "[value='hold'][checked]")
    refute has_element?(view, @radio <> "[value='pass'][checked]")
    refute has_element?(view, @radio <> "[value='refuse'][checked]")
  end

  # Each case starts away from the value under test so the save is a real change.
  for {value, start} <- [pass: :hold, refuse: :hold, spool: :hold, hold: :pass] do
    test "saving the #{value} radio stores #{inspect(value)}", %{conn: conn, tenant: tenant} do
      value = unquote(value)
      set!(tenant, unquote(start))
      view = open_proxy_form(conn, tenant)

      view
      |> form("#tenant-settings-form", %{
        "form" => %{"database_outage_policy" => to_string(value)}
      })
      |> render_submit()

      assert stored(tenant).database_outage_policy == value
    end
  end

  test "a stored value shows checked when the form opens", %{conn: conn, tenant: tenant} do
    set!(tenant, :refuse)
    view = open_proxy_form(conn, tenant)

    assert has_element?(view, @radio <> "[value='refuse'][checked]")
    refute has_element?(view, @radio <> "[value='hold'][checked]")
  end

  test "each policy is named beside its radio", %{conn: conn, tenant: tenant} do
    view = open_proxy_form(conn, tenant)

    assert has_element?(view, "#tenant-settings-database-outage-policy", "Back pressure")

    assert has_element?(
             view,
             "#tenant-settings-database-outage-policy",
             "Pass traffic unrecorded"
           )

    assert has_element?(view, "#tenant-settings-database-outage-policy", "Refuse traffic")
    assert has_element?(view, "#tenant-settings-database-outage-policy", "Spool to disk")

    set!(tenant, :pass)
    view = open_proxy_form(conn, tenant)
    assert has_element?(view, @radio <> "[value='pass'][checked]")
  end

  defp choose(view, params) do
    view |> form("#tenant-settings-form", %{"form" => params}) |> render_change()
    view
  end

  describe "If the disk fills" do
    test "is asked only while Spool to disk is chosen", %{conn: conn, tenant: tenant} do
      view = open_proxy_form(conn, tenant)
      refute has_element?(view, "#tenant-settings-spool-full-policy")

      choose(view, %{"database_outage_policy" => "spool"})
      assert has_element?(view, "#tenant-settings-spool-full-policy", "If the disk fills")
      assert has_element?(view, @full <> "[value='hold'][checked]")

      for value <- ~w(hold pass refuse),
          do: assert(has_element?(view, @full <> "[value='#{value}']"))

      refute has_element?(view, @full <> "[value='spool']")

      choose(view, %{"database_outage_policy" => "pass"})
      refute has_element?(view, "#tenant-settings-spool-full-policy")
    end

    test "is saved with the policy, and kept when another is chosen", %{
      conn: conn,
      tenant: tenant
    } do
      view = open_proxy_form(conn, tenant)
      choose(view, %{"database_outage_policy" => "spool"})

      view
      |> form("#tenant-settings-form", %{
        "form" => %{"database_outage_policy" => "spool", "spool_full_policy" => "refuse"}
      })
      |> render_submit()

      assert %{database_outage_policy: :spool, spool_full_policy: :refuse} = stored(tenant)
      assert has_element?(view, @full <> "[value='refuse'][checked]")

      choose(view, %{"database_outage_policy" => "hold"})
      view |> form("#tenant-settings-form") |> render_submit()

      assert %{database_outage_policy: :hold, spool_full_policy: :refuse} = stored(tenant)
    end
  end

  describe "while the installation's offline mode is off" do
    test "Spool to disk says what it does until then, without a link for a member", %{
      conn: conn,
      tenant: tenant
    } do
      view = open_proxy_form(conn, tenant)

      assert has_element?(view, @note, "Works as Back pressure until a system admin turns on")
      refute has_element?(view, "#tenant-settings-offline-mode-link")
    end

    test "a super admin gets a link to the Admin page", %{tenant: tenant} do
      admin = create_user(%{current_tenant_id: tenant.id, is_super_admin: true})
      view = build_conn() |> log_in_user(admin) |> open_proxy_form(tenant)

      assert has_element?(
               view,
               "#tenant-settings-offline-mode-link[href='/admin?admin_tab=offline_mode']"
             )
    end
  end
end
