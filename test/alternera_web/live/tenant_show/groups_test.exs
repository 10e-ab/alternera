defmodule AlterneraWeb.TenantShow.GroupsTest do
  @moduledoc """
  The tenant page's groups: a group is one page of stacked sections, a
  section's old address opens its group at it, and only what is near the
  window is loaded.
  """

  use AlterneraWeb.ConnCase, async: true
  import Phoenix.LiveViewTest
  import Alternera.TestHelpers

  alias Alternera.Pipelines.Convention
  alias AlterneraWeb.TenantShow.Groups
  alias AlterneraWeb.TenantShow.SettingsTab

  @shown %{
    assistant: :shown,
    rate_limits: :shown,
    simulator: :shown,
    environments: :shown,
    releases: :shown
  }

  @rule %{
    applies_to: :pipeline_name,
    rule_kind: :pattern,
    rule: "[a-z]+-[a-z]+",
    severity: :refuse,
    message: "Pipeline names are team-service",
    example: "shop-orders"
  }

  setup %{conn: conn} do
    tenant = create_tenant()
    user = create_user(%{current_tenant_id: tenant.id})
    {:ok, conn: log_in_user(conn, user), tenant: tenant}
  end

  defp page(conn, tenant, tab) do
    {:ok, view, _html} = live(conn, "/tenants/#{tenant.id}?tenants_tab=#{tab}")
    view
  end

  defp change(view, params),
    do: view |> form("#tenant-settings-form", %{"form" => params}) |> render_change()

  describe "the groups" do
    test "every section is in one of the nine, and drawn once" do
      groups = Enum.map(Groups.groups(), & &1.id)
      assert length(groups) == 9

      for {id, group, _label} <- Groups.sections(), do: assert(group in groups, id)

      drawn =
        for group <- groups, block <- Groups.blocks(group, @shown), block != :form, do: block

      in_forms = Enum.flat_map(groups, &Groups.form_pages/1)
      ids = for {id, _group, _label} <- Groups.sections(), do: id

      # Storage is both: its own cards, then the form's.
      assert Enum.sort(Enum.uniq(drawn ++ in_forms)) == Enum.sort(ids)
      assert Enum.sort(in_forms) == Enum.sort(SettingsTab.pages())
    end

    test "Environments are in Testing while Releases is off" do
      assert "environments" in Groups.shown("releases", @shown)
      off = %{@shown | releases: :hidden}
      assert "environments" in Groups.shown("testing", off)
      assert Groups.shown("releases", off) == []
    end
  end

  test "every section's address opens its group with the section drawn",
       %{conn: conn, tenant: tenant} do
    # The simulator is off until a tenant turns it on.
    for {id, _group, _label} <- Groups.sections(), id != "simulator" do
      view = page(conn, tenant, id)
      [group] = for {^id, group, _label} <- Groups.sections(), do: group

      assert has_element?(view, "#tenant-nav-group-#{group}[aria-expanded=true]"), id

      assert has_element?(view, "#tenant-nav-in-#{group} #tenant-nav-#{id}[aria-current=page]"),
             id

      assert has_element?(view, "##{Groups.anchor(id)}"), id
      refute has_element?(view, "#tenant-section-#{id}-waiting"), id
    end
  end

  test "a section further down loads when the page asks for it", %{conn: conn, tenant: tenant} do
    view = page(conn, tenant, "ssl_verification")
    assert has_element?(view, "#tenant-section-key_exchange-waiting[data-load=key_exchange]")

    view |> element("#tenant-page-content") |> render_hook("load_section", %{tab: "key_exchange"})
    assert has_element?(view, "#key-exchange-policy-form")

    # Not a section of the open group, or of any.
    for tab <- ["variables", "nothing"] do
      view |> element("#tenant-page-content") |> render_hook("load_section", %{tab: tab})
      refute has_element?(view, "#tenant-section-#{tab}")
    end
  end

  test "Storage's figures load when its section is scrolled to", %{conn: conn, tenant: tenant} do
    view = page(conn, tenant, "display")
    assert has_element?(view, "#tenant-section-storage-waiting")
    view |> element("#tenant-page-content") |> render_hook("load_section", %{tab: "storage"})
    refute has_element?(view, "#tenant-section-storage-waiting")

    # The page reads the figures in a task of its own, not in `start_async`.
    assert_eventually(fn ->
      refute has_element?(view, "#tenant-section-storage", "Loading storage statistics")
    end)
  end

  test "another section of the group keeps an edit; another group asks",
       %{conn: conn, tenant: tenant} do
    view = page(conn, tenant, "settings")
    change(view, %{"spool_threshold_bytes" => "432100"})

    view |> element("#tenant-nav-privacy") |> render_click()
    assert assert_patch(view) =~ "tenants_tab=privacy"
    assert_push_event(view, "sections:show", %{section: "privacy"})
    assert has_element?(view, "[name='form[spool_threshold_bytes]'][value='432100']")

    view |> element("#tenant-nav-group-operations") |> render_click()
    assert has_element?(view, "#tenant-settings-leave-question", "open Storage")
    assert has_element?(view, "#tenant-nav-group-proxy[aria-expanded=true]")
  end

  test "one Save writes the cards of every section in the group", %{conn: conn, tenant: tenant} do
    view = page(conn, tenant, "performance")
    change(view, %{"http1_pool_timeout_ms" => "7777", "monitor_max_scan_rows" => "50001"})
    view |> form("#tenant-settings-form") |> render_submit()

    saved = Ash.get!(Alternera.Accounts.Tenant, tenant.id, authorize?: false)
    assert saved.http1_pool_timeout_ms == 7777
    assert saved.monitor_max_scan_rows == 50_001
  end

  test "only the fields show while Not default is on", %{conn: conn, tenant: tenant} do
    view = page(conn, tenant, "settings")
    refute has_element?(view, "#tenant-section-plugins.hidden")
    render_click(view, "show_settings", %{"show" => "not_default"})
    assert has_element?(view, "#tenant-section-plugins.hidden")
  end

  # The test client always joins as a first mount (`_mounts` 0), so the mark
  # that mount leaves for a reconnect is set by hand.
  test "a reconnect draws every section, so a typed form comes back, and the page stays put",
       %{conn: conn, tenant: tenant} do
    view = page(conn, tenant, "certificates")

    :sys.replace_state(view.pid, fn state ->
      assigns = %{rejoined?: true, shown_section: nil, loaded_sections: MapSet.new()}
      %{state | socket: Phoenix.Component.assign(state.socket, assigns)}
    end)

    render_patch(view, ~p"/tenants/#{tenant.id}?tenants_tab=ssl_verification")
    assert has_element?(view, "#key-exchange-policy-form")
    refute has_element?(view, "[data-load]")
    refute_push_event(view, "sections:show", %{})
  end

  test "Context follows a rule saved or switched beside it", %{conn: conn, tenant: tenant} do
    view = page(conn, tenant, "assistant_context")
    before = view |> element("#tenant-context-section") |> render()

    Convention.create_convention!(
      Map.put(@rule, :tenant_id, tenant.id),
      tenant: tenant.id,
      authorize?: false
    )

    send(view.pid, {:conventions_section_notify, :switched})
    render(view)
    assert view |> element("#tenant-context-section") |> render() != before
  end

  test "a certificate's address draws the section that opens it", %{conn: conn, tenant: tenant} do
    view = page(conn, tenant, "certificates&ca_certificate=#{Ash.UUID.generate()}")
    refute has_element?(view, "#tenant-section-ssl_verification-waiting")
  end

  test "Variables' way to Environments asks when it leaves an edit", %{conn: conn, tenant: tenant} do
    view = page(conn, tenant, "variables")
    send(view.pid, {:settings_tab_notify, {:dirty, 1}})
    view |> element("#environments-page-link") |> render_click()
    assert has_element?(view, "#tenant-nav-group-testing[aria-expanded=true]")
  end

  test "History lists a save made above it", %{conn: conn, tenant: tenant} do
    view = page(conn, tenant, "history")
    before = view |> element("#tenant-settings-history") |> render()
    change(view, %{"name" => "Renamed while open"})
    view |> form("#tenant-settings-form") |> render_submit()
    render(view)
    assert view |> element("#tenant-settings-history") |> render() != before
  end
end
