defmodule AlterneraProxyWeb.TestsLive.EditorCollabTest do
  @moduledoc """
  Two tests editors on one editing session (feature 055, phase 4): who is
  here, edits that reach the other without a reload, who is in which field
  and who is typing in it (nothing is held: the last change wins), a
  response header added above a row the other edits, a condition, the
  Activity and Changes panels, Discard draft, masking, and watching: a log
  viewer always, a second editor without the `:collaborative_editing`
  gate.

  Ada and Bob are tenant admins, Tess a test admin (shown the tenant's
  masked values masked), Vic a log viewer. Focus is what the
  `EditingFocus` hook pushes (`render_hook` on the form that carries it).
  """

  # async: false — editing sessions run under the application's supervisor
  # and registry, the gate override reaches them through `$callers`, and
  # the LiveView reads the application-wide settings cache for the
  # tenant's mask lists.
  use AlterneraProxyWeb.ConnCase, async: false
  import Phoenix.LiveViewTest
  import AlterneraProxy.TestHelpers
  import ExUnit.CaptureLog

  alias AlterneraProxy.Editing.Draft
  alias AlterneraProxy.Editing.Session
  alias AlterneraProxy.Editing.Sessions
  alias AlterneraProxy.Licensing
  alias AlterneraProxy.MaskingFixtures
  alias AlterneraProxy.SettingsCache
  alias AlterneraProxy.SystemActor
  alias AlterneraProxy.Testing.Test
  alias AlterneraProxyWeb.TestsLive.Editor

  @secret "cust-SEKRIT-value"

  setup %{conn: conn} do
    tenant =
      create_tenant(%{
        name: "Tests collab #{System.unique_integer([:positive])}",
        mask_headers: ["x-customer-ref"]
      })

    SettingsCache.update_tenant_settings_sync(tenant.id, tenant)

    ada = MaskingFixtures.member(tenant, "tenant_admin", %{name: "Ada"})
    bob = MaskingFixtures.member(tenant, "tenant_admin", %{name: "Bob"})
    tess = MaskingFixtures.member(tenant, "test_admin", %{name: "Tess"})
    vic = MaskingFixtures.member(tenant, "log_viewer", %{name: "Vic"})

    mock =
      Test
      |> Ash.Changeset.for_create(:create, %{
        tenant_id: tenant.id,
        name: "Collab mock #{System.unique_integer([:positive])}",
        type: :mock,
        enabled: true,
        priority: 50,
        status_code: 200,
        host_pattern: "collab.example.com",
        response_headers: %{"content-type" => "application/json", "X-Customer-Ref" => @secret},
        response_text_body: ~s({"ok":true}),
        conditions: %{"0" => %{"type" => "method", "operator" => "equals", "value" => "GET"}}
      })
      |> Ash.create!(authorize?: false, tenant: tenant.id)

    key = Sessions.key(tenant.id, :test, mock.id)

    on_exit(fn ->
      if pid = Sessions.lookup(key),
        do: DynamicSupervisor.terminate_child(AlterneraProxy.Editing.SessionSupervisor, pid)
    end)

    Logger.put_module_level(Editor, :warning)
    on_exit(fn -> Logger.delete_module_level(Editor) end)

    {:ok,
     ada: log_in_user(conn, ada),
     bob: log_in_user(build_conn(), bob),
     bob_user: bob,
     tess: log_in_user(build_conn(), tess),
     vic: log_in_user(build_conn(), vic),
     tenant: tenant,
     mock: mock,
     key: key}
  end

  defp gate(on?) do
    Licensing.put_test_override(
      :features,
      Map.new(Licensing.configured_features()) |> Map.put(:collaborative_editing, on?)
    )
  end

  # The tests list under the editor is read on the socket after the first
  # render; let it land, so the page is idle when the test drives the editor
  # and a presence update forwarded to the editor is not overtaken by the
  # test's next call.
  defp open(conn, ctx) do
    {:ok, view, _html} = live(conn, "/tests/#{ctx.mock.id}/edit")
    render(view)
    view
  end

  defp settle(ctx) do
    _ = :sys.get_state(Sessions.lookup(ctx.key))
    :ok
  end

  defp draft(ctx) do
    Draft
    |> Ash.Query.for_read(:by_key, %{kind: :test, document_id: ctx.mock.id})
    |> Ash.read_one!(actor: SystemActor.new(), tenant: ctx.tenant.id)
  end

  defp stored(ctx), do: Ash.get!(Test, ctx.mock.id, authorize?: false, tenant: ctx.tenant.id)

  defp focus(view, node, field) do
    view
    |> element("#test-editor-form")
    |> render_hook("editing_focus", %{"node" => node, "field" => field})
  end

  # With the `_target` a browser sends: without one the editor takes every
  # posted field (`EditingPostedFields.take/3`), and this client's form may
  # still hold a value another client has just changed — the agent's
  # status code would be written back.
  defp type_name(view, name) do
    view
    |> form("#test-editor-form", %{"test" => %{"name" => name}})
    |> render_change(%{"_target" => ["test", "name"]})
  end

  # The UI key and the editing id of the response header row named `name`.
  defp header_row(view, name) do
    doc = view |> render() |> LazyHTML.from_fragment()

    [key] =
      doc
      |> LazyHTML.query(~s(input[phx-value-field="name"][value="#{name}"]))
      |> LazyHTML.attribute("phx-value-key")

    [id] =
      doc |> LazyHTML.query("#response-header-#{key}") |> LazyHTML.attribute("data-editing-node")

    {key, id}
  end

  defp set_header(view, key, field, value) do
    view
    |> element("#response-header-#{field}-#{key}")
    |> render_blur(%{"value" => value})
  end

  defp row(ctx, id), do: Enum.find(draft(ctx).document["response_headers"], &(&1["id"] == id))

  test "each is in the other's header; a name change reaches the other", ctx do
    a = open(ctx.ada, ctx)
    b = open(ctx.bob, ctx)
    settle(ctx)

    # Each header shows the others, never the viewer's own chip.
    assert has_element?(a, "#test-editing-presence [data-editing-client]", "Bob")
    refute has_element?(a, "#test-editing-presence [data-editing-client]", "Ada")
    assert has_element?(b, "#test-editing-presence [data-editing-client]", "Ada")
    refute has_element?(b, "#test-editing-presence [data-editing-client]", "Bob")

    assert has_element?(a, "#test-editing-presence[aria-label='In this test now']")

    type_name(a, "Renamed together")
    settle(ctx)
    assert b |> element("#test_name") |> render() =~ "Renamed together"
    assert draft(ctx).document["name"] == "Renamed together"
  end

  test "who is in a field and who is typing in it shows on it; it stays enabled", ctx do
    a = open(ctx.ada, ctx)
    b = open(ctx.bob, ctx)

    focus(a, "meta", "name")
    settle(ctx)
    assert has_element?(b, "#test-editing-in-meta-name", "Ada")
    refute has_element?(a, "#test-editing-in-meta-name")
    refute has_element?(b, "#test-editor-fields[disabled]")

    type_name(a, "Typed by Ada")
    settle(ctx)
    assert has_element?(b, "#test-editing-in-meta-name [data-editing-typing='true']", "Ada")

    # The last change wins.
    type_name(b, "Typed by Bob")
    settle(ctx)
    assert a |> element("#test_name") |> render() =~ "Typed by Bob"
  end

  test "typing on a response header row shows on that row", ctx do
    a = open(ctx.ada, ctx)
    b = open(ctx.bob, ctx)
    {key, id} = header_row(a, "content-type")

    focus(a, id, "header")
    set_header(a, key, "value", "text/plain")
    settle(ctx)

    {b_key, ^id} = header_row(b, "content-type")
    assert has_element?(b, "#response-header-#{b_key} #test-editing-in-#{id}-header", "Ada")
    assert has_element?(b, "#response-header-value-#{b_key}[value='text/plain']")
    assert row(ctx, id)["value"] == "text/plain"
  end

  test "a header added above the row the other edits: both edits survive, the row keeps its key",
       ctx do
    a = open(ctx.ada, ctx)
    b = open(ctx.bob, ctx)
    {b_key, id} = header_row(b, "content-type")

    a |> element("button[phx-click*='add_response_header']") |> render_click()
    settle(ctx)
    [new_row | _] = draft(ctx).document["response_headers"]
    refute new_row["id"] == id

    {new_key, _} =
      a
      |> render()
      |> LazyHTML.from_fragment()
      |> LazyHTML.query(~s([data-editing-node="#{new_row["id"]}"]))
      |> LazyHTML.attribute("id")
      |> then(fn ["response-header-" <> key] -> {key, new_row["id"]} end)

    set_header(a, new_key, "name", "x-added")
    set_header(b, b_key, "value", "text/csv")
    settle(ctx)

    # Bob's row kept its key (its inputs their DOM ids) under the insert.
    assert has_element?(b, "#response-header-value-#{b_key}[value='text/csv']")
    assert has_element?(b, "input[phx-value-field='name'][value='x-added']")
    assert has_element?(a, "input[phx-value-field='value'][value='text/csv']")

    rows = draft(ctx).document["response_headers"]
    assert Enum.find(rows, &(&1["id"] == new_row["id"]))["name"] == "x-added"
    assert Enum.find(rows, &(&1["id"] == id))["value"] == "text/csv"
    assert hd(rows)["id"] == new_row["id"]
  end

  test "a condition change reaches the other, with who is in the condition", ctx do
    a = open(ctx.ada, ctx)
    b = open(ctx.bob, ctx)
    [%{"_eid" => eid}] = draft(ctx).document["conditions"]

    focus(a, eid, "condition")
    a |> element("#condition-0-enabled") |> render_click()
    settle(ctx)

    assert [%{"enabled" => false}] = draft(ctx).document["conditions"]
    assert has_element?(b, "#test-editing-in-#{eid}-condition", "Ada")
    assert has_element?(b, "#condition-0-enabled")
    refute has_element?(b, "#condition-0-enabled[checked]")
  end

  test "Activity and Changes in this draft list the edits by name", ctx do
    a = open(ctx.ada, ctx)
    b = open(ctx.bob, ctx)

    type_name(a, "Changed name")
    {key, _id} = header_row(b, "content-type")
    set_header(b, key, "value", "text/html")
    settle(ctx)

    for view <- [a, b] do
      html = render(view)
      assert has_element?(view, "#test-editing-draft-changes li", "Name")
      assert has_element?(view, "#test-editing-draft-changes li [data-change-by='Ada']")
      assert has_element?(view, "#test-editing-draft-changes li", "Response header")
      assert html =~ "content-type"
      # Activity is a tab of its own, after History.
      refute has_element?(view, "#test-editing-activity")
      show_activity(view)
      assert has_element?(view, "#test-editing-activity li", "Ada set name")
      assert has_element?(view, "#test-editing-activity li", "Bob changed a response header")
    end
  end

  test "Discard draft by one puts the other back on the stored test, with an Activity line",
       ctx do
    a = open(ctx.ada, ctx)
    b = open(ctx.bob, ctx)
    type_name(a, "To be discarded")
    settle(ctx)
    assert b |> element("#test_name") |> render() =~ "To be discarded"

    b |> element("#test-editing-discard") |> render_click()
    b |> element("#test-editing-discard-confirm") |> render_click()
    settle(ctx)

    refute draft(ctx).dirty
    assert a |> element("#test_name") |> render() =~ ctx.mock.name
    refute has_element?(a, "#test-editing-draft-note")
    show_activity(a)
    assert has_element?(a, "#test-editing-activity li", "Unsaved changes discarded by Bob")
  end

  test "a save by one: the other follows the stored test, editor open on both", ctx do
    a = open(ctx.ada, ctx)
    b = open(ctx.bob, ctx)
    type_name(a, "Saved by Ada")
    a |> form("#test-editor-form") |> render_submit()
    settle(ctx)

    assert stored(ctx).name == "Saved by Ada"
    assert has_element?(a, "#test-editor-form")
    assert has_element?(b, "#test-editor-form")
    refute has_element?(b, "#test-editing-draft-note")
    assert b |> element("#test_name") |> render() =~ "Saved by Ada"
    show_activity(b)
    assert has_element?(b, "#test-editing-activity li", "Saved by Ada")
  end

  defp show_activity(view) do
    view |> element("#test-tab-activity") |> render_click()
    assert has_element?(view, "#test-tab-activity[aria-checked='true']")
  end

  test "a masked value the viewer does not touch stays real in the draft and the save", ctx do
    a = open(ctx.ada, ctx)
    t = open(ctx.tess, ctx)
    refute render(t) =~ @secret

    {t_key, id} = header_row(t, "X-Customer-Ref")
    assert has_element?(t, "#response-header-value-#{t_key}-masked")

    # Tess edits another field and the row's enabled switch, never the value.
    type_name(t, "Renamed by Tess")

    t
    |> element("#response-header-#{t_key} input[phx-click='toggle_response_header']")
    |> render_click()

    t
    |> element("#response-header-#{t_key} input[phx-click='toggle_response_header']")
    |> render_click()

    settle(ctx)
    assert row(ctx, id)["value"] == @secret

    # What Ada changes reaches Tess masked.
    {a_key, ^id} = header_row(a, "X-Customer-Ref")
    a |> element("#response-header-value-#{a_key}-reveal") |> render_click()
    set_header(a, a_key, "value", "cust-NEW-secret")
    settle(ctx)
    refute render(t) =~ "cust-NEW-secret"

    # The changes panel is masked for her too.
    refute t |> element("#test-editing-draft-changes") |> render() =~ "cust-NEW-secret"

    t |> form("#test-editor-form") |> render_submit()
    saved = stored(ctx)
    assert saved.name == "Renamed by Tess"
    assert saved.response_headers["X-Customer-Ref"] == "cust-NEW-secret"
  end

  test "a masked header the viewer renames does not take its hidden value along", ctx do
    t = open(ctx.tess, ctx)
    {key, id} = header_row(t, "X-Customer-Ref")

    set_header(t, key, "name", "X-Visible")
    settle(ctx)

    refute row(ctx, id)["value"] == @secret
    assert row(ctx, id)["name"] == "X-Visible"
  end

  test "a log viewer watches the live copy: every input disabled, no Save, no Discard", ctx do
    a = open(ctx.ada, ctx)
    v = open(ctx.vic, ctx)

    assert has_element?(v, "#test-editor-fields[disabled]")
    # The heading's Enabled switch is outside the fieldset.
    assert has_element?(v, "#test_enabled[disabled]")
    assert has_element?(v, "#test-editor-read-only-note")
    refute has_element?(v, "#test-editor-save")
    refute has_element?(v, "#test-editing-watching")
    assert has_element?(a, "#test-editor-save")
    # Vic watches: the others see it on his chip; his own header leaves him out.
    assert has_element?(a, "#test-editing-presence [data-editing-mode='watch']", "Vic")
    refute has_element?(v, "#test-editing-presence [data-editing-client]", "Vic")

    type_name(a, "Watched")
    settle(ctx)
    assert v |> element("#test_name") |> render() =~ "Watched"
    refute has_element?(v, "#test-editing-discard")

    # An event pushed by hand changes nothing.
    v
    |> with_target("[id^='test-editor-component-']")
    |> render_click("add_response_header", %{})

    assert has_element?(v, "#test-editor-form-error", "permission")
    assert length(draft(ctx).document["response_headers"]) == 2

    # Close closes at once: nothing of the watcher's is in the draft.
    v |> element("#test-editor-cancel") |> render_click()
    assert_patch(v)
  end

  test "without the gate a second editor watches until the first leaves", ctx do
    gate(false)
    a = open(ctx.ada, ctx)

    {b, log} = with_log(fn -> open(ctx.bob, ctx) end)
    assert log =~ "allows one editor"

    assert has_element?(b, "#test-editing-watching", "Ada")
    assert has_element?(b, "#test-editor-fields[disabled]")
    assert has_element?(b, "#test_enabled[disabled]")
    refute has_element?(b, "#test-editing-start-editing")
    refute has_element?(b, "#test-editor-read-only-note")
    refute has_element?(b, "#test-editor-save")
    assert has_element?(a, "#test-editor-save")

    log =
      capture_log(fn ->
        b
        |> with_target("[id^='test-editor-component-']")
        |> render_click("add_response_header", %{})
      end)

    assert log =~ "refused add_response_header: watching"

    # Back on the list (a patch), Ada's page has left the session.
    render_click(a, "close_editor")
    assert_patch(a, "/tests")
    settle(ctx)
    # The first editor's leaving reaches the watcher's view after the call
    # that caused it returns.
    await_element(b, "#test-editing-start-editing")

    b |> element("#test-editing-start-editing") |> render_click()
    refute has_element?(b, "#test-editing-watching")
    assert has_element?(b, "#test-editor-save")
    refute has_element?(b, "#test-editor-fields[disabled]")

    type_name(b, "Bob edits now")
    settle(ctx)
    assert draft(ctx).document["name"] == "Bob edits now"
  end

  describe "what an agent does, seen in the editor" do
    defp agent_of(user),
      do: %{
        user
        | __metadata__:
            Map.put(user.__metadata__ || %{}, :api_key, %{role: :tenant_admin, name: "dev-agent"})
      }

    test "its note is a toast that stays; its change flashes, raises a toast and ends the note",
         ctx do
      a = open(ctx.ada, ctx)
      settle(ctx)
      session = Sessions.lookup(ctx.key)
      {:ok, agent_id, snap} = Session.join(session, agent_of(ctx.bob_user), lease: true)

      :ok = Session.working_on(session, agent_id, "meta", "status_code", "trying 404")
      settle(ctx)

      assert_push_event(a, "notification", %{
        id: "editing-note-" <> ^agent_id,
        persist: true,
        message: "dev-agent is working on the status code: trying 404"
      })

      {:ok, %{results: [:applied]}} =
        Session.apply_many(
          session,
          agent_id,
          [%{"type" => "set_field", "field" => "status_code", "value" => 404}],
          snap.rev
        )

      settle(ctx)
      _ = render(a)

      # Rung, not labelled: the mark's badge says who.
      assert_push_event(a, "editing:flash", %{
        targets: [%{node: "meta", field: "status_code"}],
        name: "dev-agent",
        label: false
      })

      assert_push_event(a, "notification", %{
        id: "editing-changed-" <> ^agent_id,
        message: "dev-agent changed the status code",
        action: %{
          label: "Show",
          selector:
            ~s(#test-editor-form [data-editing-node="meta"][data-editing-field="status_code"])
        }
      })

      assert_push_event(a, "notification-dismiss", %{id: "editing-note-" <> ^agent_id})
    end

    test "what the agent changed stays marked until Seen; a person's change is not marked",
         ctx do
      a = open(ctx.ada, ctx)
      b = open(ctx.bob, ctx)
      settle(ctx)
      session = Sessions.lookup(ctx.key)
      {:ok, agent_id, snap} = Session.join(session, agent_of(ctx.bob_user), lease: true)

      {:ok, %{results: [:applied]}} =
        Session.apply_many(
          session,
          agent_id,
          [%{"type" => "set_field", "field" => "status_code", "value" => 418}],
          snap.rev
        )

      type_name(b, "Named by Bob")
      settle(ctx)
      await_element(a, "#test-editing-mark-meta-status_code[data-editing-mark='dev-agent']")

      # One pill, the agent's, where it changed something: no separate
      # presence chip beside it; a person's change is not marked.
      assert has_element?(
               a,
               "#test-editing-mark-meta-status_code[data-editing-mark='dev-agent']",
               "changed"
             )

      refute has_element?(a, "#test-editing-in-meta-status_code")
      refute has_element?(a, "[data-editing-mark] ~ [data-editing-client]")
      refute has_element?(a, "#test-editing-mark-meta-name")

      a |> element("#test-editing-mark-meta-status_code") |> render_click()
      assert has_element?(a, "#test-editing-mark-panel-meta-status_code", "418")

      a |> element("#test-editing-mark-panel-meta-status_code-seen") |> render_click()
      refute has_element?(a, "#test-editing-mark-meta-status_code")
    end

    test "a person's change flashes but raises no toast", ctx do
      a = open(ctx.ada, ctx)
      b = open(ctx.bob, ctx)
      type_name(b, "Typed by Bob")
      settle(ctx)
      _ = render(a)

      assert_push_event(a, "editing:flash", %{
        targets: [%{node: "meta", field: "name"}],
        name: "Bob",
        label: true
      })

      refute_push_event(a, "notification", %{id: "editing-changed-" <> _})
    end
  end

  describe "a field the other changed while it had the focus here" do
    # In a browser the focused textarea keeps the old body (LiveView never
    # patches a focused input), and the form posts it with every change and
    # on Save. Bob's page is driven as that browser would.
    @old_body ~s({"ok":true})

    defp ada_sets_body(a) do
      a
      |> form("#test-editor-form", %{"test" => %{"response_text_body" => "from ada"}})
      |> render_change(%{"_target" => ["test", "response_text_body"]})
    end

    test "the new value is pushed into it; a change elsewhere does not write the old one back",
         ctx do
      a = open(ctx.ada, ctx)
      b = open(ctx.bob, ctx)
      focus(b, "meta", "response_text_body")

      ada_sets_body(a)
      settle(ctx)

      assert_push_event(b, "editing:field-value", %{
        values: [
          %{node: "meta", field: "response_text_body", input: 0, from: @old_body, to: "from ada"}
        ]
      })

      # Bob types in Description; the form posts his stale body too.
      b
      |> form("#test-editor-form", %{
        "test" => %{"description" => "from bob", "response_text_body" => @old_body}
      })
      |> render_change(%{"_target" => ["test", "description"]})

      settle(ctx)
      assert draft(ctx).document["response_text_body"] == "from ada"
      assert draft(ctx).document["description"] == "from bob"
    end

    test "a Save does not take it either, unless it has the focus", ctx do
      a = open(ctx.ada, ctx)
      b = open(ctx.bob, ctx)
      focus(b, "meta", "response_text_body")
      ada_sets_body(a)
      settle(ctx)

      # Bob moved on to Name and saves; the form still carries the old body.
      focus(b, "meta", "name")

      b
      |> form("#test-editor-form", %{"test" => %{"response_text_body" => @old_body}})
      |> render_submit()

      assert stored(ctx).response_text_body == "from ada"

      # Typed over in the field itself, with the focus still there: his.
      focus(b, "meta", "response_text_body")

      b
      |> form("#test-editor-form", %{"test" => %{"response_text_body" => "bob's own"}})
      |> render_submit()

      assert stored(ctx).response_text_body == "bob's own"
    end
  end

  test "a pointer reaches the other, with name and colour", ctx do
    a = open(ctx.ada, ctx)
    b = open(ctx.bob, ctx)

    a
    |> element("#test-editor-form")
    |> render_hook("editing_cursor", %{
      "kind" => "pointer",
      "position" => %{"node" => "meta", "field" => "name", "rx" => 0.5, "ry" => 2}
    })

    settle(ctx)

    assert_push_event(b, "editing:cursor", %{
      name: "Ada",
      kind: :pointer,
      position: %{"node" => "meta", "field" => "name", "ry" => 1.0}
    })
  end

  # Renders until `selector` shows (up to two seconds): a session's message
  # reaches the view, and through `send_update` its component, after the
  # call that caused it returns.
  defp await_element(view, selector, text \\ nil, tries \\ 100) do
    _ = render(view)

    cond do
      if(text, do: has_element?(view, selector, text), else: has_element?(view, selector)) ->
        :ok

      tries == 0 ->
        flunk("#{selector} did not show")

      true ->
        Process.sleep(20)
        await_element(view, selector, text, tries - 1)
    end
  end
end
