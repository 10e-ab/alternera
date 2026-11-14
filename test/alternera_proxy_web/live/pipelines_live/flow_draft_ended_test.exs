defmodule AlterneraProxyWeb.PipelinesLive.FlowDraftEndedTest do
  @moduledoc """
  A new pipeline's flow when someone else ends its draft (`Editing.EndedDrafts`):
  on the page and the Workbench's tab, shown or hidden, on the canvas and in
  Parallel, the flow follows a Create to the pipeline and leaves on a Discard,
  and the draft's key is never opened again as a blank draft.

  async: false — an editing session runs, registered by its draft's key.
  """

  use AlterneraProxyWeb.ConnCase, async: false
  import Phoenix.LiveViewTest
  import AlterneraProxy.TestHelpers

  alias AlterneraProxy.Editing.Session
  alias AlterneraProxy.Editing.Sessions
  alias AlterneraProxy.MaskingFixtures
  alias AlterneraProxy.Pipelines.Pipeline
  alias AlterneraProxyWeb.Workbench
  alias AlterneraProxyWeb.WorkbenchLive

  setup %{conn: conn} do
    tenant = create_tenant()
    admin = MaskingFixtures.member(tenant, "tenant_admin")
    {:ok, conn: log_in_user(conn, admin), tenant: tenant, admin: admin}
  end

  defp pipelines(tenant), do: Ash.read!(Pipeline, tenant: tenant.id, authorize?: false)

  # Client B: joined apart from the view, a colleague or the assistant.
  defp other_client(key, admin) do
    pid = Sessions.lookup(key)
    assert is_pid(pid)
    {:ok, client, _snapshot} = Session.join(pid, admin, mode: :edit)
    {pid, client}
  end

  defp other_creates(key, admin) do
    {pid, client} = other_client(key, admin)

    for {field, value} <- [{"name", "By B"}, {"host_pattern", "b.example.com"}] do
      {:ok, _rev} =
        Session.apply(pid, client, %{"type" => "set_meta", "field" => field, "value" => value})
    end

    # A new pipeline is created with a response source (`Kinds.Pipeline`).
    {:ok, _rev} =
      Session.apply(pid, client, %{
        "type" => "insert_node",
        "list" => "implementation",
        "index" => 0,
        "node" => %{"type" => "upstream", "id" => "upstream"}
      })

    assert {:ok, %{created: true, pipeline_id: id}} = Session.commit(pid, client)
    wait_down(pid)
    to_string(id)
  end

  defp other_discards(key, admin) do
    {pid, client} = other_client(key, admin)
    assert :ok = Session.discard(pid, client)
    wait_down(pid)
  end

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
    test "the canvas follows another client's Create, keeping its layout",
         %{conn: conn, tenant: tenant, admin: admin} do
      {:ok, view, _html} = live(conn, ~p"/pipelines/new/flow?pipeline_layout=vertical")
      render(view)

      id = other_creates(page_key(view), admin)

      {path, flash} = assert_redirect(view)
      assert path == "/pipelines/#{id}/flow?pipeline_layout=vertical"
      assert flash["info"] =~ "created by #{admin.name || admin.email}"
      assert [_one] = pipelines(tenant)
    end

    test "Parallel follows another client's Create, once",
         %{conn: conn, admin: admin} do
      {:ok, view, _html} = live(conn, ~p"/pipelines/new/flow?pipeline_layout=parallel")
      render(view)
      key = page_key(view)

      id = other_creates(key, admin)

      {path, flash} = assert_redirect(view)
      assert path == "/pipelines/#{id}/flow?pipeline_layout=parallel"
      assert flash["info"] =~ "created"
    end

    test "another client's Discard leaves for the list, saying so",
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

    test "the client's own Create says so once, naming nobody",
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
    setup do
      set_feature_flag(:workbench_enabled, true)
      :ok
    end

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

    test "the canvas follows another client's Create and names who",
         %{conn: conn, tenant: tenant, admin: admin} do
      {view, key, document_id, _flow} = new_tab(conn)

      id = other_creates(session_key(tenant, document_id), admin)
      render(view)
      render(view)

      assert "pipeline-flow:#{id}" in tab_keys(view)
      refute key in tab_keys(view)
      assert_push_event(view, "notification", %{message: message})
      assert message =~ "created by #{admin.name || admin.email}"

      tab = :sys.get_state(view.pid).socket.assigns.tabs.tabs |> Enum.find(&(&1.key =~ id))
      assert tab.state.editing?
      assert [_one] = pipelines(tenant)
    end

    test "Parallel follows another client's Create in Parallel, one notice",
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

    test "another client's Discard closes the tab, saying so",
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

      {:ok, _pid} = Sessions.open(session)
      id = other_creates(session, admin)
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
      {:ok, _pid} = Sessions.open(session)
      id = other_creates(session, admin)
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
      {:ok, _pid} = Sessions.open(session)
      other_discards(session, admin)
      show(view, key)

      refute key in tab_keys(view)
      assert_no_session(session)
    end

    test "a hidden editor tab shown again becomes the created pipeline's, or closes",
         %{conn: conn, tenant: tenant, admin: admin} do
      {:ok, view, _html} = live_isolated(conn, WorkbenchLive, session: %{})
      render_hook(view, "init", %{"url" => "http://localhost/pipelines", "stored" => nil})

      for ending <- [:created, :discarded] do
        render_hook(view, "open", %{"item" => "pipeline:new"})
        render(view)
        "pipeline:new:" <> uuid = key = Enum.find(tab_keys(view), &(&1 =~ "new:"))
        hide(view, tenant, admin, key)

        session = session_key(tenant, "new:" <> uuid)
        {:ok, _pid} = Sessions.open(session)

        if ending == :created do
          id = other_creates(session, admin)
          show(view, key)
          assert "pipeline:#{id}" in tab_keys(view)
        else
          other_discards(session, admin)
          show(view, key)
        end

        refute key in tab_keys(view)
        assert_no_session(session)
      end
    end

    test "a tab hidden past the idle timeout joins again, on a blank draft",
         %{conn: conn, tenant: tenant, admin: admin} do
      {view, key, document_id, flow} = new_tab(conn)
      hide(view, tenant, admin, key)
      session = session_key(tenant, document_id)

      wait_down(Sessions.lookup(session))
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

      info = %{outcome: :discarded, by: admin.name, client_id: "lv:gone"}
      session = session_key(tenant, document_id)
      send(view.pid, {:editing_observed_ended, session, info})
      send(view.pid, {:flow_draft_ended, session, info})
      assert render(view)
    end
  end
end
