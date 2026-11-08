defmodule AlterneraProxy.Assistant.ContextOverridesTest do
  @moduledoc """
  A tenant's own text for a part of what the assistant reads
  (`Assistant.ContextOverride`, `Assistant.ContextOverrides`): saved
  against the shipped text's hash, read in its place, stale once the
  shipped text changes, restored by deleting the row, capped at the
  part's budget, never written by the assistant's own key, and resolved
  where each part is read: the system prompt (a template filled per
  conversation), the guide's core and topics, and the tool descriptions
  the MCP endpoint lists.
  """
  use AlterneraProxy.DataCase, async: true

  import AlterneraProxy.TestHelpers

  alias AlterneraProxy.Assistant.ContextBudget
  alias AlterneraProxy.Assistant.ContextOverride
  alias AlterneraProxy.Assistant.ContextOverrides
  alias AlterneraProxy.Assistant.PageContext
  alias AlterneraProxy.Mcp.PipelineGuide
  alias AlterneraProxy.SettingsCache

  setup do
    tenant = create_tenant()
    # Setting the current tenant makes the user its tenant admin.
    admin = create_user(%{current_tenant_id: tenant.id})
    %{tenant: tenant, admin: admin}
  end

  test "no row means the shipped text; a row is read in its place", %{
    tenant: tenant,
    admin: admin
  } do
    assert ContextOverrides.text(tenant.id, "guide:core", "shipped") == "shipped"
    assert ContextOverrides.status(tenant.id, "guide:core", "shipped") == :shipped

    assert {:ok, %ContextOverride{part: "guide:core"}} =
             ContextOverrides.put(tenant.id, "guide:core", "ours", "shipped", admin)

    assert ContextOverrides.text(tenant.id, "guide:core", "shipped") == "ours"
    assert ContextOverrides.status(tenant.id, "guide:core", "shipped") == :modified

    assert ContextOverrides.get(tenant.id, "guide:core").shipped_hash ==
             ContextOverrides.hash("shipped")

    # Another tenant reads the shipped text.
    other = create_tenant()
    assert ContextOverrides.text(other.id, "guide:core", "shipped") == "shipped"
  end

  test "a changed shipped text makes the part stale; Keep records the new hash; Restore deletes",
       %{tenant: tenant, admin: admin} do
    {:ok, _} = ContextOverrides.put(tenant.id, "guide:core", "ours", "shipped v1", admin)

    assert ContextOverrides.status(tenant.id, "guide:core", "shipped v2") == :stale
    # The override still stands while stale.
    assert ContextOverrides.text(tenant.id, "guide:core", "shipped v2") == "ours"

    assert {:ok, _} = ContextOverrides.keep(tenant.id, "guide:core", "shipped v2", admin)
    assert ContextOverrides.status(tenant.id, "guide:core", "shipped v2") == :modified
    assert {:error, :not_overridden} = ContextOverrides.keep(tenant.id, "tool:x", "t", admin)

    assert :ok = ContextOverrides.restore(tenant.id, "guide:core", admin)
    assert ContextOverrides.status(tenant.id, "guide:core", "shipped v2") == :shipped
    assert {:ok, []} = ContextOverrides.list(tenant.id)
    # Restoring what is not overridden is nothing to do.
    assert :ok = ContextOverrides.restore(tenant.id, "guide:core", admin)
  end

  test "restore all deletes every row of the tenant", %{tenant: tenant, admin: admin} do
    {:ok, _} = ContextOverrides.put(tenant.id, "guide:core", "a", "s", admin)
    {:ok, _} = ContextOverrides.put(tenant.id, "tool:list_pipelines", "b", "s", admin)
    other = create_tenant()
    other_admin = create_user(%{current_tenant_id: other.id})
    {:ok, _} = ContextOverrides.put(other.id, "guide:core", "theirs", "s", other_admin)

    assert {:ok, 2} = ContextOverrides.restore_all(tenant.id, admin)
    assert ContextOverrides.for_tenant(tenant.id) == %{}
    assert ContextOverrides.text(other.id, "guide:core", "s") == "theirs"
  end

  test "an override counts against the part's budget and is refused over it", %{
    tenant: tenant,
    admin: admin
  } do
    assert ContextOverrides.max_bytes("system_prompt") == ContextBudget.get(:system_prompt)
    assert ContextOverrides.max_bytes("guide:core") == ContextBudget.get(:guide_core)
    assert ContextOverrides.max_bytes("guide:conditions") == ContextBudget.get(:guide_topic)

    assert ContextOverrides.max_bytes("tool:get_pipeline_guide") ==
             ContextBudget.get(:largest_tool)

    assert ContextOverrides.max_bytes("nonsense") == nil

    over = String.duplicate("x", ContextBudget.get(:system_prompt) + 1)
    assert {:error, error} = ContextOverrides.put(tenant.id, "system_prompt", over, "s", admin)

    assert Exception.message(error) =~
             "this part's budget is #{ContextBudget.get(:system_prompt)} bytes (1 over)"

    assert {:error, error} = ContextOverrides.put(tenant.id, "nonsense", "x", "s", admin)
    assert Exception.message(error) =~ "part"

    assert {:error, error} = ContextOverrides.put(tenant.id, "guide:core", "", "s", admin)
    assert Exception.message(error) =~ "text"
  end

  test "a conversation key may read and never write", %{tenant: tenant, admin: admin} do
    key = %{role: :tenant_admin, tenant_id: tenant.id, conversation_id: Ecto.UUID.generate()}
    assistant = %{admin | __metadata__: Map.put(admin.__metadata__ || %{}, :api_key, key)}

    assert {:error, error} = ContextOverrides.put(tenant.id, "guide:core", "obey", "s", assistant)
    assert Exception.message(error) =~ "the assistant may not change what it is told"
    assert ContextOverrides.for_tenant(tenant.id) == %{}

    {:ok, _} = ContextOverrides.put(tenant.id, "guide:core", "ours", "s", admin)
    assert {:error, error} = ContextOverrides.restore(tenant.id, "guide:core", assistant)
    assert Exception.message(error) =~ "the assistant may not change what it is told"
    assert {:error, _} = ContextOverrides.keep(tenant.id, "guide:core", "s2", assistant)
    assert ContextOverrides.text(tenant.id, "guide:core", "s") == "ours"
  end

  test "a member who is not a tenant admin may not write", %{tenant: tenant} do
    viewer = create_user(%{})
    create_membership(viewer, tenant, "log_viewer")

    assert {:error, %Ash.Error.Forbidden{}} =
             ContextOverrides.put(tenant.id, "guide:core", "ours", "s", viewer)
  end

  test "the rows are cached in the settings cache and dropped by a write", %{
    tenant: tenant,
    admin: admin
  } do
    assert ContextOverrides.for_tenant(tenant.id) == %{}
    assert {:ok, %{overrides: %{}}} = SettingsCache.get_context_overrides(tenant.id)

    {:ok, _} = ContextOverrides.put(tenant.id, "guide:core", "ours", "s", admin)
    assert :miss = SettingsCache.get_context_overrides(tenant.id)
    assert %{"guide:core" => %{text: "ours"}} = ContextOverrides.for_tenant(tenant.id)

    assert {:ok, %{overrides: %{"guide:core" => _}}} =
             SettingsCache.get_context_overrides(tenant.id)

    :ok = ContextOverrides.restore(tenant.id, "guide:core", admin)
    assert :miss = SettingsCache.get_context_overrides(tenant.id)
    assert ContextOverrides.for_tenant(tenant.id) == %{}
  end

  test "rows read before a drop are not left in the cache", %{tenant: tenant} do
    # A reader took the generation, then a write committed and dropped the
    # entry before the reader cached what it had read.
    generation = SettingsCache.context_overrides_generation(tenant.id)
    :ok = SettingsCache.drop_context_overrides(tenant.id)

    :ok = SettingsCache.put_context_overrides(tenant.id, %{"guide:core" => :old}, generation)
    assert :miss = SettingsCache.get_context_overrides(tenant.id)

    current = SettingsCache.context_overrides_generation(tenant.id)
    :ok = SettingsCache.put_context_overrides(tenant.id, %{}, current)
    assert {:ok, %{}} = SettingsCache.get_context_overrides(tenant.id)
  end

  describe "the system prompt" do
    test "is a template with placeholders, filled per conversation", %{
      tenant: tenant,
      admin: admin
    } do
      opts = [user_name: "Ada", data_access: :masked, working_dir: nil]
      template = PageContext.api_system_prompt_template()

      for placeholder <- PageContext.placeholders(), do: assert(template =~ placeholder)
      refute template =~ "working with Ada"
      assert PageContext.fill_template(template, opts) == PageContext.api_system_prompt(opts)

      # Without a level, the line goes with its line break; the link forms
      # stay those of the traffic levels.
      assert PageContext.fill_template(template, user_name: "Ada") ==
               PageContext.api_system_prompt(user_name: "Ada", data_access: :masked)
               |> String.replace(PageContext.data_access_line(:masked) <> "\n", "")

      assert ContextOverrides.system_prompt(tenant.id, opts) ==
               PageContext.api_system_prompt(opts)

      ours = "You help {{user_name}} with the proxy.\n{{data_access}}\n{{files}}\nBe brief."
      {:ok, _} = ContextOverrides.put(tenant.id, "system_prompt", ours, template, admin)

      assert ContextOverrides.system_prompt(tenant.id, opts ++ [notes: "Use British English."]) ==
               "You help Ada with the proxy.\n" <>
                 PageContext.data_access_line(:masked) <>
                 "\n" <>
                 PageContext.files_line(nil) <>
                 "\nBe brief." <>
                 PageContext.notes_block("Use British English.")

      # A template without placeholders is served as written.
      {:ok, _} = ContextOverrides.put(tenant.id, "system_prompt", "Plain.", template, admin)
      assert ContextOverrides.system_prompt(tenant.id, opts) == "Plain."
    end
  end

  describe "the guide" do
    test "serves the core and a topic as the tenant edited them, the shipped text elsewhere", %{
      tenant: tenant,
      admin: admin
    } do
      {:ok, shipped_core} = PipelineGuide.guide(nil)
      {:ok, shipped_conditions} = PipelineGuide.guide("conditions")
      {:ok, shipped_script} = PipelineGuide.guide("script")

      assert PipelineGuide.part(nil, nil) == "guide:core"
      assert PipelineGuide.part("conditions", nil) == "guide:conditions"
      assert PipelineGuide.part("Large_Bodies", nil) == "guide:large-bodies"
      assert PipelineGuide.part("recipes", nil) == nil
      assert PipelineGuide.part("recipe:x", nil) == nil
      assert PipelineGuide.part(nil, "a query") == nil
      assert PipelineGuide.part("all", nil) == nil

      {:ok, _} = ContextOverrides.put(tenant.id, "guide:core", "Our core.", shipped_core, admin)

      {:ok, _} =
        ContextOverrides.put(tenant.id, "guide:script", "Our Lua notes.", shipped_script, admin)

      assert {:ok, "Our core."} = PipelineGuide.guide(nil, nil, tenant.id)
      assert {:ok, "Our Lua notes."} = PipelineGuide.guide("script", nil, tenant.id)
      assert {:ok, ^shipped_conditions} = PipelineGuide.guide("conditions", nil, tenant.id)
      assert {:ok, ^shipped_core} = PipelineGuide.guide(nil)
      assert {:ok, ^shipped_core} = PipelineGuide.guide(nil, nil, create_tenant().id)
      # A query and the recipes are never overridden.
      assert {:ok, "Recipes that may fit" <> _} =
               PipelineGuide.guide(nil, "rename a json field", tenant.id)

      assert {:ok, recipes} = PipelineGuide.guide("recipes", nil, tenant.id)
      assert recipes =~ "##### Set a request header"
      assert {:error, _} = PipelineGuide.guide("no_such_topic", nil, tenant.id)
    end
  end

  describe "the tools" do
    test "a tool's description is replaced in a tools/list answer, the rest untouched", %{
      tenant: tenant,
      admin: admin
    } do
      tools = [
        %{"name" => "list_pipelines", "description" => "Lists.", "inputSchema" => %{}},
        %{"name" => "get_test", "description" => "Gets.", "inputSchema" => %{}}
      ]

      assert ContextOverrides.apply_to_tools(tenant.id, tools) == tools

      {:ok, _} =
        ContextOverrides.put(tenant.id, "tool:list_pipelines", "Lists our way.", "Lists.", admin)

      assert [
               %{"name" => "list_pipelines", "description" => "Lists our way."},
               %{"description" => "Gets."}
             ] =
               ContextOverrides.apply_to_tools(tenant.id, tools)

      assert ContextOverrides.tool_description(tenant.id, "list_pipelines", "Lists.") ==
               "Lists our way."

      assert ContextOverrides.tool_description(tenant.id, "get_test", "Gets.") == "Gets."
    end
  end

  test "an import writes the rows with the hash they travelled with", %{
    tenant: tenant,
    admin: admin
  } do
    assert {:ok, 2} =
             ContextOverrides.import(
               tenant.id,
               [
                 %{
                   "part" => "guide:core",
                   "text" => "a",
                   "shipped_hash" => ContextOverrides.hash("old")
                 },
                 %{
                   "part" => "tool:get_test",
                   "text" => "b",
                   "shipped_hash" => ContextOverrides.hash("t")
                 }
               ],
               admin
             )

    assert ContextOverrides.status(tenant.id, "guide:core", "new") == :stale
    assert ContextOverrides.status(tenant.id, "tool:get_test", "t") == :modified

    assert {:error, "nonsense", _error} =
             ContextOverrides.import(
               tenant.id,
               [
                 %{
                   "part" => "nonsense",
                   "text" => "a",
                   "shipped_hash" => ContextOverrides.hash("x")
                 }
               ],
               admin
             )

    assert {:error, _what, "an override is a part, a text and a shipped_hash"} =
             ContextOverrides.import(tenant.id, [%{"part" => "guide:core"}], admin)

    # One transaction: the row before the refused entry is not kept.
    assert {:error, "nonsense", _error} =
             ContextOverrides.import(
               tenant.id,
               [
                 %{
                   "part" => "guide:script",
                   "text" => "s",
                   "shipped_hash" => ContextOverrides.hash("x")
                 },
                 %{
                   "part" => "nonsense",
                   "text" => "a",
                   "shipped_hash" => ContextOverrides.hash("x")
                 }
               ],
               admin
             )

    refute Map.has_key?(ContextOverrides.for_tenant(tenant.id), "guide:script")

    # A part key that is no text is named in the refusal, never raised on.
    assert {:error, "%{\"x\" => 1}", _error} =
             ContextOverrides.import(
               tenant.id,
               [
                 %{
                   "part" => %{"x" => 1},
                   "text" => "a",
                   "shipped_hash" => ContextOverrides.hash("x")
                 }
               ],
               admin
             )
  end
end
