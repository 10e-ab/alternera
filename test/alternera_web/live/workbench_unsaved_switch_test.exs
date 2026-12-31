defmodule AlterneraWeb.WorkbenchUnsavedSwitchTest do
  @moduledoc """
  Unsaved changes a Workbench tab holds alone (`Item.keeps_draft?/1`), when
  the Workbench shown makes way for another: the tab asks first. When the
  page switches tenant: the tab is set aside and comes back. And while there
  are any, the browser asks before a reload, whether the tab is drawn or not.

  The hook's events are pushed with `render_hook/3`.
  """

  use AlterneraWeb.ConnCase, async: true
  import Phoenix.LiveViewTest
  import Alternera.TestHelpers

  alias AlterneraWeb.PipelinesLive.ApiDefinitionForm
  alias AlterneraWeb.Workbench.ApiDefinitionItem
  alias AlterneraWeb.Workbench.ClientItem
  alias AlterneraWeb.Workbench.Item
  alias AlterneraWeb.Workbench.PipelineFlowItem
  alias AlterneraWeb.Workbench.Saved
  alias AlterneraWeb.Workbench.TestEditorItem
  alias AlterneraWeb.WorkbenchLive

  @name "#p0-client-display-name"
  @question "#workbench [phx-click='discard_and_close']"
  @guard "#workbench-unsaved-guard[phx-hook='UnsavedGuard'][data-reload-only]"

  setup %{conn: conn} do
    tenant = create_tenant()
    user = create_user(%{name: "Unsaved Switch User", current_tenant_id: tenant.id})
    client = create_client(tenant, %{display_name: "Billing service"})
    {:ok, erp} = Saved.create(user, tenant.id, "erp", %{})

    {:ok, view, _html} = live_isolated(log_in_user(conn, user), WorkbenchLive, session: %{})
    render_hook(view, "init", %{"url" => "http://localhost/monitor", "stored" => %{}})

    {:ok,
     view: view, user: user, tenant: tenant, erp: erp, key: ClientItem.key(tenant.id, client.id)}
  end

  defp open(view, key), do: render_hook(view, "open", %{"item" => key})
  defp switch(view, id), do: render_hook(view, "switch", %{"id" => id})

  defp edit(view) do
    view
    |> form("#p0-client-name-form", %{"user" => %{"display_name" => "Renamed"}})
    |> render_change()
  end

  defp to_tenant(view, tenant),
    do: render_hook(view, "page", %{"url" => "http://localhost/monitor?tenant_id=#{tenant.id}"})

  defp tab_keys(view) do
    view
    |> render()
    |> LazyHTML.from_fragment()
    |> LazyHTML.query("[data-workbench-tab]")
    |> LazyHTML.attribute("data-workbench-tab")
  end

  defp shows?(view, name), do: has_element?(view, "#workbench-state[data-name='#{name}']")

  describe "a switch of Workbench" do
    test "asks first, and goes ahead once the changes are discarded", ctx do
      open(ctx.view, ctx.key)
      edit(ctx.view)

      switch(ctx.view, ctx.erp.id)

      assert shows?(ctx.view, "Workbench")
      assert has_element?(ctx.view, @question)
      assert has_element?(ctx.view, ~s(#{@name}[value="Renamed"]))

      ctx.view |> element(@question) |> render_click()
      switch(ctx.view, ctx.erp.id)

      assert shows?(ctx.view, "erp")
    end

    test "asks on the tab that would lose changes, wherever it is, and closes none", ctx do
      open(ctx.view, ctx.key)
      edit(ctx.view)
      open(ctx.view, ClientItem.key(ctx.tenant.id, :new))
      keys = tab_keys(ctx.view)
      render_hook(ctx.view, "minimise", %{})

      render_hook(ctx.view, "switch", %{"id" => ctx.erp.id, "activate" => "true"})

      assert has_element?(ctx.view, ~s([data-workbench-tab="#{ctx.key}"][data-selected="true"]))
      assert has_element?(ctx.view, @question)
      assert length(keys) == 2
      assert tab_keys(ctx.view) == keys
    end

    test "from a named one to Scratch asks too", ctx do
      switch(ctx.view, ctx.erp.id)
      open(ctx.view, ctx.key)
      edit(ctx.view)

      switch(ctx.view, "scratch")

      assert shows?(ctx.view, "erp")
      assert has_element?(ctx.view, @question)
    end

    test "New Workbench asks, and creates none", ctx do
      open(ctx.view, ctx.key)
      edit(ctx.view)

      render_hook(ctx.view, "save_name", %{"kind" => "new", "workbench" => %{"name" => "google"}})

      assert shows?(ctx.view, "Workbench")
      assert has_element?(ctx.view, @question)
      assert Enum.map(Saved.list(ctx.user, ctx.tenant.id), & &1.name) == ["erp"]
    end

    test "asks nothing when nothing changed", ctx do
      open(ctx.view, ctx.key)
      switch(ctx.view, ctx.erp.id)
      assert shows?(ctx.view, "erp")
    end
  end

  describe "a switch of tenant" do
    setup ctx do
      other = create_tenant()
      create_membership(ctx.user, other)
      {:ok, other: other}
    end

    test "sets the tab aside, and brings it back to Scratch", ctx do
      open(ctx.view, ctx.key)
      edit(ctx.view)

      to_tenant(ctx.view, ctx.other)

      assert_push_event(ctx.view, "notification", %{message: "Workbench tabs with unsaved" <> _})
      assert has_element?(ctx.view, "#workbench-state[data-count='0']")
      # A reload would still lose it, but this tenant can be left freely.
      assert has_element?(ctx.view, @guard)
      refute has_element?(ctx.view, "#{@guard}[data-tenant]")

      to_tenant(ctx.view, ctx.tenant)

      assert has_element?(ctx.view, "#workbench-state[data-state='minimised'][data-count='1']")
      assert shows?(ctx.view, "Workbench")
      render_hook(ctx.view, "restore", %{})
      assert has_element?(ctx.view, ~s(#{@name}[value="Renamed"]))
    end

    test "No Workbench chosen meanwhile ends when the tab comes back", ctx do
      open(ctx.view, ctx.key)
      edit(ctx.view)
      to_tenant(ctx.view, ctx.other)
      switch(ctx.view, "none")
      assert shows?(ctx.view, "No Workbench")
      assert_push_event(ctx.view, "workbench:choice", %{none: true})

      to_tenant(ctx.view, ctx.tenant)

      # Not the user's choice, so not the one a new browser tab starts with.
      refute_push_event(ctx.view, "workbench:choice", %{none: false})
      assert shows?(ctx.view, "Workbench")
      assert has_element?(ctx.view, "#workbench-state[data-none='false'][data-count='1']")
    end

    test "No Workbench stays chosen in another tenant", ctx do
      {:ok, _named} = Saved.create(ctx.user, ctx.other.id, "google", %{})
      switch(ctx.view, "none")
      to_tenant(ctx.view, ctx.other)
      assert shows?(ctx.view, "No Workbench")
    end

    test "brings it back to the named Workbench it was in", ctx do
      switch(ctx.view, ctx.erp.id)
      open(ctx.view, ctx.key)
      edit(ctx.view)

      to_tenant(ctx.view, ctx.other)
      to_tenant(ctx.view, ctx.tenant)

      assert shows?(ctx.view, "erp")
      assert has_element?(ctx.view, "#workbench-state[data-count='1']")
      render_hook(ctx.view, "restore", %{})
      assert has_element?(ctx.view, ~s(#{@name}[value="Renamed"]))
    end

    test "brings it back in Scratch when its named Workbench is gone", ctx do
      switch(ctx.view, ctx.erp.id)
      open(ctx.view, ctx.key)
      edit(ctx.view)
      to_tenant(ctx.view, ctx.other)

      {:ok, record} = Saved.get(ctx.user, ctx.tenant.id, ctx.erp.id)
      :ok = Saved.delete(ctx.user, record)
      to_tenant(ctx.view, ctx.tenant)

      assert shows?(ctx.view, "Workbench")
      render_hook(ctx.view, "restore", %{})
      assert has_element?(ctx.view, ~s(#{@name}[value="Renamed"]))
    end

    test "sets nothing aside when nothing changed", ctx do
      open(ctx.view, ctx.key)
      to_tenant(ctx.view, ctx.other)
      refute has_element?(ctx.view, @guard)
    end
  end

  describe "the browser asks before a reload" do
    test "while a tab holds changes, drawn, minimised or behind another", ctx do
      open(ctx.view, ctx.key)
      refute has_element?(ctx.view, @guard)

      edit(ctx.view)
      assert has_element?(ctx.view, "#{@guard}[data-tenant='#{ctx.tenant.id}']")

      render_hook(ctx.view, "minimise", %{})
      assert has_element?(ctx.view, @guard)

      open(ctx.view, ClientItem.key(ctx.tenant.id, :new))
      assert has_element?(ctx.view, @guard)
    end
  end

  describe "keeps_draft?/1" do
    test "only the editors with a server draft say so" do
      {:ok, modules} = :application.get_key(:alternera, :modules)

      keeping =
        for module <- modules,
            match?(["AlterneraWeb", "Workbench", _item], Module.split(module)),
            Item.implements?(module, :type, 0),
            Item.implements?(module, :keeps_draft?, 1),
            do: module

      assert Enum.sort(keeping) ==
               Enum.sort([ApiDefinitionItem, PipelineFlowItem, TestEditorItem])
    end

    test "a saved test's draft stays; a new one's does not last" do
      saved = %{test: %{id: Ecto.UUID.generate()}, session: nil, draft_left?: true}
      assert TestEditorItem.keeps_draft?(%{state: saved})
      # Edited without a session: no draft has it.
      refute TestEditorItem.keeps_draft?(%{state: %{saved | draft_left?: false}})
      refute TestEditorItem.keeps_draft?(%{state: %{test: %{type: :mock}}})
    end

    test "an API definition's stays when its draft was joined, but for a half-typed label" do
      settings =
        for name <- ~w(name description namespace base_path reverse_site_id hosts), into: %{} do
          {name, Map.fetch!(ApiDefinitionForm.attrs(%{}, %{}), String.to_existing_atom(name))}
        end

      state = %{
        new_label: %{"key" => "", "value" => ""},
        draft: nil,
        document: "a",
        params: %{},
        labels: %{}
      }

      refute ApiDefinitionItem.keeps_draft?(%{state: state})

      doc = Map.merge(settings, %{"source" => "a", "labels" => %{}})
      left = Map.put(state, :draft_left, %{doc: doc, watched?: false})
      assert ApiDefinitionItem.keeps_draft?(%{state: left})
      refute ApiDefinitionItem.keeps_draft?(%{state: %{left | document: "b"}})

      refute ApiDefinitionItem.keeps_draft?(%{
               state: put_in(left, [:new_label, "key"], "team")
             })
    end

    test "a pipeline's stays, but for a new one and for a test edited on its flow" do
      flow = fn id, editing ->
        %{state: %{pipeline: %{id: id}, tests: %{editing: editing}}}
      end

      id = Ecto.UUID.generate()
      changed = %{read_only: false, draft: %{name: "new"}, loaded: %{name: "old"}}

      assert PipelineFlowItem.keeps_draft?(flow.(id, nil))
      refute PipelineFlowItem.keeps_draft?(flow.(id, changed))
      refute PipelineFlowItem.keeps_draft?(flow.("new:#{id}", nil))
    end
  end
end
