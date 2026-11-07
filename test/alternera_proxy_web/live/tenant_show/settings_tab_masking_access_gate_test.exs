defmodule AlterneraProxyWeb.TenantShow.SettingsTabMaskingAccessGateTest do
  @moduledoc """
  "Allow filtering on masked data" on the Privacy page's Data masking section belongs to the
  `:masking_access` gate. Without the gate the stored value is ignored and
  every search matches the recorded values
  (`AlterneraProxy.Settings.get_effective_allow_filter_on_masked_data/1`), so
  the section says that, the switch is disabled, and saving the section leaves
  the stored value alone. The mask lists themselves are not gated.
  """

  use AlterneraProxyWeb.ConnCase, async: true
  import Phoenix.LiveViewTest
  import AlterneraProxy.TestHelpers

  alias AlterneraProxy.Accounts.Tenant
  alias AlterneraProxy.Licensing

  @switch "input[type='checkbox']#tenant-settings-allow-filter-on-masked-data"

  setup %{conn: conn} do
    tenant = create_tenant()
    user = create_user(%{current_tenant_id: tenant.id})
    {:ok, conn: log_in_user(conn, user), tenant: tenant}
  end

  defp gate(on?), do: Licensing.put_test_override(:features, %{masking_access: on?})

  defp reload(tenant), do: Ash.get!(Tenant, tenant.id, authorize?: false)

  # Stored while licensed: the write bypasses the policy the way a tenant
  # that WAS licensed would have passed it.
  defp store!(tenant, attrs), do: Tenant.update!(tenant, attrs, authorize?: false)

  defp privacy_page(conn, tenant), do: live(conn, ~p"/tenants/#{tenant.id}?tenants_tab=privacy")

  describe "with the gate off" do
    setup do
      gate(false)
    end

    test "the switch is disabled, shown on, with the note in place of the explanation", %{
      conn: conn,
      tenant: tenant
    } do
      {:ok, view, _html} = privacy_page(conn, tenant)

      assert has_element?(view, @switch <> "[disabled][checked]")

      assert has_element?(
               view,
               "#masked-search-gate-note",
               "Every search matches the recorded values: keeping masked values out of search " <>
                 "is not covered by licensing."
             )

      refute has_element?(view, "#masked-search-note")
    end

    for stored <- [false, true] do
      test "the section saves and a stored #{stored} stays", %{conn: conn, tenant: tenant} do
        store!(tenant, %{allow_filter_on_masked_data: unquote(stored)})

        {:ok, view, _html} = privacy_page(conn, tenant)

        view
        |> form("#tenant-settings-form", %{"form" => %{"mask_headers" => "x-gate-off-secret"}})
        |> render_submit()

        refute has_element?(view, "#settings-error-masking")
        assert has_element?(view, "#tenant-settings-unsaved", "No unsaved changes")
        assert_push_event(view, "notification", %{type: "success"})

        saved = reload(tenant)
        assert saved.mask_headers == ["x-gate-off-secret"]
        assert saved.allow_filter_on_masked_data == unquote(stored)
      end
    end

    test "a hand-made save cannot turn the stored value on", %{conn: conn, tenant: tenant} do
      {:ok, view, _html} = privacy_page(conn, tenant)

      view
      |> with_target("#settings-tab")
      |> render_submit("save", %{
        "form" => %{
          "mask_headers" => "x-forged",
          "allow_filter_on_masked_data" => "true"
        }
      })

      saved = reload(tenant)
      assert saved.mask_headers == ["x-forged"]
      refute saved.allow_filter_on_masked_data
    end

    test "the backend takes a re-write of the stored value from a tenant admin", %{
      tenant: tenant
    } do
      # What a surface that round-trips the unchanged field relies on.
      admin = create_user(%{current_tenant_id: tenant.id})

      for stored <- [false, true] do
        tenant = store!(tenant, %{allow_filter_on_masked_data: stored})

        assert {:ok, saved} =
                 Tenant.update(
                   tenant,
                   %{mask_headers: ["x-round-trip"], allow_filter_on_masked_data: stored},
                   actor: admin
                 )

        assert saved.allow_filter_on_masked_data == stored
      end
    end
  end

  describe "with the gate on" do
    setup do
      gate(true)
    end

    test "the switch is the tenant's to set", %{conn: conn, tenant: tenant} do
      {:ok, view, _html} = privacy_page(conn, tenant)

      assert has_element?(view, @switch)
      refute has_element?(view, @switch <> "[disabled]")
      refute has_element?(view, @switch <> "[checked]")
      refute has_element?(view, "#masked-search-gate-note")
      assert has_element?(view, "#masked-search-note")

      view
      |> form("#tenant-settings-form", %{"form" => %{"allow_filter_on_masked_data" => "true"}})
      |> render_submit()

      assert reload(tenant).allow_filter_on_masked_data
      assert has_element?(view, @switch <> "[checked]")

      {:ok, view, _html} = privacy_page(conn, tenant)
      assert has_element?(view, @switch <> "[checked]")
    end
  end
end
