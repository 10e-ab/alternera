defmodule AlterneraWeb.WorkbenchApiDefinitionItemTest do
  @moduledoc """
  An API definition as a Workbench tab (`Workbench.ApiDefinitionItem`): the
  drift report per operation (link kind, chain, facts, undocumented
  pipelines) and Create pipeline on a not-implemented operation; the
  document's YAML text edited and saved as written, a text that is not YAML
  refused under the editor, pasted JSON turned into YAML, Download writing
  YAML; Re-import showing the schemas no longer in the file and the parts
  written without their comments; Settings saved; and the APIs tab's Edit
  opening it.

  As in `workbench_schema_item_test.exs`, the hook's events are pushed with
  `render_hook/3`.
  """

  use AlterneraWeb.ConnCase, async: true
  import Phoenix.LiveViewTest
  import Alternera.TestHelpers
  import Alternera.LogLevelHelpers, only: [raise_module_level: 2]

  alias Alternera.Pipelines.ApiDefinition
  alias Alternera.Pipelines.ApiDefinitions.Import
  alias Alternera.Pipelines.ApiDefinitions.Versions
  alias Alternera.Pipelines.Pipeline
  alias Alternera.Pipelines.YamlSource
  alias AlterneraWeb.Workbench
  alias AlterneraWeb.Workbench.ApiDefinitionHistoryItem
  alias AlterneraWeb.Workbench.ApiDefinitionItem
  alias AlterneraWeb.WorkbenchLive

  @host "shop.example.com"

  @paths %{
    "/orders/{id}" => %{
      "get" => %{
        "operationId" => "Get order",
        "parameters" => [%{"name" => "id", "in" => "path", "required" => true}],
        "responses" => %{"200" => %{"description" => "An order"}}
      }
    },
    "/orders" => %{"post" => %{"operationId" => "createOrder", "responses" => %{}}}
  }

  @two_schemas """
  openapi: 3.1.0
  info:
    title: Orders
    version: "1"
  paths: {}
  components:
    schemas:
      Order:
        type: object
      Line:
        type: object
  """

  @one_schema """
  openapi: 3.1.0
  info:
    title: Orders
    version: "2"
  paths: {}
  components:
    schemas:
      Order:
        type: object
        required: [id]
  """

  setup %{conn: conn} do
    raise_module_level(WorkbenchLive, :info)

    tenant = create_tenant()
    user = create_user(%{current_tenant_id: tenant.id})

    {:ok, definition} =
      ApiDefinition.create(
        %{
          tenant_id: tenant.id,
          name: "Shop",
          namespace: "shop",
          hosts: [@host],
          document: %{
            "openapi" => "3.1.0",
            "info" => %{"title" => "Shop", "version" => "1"},
            "paths" => @paths
          }
        },
        actor: user,
        tenant: tenant.id
      )

    {:ok, conn: log_in_user(conn, user), tenant: tenant, user: user, definition: definition}
  end

  # Flows open in Parallel, where the pipeline editor is drawn.
  defp parallel!(ctx) do
    Ash.update!(ctx.user, %{default_editor_layout: "parallel"},
      action: :update_preferences,
      actor: ctx.user
    )
  end

  defp mount_workbench(conn, key) do
    {:ok, view, _html} = live_isolated(conn, WorkbenchLive, session: %{})
    render_hook(view, "init", %{"url" => "http://localhost/pipelines", "stored" => nil})
    render_hook(view, "open", %{"item" => key})
    view
  end

  defp pipeline!(ctx, name, conditions, attrs \\ %{}) do
    Pipeline
    |> Ash.Changeset.for_create(
      :create,
      Map.merge(
        %{
          tenant_id: ctx.tenant.id,
          name: name,
          host_pattern: @host,
          priority: 100,
          conditions: conditions,
          implementation: [%{"id" => "upstream", "type" => "upstream"}]
        },
        attrs
      ),
      tenant: ctx.tenant.id,
      actor: ctx.user
    )
    |> Ash.create!(tenant: ctx.tenant.id)
  end

  defp method(m), do: %{"type" => "method", "operator" => "equals", "value" => m}
  defp template(t), do: %{"type" => "path", "operator" => "template", "pattern" => t}

  defp tab_keys(view) do
    view
    |> render()
    |> LazyHTML.from_fragment()
    |> LazyHTML.query("#workbench-tabs [data-workbench-tab]")
    |> LazyHTML.attribute("data-workbench-tab")
  end

  defp select_view(view, tab),
    do: view |> element("#p0-api-definition-tabs button[phx-value-tab=#{tab}]") |> render_click()

  defp definition_named(ctx, name) do
    ApiDefinition
    |> Ash.read!(tenant: ctx.tenant.id, authorize?: false)
    |> Enum.find(&(&1.name == name))
  end

  defp reload(ctx, definition),
    do: Ash.get!(ApiDefinition, definition.id, tenant: ctx.tenant.id, authorize?: false)

  # Operations are sorted by path, then method: POST /orders, GET /orders/{id}.
  @post 0
  @get 1

  test "the drift report shows each operation's link, chain and facts", ctx do
    endpoint = pipeline!(ctx, "Get order", [method("GET"), template("/orders/{id}")])
    stray = pipeline!(ctx, "Stray", [method("GET"), template("/stray")])

    view = mount_workbench(ctx.conn, ApiDefinitionItem.key(ctx.tenant.id, ctx.definition.id))

    assert has_element?(view, "#workbench-tab-0-select", "Shop")
    assert has_element?(view, "#p0-api-definition-drift-summary", "2 operations, 1 with drift")

    get = "#p0-api-definition-op-#{@get}"
    assert has_element?(view, ~s(#{get}[data-operation="GET /orders/{id}"]))
    assert has_element?(view, "#{get}-kind", "One-to-one")
    assert has_element?(view, "#{get}-drift", "In step")
    refute has_element?(view, "#{get}-create-pipeline")

    # Closed until opened: opened, it says the facts agree and shows them
    # on request, a Same value once across both columns.
    refute has_element?(view, "#{get}-details")
    view |> element("#{get}-toggle") |> render_click()
    assert has_element?(view, "#{get}-pipeline-0", "Get order")
    refute has_element?(view, "#{get}-facts")
    assert has_element?(view, "#{get}-details", "agree on every fact")

    view |> element("#{get}-all-facts") |> render_click()
    assert has_element?(view, "#{get}-facts tr[data-fact=path_params]", "Same")
    assert has_element?(view, "#{get}-facts tr[data-fact=name] td[colspan='2']")

    post = "#p0-api-definition-op-#{@post}"
    assert has_element?(view, "#{post}-kind", "Not implemented")
    assert has_element?(view, "#{post}-drift", "Drift")
    assert has_element?(view, "#{post}-create-pipeline")
    # Drifting, and still closed until opened.
    refute has_element?(view, "#{post}-details")
    view |> element("#{post}-toggle") |> render_click()
    assert has_element?(view, "#{post}-details", "No pipeline answers it.")

    # The filter keeps the drifting ones, its counts in its buttons.
    assert has_element?(view, "#p0-api-definition-filter-drift", "Drift (1)")
    view |> element("#p0-api-definition-filter-drift") |> render_click()
    refute has_element?(view, get)
    assert has_element?(view, post)
    view |> element("#p0-api-definition-filter-all") |> render_click()
    assert has_element?(view, get)

    # The pipelines no operation reaches, folded with their count.
    assert has_element?(view, "#p0-api-definition-undocumented-toggle", "(1)")
    refute has_element?(view, "#p0-api-definition-undocumented-#{stray.id}")
    view |> element("#p0-api-definition-undocumented-toggle") |> render_click()
    assert has_element?(view, "#p0-api-definition-undocumented-#{stray.id}", "Stray")

    # A pipeline of a chain opens its editor.
    view |> element("#{get}-pipeline-0") |> render_click()
    assert "pipeline-flow:#{endpoint.id}" in tab_keys(view)

    # Without release control there is no Live side.
    refute has_element?(view, "#p0-api-definition-side")
  end

  test "a fact's note shows each of its lines as a paragraph", ctx do
    respond = fn id, status ->
      %{"id" => id, "plugin" => "respond", "settings" => %{"status" => status}}
    end

    pipeline!(ctx, "Get order", [method("GET"), template("/orders/{id}")], %{
      implementation: [respond.("limit", 429), respond.("down", 503)]
    })

    view = mount_workbench(ctx.conn, ApiDefinitionItem.key(ctx.tenant.id, ctx.definition.id))
    get = "#p0-api-definition-op-#{@get}"
    view |> element("#{get}-toggle") |> render_click()

    lines =
      view
      |> render()
      |> LazyHTML.from_fragment()
      |> LazyHTML.query("#{get}-facts tr[data-fact=answers] p")
      |> Enum.map(&LazyHTML.text/1)
      |> Enum.map(&String.trim/1)

    assert "429 is not in the definition: the pipeline's Respond step limit" in lines
    assert "503 is not in the definition: the pipeline's Respond step down" in lines
  end

  test "Create pipeline opens a new pipeline seeded for the operation", ctx do
    parallel!(ctx)
    view = mount_workbench(ctx.conn, ApiDefinitionItem.key(ctx.tenant.id, ctx.definition.id))

    view |> element("#p0-api-definition-op-#{@post}-create-pipeline") |> render_click()

    assert [_definition, new] = tab_keys(view)
    assert new =~ ~r/^pipeline-flow:new:/
    assert has_element?(view, "#p0-pipeline-editor-form")
    assert has_element?(view, "#p0-pipeline_host_pattern[value='#{@host}']")
  end

  test "a pipeline saved elsewhere reaches the report without Refresh", ctx do
    view = mount_workbench(ctx.conn, ApiDefinitionItem.key(ctx.tenant.id, ctx.definition.id))
    assert has_element?(view, "#p0-api-definition-op-#{@get}-kind", "Not implemented")

    pipeline!(ctx, "Get order", [method("GET"), template("/orders/{id}")])

    assert_eventually(fn ->
      assert has_element?(view, "#p0-api-definition-op-#{@get}-kind", "One-to-one")
    end)
  end

  test "Refresh reads the report again after a pipeline is added", ctx do
    view = mount_workbench(ctx.conn, ApiDefinitionItem.key(ctx.tenant.id, ctx.definition.id))
    assert has_element?(view, "#p0-api-definition-op-#{@get}-kind", "Not implemented")

    pipeline!(ctx, "Get order", [method("GET"), template("/orders/{id}")])
    view |> element("#p0-api-definition-refresh") |> render_click()

    assert has_element?(view, "#p0-api-definition-op-#{@get}-kind", "One-to-one")
  end

  test "edits and saves the document as YAML; text that is not YAML is refused", ctx do
    view = mount_workbench(ctx.conn, ApiDefinitionItem.key(ctx.tenant.id, ctx.definition.id))
    select_view(view, "document")

    assert has_element?(
             view,
             "[data-schema-fill] #p0-api-definition-document-text" <>
               "[data-language=yaml][data-paste-json=convert_json][data-fill=true]"
           )

    assert has_element?(view, "#p0-api-definition-document-format", "Format")

    assert has_element?(
             view,
             "#p0-api-definition-document-text[data-format-yaml=format_yaml]" <>
               "[data-format-changed=p0-api-definition-document-format-changed]"
           )

    assert has_element?(view, "#p0-api-definition-document-label", "OpenAPI document (YAML)")
    assert has_element?(view, "#p0-api-definition-document-text", "openapi: 3.1.0")

    view
    |> form("#p0-api-definition-document-form", %{"document" => "openapi: [3.1.0\n"})
    |> render_change()

    assert_push_event(view, "lua_editor:diagnostics", %{
      id: "p0-api-definition-document-text",
      diagnostics: [%{severity: "error"}]
    })

    assert has_element?(view, "#wb-api-definition-discard:not([disabled])")
    view |> element("#wb-api-definition-save") |> render_click()
    assert has_element?(view, "#p0-api-definition-document-form", "is not YAML")
    assert reload(ctx, ctx.definition).revision == 1

    text = """
    # The shop's API
    openapi: 3.1.0
    info:
      title: Shop
      version: "2" # bumped
    paths:
      /orders:
        post:
          operationId: createOrder
          responses: {}
    """

    view
    |> form("#p0-api-definition-document-form", %{"document" => text})
    |> render_change()

    view |> element("#wb-api-definition-save") |> render_click()

    saved = reload(ctx, ctx.definition)
    assert saved.source == text
    assert saved.document["info"] == %{"title" => "Shop", "version" => "2"}
    assert saved.revision == 2
    refute has_element?(view, "#wb-api-definition-discard:not([disabled])")
    select_view(view, "drift")
    assert has_element?(view, "#p0-api-definition-drift-summary", "1 operations")
  end

  test "the document's editor gets the other namespaces' releases for its dependencies",
       ctx do
    {:ok, common} =
      ApiDefinition.create(
        %{
          tenant_id: ctx.tenant.id,
          name: "Common",
          namespace: "common",
          hosts: [],
          source: "openapi: 3.1.0\ninfo: {title: Common, version: '1'}\npaths: {}\n"
        },
        actor: ctx.user,
        tenant: ctx.tenant.id
      )

    {:ok, _release} = Versions.release(ctx.tenant.id, common.id, "1.2.0", actor: ctx.user)
    {:ok, _own} = Versions.release(ctx.tenant.id, ctx.definition.id, "1.0.0", actor: ctx.user)

    view = mount_workbench(ctx.conn, ApiDefinitionItem.key(ctx.tenant.id, ctx.definition.id))
    select_view(view, "document")

    [fields] =
      view
      |> render()
      |> LazyHTML.from_fragment()
      |> LazyHTML.query("#p0-api-definition-document-text")
      |> LazyHTML.attribute("data-fields")

    # The definition's own namespace (shop) is not a dependency; the
    # tenant's stored schemas come along for `registry:` references.
    assert %{
             "dependencies" => [
               %{"namespace" => "common", "name" => "Common", "versions" => [release]}
             ],
             "schemas" => schemas
           } = Jason.decode!(fields)

    assert is_list(schemas)

    assert release["version"] == "1.2.0"

    # A release made elsewhere reaches the open tab.
    {:ok, _release} = Versions.release(ctx.tenant.id, common.id, "1.3.0", actor: ctx.user)

    [fields] =
      view
      |> render()
      |> LazyHTML.from_fragment()
      |> LazyHTML.query("#p0-api-definition-document-text")
      |> LazyHTML.attribute("data-fields")

    assert %{"dependencies" => [%{"versions" => versions}]} = Jason.decode!(fields)
    assert Enum.map(versions, & &1["version"]) |> Enum.sort() == ["1.2.0", "1.3.0"]
  end

  test "the footer's Save and Discard are disabled until something changes", ctx do
    view = mount_workbench(ctx.conn, ApiDefinitionItem.key(ctx.tenant.id, ctx.definition.id))

    refute has_element?(view, "#wb-api-definition-discard:not([disabled])")
    assert has_element?(view, "#wb-api-definition-save[disabled]")
    assert has_element?(view, "#wb-api-definition-discard[disabled][data-confirm]")
    refute has_element?(view, "#wb-api-definition-unsaved-guard")

    select_view(view, "settings")

    view
    |> form("#p0-api-definition-settings-form", api_definition: %{description: "Changed"})
    |> render_change()

    assert has_element?(view, "#wb-api-definition-discard:not([disabled])")
    refute has_element?(view, "#wb-api-definition-save[disabled]")
    refute has_element?(view, "#wb-api-definition-discard[disabled]")
    # A reload asks first; a navigation keeps the Workbench and its tab.
    assert has_element?(view, "#wb-api-definition-unsaved-guard[data-reload-only]")
  end

  describe "the shared draft" do
    alias Alternera.Editing.Session
    alias Alternera.Editing.Sessions

    setup ctx do
      key = Sessions.key(ctx.tenant.id, :api_definition, ctx.definition.id)

      on_exit(fn ->
        if pid = Sessions.lookup(key),
          do: DynamicSupervisor.terminate_child(Alternera.Editing.SessionSupervisor, pid)
      end)

      bob = create_user(%{name: "Bob"})
      create_membership(bob, ctx.tenant, "tenant_admin")
      %{key: key, bob: bob}
    end

    test "another participant's edit reaches the open tab, and the tab's reaches the draft",
         ctx do
      view = mount_workbench(ctx.conn, ApiDefinitionItem.key(ctx.tenant.id, ctx.definition.id))
      # The tab joined when it was drawn.
      _ = render(view)
      pid = Sessions.lookup(ctx.key)
      assert is_pid(pid)

      parent = self()

      task =
        Task.async(fn ->
          {:ok, participant, _snap} = Session.join(pid, ctx.bob)
          send(parent, {:bob, participant})

          receive do
            {:apply, op} -> send(parent, {:applied, Session.apply(pid, participant, op)})
          end

          receive do
            :stop -> :ok
          end
        end)

      assert_receive {:bob, _participant}, 2_000
      assert has_element?(view, "#wb-api-definition-draft-others", "Bob")

      send(
        task.pid,
        {:apply, %{"type" => "set_field", "field" => "description", "value" => "Bob's"}}
      )

      assert_receive {:applied, {:ok, _rev}}, 2_000

      select_view(view, "settings")

      assert has_element?(view, ~s(#p0-api-definition-settings-form textarea), "Bob's") or
               has_element?(view, ~s(#p0-api-definition-settings-form [value="Bob's"]))

      assert has_element?(view, "#wb-api-definition-discard:not([disabled])")

      view
      |> form("#p0-api-definition-settings-form", api_definition: %{namespace: "shop2"})
      |> render_change()

      assert Session.snapshot(pid).document["namespace"] == "shop2"

      # Save goes through the draft: both changes are saved.
      view |> element("#wb-api-definition-save") |> render_click()
      saved = reload(ctx, ctx.definition)
      assert saved.description == "Bob's"
      assert saved.namespace == "shop2"
      refute Session.snapshot(pid).dirty

      send(task.pid, :stop)
    end

    # Without `:collaborative_editing` one user edits and the next only
    # watches: that tab's edits are in no draft.
    test "a tab that only watches asks before a switch, and keeps its edit when hidden", ctx do
      Alternera.Licensing.put_test_override(
        :features,
        Map.put(
          Map.new(Alternera.Licensing.configured_features()),
          :collaborative_editing,
          false
        )
      )

      {:ok, pid} = Sessions.open(ctx.key, [])
      {:ok, bobs, _snap} = Session.join(pid, ctx.bob)

      {:ok, _rev} =
        Session.apply(pid, bobs, %{
          "type" => "set_field",
          "field" => "description",
          "value" => "Bob's"
        })

      view = mount_workbench(ctx.conn, ApiDefinitionItem.key(ctx.tenant.id, ctx.definition.id))
      # The tab joined when it was drawn.
      _ = render(view)

      assert Enum.sort(Enum.map(Session.snapshot(pid).participants, & &1.mode)) ==
               [:edit, :watch]

      select_view(view, "settings")
      # Dirty with Bob's changes alone, which the draft has: nothing to lose.
      refute has_element?(view, "#workbench-unsaved-guard")

      view
      |> form("#p0-api-definition-settings-form", api_definition: %{namespace: "mine"})
      |> render_change()

      assert Session.snapshot(pid).document["namespace"] != "mine"
      assert has_element?(view, "#workbench-unsaved-guard")

      render_hook(view, "minimise", %{})
      assert has_element?(view, "#workbench-unsaved-guard")
      render_hook(view, "restore", %{})
      _ = render(view)
      assert has_element?(view, ~s(#p0-api-definition-settings-form [value="mine"]))

      render_hook(view, "save_name", %{"kind" => "new", "workbench" => %{"name" => "erp"}})
      assert has_element?(view, "#workbench-state[data-name='Workbench']")
      assert has_element?(view, "#workbench [phx-click='discard_and_close']")
    end

    # Bob edits, the tab watches with a change of its own and is hidden, Bob
    # changes the same field and goes: the tab could edit now.
    test "a tab that watched does not write over what changed while it was hidden", ctx do
      one_editor()
      {pid, bobs, stop} = bob_edits(ctx)
      set = &Session.apply(pid, bobs, %{"type" => "set_field", "field" => &1, "value" => &2})
      {:ok, _rev} = set.("namespace", "bobs")

      view = mount_workbench(ctx.conn, ApiDefinitionItem.key(ctx.tenant.id, ctx.definition.id))
      _ = render(view)
      select_view(view, "settings")

      view
      |> form("#p0-api-definition-settings-form", api_definition: %{namespace: "mine"})
      |> render_change()

      render_hook(view, "minimise", %{})
      {:ok, _rev} = set.("namespace", "bobs-later")
      stop.()

      # Shown twice: it does not write over it the second time either.
      for _time <- 1..2 do
        render_hook(view, "restore", %{})
        _ = render(view)
        _ = render(view)

        {:ok, draft} = Sessions.draft(ctx.key)
        assert draft.document["namespace"] == "bobs-later"
        assert has_element?(view, ~s(#p0-api-definition-settings-form [value="mine"]))
        assert has_element?(view, "#workbench-unsaved-guard")
        render_hook(view, "minimise", %{})
      end

      assert_push_event(view, "notification", %{message: "Your changes to" <> _})
    end

    test "a tab that watched sends its change once it can edit, if nobody changed that", ctx do
      one_editor()
      {pid, bobs, stop} = bob_edits(ctx)

      view = mount_workbench(ctx.conn, ApiDefinitionItem.key(ctx.tenant.id, ctx.definition.id))
      _ = render(view)
      select_view(view, "settings")

      view
      |> form("#p0-api-definition-settings-form", api_definition: %{namespace: "mine"})
      |> render_change()

      render_hook(view, "minimise", %{})

      {:ok, _rev} =
        Session.apply(pid, bobs, %{
          "type" => "set_field",
          "field" => "description",
          "value" => "Bob's"
        })

      stop.()
      render_hook(view, "restore", %{})
      _ = render(view)
      _ = render(view)

      {:ok, draft} = Sessions.draft(ctx.key)
      assert draft.document["namespace"] == "mine"
      assert draft.document["description"] == "Bob's"
    end

    # Discard shows the saved definition; that is no change of the tab's, to
    # send over the other editor's once it can.
    test "a watching tab's Discard does not undo the other's changes later", ctx do
      one_editor()
      {pid, bobs, stop} = bob_edits(ctx)

      {:ok, _rev} =
        Session.apply(pid, bobs, %{
          "type" => "set_field",
          "field" => "namespace",
          "value" => "bobs"
        })

      view = mount_workbench(ctx.conn, ApiDefinitionItem.key(ctx.tenant.id, ctx.definition.id))
      _ = render(view)
      view |> element("#wb-api-definition-discard") |> render_click()
      _ = render(view)
      render_hook(view, "minimise", %{})
      stop.()
      render_hook(view, "restore", %{})
      _ = render(view)
      _ = render(view)

      {:ok, draft} = Sessions.draft(ctx.key)
      assert draft.document["namespace"] == "bobs"
    end

    test "an assistant write leaves the tab in its draft", ctx do
      view = mount_workbench(ctx.conn, ApiDefinitionItem.key(ctx.tenant.id, ctx.definition.id))
      _ = render(view)
      send(view.pid, {:assistant_wrote, ctx.tenant.id})
      _ = render(view)
      select_view(view, "settings")

      view
      |> form("#p0-api-definition-settings-form", api_definition: %{namespace: "after"})
      |> render_change()

      assert Session.snapshot(Sessions.lookup(ctx.key)).document["namespace"] == "after"
      refute has_element?(view, "#workbench-unsaved-guard")
    end

    defp one_editor do
      Alternera.Licensing.put_test_override(
        :features,
        Map.put(Map.new(Alternera.Licensing.configured_features()), :collaborative_editing, false)
      )
    end

    # Bob in the draft as its one editor, and how he leaves it. The session
    # outlives him (`idle_ms`).
    defp bob_edits(ctx) do
      {:ok, pid} = Sessions.open(ctx.key, idle_ms: 60_000)
      {:ok, bobs, _snap} = Session.join(pid, ctx.bob)
      {pid, bobs, fn -> :ok = Session.leave(pid, bobs) end}
    end

    # The session crashes while the tab holds text the throttle has not sent
    # (`ApiDefinitionDraft`'s `@text_every_ms`): the tab joins a fresh
    # session (`Editing.SessionWatch`) and sends that text to it, rather
    # than taking the draft row's older copy.
    test "a session that crashes keeps the text the tab had not sent yet", ctx do
      view = mount_workbench(ctx.conn, ApiDefinitionItem.key(ctx.tenant.id, ctx.definition.id))
      _ = render(view)
      old = Sessions.lookup(ctx.key)
      select_view(view, "document")

      # Unsaved edits of someone else's: the rejoin finds a dirty draft,
      # whose copy the tab takes.
      {:ok, bob, _snap} = Session.join(old, ctx.bob)

      {:ok, _rev} =
        Session.apply(old, bob, %{"type" => "set_field", "field" => "description", "value" => "B"})

      held = "openapi: 3.1.0\ninfo: {title: Held, version: '1'}\npaths: {}\n"

      view
      |> form("#p0-api-definition-document-form", %{"document" => held})
      |> render_change()

      # Typed within a second of the join's send, it waits for the throttle.
      refute Session.snapshot(old).document["source"] == held

      ref = Process.monitor(old)
      Process.exit(old, :kill)
      assert_receive {:DOWN, ^ref, :process, ^old, :killed}

      assert_eventually(fn ->
        _ = render(view)
        fresh = Sessions.lookup(ctx.key)
        assert is_pid(fresh) and fresh != old
        assert Session.snapshot(fresh).document["source"] == held
      end)

      assert has_element?(view, "#p0-api-definition-document-text", "Held")
    end
  end

  test "pasted JSON comes back as YAML, keys in the JSON's order", ctx do
    key = ApiDefinitionItem.key(ctx.tenant.id, ctx.definition.id)
    view = mount_workbench(ctx.conn, key)
    select_view(view, "document")
    # The hook pushes to the component its textarea is in.
    item = with_target(view, "#" <> Workbench.item_dom_id(key))

    json = ~s({"responses": {"404": {"description": "Gone"}, "200": {"description": "OK"}}})

    render_hook(item, "convert_json", %{"text" => json})

    assert_reply(view, %{yaml: yaml})
    assert {first, _} = :binary.match(yaml, "404")
    assert {second, _} = :binary.match(yaml, "200")
    assert first < second
  end

  test "Format answers the document formatted, comments kept", ctx do
    key = ApiDefinitionItem.key(ctx.tenant.id, ctx.definition.id)
    view = mount_workbench(ctx.conn, key)
    select_view(view, "document")
    item = with_target(view, "#" <> Workbench.item_dom_id(key))

    render_hook(item, "format_yaml", %{
      "text" => "openapi:   3.1.0\ninfo:\n    # the name\n    title: Shop\n"
    })

    assert_reply(view, %{text: "openapi: 3.1.0\ninfo:\n  # the name\n  title: Shop\n"})
  end

  test "Download writes the document out as YAML", ctx do
    view = mount_workbench(ctx.conn, ApiDefinitionItem.key(ctx.tenant.id, ctx.definition.id))
    select_view(view, "document")

    view |> element("#p0-api-definition-download-button") |> render_click()

    assert_push_event(view, "download", %{
      filename: "shop.yaml",
      content: content,
      content_type: "application/yaml"
    })

    yaml = Base.decode64!(content)
    assert yaml =~ "openapi: 3.1.0"
    assert {:ok, %{"info" => %{"title" => "Shop"}}} = YamlElixir.read_from_string(yaml)
  end

  test "a save made elsewhere over unsaved edits keeps them, says so, and refuses Save", ctx do
    view = mount_workbench(ctx.conn, ApiDefinitionItem.key(ctx.tenant.id, ctx.definition.id))
    select_view(view, "settings")

    view
    |> form("#p0-api-definition-settings-form", api_definition: %{description: "Mine"})
    |> render_change()

    {:ok, _elsewhere} =
      ApiDefinition.update(ctx.definition, %{description: "Saved elsewhere"},
        actor: ctx.user,
        tenant: ctx.tenant.id
      )

    # The shared draft says so, with Take theirs and Keep mine; no second
    # message beside it.
    assert_eventually(fn ->
      assert has_element?(view, "#p0-api-definition-draft-diverged", "Saved elsewhere")
    end)

    refute has_element?(view, "#p0-api-definition-error")
    assert has_element?(view, "#wb-api-definition-discard:not([disabled])")

    view |> element("#wb-api-definition-save") |> render_click()
    assert has_element?(view, "#p0-api-definition-error", "saved elsewhere")
    assert reload(ctx, ctx.definition).description == "Saved elsewhere"

    # Keep mine saves the draft over theirs at once.
    view |> element("#p0-api-definition-draft-keep-mine") |> render_click()
    assert reload(ctx, ctx.definition).description == "Mine"
    refute has_element?(view, "#wb-api-definition-discard:not([disabled])")
  end

  test "Take theirs shows the saved definition as Discard does: its revision, nothing unsaved",
       ctx do
    view = mount_workbench(ctx.conn, ApiDefinitionItem.key(ctx.tenant.id, ctx.definition.id))
    select_view(view, "settings")
    revision = ctx.definition.revision
    assert has_element?(view, "#p0-api-definition-revision", "revision #{revision}")

    view
    |> form("#p0-api-definition-settings-form", api_definition: %{description: "Mine"})
    |> render_change()

    # A versioned field: the revision moves.
    source = """
    openapi: 3.1.0
    x-alternera-note: from elsewhere
    info: {title: Shop, version: "2"}
    paths: {}
    """

    {:ok, _elsewhere} =
      ApiDefinition.update(ctx.definition, %{source: source, description: "Saved elsewhere"},
        actor: ctx.user,
        tenant: ctx.tenant.id
      )

    assert_eventually(fn ->
      assert has_element?(view, "#p0-api-definition-draft-diverged", "Saved elsewhere")
    end)

    view |> element("#p0-api-definition-draft-take-theirs") |> render_click()

    refute has_element?(view, "#p0-api-definition-draft-diverged")
    assert has_element?(view, "#p0-api-definition-revision", "revision #{revision + 1}")
    refute has_element?(view, "#wb-api-definition-discard:not([disabled])")
    refute has_element?(view, "#wb-api-definition-save:not([disabled])")
    assert reload(ctx, ctx.definition).description == "Saved elsewhere"
  end

  test "a save made elsewhere is read into a tab without unsaved edits", ctx do
    view = mount_workbench(ctx.conn, ApiDefinitionItem.key(ctx.tenant.id, ctx.definition.id))
    select_view(view, "document")
    refute has_element?(view, "#p0-api-definition-document-text", "x-alternera-note")

    source = """
    openapi: 3.1.0
    x-alternera-note: from elsewhere
    info: {title: Shop, version: "2"}
    paths: {}
    """

    {:ok, _elsewhere} =
      ApiDefinition.update(ctx.definition, %{source: source},
        actor: ctx.user,
        tenant: ctx.tenant.id
      )

    assert has_element?(view, "#p0-api-definition-document-text", "x-alternera-note")
    refute has_element?(view, "#p0-api-definition-error")
    refute has_element?(view, "#wb-api-definition-discard:not([disabled])")

    # The tab's Save goes through: it read the stored row again.
    select_view(view, "settings")

    view
    |> form("#p0-api-definition-settings-form", api_definition: %{description: "Mine"})
    |> render_change()

    view |> element("#wb-api-definition-save") |> render_click()
    refute has_element?(view, "#p0-api-definition-error")
    assert reload(ctx, ctx.definition).description == "Mine"
  end

  test "saves the settings: name, labels and hosts", ctx do
    view = mount_workbench(ctx.conn, ApiDefinitionItem.key(ctx.tenant.id, ctx.definition.id))
    select_view(view, "settings")

    assert has_element?(view, "#p0-api-definition-hosts-mode-hosts[aria-checked=true]")

    view
    |> form("#p0-api-definition-settings-form", %{
      "api_definition" => %{"name" => "Shop API", "hosts" => "#{@host}\n*.shop.example.com"},
      "new_label" => %{"key" => "team", "value" => "shop"}
    })
    |> render_change()

    view |> element("#wb-api-definition-save") |> render_click()

    saved = reload(ctx, ctx.definition)
    assert saved.name == "Shop API"
    assert saved.hosts == [@host, "*.shop.example.com"]
    assert saved.labels == %{"team" => "shop"}
  end

  test "saves the base path; one with a parameter is refused under its field", ctx do
    view = mount_workbench(ctx.conn, ApiDefinitionItem.key(ctx.tenant.id, ctx.definition.id))
    select_view(view, "settings")

    view
    |> form("#p0-api-definition-settings-form", api_definition: %{base_path: "/v1/{version}"})
    |> render_change()

    view |> element("#wb-api-definition-save") |> render_click()
    assert has_element?(view, "#p0-api-definition-settings-form", "plain segments")
    assert reload(ctx, ctx.definition).base_path == nil

    view
    |> form("#p0-api-definition-settings-form", api_definition: %{base_path: "v1/"})
    |> render_change()

    view |> element("#wb-api-definition-save") |> render_click()
    assert reload(ctx, ctx.definition).base_path == "/v1"
    assert has_element?(view, "#p0-api-definition-base-path-summary", "/v1")
  end

  test "Re-import replaces the document and lists the schemas no longer in the file", ctx do
    {:ok, %{definition: definition}} =
      Import.run(
        ctx.tenant.id,
        ctx.user,
        @two_schemas,
        {:new, %{name: "Orders", namespace: "orders", hosts: ["orders.example.com"]}}
      )

    view = mount_workbench(ctx.conn, ApiDefinitionItem.key(ctx.tenant.id, definition.id))
    select_view(view, "document")

    file =
      file_input(view, "#p0-api-definition-reimport-form", :openapi, [
        %{name: "orders.yaml", content: @one_schema, type: "application/yaml"}
      ])

    render_upload(file, "orders.yaml")
    view |> form("#p0-api-definition-reimport-form") |> render_submit()

    assert has_element?(view, "#p0-api-definition-reimport-summary-updated", "orders/Order")
    assert has_element?(view, "#p0-api-definition-reimport-summary-dropped", "orders/Line")

    assert has_element?(
             view,
             "#p0-api-definition-reimport-summary-dropped",
             "No longer in the file"
           )

    assert reload(ctx, definition).document["info"]["version"] == "2"
  end

  test "Check traffic reports the recorded requests against the document", ctx do
    [_ok, failing, _cart] =
      for {path, status} <- [{"/orders/1", 200}, {"/orders/2", 500}, {"/carts/1", 200}] do
        Alternera.ListFixtures.create_http_exchange(ctx.tenant, %{
          url: "https://#{@host}#{path}",
          status_code: status
        })
      end

    view = mount_workbench(ctx.conn, ApiDefinitionItem.key(ctx.tenant.id, ctx.definition.id))
    refute has_element?(view, "#p0-api-definition-traffic-summary")

    view |> element("#p0-api-definition-check-traffic") |> render_click()
    # The check runs in a task.
    render_async(view)

    assert has_element?(
             view,
             "#p0-api-definition-traffic-summary",
             "3 requests from the last 7 days; 1 operation seen, 1 with drift."
           )

    assert has_element?(
             view,
             ~s(#p0-api-definition-traffic-operations tr[data-operation="GET /orders/{id}"]),
             "500 ×1"
           )

    # The unlisted status links its exchange, which names it to the
    # assistant; the drifting row asks the assistant with the exchange's id.
    assert has_element?(
             view,
             ~s(#p0-api-definition-traffic-op-0-status-500 a[data-workbench-open="exchange:#{failing.id}"][data-place="exchange:#{failing.id}"])
           )

    [click] =
      view
      |> render()
      |> LazyHTML.from_fragment()
      |> LazyHTML.query("#p0-api-definition-traffic-op-0-ask")
      |> LazyHTML.attribute("phx-click")

    assert click =~ "status 500"
    assert click =~ to_string(failing.id)

    assert has_element?(view, "#p0-api-definition-traffic-unmatched", "GET /carts/{cartId}")
    assert has_element?(view, "#p0-api-definition-traffic-none", "POST /orders")
    assert has_element?(view, "#p0-api-definition-check-traffic", "Check again")
  end

  test "the check reads the time range picked, again when it changes", ctx do
    for path <- ["/orders/1", "/orders/2"] do
      Alternera.ListFixtures.create_http_exchange(ctx.tenant, %{
        url: "https://#{@host}#{path}",
        status_code: 200
      })
    end

    view = mount_workbench(ctx.conn, ApiDefinitionItem.key(ctx.tenant.id, ctx.definition.id))
    view |> element("#p0-api-definition-check-traffic") |> render_click()
    render_async(view)
    summary = "#p0-api-definition-traffic-summary"
    assert has_element?(view, summary, "2 requests from the last 7 days")

    # A check on show is read again for the new range.
    view
    |> element("#p0-api-definition-traffic-range")
    |> render_change(%{"time_range" => "1440"})

    render_async(view)
    assert has_element?(view, summary, "2 requests from the last 24 hours")

    # Custom waits for its dates, and Check traffic with them.
    view
    |> element("#p0-api-definition-traffic-range")
    |> render_change(%{"time_range" => "custom"})

    refute has_element?(view, summary)
    assert has_element?(view, "#p0-api-definition-check-traffic[disabled]")

    view
    |> element("#p0-api-definition-traffic-date-from")
    |> render_change(%{"date_from" => "2026-01-01T10:00", "date_to" => "2026-01-02T10:00"})

    view |> element("#p0-api-definition-check-traffic") |> render_click()
    render_async(view)

    assert has_element?(
             view,
             summary,
             "No request to the definition's hosts recorded from 1 Jan 10:00 to 2 Jan 10:00."
           )
  end

  test "a status's links stop at the newest five and say how many more there are", ctx do
    for n <- 1..7 do
      Alternera.ListFixtures.create_http_exchange(ctx.tenant, %{
        url: "https://#{@host}/orders/#{n}",
        status_code: 500
      })
    end

    view = mount_workbench(ctx.conn, ApiDefinitionItem.key(ctx.tenant.id, ctx.definition.id))
    view |> element("#p0-api-definition-check-traffic") |> render_click()
    render_async(view)

    status = "#p0-api-definition-traffic-op-0-status-500"
    assert has_element?(view, status, "and 2 more")

    links =
      view
      |> render()
      |> LazyHTML.from_fragment()
      |> LazyHTML.query(status <> " a[data-workbench-open]")
      |> Enum.count()

    assert links == 5
  end

  test "an inferred document opens unsaved; Save writes it, its schemas into the registry",
       ctx do
    {:ok, empty} =
      ApiDefinition.create(
        %{
          tenant_id: ctx.tenant.id,
          name: "Carts",
          namespace: "carts",
          hosts: ["carts.example.com"],
          document: %{"openapi" => "3.1.0", "info" => %{"title" => "Carts", "version" => "1"}}
        },
        actor: ctx.user,
        tenant: ctx.tenant.id
      )

    key = ApiDefinitionItem.key(ctx.tenant.id, empty.id)
    view = mount_workbench(ctx.conn, key)

    send(
      view.pid,
      {:workbench_item, key,
       {:inferred, @two_schemas,
        %{requests: 4, outside_base: 0, operations: 0, schemas: 2, cut: 1}}}
    )

    assert has_element?(
             view,
             "#p0-api-definition-inferred",
             "0 operations from 4 recorded requests"
           )

    assert has_element?(view, "#p0-api-definition-inferred", "1 body recorded only in part")
    assert has_element?(view, "#p0-api-definition-inferred", "under carts/ in the registry")
    assert has_element?(view, "#wb-api-definition-discard:not([disabled])")
    assert reload(ctx, empty).revision == 1

    view |> element("#wb-api-definition-save") |> render_click()

    refute has_element?(view, "#p0-api-definition-inferred")
    saved = reload(ctx, empty)
    assert saved.document["info"]["title"] == "Orders"
    refute Map.has_key?(saved.document, "components")

    names =
      Alternera.Pipelines.Schema
      |> Ash.read!(tenant: ctx.tenant.id, authorize?: false)
      |> Enum.map(& &1.name)

    assert "carts/Order" in names
    assert "carts/Line" in names
  end

  test "an inferred document's schemas go under the namespace the form holds at Save", ctx do
    {:ok, empty} =
      ApiDefinition.create(
        %{
          tenant_id: ctx.tenant.id,
          name: "Carts",
          namespace: "carts",
          hosts: ["carts.example.com"],
          document: %{"openapi" => "3.1.0", "info" => %{"title" => "Carts", "version" => "1"}}
        },
        actor: ctx.user,
        tenant: ctx.tenant.id
      )

    key = ApiDefinitionItem.key(ctx.tenant.id, empty.id)
    view = mount_workbench(ctx.conn, key)

    send(
      view.pid,
      {:workbench_item, key,
       {:inferred, @two_schemas,
        %{requests: 4, outside_base: 0, operations: 0, schemas: 2, cut: 0}}}
    )

    select_view(view, "settings")

    view
    |> form("#p0-api-definition-settings-form", api_definition: %{namespace: "basket"})
    |> render_change()

    view |> element("#wb-api-definition-save") |> render_click()

    saved = reload(ctx, empty)
    assert saved.namespace == "basket"
    assert saved.document["info"]["title"] == "Orders"

    names =
      Alternera.Pipelines.Schema
      |> Ash.read!(tenant: ctx.tenant.id, authorize?: false)
      |> Enum.map(& &1.name)

    assert "basket/Order" in names
    refute "carts/Order" in names
  end

  test "Add to the definition puts an undescribed pipeline's operations in the document, unsaved",
       ctx do
    pipeline!(ctx, "Get order", [method("GET"), template("/orders/{id}")])
    delete = pipeline!(ctx, "Delete order", [method("DELETE"), template("/orders/{id}")])

    health =
      pipeline!(ctx, "Health", [
        method("GET"),
        %{"type" => "path", "operator" => "starts_with", "pattern" => "/health"}
      ])

    view = mount_workbench(ctx.conn, ApiDefinitionItem.key(ctx.tenant.id, ctx.definition.id))
    view |> element("#p0-api-definition-undocumented-toggle") |> render_click()

    assert has_element?(view, "#p0-api-definition-add-skip-#{health.id}", "no path template")
    view |> element("#p0-api-definition-add-#{delete.id}") |> render_click()
    # The recorded traffic is read in a task.
    render_async(view)

    # The Document view, the operation in its text, nothing saved.
    assert has_element?(view, "#p0-api-definition-added", "DELETE /orders/{id}")
    assert has_element?(view, "#p0-api-definition-document-text", "operationId: Delete order")
    refute reload(ctx, ctx.definition).document["paths"]["/orders/{id}"]["delete"]

    # Back on the report, which reads the saved definition: marked, not
    # offered again.
    select_view(view, "drift")
    assert has_element?(view, "#p0-api-definition-added-#{delete.id}", "Added, not saved")
    refute has_element?(view, "#p0-api-definition-add-#{delete.id}")

    view |> element("#wb-api-definition-save") |> render_click()
    refute has_element?(view, "#p0-api-definition-undocumented-#{delete.id}")
    saved = reload(ctx, ctx.definition)
    assert saved.document["paths"]["/orders/{id}"]["delete"]["operationId"] == "Delete order"
    assert saved.document["paths"]["/orders/{id}"]["get"]["operationId"] == "Get order"
    refute has_element?(view, "#p0-api-definition-added")
  end

  test "Add to the definition fills what the pipeline does not state from its traffic", ctx do
    pipeline!(ctx, "Delete order", [method("DELETE"), template("/orders/{id}")])

    for {n, status, body} <- [{7, 204, nil}, {8, 409, ~s({"error": "in use"})}] do
      Alternera.ListFixtures.create_http_exchange(
        ctx.tenant,
        Map.merge(
          %{method: "DELETE", url: "https://#{@host}/orders/#{n}?force=1", status_code: status},
          if(body,
            do: %{
              response_text_body: body,
              response_storage_type: :inline_text,
              response_content_type: "application/json"
            },
            else: %{}
          )
        )
      )
    end

    view = mount_workbench(ctx.conn, ApiDefinitionItem.key(ctx.tenant.id, ctx.definition.id))

    # The traffic check groups those requests under the pipeline that answers them.
    view |> element("#p0-api-definition-check-traffic") |> render_click()
    render_async(view)

    assert has_element?(
             view,
             "#p0-api-definition-traffic-unmatched",
             "answered by pipeline Delete order"
           )

    view |> element("#p0-api-definition-traffic-unmatched-0-add") |> render_click()
    render_async(view)

    assert has_element?(view, "#p0-api-definition-added", "filled from 2 recorded requests")

    select_view(view, "drift")
    assert has_element?(view, "#p0-api-definition-traffic-unmatched-0-added", "Added, not saved")
    refute has_element?(view, "#p0-api-definition-traffic-unmatched-0-add")
    select_view(view, "document")

    {:ok, document, _text} =
      view
      |> element("#p0-api-definition-document-text")
      |> render()
      |> LazyHTML.from_fragment()
      |> LazyHTML.text()
      |> YamlSource.read()

    added = document["paths"]["/orders/{id}"]["delete"]
    assert added["operationId"] == "Delete order"
    # The placeholder default gave way to the statuses seen; the 409's
    # content type, without a schema the pipeline does not check.
    assert Map.keys(added["responses"]) |> Enum.sort() == ["204", "409"]
    assert added["responses"]["409"]["content"] == %{"application/json" => %{}}

    assert Enum.any?(added["parameters"], &(&1["in"] == "query" and &1["name"] == "force"))
  end

  test "a traffic group no pipeline answers is added as an inferred operation", ctx do
    for n <- [1, 2] do
      Alternera.ListFixtures.create_http_exchange(ctx.tenant, %{
        method: "GET",
        url: "https://#{@host}/carts/#{n}",
        status_code: 200
      })
    end

    view = mount_workbench(ctx.conn, ApiDefinitionItem.key(ctx.tenant.id, ctx.definition.id))
    view |> element("#p0-api-definition-check-traffic") |> render_click()
    render_async(view)

    assert has_element?(view, "#p0-api-definition-traffic-unmatched-0", "no pipeline")
    view |> element("#p0-api-definition-traffic-unmatched-0-add") |> render_click()
    render_async(view)

    assert has_element?(view, "#p0-api-definition-added", "GET /carts/{cartId}")
    assert has_element?(view, "#p0-api-definition-added", "Added from the recorded traffic")
    assert has_element?(view, "#p0-api-definition-document-text", "/carts/{cartId}:")
  end

  test "a pipeline's link opens its flow tab, whose editor has the API section", ctx do
    delete = pipeline!(ctx, "Delete order", [method("DELETE"), template("/orders/{id}")])

    parallel!(ctx)

    view = mount_workbench(ctx.conn, ApiDefinitionItem.key(ctx.tenant.id, ctx.definition.id))
    view |> element("#p0-api-definition-undocumented-toggle") |> render_click()
    view |> element("#p0-api-definition-undocumented-#{delete.id}") |> render_click()

    assert ("pipeline-flow:" <> delete.id) in tab_keys(view)
    refute ("pipeline:" <> delete.id) in tab_keys(view)

    assert has_element?(view, "[id$=pipeline-editor-api-addable-#{ctx.definition.id}]")
    assert has_element?(view, "[id$=pipeline-editor-api-add-#{ctx.definition.id}]")
    # The hidden canvas does not draw a second one.
    flow = Workbench.item_dom_id("pipeline-flow:" <> delete.id) <> "-flow"
    refute has_element?(view, "##{flow}-api")
  end

  test "the flow's Pipeline panel shows the API section", ctx do
    get = pipeline!(ctx, "Get order", [method("GET"), template("/orders/{id}")])
    delete = pipeline!(ctx, "Delete order", [method("DELETE"), template("/orders/{id}")])

    flow_key = "pipeline-flow:" <> get.id
    flow = Workbench.item_dom_id(flow_key) <> "-flow"
    view = mount_workbench(ctx.conn, flow_key)
    refute has_element?(view, "##{flow}-api")
    open_pipeline_panel(view, flow_key)

    # Implements GET /orders/{id}: the operation with its drift, the
    # definition's name opening its tab.
    assert has_element?(
             view,
             "##{flow}-api-op-#{ctx.definition.id}-get-orders-id",
             "GET /orders/{id}"
           )

    assert has_element?(view, "##{flow}-api-drift-#{ctx.definition.id}-get-orders-id")

    definition_key = ApiDefinitionItem.key(ctx.tenant.id, ctx.definition.id)

    assert has_element?(
             view,
             ~s(##{flow}-api-open-#{ctx.definition.id}[data-workbench-open="#{definition_key}"])
           )

    refute has_element?(view, "##{flow}-api-new-definition")
    refute has_element?(view, "##{flow}-api-add-#{ctx.definition.id}")

    # Not in the definition: Add opens its tab with the operation added.
    flow_key = "pipeline-flow:" <> delete.id
    flow = Workbench.item_dom_id(flow_key) <> "-flow"
    render_hook(view, "open", %{"item" => flow_key})
    open_pipeline_panel(view, flow_key)
    view |> element("##{flow}-api-add-#{ctx.definition.id}") |> render_click()

    assert definition_key in tab_keys(view)
    assert has_element?(view, "#p0-api-definition-added", "DELETE /orders/{id}")
  end

  test "the pipeline editor's API section shows the pipeline against each definition", ctx do
    delete = pipeline!(ctx, "Delete order", [method("DELETE"), template("/orders/{id}")])
    get = pipeline!(ctx, "Get order", [method("GET"), template("/orders/{id}")])

    health =
      pipeline!(ctx, "Health", [
        method("GET"),
        %{"type" => "path", "operator" => "starts_with", "pattern" => "/health"}
      ])

    # Implements its one operation, in step; no Generate, no Add.
    parallel!(ctx)
    view = mount_workbench(ctx.conn, "pipeline-flow:" <> get.id)
    assert has_element?(view, "#p0-pipeline-editor-api")

    assert has_element?(
             view,
             "#p0-pipeline-editor-api-op-#{ctx.definition.id}-get-orders-id",
             "GET /orders/{id}"
           )

    assert has_element?(
             view,
             "#p0-pipeline-editor-api-drift-#{ctx.definition.id}-get-orders-id",
             "In step"
           )

    refute has_element?(view, "#p0-pipeline-editor-api-new-definition")
    refute has_element?(view, "#p0-pipeline-editor-api-add-#{ctx.definition.id}")

    # Cannot be added: why.
    render_hook(view, "open", %{"item" => "pipeline-flow:" <> health.id})

    assert has_element?(
             view,
             "#p0-pipeline-editor-api-skip-#{ctx.definition.id}",
             "no path template"
           )

    refute has_element?(view, "#p0-pipeline-editor-api-new-definition")

    # Not in it: Add opens the definition's tab with the operation added.
    render_hook(view, "open", %{"item" => "pipeline-flow:" <> delete.id})
    assert has_element?(view, "#p0-pipeline-editor-api-addable-#{ctx.definition.id}")
    refute has_element?(view, "#p0-pipeline-editor-api-new-definition")
    view |> element("#p0-pipeline-editor-api-add-#{ctx.definition.id}") |> render_click()

    definition_key = ApiDefinitionItem.key(ctx.tenant.id, ctx.definition.id)
    assert definition_key in tab_keys(view)
    assert has_element?(view, "#p0-api-definition-added", "DELETE /orders/{id}")
    assert has_element?(view, "#p0-api-definition-document-text", "operationId: Delete order")

    # Saved, Refresh reads the definition again: the pipeline implements it.
    view |> element("#wb-api-definition-save") |> render_click()
    render_hook(view, "open", %{"item" => "pipeline-flow:" <> delete.id})
    view |> element("#p0-pipeline-editor-api-refresh") |> render_click()

    assert has_element?(
             view,
             "#p0-pipeline-editor-api-op-#{ctx.definition.id}-delete-orders-id",
             "DELETE /orders/{id}"
           )

    refute has_element?(view, "#p0-pipeline-editor-api-add-#{ctx.definition.id}")

    # A pipeline under no definition offers to generate one for its host.
    other =
      pipeline!(ctx, "Other", [method("GET"), template("/x")], %{host_pattern: "other.test"})

    render_hook(view, "open", %{"item" => "pipeline-flow:" <> other.id})
    assert has_element?(view, "#p0-pipeline-editor-api-none")

    assert has_element?(
             view,
             ~s(#p0-pipeline-editor-api-new-definition[href="/pipelines?pipelines_tab=apis&generate_host=other.test&generate_pipeline=#{other.id}"])
           )
  end

  test "the APIs tab opens Generate for the host in its URL", ctx do
    {:ok, page, _html} =
      live(ctx.conn, ~p"/pipelines?pipelines_tab=apis&generate_host=other.test")

    assert has_element?(page, "#pipelines-apis-dialog")
    assert has_element?(page, "textarea[name='api_definition[hosts]']", "other.test")

    # Asked once: the address loses it.
    assert_patch(page, ~p"/pipelines?pipelines_tab=apis")
  end

  test "Generate opened from a pipeline is scoped to it, with a base path guess", ctx do
    host = "other.test"

    pipeline!(ctx, "Get order", [method("GET"), template("/api/v1/orders/{id}")], %{
      host_pattern: host
    })

    picked =
      pipeline!(ctx, "List orders", [method("GET"), template("/api/v1/orders")], %{
        host_pattern: host
      })

    {:ok, page, _html} =
      live(
        ctx.conn,
        ~p"/pipelines?pipelines_tab=apis&generate_host=#{host}&generate_pipeline=#{picked.id}"
      )

    assert has_element?(page, "input[name='api_definition[base_path]'][value='/api/v1']")

    assert has_element?(
             page,
             ~s(#pipelines-apis-generate-scope-pipeline[aria-checked="true"]),
             "Only List orders"
           )

    assert_patch(page, ~p"/pipelines?pipelines_tab=apis")

    page
    |> form("#pipelines-apis-dialog-form", api_definition: %{name: "Orders", namespace: "orders"})
    |> render_submit()

    assert has_element?(page, "#pipelines-apis-generate-result", "1 operation")
    definition = definition_named(ctx, "Orders")
    assert Map.keys(definition.document["paths"]) == ["/orders"]
  end

  test "Generate one… opens again for another pipeline on the same host", ctx do
    host = "other.test"

    first =
      pipeline!(ctx, "Get order", [method("GET"), template("/api/v1/orders/{id}")], %{
        host_pattern: host
      })

    second =
      pipeline!(ctx, "List orders", [method("GET"), template("/api/v1/orders")], %{
        host_pattern: host
      })

    {:ok, page, _html} =
      live(
        ctx.conn,
        ~p"/pipelines?pipelines_tab=apis&generate_host=#{host}&generate_pipeline=#{first.id}"
      )

    assert has_element?(page, "#pipelines-apis-generate-scope-pipeline", "Only Get order")
    assert_patch(page, ~p"/pipelines?pipelines_tab=apis")

    page |> element("#pipelines-apis-dialog-cancel") |> render_click()
    refute has_element?(page, "#pipelines-apis-dialog")

    render_patch(
      page,
      ~p"/pipelines?pipelines_tab=apis&generate_host=#{host}&generate_pipeline=#{second.id}"
    )

    assert has_element?(page, "#pipelines-apis-generate-scope-pipeline", "Only List orders")
  end

  test "Generate opened from a pipeline can write every pipeline under the hosts", ctx do
    host = "other.test"

    pipeline!(ctx, "Get order", [method("GET"), template("/api/v1/orders/{id}")], %{
      host_pattern: host
    })

    picked =
      pipeline!(ctx, "List orders", [method("GET"), template("/api/v1/orders")], %{
        host_pattern: host
      })

    {:ok, page, _html} =
      live(
        ctx.conn,
        ~p"/pipelines?pipelines_tab=apis&generate_host=#{host}&generate_pipeline=#{picked.id}"
      )

    page |> element("#pipelines-apis-generate-scope-all") |> render_click()
    assert has_element?(page, ~s(#pipelines-apis-generate-scope-all[aria-checked="true"]))

    page
    |> form("#pipelines-apis-dialog-form", api_definition: %{name: "Orders", namespace: "orders"})
    |> render_submit()

    definition = definition_named(ctx, "Orders")
    assert Map.keys(definition.document["paths"]) |> Enum.sort() == ["/orders", "/orders/{id}"]
  end

  test "History is a sub-tab, and the APIs tab's Edit opens the tab", ctx do
    view = mount_workbench(ctx.conn, ApiDefinitionItem.key(ctx.tenant.id, ctx.definition.id))
    history = ApiDefinitionHistoryItem.key(ctx.tenant.id, ctx.definition.id)
    refute has_element?(view, "#wb-api-definition-history")

    select_view(view, "history")
    assert has_element?(view, "#p0-api-definition-history [id='#{history}-embedded']")

    {:ok, page, _html} = live(ctx.conn, ~p"/pipelines?pipelines_tab=apis")

    # History is in the row's details, as a test's is.
    page |> element(~s(#row-#{ctx.definition.id} .main-row-content)) |> render_click()

    assert has_element?(
             page,
             ~s(#pipelines-api-history-#{ctx.definition.id}[data-workbench-open="#{history}"])
           )

    assert has_element?(page, "#pipelines-api-edit-#{ctx.definition.id}")
  end

  test "a reader sees the report without the buttons that write", ctx do
    reader = create_user()
    create_membership(reader, ctx.tenant, "log_viewer")

    view =
      mount_workbench(
        log_in_user(build_conn(), reader),
        ApiDefinitionItem.key(ctx.tenant.id, ctx.definition.id)
      )

    assert has_element?(view, "#p0-api-definition-op-#{@post}-kind", "Not implemented")
    refute has_element?(view, "#p0-api-definition-op-#{@post}-create-pipeline")
    refute has_element?(view, "#wb-api-definition-save")

    select_view(view, "document")
    assert has_element?(view, "#p0-api-definition-document-text[data-read-only=true]")
    refute has_element?(view, "#p0-api-definition-reimport-form")
    refute has_element?(view, "#p0-api-definition-download-button")

    key = ApiDefinitionItem.key(ctx.tenant.id, ctx.definition.id)
    view |> with_target("#" <> Workbench.item_dom_id(key)) |> render_click("download", %{})
    refute_push_event(view, "download", %{}, 50)
  end

  # The API section sits in the flow's Pipeline panel, which the Pipeline
  # card opens.
  defp open_pipeline_panel(view, flow_key) do
    view
    |> with_target("#" <> Workbench.item_dom_id(flow_key))
    |> render_hook("select_node", %{"path" => "pipeline"})
  end
end
