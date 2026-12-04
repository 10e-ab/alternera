defmodule AlterneraWeb.TenantShow.ContextMigrationGuidesSectionTest do
  @moduledoc """
  The Migration guides group of the Assistant's Context page
  (`TenantShow.ContextSection`): every guide with its source; New guide
  adds the tenant's own, which is edited, turned off and deleted on its
  row; a shipped guide is edited and switched as a part and offers Edit a
  copy; a member who is not a tenant admin gets no New guide and disabled
  switches.
  """

  use AlterneraWeb.ConnCase, async: true

  import Phoenix.LiveViewTest
  import Alternera.TestHelpers

  alias Alternera.Assistant.ContextBudget
  alias Alternera.Assistant.ContextOverrides
  alias Alternera.Assistant.ContextSwitch
  alias Alternera.Assistant.MigrationGuides
  alias Alternera.Licensing
  alias AlterneraWeb.TenantShow.ContextSection

  @form "#context-guide-form"
  @tenant_row "#context-part-migrate-tenant-from_acme_gateway"
  @collection "migrate-from_a_request_collection"

  defp features(overrides),
    do:
      Licensing.put_test_override(
        :features,
        Map.merge(Map.new(Licensing.configured_features()), overrides)
      )

  setup %{conn: conn} do
    features(%{multi_user: true, multi_tenant: true, assistant: true})
    tenant = create_tenant()
    # Setting the current tenant makes the user its tenant admin.
    owner = create_user(%{current_tenant_id: tenant.id})
    {:ok, conn: log_in_user(conn, owner), owner: owner, tenant: tenant}
  end

  # The page on its default tab, then patched to Context: the section is
  # built (`ContextReport.build/3`, about 100 ms) and drawn once, in the
  # connected view, where a mount at the Context URL builds it for the
  # disconnected render too. `open_by_url/2` is that mount, kept for one test.
  defp open(conn, tenant) do
    {:ok, view, _html} = live(conn, "/tenants/#{tenant.id}")
    render_patch(view, "/tenants/#{tenant.id}?tenants_tab=assistant_context")
    view
  end

  defp open_by_url(conn, tenant) do
    {:ok, view, _html} = live(conn, "/tenants/#{tenant.id}?tenants_tab=assistant_context")
    view
  end

  # The rows as stored: the test's settings cache is its own instance,
  # which the view's writes do not drop, so the table is read.
  defp stored(tenant) do
    {:ok, rows} = MigrationGuides.list(tenant.id)
    Map.new(rows, &{&1.slug, &1})
  end

  defp new_guide(view, params) do
    view |> element("#context-guide-new") |> render_click()
    view |> form(@form, %{"guide" => params}) |> render_submit()
  end

  test "lists the shipped guides with their source and a help link", %{conn: conn, tenant: tenant} do
    view = open_by_url(conn, tenant)

    assert has_element?(view, "#context-migration-guides a[href*='migration-guides']")
    assert has_element?(view, "#context-guide-source-migrate-from_another_api_gateway", "Shipped")
    assert has_element?(view, "#context-part-#{@collection}[data-source='shipped']")
    assert has_element?(view, "#context-guide-copy-#{@collection}", "Edit a copy")
  end

  test "New guide adds the tenant's own; it is edited, turned off and deleted on its row", %{
    conn: conn,
    tenant: tenant
  } do
    view = open(conn, tenant)

    new_guide(view, %{
      "title" => "From Acme Gateway",
      "source_platform" => "Acme Gateway",
      "text" => "###### Concept map\n\n| Acme route | pipeline |"
    })

    assert has_element?(view, @tenant_row <> "[data-source='tenant']")

    assert has_element?(
             view,
             "#context-guide-source-migrate-tenant-from_acme_gateway",
             "This tenant"
           )

    assert has_element?(view, @tenant_row, "From Acme Gateway")
    assert %{"from_acme_gateway" => %{source_platform: "Acme Gateway"}} = stored(tenant)

    # Edit.
    view |> element("#context-guide-edit-migrate-tenant-from_acme_gateway") |> render_click()
    assert has_element?(view, "#context-part-open-migrate-tenant-from_acme_gateway #{@form}")

    view
    |> form(@form, %{"guide" => %{"text" => "###### Concept map\n\nChanged."}})
    |> render_submit()

    assert %{"from_acme_gateway" => %{text: "###### Concept map\n\nChanged."}} = stored(tenant)

    # Off and on.
    view |> element("#context-switch-migrate-tenant-from_acme_gateway") |> render_click()
    assert has_element?(view, @tenant_row <> "[data-enabled='false']")
    assert %{"from_acme_gateway" => %{enabled: false}} = stored(tenant)
    view |> element("#context-switch-migrate-tenant-from_acme_gateway") |> render_click()
    assert %{"from_acme_gateway" => %{enabled: true}} = stored(tenant)

    # Delete.
    view |> element("#context-guide-delete-migrate-tenant-from_acme_gateway") |> render_click()
    refute has_element?(view, @tenant_row)
    assert stored(tenant) == %{}
  end

  test "a guide over the budget or without a platform is refused under its field", %{
    conn: conn,
    tenant: tenant
  } do
    view = open(conn, tenant)
    over = String.duplicate("x", ContextBudget.get(:migration_guide) + 1)

    html = new_guide(view, %{"title" => "Big", "source_platform" => "P", "text" => over})
    assert html =~ "over the budget"
    assert has_element?(view, @form)

    view
    |> form(@form, %{"guide" => %{"title" => "Nameless", "source_platform" => "", "text" => "t"}})
    |> render_submit()

    assert render(view) =~ "names the platform the guide is a migration from"
    assert stored(tenant) == %{}
  end

  test "Edit a copy opens the form filled in from a shipped guide", %{conn: conn, tenant: tenant} do
    view = open(conn, tenant)
    view |> element("#context-guide-copy-#{@collection}") |> render_click()

    assert has_element?(
             view,
             ~s(#context-guide-new-panel input[name="guide[title]"][value="From a request collection"])
           )

    assert has_element?(
             view,
             ~s(#context-guide-new-panel input[name="guide[source_platform]"][value="a request collection"])
           )

    assert view |> element("#context-guide-new-panel textarea") |> render() =~
             "###### Concept map"

    refute view |> element("#context-guide-new-panel textarea") |> render() =~ "##### From"

    view |> form(@form) |> render_submit()

    assert %{"from_a_request_collection" => %{title: "From a request collection"}} =
             stored(tenant)
  end

  test "a shipped guide is edited, restored and turned off as a part", %{
    conn: conn,
    tenant: tenant,
    owner: owner
  } do
    view = open(conn, tenant)
    view |> element("#context-part-edit-#{@collection}") |> render_click()

    view
    |> form("#context-override-form", %{"override" => %{"text" => "##### Ours\n\nOur map."}})
    |> render_submit()

    assert has_element?(view, "#context-part-modified-#{@collection}")
    {:ok, [row]} = ContextOverrides.list(tenant.id)
    assert row.part == "migrate:from_a_request_collection"

    view |> element("#context-part-restore-#{@collection}") |> render_click()
    assert {:ok, []} = ContextOverrides.list(tenant.id)

    view |> element("#context-switch-#{@collection}") |> render_click()
    assert has_element?(view, "#context-part-off-#{@collection}", "Off")
    {:ok, switches} = ContextSwitch.list(actor: owner, tenant: tenant.id)
    assert Enum.map(switches, & &1.item) == ["migrate:from_a_request_collection"]
  end

  test "a member who is not a tenant admin gets no New guide and disabled switches", %{
    owner: owner,
    tenant: tenant
  } do
    {:ok, _} =
      MigrationGuides.create(
        tenant.id,
        %{title: "From Acme Gateway", source_platform: "Acme Gateway", text: "Map."},
        owner
      )

    viewer = create_user(%{})
    create_membership(viewer, tenant, "log_viewer")

    document =
      render_component(ContextSection,
        id: "tenant-context-section",
        tenant: tenant,
        current_user: viewer,
        is_tenant_admin: false
      )
      |> LazyHTML.from_fragment()

    assert Enum.empty?(LazyHTML.query(document, "#context-guide-new"))

    assert Enum.empty?(
             LazyHTML.query(document, "#context-guide-edit-migrate-tenant-from_acme_gateway")
           )

    assert Enum.empty?(LazyHTML.query(document, "#context-guide-copy-#{@collection}"))
    refute Enum.empty?(LazyHTML.query(document, "#context-switch-#{@collection}[disabled]"))

    refute Enum.empty?(
             LazyHTML.query(
               document,
               "#context-switch-migrate-tenant-from_acme_gateway[disabled]"
             )
           )
  end
end
