defmodule AlterneraProxyWeb.TenantShow.SettingsTabDatabaseOutagePolicyTest do
  @moduledoc """
  The "Database outage" radio group on the Proxy Settings card
  (`database_outage_policy`, recording group): hold by default, each of the
  three values saved through the form, and shown on the read-only card.
  """

  use AlterneraProxyWeb.ConnCase, async: true
  import Phoenix.LiveViewTest
  import AlterneraProxy.TestHelpers

  alias AlterneraProxy.Accounts.Tenant

  @radio "#edit-proxy-form input[name='form[database_outage_policy]']"

  setup %{conn: conn} do
    tenant = create_tenant()
    user = create_user(%{current_tenant_id: tenant.id})
    {:ok, conn: log_in_user(conn, user), tenant: tenant}
  end

  defp open_proxy_form(conn, tenant) do
    {:ok, view, _html} = live(conn, ~p"/tenants/#{tenant.id}")

    view
    |> element("button[phx-click='edit_section'][phx-value-section='proxy']")
    |> render_click()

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

  test "the form has the three radios with hold checked by default", %{
    conn: conn,
    tenant: tenant
  } do
    view = open_proxy_form(conn, tenant)

    for value <- ~w(hold pass refuse) do
      assert has_element?(view, @radio <> "[value='#{value}'].alternera-radio")
    end

    assert has_element?(view, @radio <> "[value='hold'][checked]")
    refute has_element?(view, @radio <> "[value='pass'][checked]")
    refute has_element?(view, @radio <> "[value='refuse'][checked]")
  end

  # Each case starts away from the value under test so the save is a real change.
  for {value, start} <- [pass: :hold, refuse: :hold, hold: :pass] do
    test "saving the #{value} radio stores #{inspect(value)}", %{conn: conn, tenant: tenant} do
      value = unquote(value)
      set!(tenant, unquote(start))
      view = open_proxy_form(conn, tenant)

      view
      |> form("#edit-proxy-form", %{"form" => %{"database_outage_policy" => to_string(value)}})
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

  test "the read-only card names the policy", %{conn: conn, tenant: tenant} do
    {:ok, view, _html} = live(conn, ~p"/tenants/#{tenant.id}")

    assert has_element?(view, "#tenant-settings-database-outage-policy-summary", "Hold traffic")

    set!(tenant, :pass)
    {:ok, view, _html} = live(conn, ~p"/tenants/#{tenant.id}")

    assert has_element?(
             view,
             "#tenant-settings-database-outage-policy-summary",
             "Pass traffic unrecorded"
           )

    set!(tenant, :refuse)
    {:ok, view, _html} = live(conn, ~p"/tenants/#{tenant.id}")

    assert has_element?(
             view,
             "#tenant-settings-database-outage-policy-summary",
             "Refuse traffic"
           )
  end
end
