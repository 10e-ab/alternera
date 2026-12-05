defmodule AlterneraWeb.TenantShow.ContextOverridesSectionTest do
  @moduledoc """
  The Context page's overrides (`TenantShow.ContextSection`): Edit opens
  a textarea with the live size against the part's budget and Save keeps
  the tenant's text with a Modified badge; Compare draws the shipped text
  against the tenant's; Restore deletes it; the system prompt is edited as
  a template; Restore all restores every part; and a member who is not a
  tenant admin gets none of the controls.

  A part whose shipped text changed, a text over the budget and the tools
  are in `AlterneraWeb.TenantShow.ContextOverridesPartsTest`; the two share
  `AlterneraWeb.ContextOverridesHelpers` and run side by side.
  """

  use AlterneraWeb.ConnCase, async: true

  import Phoenix.LiveViewTest
  import Alternera.TestHelpers
  import AlterneraWeb.ContextOverridesHelpers

  alias Alternera.Assistant.ContextBudget
  alias Alternera.Assistant.ContextOverrides
  alias Alternera.Mcp.PipelineGuide
  alias AlterneraWeb.TenantShow.ContextSection

  @form "#context-override-form"

  setup :setup_context_overrides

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
