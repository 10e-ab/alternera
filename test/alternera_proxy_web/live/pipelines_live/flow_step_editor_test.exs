defmodule AlterneraProxyWeb.PipelinesLive.FlowStepEditorTest do
  @moduledoc """
  A step's configuration in the flow view's details
  (`PipelinesLive.FlowStepEditor`): the plugin's own step editor, locked
  until Edit; Save writes the step to the pipeline, refused when the
  pipeline changed since the flow read it, or, with the pipeline's draft
  open in the user's editor, puts the change in that draft; the flow then
  draws the draft.

  async: false — the draft cases run an editing session, registered by its
  pipeline's key, and some set the application-wide `flow_follow_draft_ms`.
  """

  use AlterneraProxyWeb.ConnCase, async: false
  import Phoenix.LiveViewTest
  import AlterneraProxy.TestHelpers

  alias AlterneraProxy.Editing.Session
  alias AlterneraProxy.Editing.Sessions
  alias AlterneraProxy.Pipelines.Pipeline

  @deny %{"id" => "deny", "plugin" => "fail", "settings" => %{"type" => "failed"}}

  setup %{conn: conn} do
    tenant = create_tenant()

    user =
      create_user(%{
        email: "flow-step-#{System.unique_integer([:positive])}@example.com",
        current_tenant_id: tenant.id,
        role: :tenant_admin
      })

    pipeline =
      Pipeline
      |> Ash.Changeset.for_create(
        :create,
        %{
          tenant_id: tenant.id,
          name: "Step edit #{System.unique_integer([:positive])}",
          host_pattern: "step-edit-#{tenant.id}.example.com",
          priority: 50,
          before: [@deny],
          implementation: [%{"id" => "upstream", "plugin" => "upstream"}]
        },
        authorize?: false,
        tenant: tenant.id
      )
      |> Ash.create!(tenant: tenant.id)

    key = Sessions.key(tenant.id, :pipeline, pipeline.id)

    on_exit(fn ->
      if pid = Sessions.lookup(key),
        do: DynamicSupervisor.terminate_child(AlterneraProxy.Editing.SessionSupervisor, pid)
    end)

    {:ok, conn: log_in_user(conn, user), user: user, tenant: tenant, pipeline: pipeline, key: key}
  end

  @editor "#pipeline-flow-step-editor"
  # The Fail editor's Type field, under the host's first generation.
  @type_field "pipeline-flow-step-editor-1-type"

  defp open_deny(conn, pipeline) do
    {:ok, view, _html} = live(conn, ~p"/pipelines/#{pipeline}/flow")
    render_hook(view, "select_node", %{"path" => "before/0"})
    view
  end

  defp type(view, value) do
    view
    |> element("##{@type_field}")
    |> render_change(%{"_target" => [@type_field], @type_field => value})
  end

  # The flow draws a draft's changes a moment after they stop coming
  # (`FlowState.schedule_follow/2`): wait that moment out.
  defp settle(pid) do
    _ = :sys.get_state(pid)
    Process.sleep(Application.get_env(:alternera_proxy, :flow_follow_draft_ms) + 30)
    _ = :sys.get_state(pid)
  end

  defp count_queries(pid, source, fun) do
    test_pid = self()
    handler = "flow-query-count-#{System.unique_integer([:positive])}"

    :telemetry.attach(
      handler,
      [:alternera_proxy, :repo, :query],
      fn _event, _measurements, metadata, _config ->
        if self() == pid and metadata[:source] == source, do: send(test_pid, {:counted, handler})
      end,
      nil
    )

    try do
      fun.()
      count_received(handler, 0)
    after
      :telemetry.detach(handler)
    end
  end

  defp count_received(handler, n) do
    receive do
      {:counted, ^handler} -> count_received(handler, n + 1)
    after
      50 -> n
    end
  end

  defp stored_type(tenant, pipeline) do
    Pipeline
    |> Ash.get!(pipeline.id, tenant: tenant.id, authorize?: false)
    |> Map.fetch!(:before)
    |> hd()
    |> get_in(["settings", "type"])
  end

  test "shows the plugin's editor locked, with Edit", %{conn: conn, pipeline: pipeline} do
    view = open_deny(conn, pipeline)

    assert has_element?(view, "#{@editor} [data-locked='true'] ##{@type_field}")
    assert has_element?(view, "#pipeline-flow-details-edit-inline", "Edit inline")
    refute has_element?(view, "#{@editor}-save")
    assert has_element?(view, "#pipeline-flow-details-edit", "Open in editor")
  end

  test "Edit, a change and Save write the step to the pipeline", %{
    conn: conn,
    tenant: tenant,
    pipeline: pipeline
  } do
    view = open_deny(conn, pipeline)
    view |> element("#pipeline-flow-details-edit-inline") |> render_click()
    assert has_element?(view, "#{@editor} [data-locked='false']")

    type(view, "denied")
    view |> element("#{@editor}-save") |> render_click()

    assert stored_type(tenant, pipeline) == "denied"
    assert has_element?(view, "#{@editor}-message", "Saved.")
    assert has_element?(view, "#{@editor} [data-locked='true']")
  end

  test "Cancel drops the change", %{conn: conn, tenant: tenant, pipeline: pipeline} do
    view = open_deny(conn, pipeline)
    view |> element("#pipeline-flow-details-edit-inline") |> render_click()
    type(view, "denied")
    view |> element("#{@editor}-cancel") |> render_click()

    assert stored_type(tenant, pipeline) == "failed"
    assert has_element?(view, "#{@editor} [data-locked='true']")
  end

  test "a step changed by someone else while it is edited is not overwritten", %{
    conn: conn,
    tenant: tenant,
    pipeline: pipeline
  } do
    view = open_deny(conn, pipeline)
    view |> element("#pipeline-flow-details-edit-inline") |> render_click()
    type(view, "denied")

    pipeline
    |> Ash.Changeset.for_update(
      :update,
      %{before: [put_in(@deny, ["settings", "type"], "theirs")]},
      authorize?: false,
      tenant: tenant.id
    )
    |> Ash.update!(tenant: tenant.id)

    # The page redraws on the save, as the tenant's topic announces it.
    send(view.pid, {:pipeline_changed, tenant.id, pipeline.id, %{}})
    view |> element("#{@editor}-save") |> render_click()

    assert stored_type(tenant, pipeline) == "theirs"
    assert has_element?(view, "#{@editor}-message", "Someone changed this step")
  end

  test "another part of the pipeline changed meanwhile: the step still saves", %{
    conn: conn,
    tenant: tenant,
    pipeline: pipeline
  } do
    view = open_deny(conn, pipeline)
    view |> element("#pipeline-flow-details-edit-inline") |> render_click()
    type(view, "denied")

    pipeline
    |> Ash.Changeset.for_update(:update, %{priority: 60}, authorize?: false, tenant: tenant.id)
    |> Ash.update!(tenant: tenant.id)

    send(view.pid, {:pipeline_changed, tenant.id, pipeline.id, %{}})
    view |> element("#{@editor}-save") |> render_click()

    saved = Ash.get!(Pipeline, pipeline.id, tenant: tenant.id, authorize?: false)
    assert saved.priority == 60
    assert stored_type(tenant, pipeline) == "denied"
  end

  test "with the draft open in the user's editor, the flow draws it and Save puts the change in it",
       %{conn: conn, user: user, tenant: tenant, pipeline: pipeline, key: key} do
    {:ok, session} = Sessions.open(key, idle_ms: 60_000)
    {:ok, client_id, _snapshot} = Session.join(session, user)

    {:ok, _rev} =
      Session.apply(session, client_id, %{
        "type" => "set_settings",
        "id" => "deny",
        "settings" => %{"type" => "drafted"}
      })

    view = open_deny(conn, pipeline)
    assert has_element?(view, "#pipeline-flow-draft", "Showing your open draft")
    assert has_element?(view, "##{@type_field}[value='drafted']")

    view |> element("#pipeline-flow-details-edit-inline") |> render_click()
    assert has_element?(view, "#{@editor}-save", "Put in draft")
    type(view, "from-the-flow")
    view |> element("#{@editor}-save") |> render_click()

    assert has_element?(view, "#{@editor}-message", "Put in your draft")
    assert stored_type(tenant, pipeline) == "failed"

    %{document: document} = Session.snapshot(session)
    assert get_in(hd(document["before"]), ["settings", "type"]) == "from-the-flow"
  end

  test "Put in draft reads nothing again: the draft's own change redraws the flow", %{
    conn: conn,
    user: user,
    pipeline: pipeline,
    key: key
  } do
    {:ok, session} = Sessions.open(key, idle_ms: 60_000)
    {:ok, _client_id, _snapshot} = Session.join(session, user)

    view = open_deny(conn, pipeline)
    view |> element("#pipeline-flow-details-edit-inline") |> render_click()
    type(view, "from-the-flow")

    reads =
      count_queries(view.pid, "pipelines", fn ->
        view |> element("#{@editor}-save") |> render_click()
        settle(view.pid)
      end)

    assert reads == 0
    assert has_element?(view, "#{@editor} [id$='-type'][value='from-the-flow']")
  end

  test "a step removed from the draft while it is edited says so on Save", %{
    conn: conn,
    user: user,
    pipeline: pipeline,
    key: key
  } do
    {:ok, session} = Sessions.open(key, idle_ms: 60_000)
    {:ok, client_id, _snapshot} = Session.join(session, user)

    view = open_deny(conn, pipeline)
    view |> element("#pipeline-flow-details-edit-inline") |> render_click()
    type(view, "denied")

    # Removed in the editor before the flow draws the change.
    wait = Application.get_env(:alternera_proxy, :flow_follow_draft_ms)
    Application.put_env(:alternera_proxy, :flow_follow_draft_ms, 60_000)
    on_exit(fn -> Application.put_env(:alternera_proxy, :flow_follow_draft_ms, wait) end)

    {:ok, _rev} = Session.apply(session, client_id, %{"type" => "remove_node", "id" => "deny"})
    _ = :sys.get_state(view.pid)
    view |> element("#{@editor}-save") |> render_click()

    assert has_element?(view, "#{@editor}-message", "no longer in your draft")
  end

  test "a step editor open on a path another step takes in the draft is closed", %{
    conn: conn,
    user: user,
    pipeline: pipeline,
    key: key
  } do
    {:ok, session} = Sessions.open(key, idle_ms: 60_000)
    {:ok, client_id, _snapshot} = Session.join(session, user)

    view = open_deny(conn, pipeline)
    view |> element("#pipeline-flow-details-edit-inline") |> render_click()
    type(view, "denied")

    # Another step goes in before Deny: before/0 is now that one.
    {:ok, _rev} =
      Session.apply(session, client_id, %{
        "type" => "insert_node",
        "list" => "before",
        "index" => 0,
        "node" => %{"id" => "other", "plugin" => "fail", "settings" => %{}}
      })

    settle(view.pid)

    assert has_element?(view, "#{@editor} [data-locked='true']")
    refute has_element?(view, "#{@editor}-save")
  end

  test "a draft whose session is busy does not hold the flow up: the saved pipeline is drawn", %{
    conn: conn,
    user: user,
    pipeline: pipeline,
    key: key
  } do
    {:ok, session} = Sessions.open(key, idle_ms: 60_000)
    {:ok, _client_id, _snapshot} = Session.join(session, user)
    :ok = :sys.suspend(session)

    try do
      {micros, {:ok, view, _html}} =
        :timer.tc(fn -> live(conn, ~p"/pipelines/#{pipeline}/flow") end)

      assert micros < 5_000_000
      refute has_element?(view, "#pipeline-flow-draft")
      assert has_element?(view, "[id='pipeline-flow-node-before/0']")
    after
      :ok = :sys.resume(session)
    end
  end

  describe "following the draft" do
    defp insert_step(session, client_id, id) do
      {:ok, _rev} =
        Session.apply(session, client_id, %{
          "type" => "insert_node",
          "list" => "after",
          "node" => %{"id" => id, "plugin" => "fail", "settings" => %{}}
        })
    end

    test "the flow page redraws as the user's draft changes", %{
      conn: conn,
      user: user,
      pipeline: pipeline,
      key: key
    } do
      {:ok, session} = Sessions.open(key, idle_ms: 60_000)
      {:ok, client_id, _snapshot} = Session.join(session, user)

      {:ok, view, _html} = live(conn, ~p"/pipelines/#{pipeline}/flow")
      refute has_element?(view, "[id='pipeline-flow-node-after/0']")

      insert_step(session, client_id, "added")
      # The session told the page; let it take the message.
      settle(view.pid)

      assert has_element?(view, "[id='pipeline-flow-node-after/0']", "added")
      assert has_element?(view, "#pipeline-flow-draft", "Showing your open draft")
    end

    test "the Preview dry-runs the draft as it changes", %{
      conn: conn,
      user: user,
      tenant: tenant,
      pipeline: pipeline,
      key: key
    } do
      exchange =
        AlterneraProxy.ListFixtures.create_http_exchange(tenant, %{
          url: "https://step-edit.test/a"
        })

      {:ok, session} = Sessions.open(key, idle_ms: 60_000)
      {:ok, client_id, _snapshot} = Session.join(session, user)

      {:ok, view, _html} = live(conn, ~p"/pipelines/#{pipeline}/flow?exchange=#{exchange.id}")
      view |> element("#pipeline-flow-mode [phx-value-tab='preview']") |> render_click()
      assert has_element?(view, "[id='pipeline-flow-node-before/0'] .ap-pill", "failed")

      {:ok, _rev} =
        Session.apply(session, client_id, %{
          "type" => "set_node",
          "id" => "deny",
          "field" => "enabled",
          "value" => false
        })

      settle(view.pid)

      assert has_element?(view, "[id='pipeline-flow-node-before/0'] .ap-pill", "disabled")
      render_hook(view, "select_node", %{"path" => "before/0"})
      assert has_element?(view, "#pipeline-flow-preview-kind", "A dry run of your draft")
    end

    test "a burst of changes is drawn once, after it", %{
      conn: conn,
      user: user,
      pipeline: pipeline,
      key: key
    } do
      {:ok, session} = Sessions.open(key, idle_ms: 60_000)
      {:ok, client_id, _snapshot} = Session.join(session, user)
      {:ok, view, _html} = live(conn, ~p"/pipelines/#{pipeline}/flow")

      wait = Application.get_env(:alternera_proxy, :flow_follow_draft_ms)
      Application.put_env(:alternera_proxy, :flow_follow_draft_ms, 60_000)
      on_exit(fn -> Application.put_env(:alternera_proxy, :flow_follow_draft_ms, wait) end)

      for id <- ~w(a b c), do: insert_step(session, client_id, id)
      _ = :sys.get_state(view.pid)

      # Not drawn per change: one follow waits for the burst to end.
      refute has_element?(view, "[id='pipeline-flow-node-after/0']")
      send(view.pid, {:flow_follow_draft, key})
      assert has_element?(view, "[id='pipeline-flow-node-after/2']")
    end

    test "a Call step's callee stays in its Call step as steps go in before it", %{
      conn: conn,
      user: user,
      tenant: tenant
    } do
      callee =
        Pipeline
        |> Ash.Changeset.for_create(
          :create,
          %{
            tenant_id: tenant.id,
            name: "Callee #{System.unique_integer([:positive])}",
            host_pattern: "callee-#{tenant.id}.example.com",
            priority: 70,
            implementation: [%{"id" => "upstream", "plugin" => "upstream"}]
          },
          authorize?: false,
          tenant: tenant.id
        )
        |> Ash.create!(tenant: tenant.id)

      caller =
        Pipeline
        |> Ash.Changeset.for_create(
          :create,
          %{
            tenant_id: tenant.id,
            name: "Caller #{System.unique_integer([:positive])}",
            host_pattern: "caller-#{tenant.id}.example.com",
            priority: 60,
            implementation: [
              %{"id" => "go", "plugin" => "call", "settings" => %{"pipeline_id" => callee.id}}
            ]
          },
          authorize?: false,
          tenant: tenant.id
        )
        |> Ash.create!(tenant: tenant.id)

      caller_key = Sessions.key(tenant.id, :pipeline, caller.id)

      on_exit(fn ->
        if pid = Sessions.lookup(caller_key),
          do: DynamicSupervisor.terminate_child(AlterneraProxy.Editing.SessionSupervisor, pid)
      end)

      {:ok, session} = Sessions.open(caller_key, idle_ms: 60_000)
      {:ok, client_id, _snapshot} = Session.join(session, user)

      {:ok, view, _html} = live(conn, ~p"/pipelines/#{caller}/flow")
      view |> element("#pipeline-flow-calls") |> render_click()
      assert has_element?(view, "[id='pipeline-flow-node-implementation/0'].ap-flow-call")

      {:ok, _rev} =
        Session.apply(session, client_id, %{
          "type" => "insert_node",
          "list" => "implementation",
          "index" => 0,
          "node" => %{"id" => "first", "plugin" => "fail", "settings" => %{}}
        })

      settle(view.pid)

      refute has_element?(view, "[id='pipeline-flow-node-implementation/0'].ap-flow-call")
      assert has_element?(view, "[id='pipeline-flow-node-implementation/1'].ap-flow-call")
    end

    test "a Workbench flow tab redraws as the user's draft changes while it is shown", %{
      conn: conn,
      user: user,
      pipeline: pipeline,
      key: key
    } do
      set_feature_flag(:workbench_enabled, true)
      {:ok, session} = Sessions.open(key, idle_ms: 60_000)
      {:ok, client_id, _snapshot} = Session.join(session, user)

      {:ok, view, _html} =
        live_isolated(conn, AlterneraProxyWeb.WorkbenchLive, session: %{})

      render_hook(view, "init", %{"url" => "http://localhost/pipelines", "stored" => nil})
      tab = "pipeline-flow:#{pipeline.id}"
      render_hook(view, "open", %{"item" => tab})
      canvas = AlterneraProxyWeb.Workbench.item_dom_id(tab) <> "-flow"

      insert_step(session, client_id, "added")
      settle(view.pid)

      assert has_element?(view, "[id='#{canvas}-node-after/0']", "added")
    end
  end
end
