defmodule AlterneraProxyWeb.TenantShow.SettingsTabSaveBarTest do
  @moduledoc """
  The tenant page's edit-in-place settings pages (`TenantShow.SettingsTab`):
  one form per page with a bar that counts the unsaved changes, Discard and
  Save. A changed field is marked `data-changed`; Discard puts the stored
  values back; one Save writes every changed section of the page, and a
  section that fails keeps its edit and its error while the others save.
  Picking another sidebar entry with unsaved changes asks first, in the bar.
  The old tab ids and `?group=` still land on the page that holds them.
  """

  use AlterneraProxyWeb.ConnCase, async: true
  import Phoenix.LiveViewTest
  import AlterneraProxy.TestHelpers

  alias AlterneraProxy.Accounts.Tenant
  alias AlterneraProxy.Licensing

  setup %{conn: conn} do
    tenant = create_tenant()
    user = create_user(%{current_tenant_id: tenant.id})
    {:ok, conn: log_in_user(conn, user), tenant: tenant}
  end

  @pool_size "#tenant-settings-form input[name='form[streaming_h1_pool_size]']"
  @max_value "#tenant-settings-form input[name='form[store_max_value_bytes]']"

  defp page(conn, tenant, tab), do: live(conn, ~p"/tenants/#{tenant.id}?tenants_tab=#{tab}")

  defp change(view, params) do
    view |> form("#tenant-settings-form", %{"form" => params}) |> render_change()
  end

  defp stored(tenant), do: Ash.get!(Tenant, tenant.id, authorize?: false)

  describe "the bar" do
    test "starts with nothing to save", %{conn: conn, tenant: tenant} do
      {:ok, view, _html} = page(conn, tenant, "performance")

      assert has_element?(
               view,
               "#tenant-settings-bar #tenant-settings-unsaved",
               "No unsaved changes"
             )

      assert has_element?(view, "#tenant-settings-save[disabled]")
      refute has_element?(view, "#tenant-settings-discard")
      refute has_element?(view, ".alternera-setting[data-changed]")
    end

    test "a change marks the field and the bar counts it", %{conn: conn, tenant: tenant} do
      {:ok, view, _html} = page(conn, tenant, "performance")

      change(view, %{"streaming_h1_pool_size" => "25"})

      assert has_element?(
               view,
               ".alternera-setting[data-setting='streaming_h1_pool_size'][data-changed]"
             )

      refute has_element?(
               view,
               ".alternera-setting[data-setting='read_timeout_ms'][data-changed]"
             )

      assert has_element?(view, "#tenant-settings-unsaved", "1 unsaved change")
      refute has_element?(view, "#tenant-settings-save[disabled]")

      change(view, %{"streaming_h1_pool_size" => "25", "store_max_entries" => "500"})
      assert has_element?(view, "#tenant-settings-unsaved", "2 unsaved changes")

      # Typing the stored value back is not a change.
      change(view, %{"streaming_h1_pool_size" => "", "store_max_entries" => "500"})
      assert has_element?(view, "#tenant-settings-unsaved", "1 unsaved change")
    end

    test "Discard restores the stored values and the count", %{conn: conn, tenant: tenant} do
      Tenant.update!(tenant, %{streaming_h1_pool_size: 7}, authorize?: false)
      {:ok, view, _html} = page(conn, tenant, "performance")

      change(view, %{"streaming_h1_pool_size" => "25", "store_max_entries" => "500"})
      assert has_element?(view, @pool_size <> "[value='25']")

      view |> element("#tenant-settings-discard") |> render_click()

      assert has_element?(view, @pool_size <> "[value='7']")
      assert has_element?(view, "#tenant-settings-store-max-entries[value='']")
      assert has_element?(view, "#tenant-settings-unsaved", "No unsaved changes")
      refute has_element?(view, ".alternera-setting[data-changed]")
      assert stored(tenant).streaming_h1_pool_size == 7
    end
  end

  describe "Save" do
    test "one Save stores both sections of the page", %{conn: conn, tenant: tenant} do
      {:ok, view, _html} = page(conn, tenant, "performance")

      view
      |> form("#tenant-settings-form", %{
        "form" => %{"streaming_h1_pool_size" => "25", "store_max_entries" => "500"}
      })
      |> render_submit()

      saved = stored(tenant)
      assert saved.streaming_h1_pool_size == 25
      assert saved.store_max_entries == 500

      assert_push_event(view, "notification", %{type: "success", message: "Settings saved"})
      assert has_element?(view, "#tenant-settings-unsaved", "No unsaved changes")
      refute has_element?(view, "#tenant-settings-bar-errors")
    end

    test "the Display page saves monitor and tree views together", %{conn: conn, tenant: tenant} do
      {:ok, view, _html} = page(conn, tenant, "display")

      view
      |> form("#tenant-settings-form", %{
        "form" => %{
          "monitor_max_scan_rows" => "123456",
          "default_pipeline_organize_by" => "host, name"
        }
      })
      |> render_submit()

      saved = stored(tenant)
      assert saved.monitor_max_scan_rows == 123_456
      assert saved.default_pipeline_organize_by == ["host", "name"]
    end

    test "a failing section keeps its edit and error while the other saves", %{
      conn: conn,
      tenant: tenant
    } do
      {:ok, view, _html} = page(conn, tenant, "performance")

      # The store refuses a value below its minimum; the pools take theirs.
      view
      |> form("#tenant-settings-form", %{
        "form" => %{"streaming_h1_pool_size" => "25", "store_max_value_bytes" => "10"}
      })
      |> render_submit()

      saved = stored(tenant)
      assert saved.streaming_h1_pool_size == 25
      assert saved.store_max_value_bytes == nil

      assert_push_event(view, "notification", %{type: "warning", message: message})
      assert message =~ "Saved Connection pools; not saved: Store and cache."

      assert has_element?(view, "#settings-error-store")
      refute has_element?(view, "#settings-error-pool-tuning")
      assert has_element?(view, "#tenant-settings-bar-errors", "Store and cache")

      # The failed edit stays and still counts; the saved one does not.
      assert has_element?(view, @max_value <> "[value='10']")

      assert has_element?(
               view,
               ".alternera-setting[data-setting='store_max_value_bytes'][data-changed]"
             )

      refute has_element?(
               view,
               ".alternera-setting[data-setting='streaming_h1_pool_size'][data-changed]"
             )

      assert has_element?(view, "#tenant-settings-unsaved", "1 unsaved change")
    end

    test "a page where every section fails says so", %{conn: conn, tenant: tenant} do
      {:ok, view, _html} = page(conn, tenant, "performance")

      view
      |> form("#tenant-settings-form", %{"form" => %{"store_max_value_bytes" => "10"}})
      |> render_submit()

      assert_push_event(view, "notification", %{type: "error", message: message})
      assert message == "Settings not saved: Store and cache. See the section for why."
    end
  end

  describe "leaving with unsaved changes" do
    test "asks in the bar and stays; Keep editing keeps the edits", %{
      conn: conn,
      tenant: tenant
    } do
      {:ok, view, _html} = page(conn, tenant, "performance")
      change(view, %{"streaming_h1_pool_size" => "25"})

      view |> element("#tenant-nav-overview") |> render_click()

      assert has_element?(view, "#tenant-settings-leave")
      assert has_element?(view, "#tenant-settings-leave-question", "Overview")
      assert has_element?(view, "#settings-card-pool-tuning")
      refute has_element?(view, "#settings-card-basic")

      view |> element("#tenant-settings-keep-editing") |> render_click()

      refute has_element?(view, "#tenant-settings-leave")
      assert has_element?(view, "#settings-card-pool-tuning")
      assert has_element?(view, @pool_size <> "[value='25']")
      assert has_element?(view, "#tenant-settings-unsaved", "1 unsaved change")
    end

    test "Discard and leave opens the picked entry and stores nothing", %{
      conn: conn,
      tenant: tenant
    } do
      {:ok, view, _html} = page(conn, tenant, "performance")
      change(view, %{"streaming_h1_pool_size" => "25"})

      view |> element("#tenant-nav-overview") |> render_click()
      view |> element("#tenant-settings-discard-leave") |> render_click()

      path = assert_patch(view)
      assert path =~ "tenants_tab=overview"
      assert has_element?(view, "#settings-card-basic")
      refute has_element?(view, "#tenant-settings-leave")
      assert stored(tenant).streaming_h1_pool_size == nil
    end

    test "leaving by a patch, not the navigation, leaves nothing unsaved behind", %{
      conn: conn,
      tenant: tenant
    } do
      {:ok, view, _html} = page(conn, tenant, "performance")
      change(view, %{"streaming_h1_pool_size" => "25"})

      # Back, a patch link or a redirect: the form unmounts without asking.
      render_patch(view, ~p"/tenants/#{tenant.id}?tenants_tab=certificates")

      view |> element("#tenant-nav-client_certificates") |> render_click()

      assert has_element?(view, "#tenant-nav-client_certificates[aria-current='page']")
    end

    test "without changes another entry opens at once", %{conn: conn, tenant: tenant} do
      {:ok, view, _html} = page(conn, tenant, "performance")

      view |> element("#tenant-nav-overview") |> render_click()

      path = assert_patch(view)
      assert path =~ "tenants_tab=overview"
      assert has_element?(view, "#settings-card-basic")
    end
  end

  describe "addresses" do
    test "the tenant page lands on the Overview", %{conn: conn, tenant: tenant} do
      {:ok, view, _html} = live(conn, ~p"/tenants/#{tenant.id}")

      assert has_element?(view, "#settings-card-basic")
      assert has_element?(view, "#tenant-nav-overview[aria-current='page']")
    end

    test "the old Configuration id opens the Settings page", %{conn: conn, tenant: tenant} do
      {:ok, view, _html} = page(conn, tenant, "settings")

      assert has_element?(view, "#settings-card-proxy")
      assert has_element?(view, "#settings-card-recording")
      assert has_element?(view, "#settings-card-resilience")
    end

    test "?group= opens the page holding the section", %{conn: conn, tenant: tenant} do
      {:ok, view, _html} = live(conn, ~p"/tenants/#{tenant.id}?group=pool_tuning")
      render_async(view)

      assert has_element?(view, "#settings-card-pool-tuning")
      assert_push_event(view, "assistant:scroll_to", %{id: "settings-card-pool-tuning"})
    end

    test "?tenants_tab=reverse_sites still works when licensed", %{conn: conn, tenant: tenant} do
      global = Application.get_env(:alternera_proxy, :features, %{})
      Licensing.put_test_override(:features, Map.put(global, :reverse_proxy, true))

      {:ok, view, _html} = page(conn, tenant, "reverse_sites")

      assert has_element?(view, "#reverse-sites-tab")
      assert has_element?(view, "#tenant-nav-reverse_sites[aria-current='page']")
    end
  end
end
