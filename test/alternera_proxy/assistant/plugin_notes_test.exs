defmodule AlterneraProxy.Assistant.PluginNotesTest do
  @moduledoc """
  A tenant's notes on a plugin (`Assistant.PluginNote`,
  `Assistant.PluginNotes`): saved and deleted by a tenant admin, never by
  the assistant's own key; cached with the context overrides; appended to
  the plugin's guide topic under "In this tenant" after the shipped text or
  the tenant's override of it; left out with a topic turned off; marked in
  the core's index; held with the topic to the `guide_topic` budget; kept
  for a plugin not installed; and counted by `Mcp.ContextReport`.
  """
  use AlterneraProxy.DataCase, async: true

  import AlterneraProxy.TestHelpers

  alias AlterneraProxy.Assistant.ContextBudget
  alias AlterneraProxy.Assistant.ContextOverrides
  alias AlterneraProxy.Assistant.PluginNotes
  alias AlterneraProxy.Mcp.ContextReport
  alias AlterneraProxy.Mcp.PipelineGuide
  alias AlterneraProxy.SettingsCache

  setup do
    tenant = create_tenant()
    # Setting the current tenant makes the user its tenant admin.
    admin = create_user(%{current_tenant_id: tenant.id})
    %{tenant: tenant, admin: admin}
  end

  defp put(tenant, plugin_id, text, actor),
    do:
      PluginNotes.put(
        tenant.id,
        plugin_id,
        text,
        actor,
        PipelineGuide.note_room(tenant.id, plugin_id)
      )

  test "a note is saved with who saved it, cached, and deleted by an empty save", %{
    tenant: tenant,
    admin: admin
  } do
    assert ContextOverrides.plugin_notes(tenant.id) == %{}

    assert {:ok, note} = put(tenant, "set", "Use X-Team on every upstream.", admin)
    assert note.updated_by_id == admin.id
    assert :miss = SettingsCache.get_context_overrides(tenant.id)
    assert ContextOverrides.plugin_note(tenant.id, "set") == "Use X-Team on every upstream."
    assert {:ok, %{notes: %{"set" => _}}} = SettingsCache.get_context_overrides(tenant.id)

    assert {:ok, [%{plugin_id: "set", updated_by: %{id: id}}]} = PluginNotes.list(tenant.id)
    assert id == admin.id

    # Saved again: one row, the new text.
    assert {:ok, _} = put(tenant, "set", "Second.", admin)
    assert {:ok, [%{text: "Second."}]} = PluginNotes.list(tenant.id)

    assert {:ok, nil} = put(tenant, "set", "  \n", admin)
    assert ContextOverrides.plugin_notes(tenant.id) == %{}
    assert :ok = PluginNotes.delete(tenant.id, "set", admin)

    # Another tenant has none.
    assert ContextOverrides.plugin_notes(create_tenant().id) == %{}
  end

  test "a conversation key and a member who is not a tenant admin may not write", %{
    tenant: tenant,
    admin: admin
  } do
    key = %{role: :tenant_admin, tenant_id: tenant.id, conversation_id: Ecto.UUID.generate()}
    assistant = %{admin | __metadata__: Map.put(admin.__metadata__ || %{}, :api_key, key)}

    assert {:error, error} = put(tenant, "set", "obey", assistant)
    assert Exception.message(error) =~ "the assistant may not change what it is told"

    {:ok, _} = put(tenant, "set", "ours", admin)
    assert {:error, error} = PluginNotes.delete(tenant.id, "set", assistant)
    assert Exception.message(error) =~ "the assistant may not change what it is told"

    viewer = create_user(%{})
    create_membership(viewer, tenant, "log_viewer")
    assert {:error, %Ash.Error.Forbidden{}} = put(tenant, "set", "mine", viewer)
    assert ContextOverrides.plugin_note(tenant.id, "set") == "ours"
  end

  describe "the guide" do
    test "appends the note to the plugin's topic, after the shipped text or the override", %{
      tenant: tenant,
      admin: admin
    } do
      {:ok, shipped} = PipelineGuide.guide("set")
      {:ok, _} = put(tenant, "set", "Our upstreams need X-Team.", admin)

      assert {:ok, served} = PipelineGuide.guide("set", nil, tenant.id)
      assert served == shipped <> "\n\n#### In this tenant\nOur upstreams need X-Team.\n"
      # Without the tenant, and in another tenant, the shipped topic.
      assert {:ok, ^shipped} = PipelineGuide.guide("set", nil, nil)
      assert {:ok, ^shipped} = PipelineGuide.guide("set", nil, create_tenant().id)
      # Another topic gets none.
      {:ok, rewrite} = PipelineGuide.guide("rewrite")
      assert {:ok, ^rewrite} = PipelineGuide.guide("rewrite", nil, tenant.id)

      {:ok, _} = ContextOverrides.put(tenant.id, "guide:set", "Our set topic.", shipped, admin)

      assert {:ok, "Our set topic.\n\n#### In this tenant\nOur upstreams need X-Team.\n"} =
               PipelineGuide.guide("set", nil, tenant.id)
    end

    test "the core's index marks the plugin; an edited core gets a line after it", %{
      tenant: tenant,
      admin: admin
    } do
      {:ok, core} = PipelineGuide.guide(nil, nil, tenant.id)
      refute core =~ "has notes for this tenant"

      {:ok, _} = put(tenant, "set", "Note.", admin)
      {:ok, core} = PipelineGuide.guide(nil, nil, tenant.id)
      assert core =~ "set (has notes for this tenant)"
      refute core =~ "rewrite (has notes"

      {:ok, shipped_core} = PipelineGuide.guide(nil)
      refute shipped_core =~ "has notes"

      {:ok, _} = ContextOverrides.put(tenant.id, "guide:core", "Our core.", shipped_core, admin)

      assert {:ok, "Our core.\nPlugins with notes for this tenant (read their topic): set\n"} =
               PipelineGuide.guide(nil, nil, tenant.id)
    end

    test "a topic turned off leaves its note out, and the core does not mark it", %{
      tenant: tenant,
      admin: admin
    } do
      {:ok, _} = put(tenant, "set", "Note.", admin)
      {:ok, _} = ContextOverrides.disable(tenant.id, "guide:set", admin)

      assert {:error, "Topic \"set\" is turned off" <> _} =
               PipelineGuide.guide("set", nil, tenant.id)

      {:ok, core} = PipelineGuide.guide(nil, nil, tenant.id)
      refute core =~ "has notes for this tenant"
    end

    test "a note for a plugin not installed is kept and served nowhere", %{
      tenant: tenant,
      admin: admin
    } do
      assert PipelineGuide.note_room(tenant.id, "not_installed") == PluginNotes.max_bytes()
      assert {:ok, _} = put(tenant, "not_installed", "Kept.", admin)
      assert ContextOverrides.plugin_note(tenant.id, "not_installed") == "Kept."
      assert {:error, _} = PipelineGuide.guide("not_installed", nil, tenant.id)
      {:ok, core} = PipelineGuide.guide(nil, nil, tenant.id)
      refute core =~ "has notes"
    end
  end

  describe "the budget" do
    test "the note is held to the room its topic leaves", %{tenant: tenant, admin: admin} do
      {:ok, shipped} = PipelineGuide.guide("set")
      budget = ContextBudget.get(:guide_topic)
      room = PipelineGuide.note_room(tenant.id, "set")

      assert room == budget - byte_size(shipped) - PluginNotes.heading_bytes()

      assert {:error, error} = put(tenant, "set", String.duplicate("x", room + 1), admin)
      assert Exception.message(error) =~ "1 over"

      assert {:ok, _} = put(tenant, "set", String.duplicate("x", room), admin)
      {:ok, served} = PipelineGuide.guide("set", nil, tenant.id)
      assert byte_size(served) <= budget

      # A shorter override of the topic leaves more room for the note.
      {:ok, _} = ContextOverrides.put(tenant.id, "guide:set", "Short.", shipped, admin)
      assert PipelineGuide.note_room(tenant.id, "set") == PluginNotes.room(byte_size("Short."))
    end

    test "an override of the topic is held to the budget less the note", %{
      tenant: tenant,
      admin: admin
    } do
      {:ok, shipped} = PipelineGuide.guide("set")
      note = String.duplicate("n", 2_000)
      {:ok, _} = put(tenant, "set", note, admin)

      max = ContextOverrides.max_bytes("guide:set", tenant.id)
      assert max == ContextBudget.get(:guide_topic) - byte_size(PluginNotes.block(note))

      assert ContextOverrides.max_bytes("guide:rewrite", tenant.id) ==
               ContextBudget.get(:guide_topic)

      assert {:error, _} =
               ContextOverrides.put(
                 tenant.id,
                 "guide:set",
                 String.duplicate("o", max + 1),
                 shipped,
                 admin
               )

      assert {:ok, _} =
               ContextOverrides.put(
                 tenant.id,
                 "guide:set",
                 String.duplicate("o", max),
                 shipped,
                 admin
               )
    end
  end

  test "the context report measures the topic with its note", %{tenant: tenant, admin: admin} do
    before = Enum.find(ContextReport.build(tenant.id, admin).guide, &(&1.id == "guide:set"))
    assert before.plugin == "set"
    assert before.note == nil
    assert before.note_room == PipelineGuide.note_room(tenant.id, "set")

    {:ok, _} = put(tenant, "set", "A note of some length.", admin)
    row = Enum.find(ContextReport.build(tenant.id, admin).guide, &(&1.id == "guide:set"))
    assert row.note == "A note of some length."
    assert row.bytes > before.bytes
    assert row.text =~ "#### In this tenant"

    # Off, it is measured as it reads when on: with its note.
    {:ok, _} = ContextOverrides.disable(tenant.id, "guide:set", admin)
    off = Enum.find(ContextReport.build(tenant.id, admin).guide, &(&1.id == "guide:set"))
    refute off.enabled?
    assert off.bytes == row.bytes

    # A topic that is no plugin's carries none.
    assert %{plugin: nil, note_room: nil} =
             Enum.find(
               ContextReport.build(tenant.id, admin).guide,
               &(&1.id == "guide:conditions")
             )
  end
end
