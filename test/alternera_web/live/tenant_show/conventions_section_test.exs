defmodule AlterneraWeb.TenantShow.ConventionsSectionTest do
  @moduledoc """
  The tenant page's Assistant tab and its Conventions sub-tab
  (`TenantShow.ConventionsSection`): the tab and the sub-tabs render and
  follow the URL; a tenant admin saves a rule and sees it in the table,
  sees the resource's error under the field it is about, switches a rule
  off and deletes it; the try box answers as a save would; a member who is
  not a tenant admin reads the rules and changes nothing.
  """

  use AlterneraWeb.ConnCase, async: true

  import Phoenix.LiveViewTest
  import Alternera.TestHelpers

  alias Alternera.Licensing
  alias Alternera.Pipelines.Convention
  alias Alternera.Pipelines.Conventions
  alias AlterneraWeb.TenantShow.ConventionsSection

  @form "#convention-form"
  @try "#convention-try-form"

  @name_rule %{
    applies_to: :pipeline_name,
    rule_kind: :pattern,
    rule: "[a-z]+-[a-z]+",
    severity: :refuse,
    message: "Pipeline names are team-service",
    example: "shop-orders"
  }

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

  defp open(conn, tenant, query \\ "tenants_tab=assistant_conventions") do
    {:ok, view, _html} = live(conn, "/tenants/#{tenant.id}?#{query}")
    view
  end

  defp create_rule(tenant, attrs \\ @name_rule) do
    Convention.create_convention!(Map.put(attrs, :tenant_id, tenant.id),
      tenant: tenant.id,
      authorize?: false
    )
  end

  defp rules(tenant), do: Convention.list_conventions!(tenant: tenant.id, authorize?: false)

  test "the Assistant group's entries open its pages, and an old sub-tab link still works", %{
    conn: conn,
    tenant: tenant
  } do
    view = open(conn, tenant, "tenants_tab=assistant")

    for page <- ~w(assistant assistant_conventions assistant_context assistant_recipes) do
      assert has_element?(view, "#tenant-nav-#{page}")
    end

    assert has_element?(view, "a[data-help-topic=settings_assistant]")
    assert has_element?(view, "#tenant-assistant-section")
    refute has_element?(view, "#tenant-conventions-section")

    view |> element("#tenant-nav-assistant_conventions") |> render_click()

    path = assert_patch(view)
    assert path =~ "tenants_tab=assistant_conventions"

    assert has_element?(view, "#tenant-conventions-section")
    assert has_element?(view, "a[data-help-topic=conventions]")
    assert has_element?(view, "#conventions-empty")
    # The group is one page: what was open above it stays.
    assert has_element?(view, "#tenant-assistant-section")

    # A link opens the page directly; the Configuration page has no
    # Assistant card any more.
    assert has_element?(open(conn, tenant), "#tenant-conventions-section")
    refute has_element?(open(conn, tenant, "tenants_tab=settings"), "#tenant-settings-assistant")

    # The old sub-tab bar's link opens the page that took its place.
    old = "/tenants/#{tenant.id}?tenants_tab=assistant&assistant_tab=conventions"
    assert {:error, {:live_redirect, %{to: to}}} = live(conn, old)
    assert to =~ "tenants_tab=assistant_conventions"
    refute to =~ "assistant_tab"
  end

  test "without the assistant's licence the tab is gone and its link lands on Configuration",
       %{conn: conn, tenant: tenant} do
    features(%{multi_user: true, multi_tenant: true, assistant: false})
    path = "/tenants/#{tenant.id}?tenants_tab=assistant_conventions"
    assert {:error, {:live_redirect, %{to: to}}} = live(conn, path)
    assert to =~ "tenants_tab=overview"
    refute to =~ "assistant_tab"

    {:ok, view, _html} = live(conn, to)

    refute has_element?(view, "#tenant-nav-assistant")
    refute has_element?(view, "#tenant-nav-assistant_conventions")
    assert has_element?(view, "#settings-tab")
  end

  test "an admin saves a pattern rule and sees it in the table", %{conn: conn, tenant: tenant} do
    view = open(conn, tenant)

    view |> element("#convention-new") |> render_click()
    assert has_element?(view, @form)

    view
    |> form(@form, %{"convention" => %{"message" => "Pipeline names are team-service"}})
    |> render_change()

    assert has_element?(view, "#convention-message-count", "31 of 200 characters")

    view
    |> form(@form, %{
      "convention" => %{
        "applies_to" => "pipeline_name",
        "rule_kind" => "pattern",
        "rule" => "[a-z]+-[a-z]+",
        "severity" => "refuse",
        "message" => "Pipeline names are team-service",
        "example" => "shop-orders"
      }
    })
    |> render_submit()

    assert [rule] = rules(tenant)
    assert rule.rule == "[a-z]+-[a-z]+"
    assert rule.enabled

    refute has_element?(view, @form)
    assert has_element?(view, "#convention-#{rule.id}", "Pipeline names")
    assert has_element?(view, "#convention-#{rule.id} code", "[a-z]+-[a-z]+")
    assert has_element?(view, "#convention-severity-#{rule.id}", "Refuse")
    assert has_element?(view, "#convention-#{rule.id}", "for example")

    hint = Conventions.hint_rules([Conventions.compile(rule)], [:pipeline_name])

    assert has_element?(view, "#convention-bytes-#{rule.id}", "#{byte_size(hint)} B")
  end

  test "a rule whose example does not match its pattern shows the error under the example",
       %{conn: conn, tenant: tenant} do
    view = open(conn, tenant)
    view |> element("#convention-new") |> render_click()

    view
    |> form(@form, %{
      "convention" => %{
        "applies_to" => "pipeline_name",
        "rule_kind" => "pattern",
        "rule" => "[a-z]+-[a-z]+",
        "severity" => "refuse",
        "message" => "Pipeline names are team-service",
        "example" => "Shop Orders"
      }
    })
    |> render_submit()

    assert has_element?(view, @form, "does not match the pattern")
    assert rules(tenant) == []
  end

  test "an admin edits a rule into a warning", %{conn: conn, tenant: tenant} do
    rule = create_rule(tenant)
    view = open(conn, tenant)

    view |> element("#convention-edit-#{rule.id}") |> render_click()
    assert has_element?(view, "#{@form} option[value=pattern][selected]")

    view
    |> form(@form, %{"convention" => %{"severity" => "warn"}})
    |> render_submit()

    assert [%{severity: :warn}] = rules(tenant)
    assert has_element?(view, "#convention-severity-#{rule.id}", "Warn")
  end

  test "the try box answers with the refusal for a breaking value and Accepted for a good one",
       %{conn: conn, tenant: tenant} do
    create_rule(tenant)
    view = open(conn, tenant)

    view
    |> form(@try, %{"try" => %{"applies_to" => "pipeline_name", "value" => "Bad Name"}})
    |> render_submit()

    assert has_element?(view, "#convention-try-finding-0", "Refuse")

    assert has_element?(
             view,
             "#convention-try-finding-0",
             "Pipeline names are team-service (for example shop-orders)"
           )

    view
    |> form(@try, %{"try" => %{"applies_to" => "pipeline_name", "value" => "shop-orders"}})
    |> render_change()

    assert has_element?(view, "#convention-try-accepted")
    refute has_element?(view, "#convention-try-finding-0")
  end

  test "the switch disables a rule, and the try box no longer applies it", %{
    conn: conn,
    tenant: tenant
  } do
    rule = create_rule(tenant)
    view = open(conn, tenant)

    assert has_element?(view, "#convention-enabled-#{rule.id}[aria-checked=true]")
    view |> element("#convention-enabled-#{rule.id}") |> render_click()

    assert has_element?(view, "#convention-enabled-#{rule.id}[aria-checked=false]")
    assert [%{enabled: false}] = rules(tenant)

    view
    |> form(@try, %{"try" => %{"applies_to" => "pipeline_name", "value" => "Bad Name"}})
    |> render_submit()

    assert has_element?(view, "#convention-try-accepted")
  end

  test "delete removes a rule", %{conn: conn, tenant: tenant} do
    rule = create_rule(tenant)
    view = open(conn, tenant)

    view |> element("#convention-delete-#{rule.id}") |> render_click()

    assert rules(tenant) == []
    refute has_element?(view, "#convention-#{rule.id}")
    assert has_element?(view, "#conventions-empty")
  end

  test "a member who is not a tenant admin reads the rules and changes nothing", %{
    tenant: tenant
  } do
    rule = create_rule(tenant)
    viewer = create_user(%{})
    create_membership(viewer, tenant, "log_viewer")

    # The tenant page admits tenant admins and super admins only, so the
    # read-only table is the component's, rendered for the member.
    html =
      render_component(ConventionsSection,
        id: "tenant-conventions-section",
        tenant: tenant,
        current_user: viewer,
        is_tenant_admin: false
      )

    document = LazyHTML.from_fragment(html)
    row = LazyHTML.query(document, "#convention-#{rule.id}")

    assert LazyHTML.text(row) =~ "Pipeline names are team-service"
    assert LazyHTML.text(LazyHTML.query(row, "#convention-enabled-#{rule.id}")) =~ "On"
    assert Enum.empty?(LazyHTML.query(document, "button[role=switch]"))
    assert Enum.empty?(LazyHTML.query(document, "#convention-new"))
    assert Enum.empty?(LazyHTML.query(document, "#convention-edit-#{rule.id}"))
    assert Enum.empty?(LazyHTML.query(document, "#convention-delete-#{rule.id}"))
    assert Enum.empty?(LazyHTML.query(document, "#convention-form"))
  end
end
