defmodule AlterneraWeb.TenantShow.ContextPluginNotesSectionTest do
  @moduledoc """
  The Context page's plugin notes (`TenantShow.ContextSection`): a plugin's
  topic row has Notes beside Edit with the size against the room the topic
  leaves; Save keeps the note with a Has notes badge and the topic's text
  ends with it; a note over the room is refused; Delete notes deletes it; a
  note on a plugin not installed is listed under the table; and a member
  who is not a tenant admin gets no Notes action.
  """

  use AlterneraWeb.ConnCase, async: true

  import Phoenix.LiveViewTest
  import Alternera.TestHelpers

  alias Alternera.Assistant.PluginNotes
  alias Alternera.Licensing
  alias Alternera.Mcp.PipelineGuide
  alias AlterneraWeb.TenantShow.ContextSection

  @form "#context-note-form"

  setup %{conn: conn} do
    Licensing.put_test_override(
      :features,
      Map.merge(Map.new(Licensing.configured_features()), %{
        multi_user: true,
        multi_tenant: true,
        assistant: true
      })
    )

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

  defp stored(tenant) do
    {:ok, rows} = PluginNotes.list(tenant.id)
    Map.new(rows, &{&1.plugin_id, &1.text})
  end

  test "Notes, Save, Has notes and Delete notes on a plugin's topic", %{
    conn: conn,
    tenant: tenant,
    owner: owner
  } do
    view = open(conn, tenant)
    room = PipelineGuide.note_room(tenant.id, "set")

    # Only a plugin's topic has Notes.
    refute has_element?(view, "#context-part-notes-guide-conditions")
    refute has_element?(view, "#context-part-noted-guide-set")

    assert has_element?(
             view,
             "#context-part-notes-guide-set",
             "of #{ContextSection.size(room)}"
           )

    view |> element("#context-part-notes-guide-set") |> render_click()
    assert has_element?(view, @form)
    refute has_element?(view, "#context-note-delete")

    view |> form(@form, %{"note" => %{"text" => "Use X-Team."}}) |> render_change()
    assert has_element?(view, "#context-note-count", "11 B of #{ContextSection.size(room)}")

    view |> form(@form, %{"note" => %{"text" => "Use X-Team."}}) |> render_submit()
    refute has_element?(view, @form)
    assert stored(tenant) == %{"set" => "Use X-Team."}
    assert has_element?(view, "#context-part-noted-guide-set", "Has notes")
    assert has_element?(view, "#context-part-notes-guide-set", "11 B of")

    view |> element("#context-part-toggle-guide-set") |> render_click()
    assert has_element?(view, "#context-part-text-guide-set-code", "In this tenant")

    view |> element("#context-part-notes-guide-set") |> render_click()
    assert has_element?(view, "#context-note-saved", owner.name || to_string(owner.email))
    view |> element("#context-note-delete") |> render_click()
    assert stored(tenant) == %{}
    refute has_element?(view, "#context-part-noted-guide-set")
  end

  test "a note over the room is refused under the field", %{conn: conn, tenant: tenant} do
    view = open(conn, tenant)
    room = PipelineGuide.note_room(tenant.id, "set")

    view |> element("#context-part-notes-guide-set") |> render_click()
    long = String.duplicate("x", room + 1)
    view |> form(@form, %{"note" => %{"text" => long}}) |> render_submit()

    assert has_element?(view, @form)
    assert render(view) =~ "1 over"
    assert stored(tenant) == %{}
  end

  test "a note on a plugin not installed is listed and can be deleted", %{
    conn: conn,
    tenant: tenant,
    owner: owner
  } do
    {:ok, _} = PluginNotes.put(tenant.id, "gone_plugin", "Old note.", owner, nil)
    view = open_by_url(conn, tenant)

    assert has_element?(view, "#context-orphan-note-gone_plugin", "Not installed")
    view |> element("#context-orphan-note-toggle-gone_plugin") |> render_click()
    assert has_element?(view, "#context-orphan-note-text-gone_plugin-code", "Old note.")

    view |> element("#context-orphan-note-delete-gone_plugin") |> render_click()
    assert stored(tenant) == %{}
    refute has_element?(view, "#context-orphan-notes")
  end

  test "a member who is not a tenant admin sees the badge and no Notes", %{
    tenant: tenant,
    owner: owner
  } do
    {:ok, _} = PluginNotes.put(tenant.id, "set", "Note.", owner, nil)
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

    refute Enum.empty?(LazyHTML.query(document, "#context-part-noted-guide-set"))
    assert Enum.empty?(LazyHTML.query(document, "#context-part-notes-guide-set"))
  end
end
