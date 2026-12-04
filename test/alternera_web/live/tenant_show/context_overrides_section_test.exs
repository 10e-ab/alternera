defmodule AlterneraWeb.TenantShow.ContextOverridesSectionTest do
  @moduledoc """
  The Context page's overrides (`TenantShow.ContextSection`): Edit opens
  a textarea with the live size against the part's budget and Save keeps
  the tenant's text with a Modified badge; Compare draws the shipped text
  against the tenant's; Restore deletes it; a part whose shipped text
  changed since the edit says so with Keep; Restore all restores every
  part; a text over the budget is refused; the tools are listed with
  their descriptions editable; and a member who is not a tenant admin
  gets none of the controls.
  """

  use AlterneraWeb.ConnCase, async: true

  import Phoenix.LiveViewTest
  import Alternera.TestHelpers

  alias Alternera.Assistant.ContextBudget
  alias Alternera.Assistant.ContextOverrides
  alias Alternera.Licensing
  alias Alternera.Mcp.PipelineGuide
  alias AlterneraWeb.TenantShow.ContextSection

  @form "#context-override-form"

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

  # The row as stored: the test's settings cache is its own instance, which
  # the view's writes do not drop, so the table is read.
  defp stored(tenant, part) do
    {:ok, rows} = ContextOverrides.list(tenant.id)
    Enum.find(rows, &(&1.part == part))
  end

  test "Edit, Save, Compare and Restore on the guide's core", %{conn: conn, tenant: tenant} do
    view = open(conn, tenant)
    {:ok, shipped} = PipelineGuide.guide(nil)

    refute has_element?(view, "#context-part-modified-guide-core")
    refute has_element?(view, "#context-restore-all")

    view |> element("#context-part-edit-guide-core") |> render_click()
    assert has_element?(view, @form)

    assert view |> element("#{@form} textarea[name='override[text]']") |> render() =~
             "#### The sections"

    assert has_element?(
             view,
             "#context-override-count",
             "of #{ContextSection.size(ContextBudget.get(:guide_core))}"
           )

    view |> form(@form, %{"override" => %{"text" => "Our core.\n"}}) |> render_change()
    assert has_element?(view, "#context-override-count", "10 B of")
    assert has_element?(view, "#context-override-save[data-confirm*='10 B yours']")

    view |> form(@form, %{"override" => %{"text" => "Our core.\n"}}) |> render_submit()
    refute has_element?(view, @form)
    assert has_element?(view, "#context-part-modified-guide-core", "Modified")
    assert has_element?(view, "#context-restore-all")
    assert has_element?(view, "#context-overridden-count", "1 part modified")
    assert %{text: "Our core.\n"} = stored(tenant, "guide:core")
    assert ContextOverrides.hash(shipped) == stored(tenant, "guide:core").shipped_hash

    # The row's size is the tenant's text as the model reads it.
    # JSON as the tool result carries it: the text in quotes, its newline escaped.
    assert has_element?(view, "#context-part-bytes-guide-core", "13 B")

    view |> element("#context-part-compare-guide-core") |> render_click()

    assert has_element?(
             view,
             "#context-part-compare-view-guide-core tr[data-diff-line=added]",
             "Our core."
           )

    assert has_element?(
             view,
             "#context-part-compare-view-guide-core tr[data-diff-line=removed]",
             "The sections"
           )

    refute has_element?(view, "#context-part-stale-notice-guide-core")

    view |> element("#context-part-restore-guide-core") |> render_click()
    refute has_element?(view, "#context-part-modified-guide-core")
    assert stored(tenant, "guide:core") == nil
    refute has_element?(view, "#context-restore-all")
  end

  test "the system prompt is edited as a template and read filled in", %{
    conn: conn,
    owner: owner,
    tenant: tenant
  } do
    view = open(conn, tenant)

    view |> element("#context-part-edit-system_prompt") |> render_click()
    assert has_element?(view, "#context-override-placeholders", "{{user_name}}")

    assert view |> element("#{@form} textarea[name='override[text]']") |> render() =~
             "{{user_name}}"

    text = "You help {{user_name}}.\n{{data_access}}\n{{files}}"
    view |> form(@form, %{"override" => %{"text" => text}}) |> render_submit()
    assert has_element?(view, "#context-part-modified-system_prompt")

    view |> element("#context-part-toggle-system_prompt") |> render_click()
    shown = view |> element("#context-part-text-system_prompt-code") |> render()
    assert shown =~ "You help #{owner.name || owner.email}."
    refute shown =~ "{{user_name}}"
    assert shown =~ "You have no file or command tools here"
  end

  test "a part whose shipped text changed says so, with Keep and Restore", %{
    conn: conn,
    owner: owner,
    tenant: tenant
  } do
    # Written against a shipped text that no longer exists.
    {:ok, _} =
      ContextOverrides.put(
        tenant.id,
        "guide:conditions",
        "Our conditions.",
        "an older shipped text",
        owner
      )

    view = open_by_url(conn, tenant)

    assert has_element?(
             view,
             "#context-stale-callout",
             "A release changed shipped text you edited"
           )

    assert has_element?(view, "#context-part-stale-guide-conditions", "shipped text changed")
    assert has_element?(view, "#context-overridden-count", "1 with a changed shipped text")

    view |> element("#context-part-compare-guide-conditions") |> render_click()

    assert has_element?(
             view,
             "#context-part-stale-notice-guide-conditions",
             "The shipped text changed since you edited this"
           )

    view |> element("#context-part-keep-guide-conditions") |> render_click()
    refute has_element?(view, "#context-stale-callout")
    assert has_element?(view, "#context-part-modified-guide-conditions", "Modified")
    {:ok, shipped} = PipelineGuide.guide("conditions")
    assert stored(tenant, "guide:conditions").shipped_hash == ContextOverrides.hash(shipped)
  end

  test "Restore all restores every part", %{conn: conn, owner: owner, tenant: tenant} do
    {:ok, core} = PipelineGuide.guide(nil)
    {:ok, _} = ContextOverrides.put(tenant.id, "guide:core", "a", core, owner)
    {:ok, _} = ContextOverrides.put(tenant.id, "tool:list_pipelines", "b", "shipped", owner)
    view = open(conn, tenant)

    assert has_element?(view, "#context-overridden-count", "2 parts modified")
    view |> element("#context-restore-all") |> render_click()
    refute has_element?(view, "#context-restore-all")
    assert {:ok, []} = ContextOverrides.list(tenant.id)
  end

  test "a text over the part's budget is refused under the field", %{conn: conn, tenant: tenant} do
    view = open(conn, tenant)
    view |> element("#context-part-edit-guide-core") |> render_click()
    over = String.duplicate("x", ContextBudget.get(:guide_core) + 5)

    view |> form(@form, %{"override" => %{"text" => over}}) |> render_change()
    assert has_element?(view, "#context-override-count", "5 B over the budget")

    view |> form(@form, %{"override" => %{"text" => over}}) |> render_submit()

    assert has_element?(
             view,
             @form,
             "this part's budget is #{ContextBudget.get(:guide_core)} bytes"
           )

    assert stored(tenant, "guide:core") == nil
  end

  test "the tools are listed under the tool list, each description editable", %{
    conn: conn,
    tenant: tenant
  } do
    view = open(conn, tenant)
    refute has_element?(view, "#context-tools-table")

    view |> element("#context-tools-toggle") |> render_click()
    assert has_element?(view, "#context-tools", "every MCP client in this tenant")

    assert has_element?(
             view,
             "#context-tools-table #context-part-tool-list_pipelines",
             "list_pipelines"
           )

    assert has_element?(view, "#context-part-edit-tool-list_pipelines")

    view |> element("#context-part-edit-tool-list_pipelines") |> render_click()
    assert has_element?(view, "#context-override-tool-note", "every MCP client")
    view |> form(@form, %{"override" => %{"text" => "Lists our pipelines."}}) |> render_submit()
    assert %{text: "Lists our pipelines."} = stored(tenant, "tool:list_pipelines")
    assert has_element?(view, "#context-tools-table #context-part-modified-tool-list_pipelines")
  end

  test "a member who is not a tenant admin gets no override controls", %{
    owner: owner,
    tenant: tenant
  } do
    {:ok, core} = PipelineGuide.guide(nil)
    {:ok, _} = ContextOverrides.put(tenant.id, "guide:core", "Ours.", core, owner)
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

    refute Enum.empty?(LazyHTML.query(document, "#context-part-modified-guide-core"))
    refute Enum.empty?(LazyHTML.query(document, "#context-part-compare-guide-core"))
    assert Enum.empty?(LazyHTML.query(document, "#context-part-edit-guide-core"))
    assert Enum.empty?(LazyHTML.query(document, "#context-part-restore-guide-core"))
    assert Enum.empty?(LazyHTML.query(document, "#context-restore-all"))
  end
end
