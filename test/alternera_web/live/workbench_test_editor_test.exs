defmodule AlterneraWeb.WorkbenchTestEditorTest do
  @moduledoc """
  The test editor as a Workbench item (step 3 of `docs/design/WORKBENCH_DESIGN.md`,
  `Workbench.TestEditorItem`) in isolation: saved and new tests as tabs,
  the close question on a draft with unsaved changes and each of its
  answers, Close all stopping at the first such tab, saving (kept open,
  closed, a new test re-keyed in place), the editing session joined while
  the tab is drawn and left when it is not, and a reload.

  As in `workbench_live_test.exs`, the hook's events are pushed with
  `render_hook/3`.
  """

  # Each test's editing sessions are keyed by its own tenant and stopped
  # when it exits, so the application's registry and supervisor are
  # shared without one test seeing another's.
  use AlterneraWeb.ConnCase, async: true
  import ExUnit.CaptureLog
  import Phoenix.LiveViewTest
  import Alternera.TestHelpers
  import Alternera.ListFixtures, only: [create_http_exchange: 2]
  import Alternera.LogLevelHelpers, only: [raise_module_level: 2]

  alias Alternera.Editing.EndedDrafts
  alias Alternera.Editing.Session
  alias Alternera.Editing.Sessions
  alias Alternera.MaskingFixtures
  alias Alternera.Testing.Test
  alias AlterneraWeb.Workbench.Saved
  alias AlterneraWeb.WorkbenchLive

  setup %{conn: conn} do
    # What does not open or restore is logged at warning and info level.
    raise_module_level(WorkbenchLive, :info)

    tenant = create_tenant(%{name: "WB editor #{System.unique_integer([:positive])}"})
    ada = MaskingFixtures.member(tenant, "tenant_admin", %{name: "Ada"})
    [one, two, three] = for name <- ["One", "Two", "Three"], do: create_mock(tenant, name)

    on_exit(fn -> stop_sessions(tenant) end)

    {:ok,
     conn: log_in_user(conn, ada), ada: ada, tenant: tenant, one: one, two: two, three: three}
  end

  defp create_mock(tenant, name) do
    Test
    |> Ash.Changeset.for_create(:create, %{
      tenant_id: tenant.id,
      name: "#{name} #{System.unique_integer([:positive])}",
      type: :mock,
      enabled: true,
      priority: 50,
      status_code: 200,
      host_pattern: "#{String.downcase(name)}.example.com",
      response_headers: %{"content-type" => "application/json"},
      response_text_body: ~s({"ok":true}),
      conditions: %{"0" => %{"type" => "method", "operator" => "equals", "value" => "GET"}}
    })
    |> Ash.create!(authorize?: false, tenant: tenant.id)
  end

  defp stop_sessions(tenant) do
    for {{tenant_id, _kind, _id}, pid} <-
          Registry.select(Alternera.Editing.SessionRegistry, [
            {{:"$1", :"$2", :_}, [], [{{:"$1", :"$2"}}]}
          ]),
        tenant_id == tenant.id,
        do: DynamicSupervisor.terminate_child(Alternera.Editing.SessionSupervisor, pid)
  end

  defp mount_workbench(conn) do
    {:ok, view, _html} = live_isolated(conn, WorkbenchLive, session: %{})
    render_hook(view, "init", %{"url" => "http://localhost/tests", "stored" => nil})
    view
  end

  defp open(view, key), do: render_hook(view, "open", %{"item" => key})
  defp open_test(view, test), do: open(view, "test:" <> test.id)

  defp tab_keys(view) do
    view
    |> render()
    |> LazyHTML.from_fragment()
    |> LazyHTML.query("#workbench-tabs [data-workbench-tab]")
    |> LazyHTML.attribute("data-workbench-tab")
  end

  defp selected_key(view) do
    view
    |> render()
    |> LazyHTML.from_fragment()
    |> LazyHTML.query("#workbench-tabs [data-selected='true']")
    |> LazyHTML.attribute("data-workbench-tab")
    |> List.first()
  end

  defp tab_title(view, key) do
    view
    |> render()
    |> LazyHTML.from_fragment()
    |> LazyHTML.query(
      ~s(#workbench-tabs [data-workbench-tab="#{key}"] button[phx-click="select"])
    )
    |> LazyHTML.attribute("title")
    |> List.first()
  end

  defp select_tab(view, key),
    do: render_click(view, "select", %{"key" => key})

  defp type_name(view, name) do
    view
    |> form("#p0-test-editor-form", %{"test" => %{"name" => name}})
    |> render_change()
  end

  defp session_key(tenant, "test:new:" <> uuid),
    do: Sessions.key(tenant.id, :test, "new:" <> uuid)

  defp session_key(tenant, "test:" <> id), do: Sessions.key(tenant.id, :test, id)

  defp participants(tenant, key) do
    ask_session(tenant, key, [], &Session.snapshot(&1).participants)
  end

  # What `ask` gets from the tab's session, `none` when it has none. One that
  # nobody is in any more stops after `:editing_idle_ms` (100 ms in tests), so
  # it can end between the lookup and the call; one that crashed still fails.
  defp ask_session(tenant, key, none, ask) do
    case Sessions.lookup(session_key(tenant, key)) do
      nil -> none
      pid -> ask.(pid)
    end
  catch
    :exit, {reason, _call} when reason in [:noproc, :normal] -> none
  end

  defp draft(tenant, key) do
    {:ok, draft} = Sessions.draft(session_key(tenant, key))
    draft
  end

  # The session has applied what the editor sent, and the Workbench has
  # handled what the editor told it.
  defp settle(view, tenant, key) do
    _ = ask_session(tenant, key, nil, &:sys.get_state/1)
    _ = render(view)
    :ok
  end

  defp stored(ctx, test), do: Ash.get!(Test, test.id, authorize?: false, tenant: ctx.tenant.id)

  describe "opening" do
    test "a saved test opens with its title and its editor", %{conn: conn} = ctx do
      view = mount_workbench(conn)
      open_test(view, ctx.one)

      key = "test:" <> ctx.one.id
      assert tab_keys(view) == [key]
      assert tab_title(view, key) == "Edit · " <> ctx.one.name
      assert has_element?(view, "#workbench-item-test-#{ctx.one.id} #p0-test-editor-form")
      assert has_element?(view, "#wb-test-editor-save")
      assert has_element?(view, "#workbench-close")
    end

    # An editor starts where the work grows: its frame is pinned from the
    # first tab, not centred as a lone viewer is.
    test "an editor's tab pins the frame on its own", %{conn: conn} = ctx do
      view = mount_workbench(conn)
      open_test(view, ctx.one)

      assert has_element?(view, "#workbench[data-pinned='true']")
      assert has_element?(view, "#workbench-modal-row[data-modal-pinned]")
      # At the top of the window, not at a viewer's corner.
      assert has_element?(view, "#workbench[data-pin-at-top='true']")
    end

    test "a new test opens as test:new:<uuid>, titled New test", %{conn: conn} do
      view = mount_workbench(conn)
      open(view, "test:new?type=spy")

      assert [key] = tab_keys(view)
      assert key =~ ~r/^test:new:[0-9a-f-]{36}$/
      assert tab_title(view, key) == "New test"
      assert has_element?(view, "#p0-test-editor-form")

      # The same seed again is the same tab; another seed is another.
      open(view, "test:new?type=spy")
      assert tab_keys(view) == [key]
      open(view, "test:new?type=mock")
      assert [^key, _other] = tab_keys(view)
    end

    test "a new test from an exchange is seeded from it", %{conn: conn} = ctx do
      exchange =
        create_http_exchange(ctx.tenant, %{
          url: "https://seeded.example.test/orders/7",
          response_storage_type: :inline_text,
          response_text_body: ~s({"order": 7}),
          response_body_size: 12,
          response_content_type: "application/json"
        })

      view = mount_workbench(conn)
      open(view, "test:new?type=mock&from_exchange=#{exchange.id}")

      assert [_key] = tab_keys(view)
      assert render(view) =~ "seeded.example.test"
      refute has_element?(view, "#p0-wb-test-editor-notice")
    end

    test "a seed the exchange cannot give opens a blank test and says why", %{conn: conn} do
      view = mount_workbench(conn)

      capture_log(fn ->
        open(view, "test:new?type=mock&from_exchange=#{Ecto.UUID.generate()}")
      end)

      assert [_key] = tab_keys(view)
      assert has_element?(view, "#p0-wb-test-editor-notice", "Request not found.")
    end

    test "a member who may not create tests gets no new test", %{conn: conn} = ctx do
      viewer = MaskingFixtures.member(ctx.tenant, "log_viewer")
      view = mount_workbench(log_in_user(conn, viewer))

      log = capture_log(fn -> open(view, "test:new?type=mock") end)

      assert log =~ ~s(Could not open "test:new?type=mock")
      assert tab_keys(view) == []
    end
  end

  describe "closing" do
    test "a clean editor closes at once", %{conn: conn} = ctx do
      view = mount_workbench(conn)
      open_test(view, ctx.one)

      view |> element("#workbench-close") |> render_click()
      assert tab_keys(view) == []
    end

    test "Close, × and Escape on unsaved changes ask; Keep editing stays", %{conn: conn} = ctx do
      view = mount_workbench(conn)
      open_test(view, ctx.one)
      key = "test:" <> ctx.one.id
      type_name(view, "Unsaved")
      settle(view, ctx.tenant, key)

      ask = fn ->
        assert has_element?(view, "#wb-test-editor-close-warning", "unsaved changes")
        assert has_element?(view, "#wb-test-editor-close-keep", "Close and keep the draft")
        assert has_element?(view, "#wb-test-editor-close-discard", "Discard and close")
        assert has_element?(view, "#wb-test-editor-close-save", "Save and close")
        refute has_element?(view, "#workbench-close")
        refute has_element?(view, "#wb-test-editor-save")
        assert tab_keys(view) == [key]

        view |> element("#wb-test-editor-close-stay") |> render_click()
        refute has_element?(view, "#wb-test-editor-close-warning")
        assert has_element?(view, "#workbench-close")
      end

      view |> element("#workbench-close") |> render_click()
      ask.()

      view |> element("#workbench-tab-0-close") |> render_click()
      ask.()
    end

    test "Discard and close closes the tab and drops the draft", %{conn: conn} = ctx do
      view = mount_workbench(conn)
      open_test(view, ctx.one)
      key = "test:" <> ctx.one.id
      type_name(view, "Thrown away")
      settle(view, ctx.tenant, key)

      view |> element("#workbench-close") |> render_click()
      view |> element("#wb-test-editor-close-discard") |> render_click()

      assert_push_event(view, "notification", %{message: "Unsaved changes discarded"})
      assert tab_keys(view) == []
      refute draft(ctx.tenant, key).dirty
      assert stored(ctx, ctx.one).name == ctx.one.name
    end

    test "Close and keep the draft closes the tab and keeps the draft", %{conn: conn} = ctx do
      view = mount_workbench(conn)
      open_test(view, ctx.one)
      key = "test:" <> ctx.one.id
      type_name(view, "Kept for later")
      settle(view, ctx.tenant, key)

      view |> element("#workbench-tab-0-close") |> render_click()
      view |> element("#wb-test-editor-close-keep") |> render_click()

      assert tab_keys(view) == []
      assert draft(ctx.tenant, key).dirty
      assert draft(ctx.tenant, key).document["name"] == "Kept for later"
      assert participants(ctx.tenant, key) == []
    end

    test "Save and close saves and closes the tab, the neighbour selected", %{conn: conn} = ctx do
      view = mount_workbench(conn)
      open_test(view, ctx.two)
      select_tab(view, "test:" <> ctx.two.id)
      open_test(view, ctx.one)
      key = "test:" <> ctx.one.id
      type_name(view, "Saved on the way out")
      settle(view, ctx.tenant, key)

      view |> element("#workbench-close") |> render_click()

      assert has_element?(
               view,
               "#wb-test-editor-close-save[type='submit'][form='p0-test-editor-form'][name='close'][value='true']"
             )

      view |> form("#p0-test-editor-form") |> render_submit(%{"close" => "true"})

      assert_push_event(view, "notification", %{message: "Test updated successfully"})
      assert stored(ctx, ctx.one).name == "Saved on the way out"
      assert tab_keys(view) == ["test:" <> ctx.two.id]
      assert selected_key(view) == "test:" <> ctx.two.id
    end

    test "a new test's question has no draft to keep", %{conn: conn} = ctx do
      view = mount_workbench(conn)
      open(view, "test:new?type=mock")
      [key] = tab_keys(view)
      type_name(view, "Never saved")
      settle(view, ctx.tenant, key)

      view |> element("#workbench-close") |> render_click()

      assert has_element?(
               view,
               "#wb-test-editor-close-warning",
               "This test is not saved yet. Save it, or discard it."
             )

      refute has_element?(view, "#wb-test-editor-close-keep")

      view |> element("#wb-test-editor-close-discard") |> render_click()
      assert tab_keys(view) == []
      assert draft(ctx.tenant, key) == nil
    end

    test "a switch of Workbench leaves a saved test's draft, and asks about a new test",
         %{conn: conn} = ctx do
      Alternera.ScopedEnv.put_test_override(:editing_idle_ms, 60_000)
      {:ok, erp} = Saved.create(ctx.ada, ctx.tenant.id, "erp", %{})
      # `init` shows the latest named Workbench: erp.
      view = mount_workbench(conn)
      open_test(view, ctx.one)
      key = "test:" <> ctx.one.id
      type_name(view, "Kept through a switch")
      settle(view, ctx.tenant, key)

      render_hook(view, "switch", %{"id" => "scratch"})
      assert has_element?(view, "#workbench-state[data-name='Workbench']")
      assert draft(ctx.tenant, key).dirty

      open(view, "test:new?type=mock")
      [new_key] = tab_keys(view)
      type_name(view, "New, not saved")
      settle(view, ctx.tenant, new_key)

      render_hook(view, "switch", %{"id" => erp.id})
      assert has_element?(view, "#workbench-state[data-name='Workbench']")
      assert has_element?(view, "#wb-test-editor-close-warning")
    end

    test "Close all closes the clean tabs before the first dirty one and stops there",
         %{conn: conn} = ctx do
      view = mount_workbench(conn)
      [one, two, three] = for t <- [ctx.one, ctx.two, ctx.three], do: "test:" <> t.id

      open(view, one)
      open(view, two)
      type_name(view, "Two, unsaved")
      settle(view, ctx.tenant, two)
      open(view, three)
      assert selected_key(view) == three

      view |> element("#workbench-close-all") |> render_click()
      settle(view, ctx.tenant, two)

      assert tab_keys(view) == [two, three]
      assert selected_key(view) == two
      assert has_element?(view, "#wb-test-editor-close-warning")

      view |> element("#wb-test-editor-close-keep") |> render_click()
      assert tab_keys(view) == [three]
    end
  end

  describe "saving" do
    test "Save keeps the tab and retitles it", %{conn: conn} = ctx do
      view = mount_workbench(conn)
      open_test(view, ctx.one)
      key = "test:" <> ctx.one.id
      type_name(view, "Renamed")

      view |> form("#p0-test-editor-form") |> render_submit()

      assert_push_event(view, "notification", %{message: "Test updated successfully"})
      assert stored(ctx, ctx.one).name == "Renamed"
      assert tab_keys(view) == [key]
      assert tab_title(view, key) == "Edit · Renamed"
      assert has_element?(view, "#p0-test-editor-form")
    end

    test "a new test saved and kept open becomes test:<id> in place", %{conn: conn} = ctx do
      view = mount_workbench(conn)
      one = "test:" <> ctx.one.id
      two = "test:" <> ctx.two.id
      open(view, one)
      open(view, two)
      select_tab(view, one)
      open(view, "test:new?type=mock")
      assert [^one, new_key, ^two] = tab_keys(view)

      view
      |> form("#p0-test-editor-form", %{"test" => %{"name" => "Brand new mock"}})
      |> render_submit()

      assert_push_event(view, "notification", %{message: "Test created successfully"})
      assert [^one, saved_key, ^two] = tab_keys(view)
      assert "test:" <> id = saved_key
      refute saved_key == new_key
      assert selected_key(view) == saved_key
      assert tab_title(view, saved_key) == "Edit · Brand new mock"
      assert Ash.get!(Test, id, authorize?: false, tenant: ctx.tenant.id).name == "Brand new mock"

      settle(view, ctx.tenant, saved_key)
      assert has_element?(view, "#workbench-item-test-#{id} #p0-test-editor-form")
      assert [_] = participants(ctx.tenant, saved_key)
    end
  end

  describe "the editing session" do
    test "is joined while the tab is drawn and left on a switch; the draft stays",
         %{conn: conn} = ctx do
      view = mount_workbench(conn)
      one = "test:" <> ctx.one.id
      open(view, one)
      settle(view, ctx.tenant, one)
      assert [_] = participants(ctx.tenant, one)

      type_name(view, "Draft across a switch")
      settle(view, ctx.tenant, one)

      # Switching away asks nothing.
      open_test(view, ctx.two)
      settle(view, ctx.tenant, one)
      assert tab_keys(view) == [one, "test:" <> ctx.two.id]
      refute has_element?(view, "#wb-test-editor-close-warning")
      assert participants(ctx.tenant, one) == []
      assert [_] = participants(ctx.tenant, "test:" <> ctx.two.id)
      assert draft(ctx.tenant, one).dirty

      select_tab(view, one)
      settle(view, ctx.tenant, one)
      assert [_] = participants(ctx.tenant, one)
      assert participants(ctx.tenant, "test:" <> ctx.two.id) == []
      assert view |> element("#p0-test_name") |> render() =~ "Draft across a switch"
    end

    test "a new test's draft stays across a switch", %{conn: conn} = ctx do
      # A session stops `:editing_idle_ms` (100 ms in tests) after its last
      # participant leaves, and a new test's draft goes with it: on a busy machine
      # the switch back came later than that.
      Alternera.ScopedEnv.put_test_override(:editing_idle_ms, 60_000)
      view = mount_workbench(conn)
      open(view, "test:new?type=mock")
      [key] = tab_keys(view)
      type_name(view, "New, kept")
      settle(view, ctx.tenant, key)

      open_test(view, ctx.one)
      settle(view, ctx.tenant, key)
      assert participants(ctx.tenant, key) == []

      select_tab(view, key)
      settle(view, ctx.tenant, key)
      assert [_] = participants(ctx.tenant, key)
      assert view |> element("#p0-test_name") |> render() =~ "New, kept"
    end

    # The session idles out 100 ms after its last participant left (ten
    # minutes outside tests), and would take a new test's draft with it.
    test "a new test's draft outlasts the idle time while its tab is hidden or set aside",
         %{conn: conn} = ctx do
      other = create_tenant()
      create_membership(ctx.ada, other)
      view = mount_workbench(conn)
      open(view, "test:new?type=mock")
      [key] = tab_keys(view)
      type_name(view, "New, kept")
      settle(view, ctx.tenant, key)

      render_hook(view, "minimise", %{})
      Process.sleep(300)
      assert draft(ctx.tenant, key).dirty

      for tenant <- [other, ctx.tenant] do
        render_hook(view, "page", %{"url" => "http://localhost/tests?tenant_id=#{tenant.id}"})
        Process.sleep(300)
        assert draft(ctx.tenant, key).dirty
      end

      render_hook(view, "restore", %{})
      settle(view, ctx.tenant, key)
      assert view |> element("#p0-test_name") |> render() =~ "New, kept"
    end

    # Closed, a new test's tab no longer keeps its session open: the session
    # idles out again (100 ms in tests) and takes the draft along.
    test "a closed tab lets go of its new test's session", %{conn: conn} = ctx do
      view = mount_workbench(conn)
      open(view, "test:new?type=mock")
      [key] = tab_keys(view)
      settle(view, ctx.tenant, key)
      render_hook(view, "minimise", %{})
      pid = Sessions.lookup(session_key(ctx.tenant, key))
      assert is_pid(pid)
      ref = Process.monitor(pid)

      render_hook(view, "close", %{"key" => key})
      assert tab_keys(view) == []
      assert_receive {:DOWN, ^ref, :process, _pid, :normal}, 2_000
    end

    # An assistant turn reads clean tabs again; the drawn editor stays in its
    # session and does not say so again.
    test "stays the tab's after an assistant write, so a switch asks nothing",
         %{conn: conn} = ctx do
      {:ok, _erp} = Saved.create(ctx.ada, ctx.tenant.id, "erp", %{})
      view = mount_workbench(conn)
      open_test(view, ctx.one)
      key = "test:" <> ctx.one.id
      settle(view, ctx.tenant, key)

      send(view.pid, {:assistant_wrote, ctx.tenant.id})
      settle(view, ctx.tenant, key)
      type_name(view, "After the assistant")
      settle(view, ctx.tenant, key)

      render_hook(view, "switch", %{"id" => "scratch"})
      assert has_element?(view, "#workbench-state[data-name='Workbench']")
      assert draft(ctx.tenant, key).dirty
      # The participant left with the tab, not a second one behind it.
      assert participants(ctx.tenant, key) == []
    end

    test "a saved test edited without a session after it was hidden asks before a switch",
         %{conn: conn} = ctx do
      {:ok, _erp} = Saved.create(ctx.ada, ctx.tenant.id, "erp", %{})
      view = mount_workbench(conn)
      open_test(view, ctx.one)
      key = "test:" <> ctx.one.id
      settle(view, ctx.tenant, key)
      render_hook(view, "minimise", %{})

      ExUnit.CaptureLog.capture_log(fn ->
        # No session can be opened for it any more.
        :ok = EndedDrafts.put(session_key(ctx.tenant, key), %{how: :discarded})
        render_hook(view, "restore", %{})
        settle(view, ctx.tenant, key)
        type_name(view, "In no draft")
        # A key pressed marks the editor changed, session or not.
        view |> element("#p0-test-editor-form") |> render_hook("test_touched", %{})
        settle(view, ctx.tenant, key)
      end)

      render_hook(view, "switch", %{"id" => "scratch"})
      assert has_element?(view, "#workbench-state[data-name='erp']")
      assert has_element?(view, "#wb-test-editor-close-warning")
    end

    test "is left when the tab closes and when the Workbench minimises", %{conn: conn} = ctx do
      view = mount_workbench(conn)
      one = "test:" <> ctx.one.id
      open(view, one)
      settle(view, ctx.tenant, one)
      assert [_] = participants(ctx.tenant, one)

      view |> element("#workbench-minimise") |> render_click()
      settle(view, ctx.tenant, one)
      assert participants(ctx.tenant, one) == []

      render_click(view, "restore", %{})
      settle(view, ctx.tenant, one)
      assert [_] = participants(ctx.tenant, one)

      view |> element("#workbench-close") |> render_click()
      settle(view, ctx.tenant, one)
      assert participants(ctx.tenant, one) == []
    end
  end

  describe "a reload" do
    test "restores a saved test's tab and a new test's while its draft is there; drops one whose draft is gone",
         %{conn: conn} = ctx do
      first = mount_workbench(conn)
      open(first, "test:new?type=spy")
      [new_key] = tab_keys(first)
      type_name(first, "Survives a reload")
      settle(first, ctx.tenant, new_key)

      gone = "test:new:" <> Ecto.UUID.generate()
      one = "test:" <> ctx.one.id

      {:ok, view, _html} = live_isolated(conn, WorkbenchLive, session: %{})

      log =
        capture_log(fn ->
          render_hook(view, "init", %{
            "url" => "http://localhost/tests",
            "stored" => %{
              "items" => [
                %{"key" => one, "tenant_id" => ctx.tenant.id},
                %{"key" => new_key, "tenant_id" => ctx.tenant.id},
                %{"key" => gone, "tenant_id" => ctx.tenant.id}
              ],
              "selected" => new_key,
              "minimised" => false
            }
          })
        end)

      assert log =~ ~s(Not restoring "#{gone}": its draft is gone)
      assert tab_keys(view) == [one, new_key]
      assert selected_key(view) == new_key
      assert tab_title(view, new_key) == "New test"
      settle(view, ctx.tenant, new_key)
      assert view |> element("#p0-test_name") |> render() =~ "Survives a reload"
    end
  end
end
