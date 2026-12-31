defmodule AlterneraWeb.TestsLive.EditorTextTest do
  @moduledoc """
  The test editor's layouts (`TestsLive.Editor.TextMode`): Parallel, the
  form's columns, and Text, the test as YAML. A text that reads goes into
  the draft as a field's change does; one that does not changes nothing and
  says where; a change from elsewhere replaces the text. History: the
  versions, compared and restored, and a masked value that stays masked in
  an old version.
  """

  # Each test's session is keyed by its own tenant and test, and the
  # PubSub topic it hears test writes on is the tenant's, so the
  # application's supervisor and registry are shared without one test
  # seeing another's.
  use AlterneraWeb.ConnCase, async: true
  import AlterneraWeb.WorkbenchHelpers
  import Phoenix.LiveViewTest
  import Alternera.TestHelpers

  alias Alternera.Editing.Draft
  alias Alternera.Editing.Sessions
  alias Alternera.MaskingFixtures
  alias Alternera.SettingsCache
  alias Alternera.SystemActor
  alias Alternera.Testing.Test
  alias Alternera.Testing.TestExecution
  alias AlterneraWeb.Workbench.TestEditorItem

  setup %{conn: conn} do
    tenant = create_tenant(%{name: "Test text #{System.unique_integer([:positive])}"})
    ada = MaskingFixtures.member(tenant, "tenant_admin", %{name: "Ada"})

    mock =
      Test
      |> Ash.Changeset.for_create(:create, %{
        tenant_id: tenant.id,
        name: "Text mock #{System.unique_integer([:positive])}",
        type: :mock,
        enabled: true,
        priority: 50,
        status_code: 200,
        host_pattern: "text.example.com",
        response_headers: %{"content-type" => "application/json"},
        response_text_body: ~s({"ok":true}),
        conditions: %{"0" => %{"type" => "method", "operator" => "equals", "value" => "GET"}}
      })
      |> Ash.create!(authorize?: false, tenant: tenant.id)

    key = Sessions.key(tenant.id, :test, mock.id)

    on_exit(fn ->
      if pid = Sessions.lookup(key),
        do: DynamicSupervisor.terminate_child(Alternera.Editing.SessionSupervisor, pid)
    end)

    {:ok, conn: log_in_user(conn, ada), tenant: tenant, ada: ada, mock: mock, key: key}
  end

  defp open(ctx), do: elem(live_test_editor(ctx.conn, "/tests/#{ctx.mock.id}/edit"), 1)

  defp open_history(ctx) do
    {:ok, view, _html} = live_test_editor(ctx.conn, "/tests/#{ctx.mock.id}/edit?test_layout=text")
    view |> element("#p0-test-tab-history") |> render_click()
    view
  end

  defp open_text(ctx) do
    view = open(ctx)
    view |> element("#p0-test-layout-text") |> render_click()
    view
  end

  defp draft(ctx) do
    Draft
    |> Ash.Query.for_read(:by_key, %{kind: :test, document_id: ctx.mock.id})
    |> Ash.read_one!(actor: SystemActor.new(), tenant: ctx.tenant.id)
  end

  defp stored(ctx), do: Ash.get!(Test, ctx.mock.id, authorize?: false, tenant: ctx.tenant.id)

  defp settle(ctx) do
    _ = :sys.get_state(Sessions.lookup(ctx.key))
    :ok
  end

  # The text the hook gets as it opens (`test_text_open`).
  defp opened_text(view) do
    view |> element("#p0-test-text") |> render_hook("test_text_open", %{})
    assert_push_event(view, "test_text:set", %{id: "p0-test-text", text: text})
    text
  end

  defp change_text(view, text),
    do: view |> element("#p0-test-text") |> render_hook("test_text_change", %{"text" => text})

  test "Parallel is the default; Text draws the test as YAML in the columns' place", ctx do
    view = open(ctx)

    assert has_element?(view, "#p0-test-layout-parallel[aria-checked='true']")
    assert has_element?(view, "#p0-test-editor-fields")
    refute has_element?(view, "#p0-test-text")

    view |> element("#p0-test-layout-text") |> render_click()

    assert has_element?(view, "#p0-test-layout-text[aria-checked='true']")
    refute has_element?(view, "#p0-test-editor-fields")

    assert has_element?(
             view,
             "#p0-test-text[phx-hook='YamlText'][data-events='test_text'][data-language='test_yaml']"
           )

    assert view |> element("#p0-test-text-source") |> render() =~ "status_code: 200"

    view |> element("#p0-test-layout-parallel") |> render_click()
    assert has_element?(view, "#p0-test-editor-fields")
  end

  test "text that does not read asks before the page is left, until it reads", ctx do
    view = open(ctx)
    view |> element("#p0-test-layout-text") |> render_click()
    text = opened_text(view)
    refute has_element?(view, "#p0-test-text-unreadable")

    change_text(view, text <> "bogus: 1\n")
    assert has_element?(view, "#p0-test-text-unreadable[phx-hook=UnsavedGuard]")

    change_text(view, text)
    refute has_element?(view, "#p0-test-text-unreadable")
  end

  test "the switch keeps the layout in the address, and a tab opens in the address's", ctx do
    view = open(ctx)

    assert has_element?(
             view,
             "#p0-test-layout[phx-hook='LayoutAddress'][data-param='test_layout'][data-event='test_layout']"
           )

    ctx_with = fn url -> %{current_user: ctx.ada, tenant_id: ctx.tenant.id, page_url: url} end

    assert {:ok, %{layout: "text"}} =
             TestEditorItem.load(ctx.mock.id, ctx_with.("/tests?test_layout=text"))

    assert {:ok, %{layout: nil}} = TestEditorItem.load(ctx.mock.id, ctx_with.("/tests"))
  end

  test "the hook's open brings the text and what completion offers", ctx do
    view = open_text(ctx)

    text = opened_text(view)
    assert text =~ "name: #{ctx.mock.name}"
    assert text =~ "host_pattern: text.example.com"
    assert text =~ "- name: content-type"

    assert_push_event(view, "test_text:schema", %{id: "p0-test-text", schema: schema})
    assert Enum.any?(schema.fields, &(&1.key == "response_script" and &1.description != nil))
    assert Enum.any?(schema.conditions, &(&1.type == "method"))
  end

  test "a text that reads goes into the draft, and Save stores it", ctx do
    view = open_text(ctx)
    text = opened_text(view)

    change_text(view, String.replace(text, "status_code: 200", "status_code: 201"))

    assert_push_event(view, "test_text:diagnostics", %{id: "p0-test-text", diagnostics: []})
    assert draft(ctx).dirty
    assert draft(ctx).document["status_code"] == 201
    # One change, the status: the fields the text leaves out are as they were.
    assert [%{"type" => "set_field", "field" => "status_code"}] = draft(ctx).log

    view |> form("#p0-test-editor-form") |> render_submit()

    assert stored(ctx).status_code == 201
    assert stored(ctx).response_text_body == ~s({"ok":true})
    assert stored(ctx).response_headers == %{"content-type" => "application/json"}
  end

  test "a text that does not read changes nothing and says where", ctx do
    view = open_text(ctx)
    text = opened_text(view)

    change_text(view, String.replace(text, "priority: 50", "priority: high"))

    assert_push_event(view, "test_text:diagnostics", %{
      diagnostics: [%{line: line, severity: "error", message: "priority: a whole number."}]
    })

    assert text |> String.split("\n") |> Enum.at(line - 1) == "priority: 50"
    refute draft(ctx).dirty
  end

  test "a draft older than a field still saves", ctx do
    open(ctx)
    pid = Sessions.lookup(ctx.key)
    DynamicSupervisor.terminate_child(Alternera.Editing.SessionSupervisor, pid)

    Alternera.Repo.query!(
      "UPDATE editing_drafts SET document = document - 'answer_over_pipeline' " <>
        "WHERE document_id = $1",
      [ctx.mock.id]
    )

    view = open_text(ctx)
    change_text(view, String.replace(opened_text(view), "priority: 50", "priority: 51"))

    view |> form("#p0-test-editor-form") |> render_submit()

    assert stored(ctx).priority == 51
    assert stored(ctx).answer_over_pipeline == false
  end

  test "the save's check is marked on its line, and the change still goes in", ctx do
    view = open_text(ctx)
    text = opened_text(view)

    change_text(view, String.replace(text, "status_code: 200", "status_code: 99"))

    assert_push_event(view, "test_text:diagnostics", %{diagnostics: [diagnostic]})
    assert diagnostic.message =~ "status_code"
    assert text |> String.split("\n") |> Enum.at(diagnostic.line - 1) =~ "status_code"
    assert draft(ctx).document["status_code"] == 99
  end

  test "a save made elsewhere replaces the text", ctx do
    view = open_text(ctx)
    _text = opened_text(view)

    ctx.mock
    |> Ash.Changeset.for_update(:update, %{status_code: 202})
    |> Ash.update!(actor: ctx.ada, tenant: ctx.tenant.id)

    settle(ctx)

    assert_push_event(view, "test_text:set", %{id: "p0-test-text", text: text}, 1_000)
    assert text =~ "status_code: 202"
  end

  test "a member who may not change tests reads the text and changes nothing", ctx do
    viewer = MaskingFixtures.member(ctx.tenant, "log_viewer", %{name: "Lee"})
    conn = log_in_user(build_conn(), viewer)
    {:ok, view, _html} = live_test_editor(conn, "/tests/#{ctx.mock.id}/edit")
    view |> element("#p0-test-layout-text") |> render_click()

    assert has_element?(view, "#p0-test-text[data-read-only='true']")
    text = opened_text(view)

    change_text(view, String.replace(text, "status_code: 200", "status_code: 201"))

    refute_push_event(view, "test_text:diagnostics", %{}, 100)
    assert is_nil(draft(ctx)) or not draft(ctx).dirty
  end

  describe "the tabs" do
    defp run(ctx, result) do
      TestExecution
      |> Ash.Changeset.for_create(:create, %{
        tenant_id: ctx.tenant.id,
        test_id: ctx.mock.id,
        match_type: :conditions,
        execution_type: :mock,
        execution_result: result
      })
      |> Ash.create!(authorize?: false, tenant: ctx.tenant.id)
    end

    test "the layouts stay on every tab; the others replace the fields and keep the form", ctx do
      view = open(ctx)

      assert has_element?(view, "#p0-test-tab-configuration[aria-checked='true']")
      assert has_element?(view, "#p0-test-layout")

      view |> element("#p0-test-tab-executions") |> render_click()

      assert has_element?(view, "#p0-test-executions")
      assert has_element?(view, "#p0-test-editor-form")
      refute has_element?(view, "#p0-test-editor-fields")
      assert has_element?(view, "#p0-test-layout")
    end

    test "Executions lists the test's runs, each with its result in words", ctx do
      passed = run(ctx, :success)
      failed = run(ctx, :failure)

      view = open(ctx)
      view |> element("#p0-test-tab-executions") |> render_click()

      assert has_element?(view, "#p0-test-execution-#{passed.id}", "Passed")
      assert has_element?(view, "#p0-test-execution-#{failed.id}", "Failed")

      later = run(ctx, :error)
      refute has_element?(view, "#p0-test-execution-#{later.id}")

      view |> element("#p0-test-executions-reload") |> render_click()
      assert has_element?(view, "#p0-test-execution-#{later.id}", "Error")
    end

    test "a test that never ran says so", ctx do
      view = open(ctx)
      view |> element("#p0-test-tab-executions") |> render_click()
      assert has_element?(view, "#p0-test-executions-empty")
    end

    test "the list pages 20 rows, and the range narrows it", ctx do
      for _run <- 1..21, do: run(ctx, :success)

      view = open(ctx)
      view |> element("#p0-test-tab-executions") |> render_click()

      rows = "#p0-test-executions tbody tr"

      assert view |> render() |> LazyHTML.from_fragment() |> LazyHTML.query(rows) |> Enum.count() ==
               20

      view |> element("#p0-test-executions-pager button[phx-value-page='2']") |> render_click()

      assert view |> render() |> LazyHTML.from_fragment() |> LazyHTML.query(rows) |> Enum.count() ==
               1

      editor = with_target(view, "#p0-test-editor-component-#{ctx.mock.id}")

      render_click(editor, "test_executions_range", %{"time_range" => "custom"})
      assert has_element?(view, "#p0-test-executions-date-from")

      editor
      |> render_click("test_executions_dates", %{
        "date_from" => "2020-01-01T00:00",
        "date_to" => "2020-01-02T00:00"
      })

      assert has_element?(view, "#p0-test-executions-empty")
    end

    test "the tabs keep the tab in the address through the hook", ctx do
      view = open(ctx)

      assert has_element?(
               view,
               "#p0-test-mode[phx-hook='LayoutAddress'][data-param='test_tab'][data-event='test_tab']"
             )

      assert has_element?(view, "#p0-test-tab-history[data-layout='history']")
    end

    test "a change in the draft survives a trip through the other tabs", ctx do
      view = open_text(ctx)
      text = opened_text(view)
      change_text(view, String.replace(text, "status_code: 200", "status_code: 201"))

      view |> element("#p0-test-tab-executions") |> render_click()
      view |> element("#p0-test-tab-configuration") |> render_click()

      assert has_element?(view, "#p0-test-layout-text[aria-checked='true']")
      assert draft(ctx).document["status_code"] == 201
    end

    test "a member who only reads can open the tabs", ctx do
      viewer = MaskingFixtures.member(ctx.tenant, "log_viewer", %{name: "Lee"})

      {:ok, view, _html} =
        live_test_editor(log_in_user(build_conn(), viewer), "/tests/#{ctx.mock.id}/edit")

      view |> element("#p0-test-tab-executions") |> render_click()
      assert has_element?(view, "#p0-test-executions")
    end

    test "a new test has Configuration, the others disabled", ctx do
      {:ok, view, _html} = live_test_editor(ctx.conn, "/tests/new?type=mock")

      refute has_element?(view, "#p0-test-tab-configuration[disabled]")
      assert has_element?(view, "#p0-test-tab-executions[disabled]")
    end
  end

  describe "History" do
    setup ctx do
      for status <- [201, 202] do
        ctx.mock
        |> Ash.Changeset.for_update(:update, %{status_code: status})
        |> Ash.update!(actor: ctx.ada, tenant: ctx.tenant.id)
      end

      view = open_history(ctx)
      {:ok, view: view}
    end

    test "the versions page 20, ticks staying across pages", ctx do
      for status <- 300..320 do
        ctx.mock
        |> Ash.Changeset.for_update(:update, %{status_code: status})
        |> Ash.update!(actor: ctx.ada, tenant: ctx.tenant.id)
      end

      view = open_history(ctx)

      view |> element("#p0-test-history-compare-24") |> render_click()
      view |> element("#p0-test-history-pager button[phx-value-page='2']") |> render_click()
      refute has_element?(view, "#p0-test-history-pick-24")
      assert has_element?(view, "#p0-test-history-pick-1")

      view |> element("#p0-test-history-compare-1") |> render_click()
      assert has_element?(view, "#p0-test-history-changed", "status_code")
      assert has_element?(view, "#p0-test-history-diff", "status_code: 320")
    end

    test "shows the newest whole, and an old version read only", %{view: view} do
      assert has_element?(view, "#p0-test-history-text-code", "status_code: 202")
      assert has_element?(view, "#p0-test-history-text-code", "host_pattern: text.example.com")
      refute has_element?(view, "#p0-test-history-restore")

      view |> element("#p0-test-history-pick-1") |> render_click()

      assert has_element?(view, "#p0-test-history-text-code", "status_code: 200")
      assert has_element?(view, "#p0-test-history-text-code", "host_pattern: text.example.com")
      assert has_element?(view, "#p0-test-history-restore")
    end

    test "two ticked compare as whole tests, and a third replaces the first", %{view: view} do
      view |> element("#p0-test-history-compare-1") |> render_click()
      view |> element("#p0-test-history-compare-3") |> render_click()

      assert has_element?(view, "#p0-test-history-changed", "status_code")
      assert has_element?(view, "#p0-test-history-diff", "status_code: 200")
      assert has_element?(view, "#p0-test-history-diff", "status_code: 202")

      view |> element("#p0-test-history-compare-2") |> render_click()
      refute has_element?(view, "#p0-test-history-diff", "status_code: 200")
      assert has_element?(view, "#p0-test-history-diff", "status_code: 201")
    end

    test "a tick on a version that does not exist is dropped", %{view: view} do
      view |> element("#p0-test-history-compare-1") |> render_click()

      for revision <- ["999", "junk"] do
        view |> element("#p0-test-history-compare-3") |> render_click(%{"revision" => revision})
      end

      refute has_element?(view, "#p0-test-history-diff")
      view |> element("#p0-test-history-compare-3") |> render_click()
      assert has_element?(view, "#p0-test-history-diff", "status_code: 202")
    end

    test "Restore saves the whole version as a new one", %{view: view} = ctx do
      view |> element("#p0-test-history-pick-1") |> render_click()
      view |> element("#p0-test-history-restore") |> render_click()

      assert stored(ctx).status_code == 200
      assert stored(ctx).host_pattern == "text.example.com"
      assert has_element?(view, "#p0-test-history-pick-4")
      assert has_element?(view, "#p0-test-history-text-code", "status_code: 200")
    end

    test "a member who only reads sees versions and cannot restore", ctx do
      viewer = MaskingFixtures.member(ctx.tenant, "log_viewer", %{name: "Lee"})

      {:ok, view, _html} =
        live_test_editor(log_in_user(build_conn(), viewer), "/tests/#{ctx.mock.id}/edit")

      view |> element("#p0-test-tab-history") |> render_click()
      view |> element("#p0-test-history-pick-1") |> render_click()
      refute has_element?(view, "#p0-test-history-restore")

      view
      |> with_target("#p0-test-editor-component-#{ctx.mock.id}")
      |> render_click("test_history_restore", %{"revision" => "1"})

      assert stored(ctx).status_code == 202
    end
  end

  test "History: a masked value stays masked in an old version", ctx do
    # The tenant's mask lists, in this test's own settings cache instance,
    # which the page reads through `$callers`.
    :ok = SettingsCache.update_tenant_settings_sync(ctx.tenant.id, ctx.tenant)

    ctx.mock
    |> Ash.Changeset.for_update(:update, %{request_headers: %{"authorization" => "Bearer secret"}})
    |> Ash.update!(actor: ctx.ada, tenant: ctx.tenant.id)

    viewer = MaskingFixtures.member(ctx.tenant, "log_viewer", %{name: "Lee"})

    {:ok, view, _html} =
      live_test_editor(log_in_user(build_conn(), viewer), "/tests/#{ctx.mock.id}/edit")

    view |> element("#p0-test-tab-history") |> render_click()
    refute render(view) =~ "Bearer secret"
  end
end
