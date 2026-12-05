defmodule AlterneraWeb.TenantShow.ContextOverridesPartsTest do
  @moduledoc """
  The Context page's overrides (`TenantShow.ContextSection`), continued
  from `AlterneraWeb.TenantShow.ContextOverridesSectionTest`: a part whose
  shipped text changed since the edit says so with Keep; a text over the
  budget is refused; and the tools are listed with their descriptions
  editable. The two files share `AlterneraWeb.ContextOverridesHelpers` and
  run side by side.
  """

  use AlterneraWeb.ConnCase, async: true

  import Phoenix.LiveViewTest
  import AlterneraWeb.ContextOverridesHelpers

  alias Alternera.Assistant.ContextBudget
  alias Alternera.Assistant.ContextOverrides
  alias Alternera.Mcp.PipelineGuide

  @form "#context-override-form"

  setup :setup_context_overrides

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
end
