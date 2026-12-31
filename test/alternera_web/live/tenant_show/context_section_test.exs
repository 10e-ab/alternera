defmodule AlterneraWeb.TenantShow.ContextSectionTest do
  @moduledoc """
  The Assistant tab's Context sub-tab (`TenantShow.ContextSection`): every
  section renders with a size on each row, Show opens a part's text, the
  notes counter follows the textarea, a note over the cap is refused with
  the resource's message and not saved, a valid note saves and joins the
  Every request table, and a member who is not a tenant admin gets no form.
  """

  use AlterneraWeb.ConnCase, async: true

  import Phoenix.LiveViewTest
  import Alternera.TestHelpers

  alias Alternera.Assistant.PageContext
  alias Alternera.Assistant.TenantConfig
  alias Alternera.Licensing
  alias Alternera.Mcp.ContextReport
  alias Alternera.Settings
  alias AlterneraWeb.Plugs.McpNormalizeInput
  alias AlterneraWeb.TenantShow.ContextSection

  @form "#assistant-notes-form"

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
  # built (`ContextReport.build/3`, about 15 ms) and drawn once, in the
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

  defp dom_id(part_id), do: String.replace(part_id, ~r/[^A-Za-z0-9_-]/, "-")

  defp report(tenant, user),
    do:
      ContextReport.build(tenant.id, user,
        data_access: Settings.get_assistant_data_access(tenant.id),
        notes: TenantConfig.get(tenant.id).notes,
        user_name: user.name || to_string(user.email),
        available: &McpNormalizeInput.available_tools(&1, tenant.id)
      )

  test "the page renders every section with a size on each row", %{
    conn: conn,
    owner: owner,
    tenant: tenant
  } do
    view = open_by_url(conn, tenant)

    assert has_element?(view, "#tenant-nav-assistant_context[aria-current='page']")
    assert has_element?(view, "#tenant-context-section")
    assert has_element?(view, "a[data-help-topic=assistant_context]")
    assert has_element?(view, "#context-total-every-request")
    assert has_element?(view, "#context-total-first-change")
    assert has_element?(view, "#context-full-tools")

    report = report(tenant, owner)

    for {table, parts} <- [
          {"#context-every-request-table", report.every_request},
          {"#context-areas-table", report.areas},
          {"#context-guide-table", report.guide}
        ] do
      assert has_element?(view, table)
      assert parts != []

      for part <- parts do
        bytes = "#{table} #context-part-bytes-#{dom_id(part.id)}"
        assert has_element?(view, bytes)
        assert view |> element(bytes) |> render() =~ ~r/\d/
      end
    end

    # No notes yet: the Every request table holds no notes row.
    refute has_element?(view, "#context-part-notes")

    # The recipes are one line, with a link to the Recipes sub-tab.
    assert has_element?(
             view,
             "#context-recipes-summary",
             "Topic recipes: #{ContextSection.size(report.recipes.topic.bytes)}"
           )

    assert has_element?(
             view,
             "#context-recipes-summary",
             "#{report.recipes.shipped} shipped, #{report.recipes.plugin} from plugins, 0 of this tenant's own"
           )

    assert has_element?(view, "#context-recipes-link[href*='tenants_tab=assistant_recipes']")
    refute has_element?(view, "#context-recipes-table")
  end

  # The report asks every tool's policies about one stand-in key, which
  # carries the user's memberships from one read
  # (`Checks.ActorRoles.memberships/1`); asked one by one, they read the
  # membership row twice per tool.
  test "the report reads the membership once", %{owner: owner, tenant: tenant} do
    me = self()
    id = "context-report-reads-#{System.unique_integer([:positive])}"

    :telemetry.attach(
      id,
      [:alternera, :repo, :query],
      fn _event, _measurements, %{source: source}, _ ->
        if self() == me and source == "user_tenant_memberships", do: send(me, {id, :read})
      end,
      nil
    )

    try do
      report = report(tenant, owner)
      assert length(report.tools) > 20
    after
      :telemetry.detach(id)
    end

    assert_received {^id, :read}
    refute_received {^id, :read}
  end

  test "Show opens a part's text and Hide closes it", %{conn: conn, tenant: tenant} do
    view = open(conn, tenant)

    refute has_element?(view, "#context-part-text-system_prompt-code")

    view |> element("#context-part-toggle-system_prompt") |> render_click()
    assert has_element?(view, "#context-part-text-system_prompt-code")
    assert has_element?(view, "#context-part-toggle-system_prompt", "Hide")

    # The guide core's id holds a colon, which the DOM id replaces.
    view |> element("#context-part-toggle-guide-core") |> render_click()
    assert has_element?(view, "#context-part-text-guide-core-code")
    refute has_element?(view, "#context-part-text-system_prompt-code")

    view |> element("#context-part-toggle-guide-core") |> render_click()
    refute has_element?(view, "#context-part-text-guide-core-code")
  end

  test "the counter follows the textarea", %{conn: conn, tenant: tenant} do
    view = open(conn, tenant)

    assert has_element?(view, "#assistant-notes-count", "0 B of 2.0 KB")
    assert has_element?(view, "#assistant-notes-count", "adds ~0 tokens")

    text = "Answer in British English."
    view |> form(@form, %{"notes" => %{"text" => text}}) |> render_change()

    added =
      ContextReport.tokens(byte_size(PageContext.notes_block(text)))

    assert has_element?(view, "#assistant-notes-count", "26 B of 2.0 KB")
    assert has_element?(view, "#assistant-notes-count", "adds ~#{added} tokens")
    refute has_element?(view, "#assistant-notes-count", "over the limit")

    over = String.duplicate("é", 1025)
    view |> form(@form, %{"notes" => %{"text" => over}}) |> render_change()
    assert has_element?(view, "#assistant-notes-count", "2.0 KB of 2.0 KB")
    assert has_element?(view, "#assistant-notes-count", "2 B over the limit")
  end

  test "a note over the cap is refused with the message and not saved", %{
    conn: conn,
    tenant: tenant
  } do
    view = open(conn, tenant)
    over = String.duplicate("é", 1025)

    view |> form(@form, %{"notes" => %{"text" => over}}) |> render_submit()

    assert has_element?(view, @form, "is longer than 2048 bytes (2050 bytes)")
    assert TenantConfig.get(tenant.id).notes == nil
    refute has_element?(view, "#context-part-notes")
  end

  test "a valid note saves and joins the Every request table", %{conn: conn, tenant: tenant} do
    view = open(conn, tenant)

    view
    |> form(@form, %{"notes" => %{"text" => "Our upstreams are named after the team."}})
    |> render_submit()

    assert TenantConfig.get(tenant.id).notes == "Our upstreams are named after the team."
    assert has_element?(view, "#context-every-request-table #context-part-notes")
    assert has_element?(view, "#context-part-bytes-notes")

    view |> element("#context-part-toggle-notes") |> render_click()

    assert has_element?(
             view,
             "#context-part-text-notes-code",
             "Our upstreams are named after the team."
           )
  end

  test "a member who is not a tenant admin reads the notes and gets no form", %{
    owner: owner,
    tenant: tenant
  } do
    viewer = create_user(%{})
    create_membership(viewer, tenant, "log_viewer")

    # The tenant page admits tenant admins and super admins only, so the
    # read-only view is the component's, rendered for the member.
    render = fn ->
      render_component(ContextSection,
        id: "tenant-context-section",
        tenant: tenant,
        current_user: viewer,
        is_tenant_admin: false
      )
      |> LazyHTML.from_fragment()
    end

    document = render.()
    assert Enum.empty?(LazyHTML.query(document, @form))
    assert LazyHTML.text(LazyHTML.query(document, "#assistant-notes-empty")) =~ "No notes"
    refute Enum.empty?(LazyHTML.query(document, "#context-every-request-table"))

    {:ok, _settings} = TenantConfig.put(tenant.id, %{notes: "Be brief."}, owner)

    document = render.()
    assert Enum.empty?(LazyHTML.query(document, @form))
    assert LazyHTML.text(LazyHTML.query(document, "#assistant-notes-read")) =~ "Be brief."
  end
end
