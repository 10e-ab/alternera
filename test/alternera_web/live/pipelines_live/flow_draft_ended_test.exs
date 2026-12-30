defmodule AlterneraWeb.PipelinesLive.FlowDraftEndedTest do
  @moduledoc """
  A new pipeline's flow when someone else ends its draft (`Editing.EndedDrafts`):
  on the page and the Workbench's tab, shown or hidden, on the canvas and in
  Parallel, the flow follows a Create to the pipeline and leaves on a Discard,
  and the draft's key is never opened again as a blank draft.
  """

  use AlterneraWeb.ConnCase, async: true
  import Phoenix.LiveViewTest
  import Alternera.TestHelpers

  alias Alternera.Accounts.MemberName
  alias Alternera.Editing.Session
  alias Alternera.Editing.Sessions
  alias Alternera.MaskingFixtures
  alias Alternera.Pipelines.Pipeline
  alias AlterneraWeb.Workbench
  alias AlterneraWeb.WorkbenchLive

  setup %{conn: conn} do
    tenant = create_tenant()
    admin = MaskingFixtures.member(tenant, "tenant_admin")
    {:ok, conn: log_in_user(conn, admin), tenant: tenant, admin: admin}
  end

  defp pipelines(tenant), do: Ash.read!(Pipeline, tenant: tenant.id, authorize?: false)

  # Client B: joined apart from the view, a colleague or the assistant.
  # By default the view is in the session, so it must be running. With
  # `hidden: true` the view has left it, and a session no view is in stops
  # after `:editing_idle_ms` (100 ms in test), which a slow run can pass
  # before this join: `Sessions.open_and_join/4` opens it again (from its
  # stored draft) and joins anew.
  defp other_participant(key, admin, opts) do
    if Keyword.get(opts, :hidden, false) do
      {:ok, pid, participant, _snapshot} = Sessions.open_and_join(key, admin, mode: :edit)
      {pid, participant}
    else
      pid = Sessions.lookup(key)
      assert is_pid(pid) and Process.alive?(pid)
      {:ok, participant, _snapshot} = Session.join(pid, admin, mode: :edit)
      {pid, participant}
    end
  end

  defp other_creates(key, admin, opts \\ []) do
    {pid, participant} = other_participant(key, admin, opts)

    for {field, value} <- [{"name", "By B"}, {"host_pattern", "b.example.com"}] do
      {:ok, _rev} =
        Session.apply(pid, participant, %{
          "type" => "set_meta",
          "field" => field,
          "value" => value
        })
    end

    # A new pipeline is created with a response source (`Kinds.Pipeline`).
    {:ok, _rev} =
      Session.apply(pid, participant, %{
        "type" => "insert_node",
        "list" => "implementation",
        "index" => 0,
        "node" => %{"type" => "upstream", "id" => "upstream"}
      })

    assert {:ok, %{created: true, pipeline_id: id}} = Session.commit(pid, participant)
    wait_down(pid)
    to_string(id)
  end

  defp other_discards(key, admin, opts \\ []) do
    {pid, participant} = other_participant(key, admin, opts)
    assert :ok = Session.discard(pid, participant)
    wait_down(pid)
  end

  # A session already gone (the 100 ms idle timeout can run out before a
  # loaded run looks it up) is down: nil has nothing to wait for.
  defp wait_down(nil), do: :ok

  defp wait_down(pid) do
    ref = Process.monitor(pid)
    assert_receive {:DOWN, ^ref, :process, ^pid, _reason}, 2_000
  end

  # The registry forgets a stopped session a moment later.
  defp assert_no_session(key) do
    pid = Sessions.lookup(key)
    refute pid && Process.alive?(pid)
  end

  defp page_key(view), do: :sys.get_state(view.pid).socket.assigns.flow |> draft_key()

  defp draft_key(flow), do: Sessions.key(flow.tenant_id, :pipeline, flow.pipeline.id)

  defp set_name(view, flow, name) do
    view
    |> element("#{flow}-pipeline-form")
    |> render_change(%{"_target" => ["pipeline", "name"], "pipeline" => %{"name" => name}})
  end

  describe "on the page" do
    test "the canvas follows another participant's Create, keeping its layout",
         %{conn: conn, tenant: tenant, admin: admin} do
      {:ok, view, _html} = live(conn, ~p"/pipelines/new/flow?pipeline_layout=vertical")
      render(view)

      id = other_creates(page_key(view), admin)

      {path, flash} = assert_redirect(view)
      assert path == "/pipelines/#{id}/flow?pipeline_layout=vertical"
      assert flash["info"] =~ "created by #{MemberName.shown(admin)}"
      assert [_one] = pipelines(tenant)
    end

    test "Parallel follows another participant's Create, once",
         %{conn: conn, admin: admin} do
      {:ok, view, _html} = live(conn, ~p"/pipelines/new/flow?pipeline_layout=parallel")
      render(view)
      key = page_key(view)

      id = other_creates(key, admin)

      {path, flash} = assert_redirect(view)
      assert path == "/pipelines/#{id}/flow?pipeline_layout=parallel"
      assert flash["info"] =~ "created"
    end

    test "another participant's Discard leaves for the list, saying so",
         %{conn: conn, admin: admin} do
      {:ok, view, _html} = live(conn, ~p"/pipelines/new/flow")
      render(view)

      other_discards(page_key(view), admin)

      {path, flash} = assert_redirect(view)
      assert path == "/pipelines"
      assert flash["info"] =~ "discarded by"
    end

    test "an edit on a draft that ended unseen opens nothing and follows it",
         %{conn: conn, tenant: tenant, admin: admin} do
      {:ok, view, _html} = live(conn, ~p"/pipelines/new/flow")
      render(view)
      key = page_key(view)
      Session.unobserve(Sessions.lookup(key), view.pid)
      render(view)

      id = other_creates(key, admin)
      refute_redirected(view)

      view |> element("#pipeline-flow") |> render_hook("select_node", %{"path" => "pipeline"})
      set_name(view, "#pipeline-flow", "Late")

      assert {"/pipelines/" <> rest, _flash} = assert_redirect(view)
      assert rest =~ id
      assert_no_session(key)
      assert [_one] = pipelines(tenant)
    end

    test "the address of an ended draft does not open a blank one",
         %{conn: conn, admin: admin} do
      {:ok, view, _html} = live(conn, ~p"/pipelines/new/flow")
      render(view)
      {_tenant_id, :pipeline, document_id} = key = page_key(view)

      other_discards(key, admin)
      assert_redirect(view)

      assert {:error, {:live_redirect, %{to: "/pipelines", flash: flash}}} =
               live(conn, "/pipelines/#{document_id}/flow")

      assert flash["error"] =~ "discarded"
      assert_no_session(key)
    end

    test "the participant's own Create says so once, naming nobody",
         %{conn: conn, tenant: tenant} do
      {:ok, view, _html} = live(conn, ~p"/pipelines/new/flow?pipeline_layout=parallel")

      params = %{"pipeline" => %{"name" => "Mine", "host_pattern" => "mine.example.com"}}
      view |> form("#pipeline-editor-form", params) |> render_change()

      view
      |> element("#pipeline-add-step-implementation")
      |> render_change(%{
        "_target" => ["add_step", "implementation"],
        "add_step" => %{"implementation" => "upstream"}
      })

      view |> form("#pipeline-editor-form", params) |> render_submit()

      {_path, flash} = assert_redirect(view)
      assert flash["info"] =~ "Pipeline created."
      refute flash["info"] =~ "created by"
      assert [_one] = pipelines(tenant)
    end
  end

  describe "on the Workbench's tab" do
    defp new_tab(conn, url \\ "http://localhost/pipelines") do
      {:ok, view, _html} = live_isolated(conn, WorkbenchLive, session: %{})
      render_hook(view, "init", %{"url" => url, "stored" => nil})
      render_hook(view, "open", %{"item" => "pipeline-flow:new"})

      key = render(view) |> then(&Regex.run(~r/data-workbench-item="([^"]+)"/, &1)) |> Enum.at(1)
      assert "pipeline-flow:new:" <> document_id = key
      {view, key, "new:" <> document_id, "#" <> Workbench.item_dom_id(key) <> "-flow"}
    end

    defp session_key(tenant, document_id), do: Sessions.key(tenant.id, :pipeline, document_id)

    # A second tab selected, so the new pipeline's is not drawn any more.
    defp hide(view, tenant, admin, key) do
      stored =
        Pipeline
        |> Ash.Changeset.for_create(:create, %{
          tenant_id: tenant.id,
          name: "Other #{System.unique_integer([:positive])}",
          host_pattern: "other.example.com"
        })
        |> Ash.create!(actor: admin)

      render_hook(view, "open", %{"item" => "pipeline-flow:#{stored.id}"})
      refute has_element?(view, ~s|[data-workbench-item="#{key}"]|)
      stored
    end

    defp show(view, key) do
      render_hook(view, "select", %{"key" => key})
      render(view)
      render(view)
    end

    defp tab_keys(view),
      do: :sys.get_state(view.pid).socket.assigns.tabs.tabs |> Enum.map(& &1.key)

    # On the canvas too, where no editor is in the session: hidden, the tab
    # is the only way back to the draft (`:editing_idle_ms`, 100 ms here).
    test "a new pipeline drawn on the canvas keeps its draft while hidden",
         %{conn: conn, tenant: tenant} do
      {view, _key, document_id, flow} = new_tab(conn)
      session_key = session_key(tenant, document_id)

      view
      |> element(flow)
      |> render_hook("flow_add_at", %{"list" => "implementation", "index" => "0"})

      view |> element("#{flow}-add-upstream") |> render_click()
      _ = render(view)
      assert is_pid(Sessions.lookup(session_key))

      render_hook(view, "minimise", %{})
      Process.sleep(300)

      assert {:ok, %{dirty: true}} = Sessions.draft(session_key)
      render_hook(view, "restore", %{})
      _ = render(view)
      assert has_element?(view, ~s(#{flow} [data-flow-node="implementation/0"]))
    end

    test "the canvas follows another participant's Create and names who",
         %{conn: conn, tenant: tenant, admin: admin} do
      {view, key, document_id, _flow} = new_tab(conn)

      id = other_creates(session_key(tenant, document_id), admin)
      render(view)
      render(view)

      assert "pipeline-flow:#{id}" in tab_keys(view)
      refute key in tab_keys(view)
      assert_push_event(view, "notification", %{message: message})
      assert message =~ "created by #{MemberName.shown(admin)}"

      tab = :sys.get_state(view.pid).socket.assigns.tabs.tabs |> Enum.find(&(&1.key =~ id))
      assert tab.state.editing?
      assert [_one] = pipelines(tenant)
    end

    test "Parallel follows another participant's Create in Parallel, one notice",
         %{conn: conn, tenant: tenant, admin: admin} do
      {view, _key, document_id, _flow} =
        new_tab(conn, "http://localhost/pipelines?pipeline_layout=parallel")

      id = other_creates(session_key(tenant, document_id), admin)
      render(view)
      render(view)

      new_flow = "#" <> Workbench.item_dom_id("pipeline-flow:#{id}") <> "-flow"
      assert has_element?(view, "#{new_flow}[data-layout='parallel']")
      assert_push_event(view, "notification", %{message: _message})
      refute_push_event(view, "notification", %{message: _other}, 100)
    end

    test "another participant's Discard closes the tab, saying so",
         %{conn: conn, tenant: tenant, admin: admin} do
      {view, key, document_id, flow} = new_tab(conn)

      other_discards(session_key(tenant, document_id), admin)
      render(view)
      render(view)

      refute has_element?(view, flow)
      refute key in tab_keys(view)
      assert_push_event(view, "notification", %{message: message})
      assert message =~ "discarded by"
    end

    test "a hidden canvas shown again follows the Create; no second draft",
         %{conn: conn, tenant: tenant, admin: admin} do
      {view, key, document_id, _flow} = new_tab(conn)
      stored = hide(view, tenant, admin, key)
      session = session_key(tenant, document_id)

      id = other_creates(session, admin, hidden: true)
      show(view, key)

      assert "pipeline-flow:#{id}" in tab_keys(view)
      assert_no_session(session)
      assert Enum.sort([stored.id, id]) == pipelines(tenant) |> Enum.map(& &1.id) |> Enum.sort()
    end

    test "a hidden Parallel tab shown again does not reopen the created draft",
         %{conn: conn, tenant: tenant, admin: admin} do
      {view, key, document_id, _flow} =
        new_tab(conn, "http://localhost/pipelines?pipeline_layout=parallel")

      hide(view, tenant, admin, key)
      session = session_key(tenant, document_id)
      id = other_creates(session, admin, hidden: true)
      show(view, key)

      assert "pipeline-flow:#{id}" in tab_keys(view)
      refute key in tab_keys(view)
      assert_no_session(session)
      assert_push_event(view, "notification", %{message: message})
      assert message =~ "created by"
    end

    test "a hidden Parallel tab shown again closes on a Discard",
         %{conn: conn, tenant: tenant, admin: admin} do
      {view, key, document_id, _flow} =
        new_tab(conn, "http://localhost/pipelines?pipeline_layout=parallel")

      hide(view, tenant, admin, key)
      session = session_key(tenant, document_id)
      other_discards(session, admin, hidden: true)
      show(view, key)

      refute key in tab_keys(view)
      assert_no_session(session)
    end

    # The Workbench holds a hidden tab's session (`Session.hold/1`); here it
    # is made to let go, so the session idles out with its draft.
    test "a hidden tab whose session idled out joins again, on a blank draft",
         %{conn: conn, tenant: tenant, admin: admin} do
      {view, key, document_id, flow} = new_tab(conn)
      hide(view, tenant, admin, key)
      session = session_key(tenant, document_id)

      held = Sessions.lookup(session)
      GenServer.cast(held, {:release, view.pid})
      wait_down(held)
      show(view, key)

      assert key in tab_keys(view)
      assert has_element?(view, flow)
      pid = Sessions.lookup(session)
      assert is_pid(pid)
      # A new session: a blank pipeline's, with no step in any section.
      # (Its defaults match `Editing.Document.new/1`'s, so they cannot tell
      # a seeded draft from an unseeded one.)
      document = Session.snapshot(pid).document
      assert Enum.all?(~w(before implementation after on_error), &(document[&1] == []))
    end

    test "the own Create on the canvas makes one pipeline and no other's notice",
         %{conn: conn, tenant: tenant} do
      {view, _key, _document_id, flow} = new_tab(conn)

      view |> element(flow) |> render_hook("select_node", %{"path" => "pipeline"})
      set_name(view, flow, "Mine")
      view |> element(flow) |> render_hook("select_node", %{"path" => "match"})
      view |> element("#{flow}-match-host") |> render_change(%{"host_pattern" => "m.example.com"})

      view
      |> element(flow)
      |> render_hook("flow_add_at", %{"list" => "implementation", "index" => "0"})

      view |> element("#{flow}-add-upstream") |> render_click()
      view |> element("#{flow}-edit-save") |> render_click()
      render(view)
      render(view)

      assert [created] = pipelines(tenant)
      assert "pipeline-flow:#{created.id}" in tab_keys(view)
      refute_push_event(view, "notification", %{message: _message}, 100)
    end

    test "the ending of a draft whose tab is closed is dropped",
         %{conn: conn, tenant: tenant, admin: admin} do
      {view, key, document_id, _flow} = new_tab(conn)
      render_hook(view, "close", %{"key" => key})
      render(view)
      refute key in tab_keys(view)

      info = %{outcome: :discarded, by: admin.name, participant_id: "lv:gone"}
      session = session_key(tenant, document_id)
      send(view.pid, {:editing_observed_ended, session, info})
      send(view.pid, {:flow_draft_ended, session, info})
      assert render(view)
    end
  end
end
