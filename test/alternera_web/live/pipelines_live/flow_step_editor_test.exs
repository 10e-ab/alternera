defmodule AlterneraWeb.PipelinesLive.FlowStepEditorTest do
  @moduledoc """
  A step's configuration in the flow view's details
  (`PipelinesLive.FlowStepEditor`): the plugin's own step editor, locked
  until Edit; Save writes the step to the pipeline, refused when the
  pipeline changed since the flow read it, or, with the pipeline's draft
  open in the user's editor, puts the change in that draft; the flow then
  draws the draft.

  Each test's editing session is keyed by its own tenant and pipeline, and
  it carries its opener's `$callers`, so the application's supervisor and
  registry are shared without one test seeing another's. The waits the
  flow reads (`flow_follow_draft_ms`, `flow_draft_read_ms`,
  `flow_draft_call_ms`) are read through `ScopedEnv`, so a test holds or
  shortens them for its own LiveView only.
  """

  use AlterneraWeb.ConnCase, async: true
  import Phoenix.LiveViewTest
  import Alternera.TestHelpers

  alias Alternera.Editing.Session
  alias Alternera.Editing.Sessions
  alias Alternera.MaskingFixtures
  alias Alternera.Pipelines.Pipeline
  alias Alternera.Plugin.Provisional.Files
  alias Alternera.PluginWasmFramework.ModuleFile
  alias Alternera.PluginWasmFramework.Modules
  alias Alternera.PluginWasmFramework.Uses
  alias Alternera.ScopedEnv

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
          implementation: [%{"id" => "upstream", "type" => "upstream"}]
        },
        authorize?: false,
        tenant: tenant.id
      )
      |> Ash.create!(tenant: tenant.id)

    key = Sessions.key(tenant.id, :pipeline, pipeline.id)

    on_exit(fn ->
      if pid = Sessions.lookup(key),
        do: DynamicSupervisor.terminate_child(Alternera.Editing.SessionSupervisor, pid)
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

  # The flow draws a draft's changes a moment after they stop coming
  # (`FlowState.schedule_follow/2`): wait that moment out.
  defp settle(pid) do
    _ = :sys.get_state(pid)
    Process.sleep(Application.get_env(:alternera, :flow_follow_draft_ms) + 30)
    _ = :sys.get_state(pid)
  end

  defp count_queries(pid, source, fun) do
    test_pid = self()
    handler = "flow-query-count-#{System.unique_integer([:positive])}"

    :telemetry.attach(
      handler,
      [:alternera, :repo, :query],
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

  # Edit mode, and the step's details open.
  defp edit_deny(view) do
    render_hook(view, "select_node", %{"path" => "before/0"})
    view
  end

  # The Fail editor's Type field as drawn now: its id carries the editor's
  # generation, which a lock or unlock moves on.
  defp typed(view, value) do
    [id] =
      view
      |> element("#{@editor} [id$='-type']")
      |> render()
      |> LazyHTML.from_fragment()
      |> LazyHTML.attribute("id")

    html = view |> element("##{id}") |> render_change(%{"_target" => [id], id => value})

    # The change reaches the draft by the plugin editor's `send_update` to
    # the page, handled after the event returns: a render waits for it
    # (the page's mailbox holds it first), so the draft read next has it.
    _ = render(view)
    html
  end

  defp draft_type(key) do
    %{document: document} = key |> Sessions.lookup() |> Session.snapshot()
    get_in(hd(document["before"]), ["settings", "type"])
  end

  test "outside edit mode the plugin's editor is locked, with no Edit inline", %{
    conn: conn,
    tenant: tenant,
    pipeline: pipeline
  } do
    viewer = MaskingFixtures.member(tenant, "log_viewer")
    view = conn |> log_in_user(viewer) |> open_deny(pipeline)

    assert has_element?(view, "#{@editor} [data-locked='true'] ##{@type_field}")
    refute has_element?(view, "#pipeline-flow-details-edit-inline")
    refute has_element?(view, "#pipeline-flow-details-edit")
  end

  test "in edit mode it is unlocked and each change goes into the draft", %{
    conn: conn,
    tenant: tenant,
    pipeline: pipeline,
    key: key
  } do
    view = conn |> open_deny(pipeline) |> edit_deny()
    assert has_element?(view, "#{@editor} [data-locked='false']")
    assert has_element?(view, "#{@editor}-state", "Changes go into the draft")

    typed(view, "denied")

    assert draft_type(key) == "denied"
    assert stored_type(tenant, pipeline) == "failed"
  end

  test "with the user's editor open, the change goes into that draft",
       %{conn: conn, user: user, tenant: tenant, pipeline: pipeline, key: key} do
    {:ok, session} = Sessions.open(key, idle_ms: 60_000)
    {:ok, participant_id, _snapshot} = Session.join(session, user)

    {:ok, _rev} =
      Session.apply(session, participant_id, %{
        "type" => "set_settings",
        "id" => "deny",
        "settings" => %{"type" => "drafted"}
      })

    view = open_deny(conn, pipeline)
    assert has_element?(view, "##{@type_field}[value='drafted']")

    edit_deny(view)
    typed(view, "from-the-flow")

    assert stored_type(tenant, pipeline) == "failed"
    assert draft_type(key) == "from-the-flow"
  end

  test "a change reads nothing again: the draft's own change redraws the flow", %{
    conn: conn,
    pipeline: pipeline
  } do
    view = conn |> open_deny(pipeline) |> edit_deny()

    reads =
      count_queries(view.pid, "pipelines", fn ->
        typed(view, "from-the-flow")
        settle(view.pid)
      end)

    assert reads == 0
    assert has_element?(view, "#{@editor} [id$='-type'][value='from-the-flow']")
  end

  test "a step removed from the draft while it is edited says so", %{
    conn: conn,
    user: user,
    pipeline: pipeline,
    key: key
  } do
    view = conn |> open_deny(pipeline) |> edit_deny()

    # Removed by someone else before the flow draws the change.
    ScopedEnv.put_test_override(:flow_follow_draft_ms, 60_000)

    session = Sessions.lookup(key)
    holder = spawn_link(fn -> Process.sleep(:infinity) end)
    {:ok, participant_id, _snapshot} = Session.join(session, user, pid: holder)

    {:ok, _rev} =
      Session.apply(session, participant_id, %{"type" => "remove_node", "id" => "deny"})

    _ = :sys.get_state(view.pid)

    typed(view, "denied")

    assert has_element?(view, "#{@editor}-message", "no longer in your draft")
  end

  test "a step editor open on a path another step takes in the draft is drawn anew", %{
    conn: conn,
    user: user,
    pipeline: pipeline,
    key: key
  } do
    view = conn |> open_deny(pipeline) |> edit_deny()
    typed(view, "denied")

    # Another step goes in before Deny: before/0 is now that one.
    session = Sessions.lookup(key)
    holder = spawn_link(fn -> Process.sleep(:infinity) end)
    {:ok, participant_id, _snapshot} = Session.join(session, user, pid: holder)

    {:ok, _rev} =
      Session.apply(session, participant_id, %{
        "type" => "insert_node",
        "list" => "before",
        "index" => 0,
        "node" => %{"id" => "other", "plugin" => "fail", "settings" => %{}}
      })

    settle(view.pid)

    # Drawn after the follow timer: a loaded machine can take longer than
    # `settle/1`'s fixed wait.
    assert_eventually(
      fn ->
        assert has_element?(view, "#pipeline-flow-details", "other")
        refute has_element?(view, "#{@editor} [id$='-type'][value='denied']")
      end,
      timeout: 10_000
    )
  end

  test "a step's From offers the steps before it, as the pipeline editor does", %{
    conn: conn,
    tenant: tenant,
    pipeline: pipeline
  } do
    first = %{"id" => "first", "plugin" => "transform", "settings" => %{"actions" => []}}

    second = %{
      "id" => "second",
      "plugin" => "transform",
      "settings" => %{
        "actions" => [],
        "source" => %{"in" => "steps", "id" => "first", "output" => "body"}
      }
    }

    pipeline
    |> Ash.Changeset.for_update(:update, %{before: [first, second, @deny]},
      authorize?: false,
      tenant: tenant.id
    )
    |> Ash.update!(tenant: tenant.id)

    {:ok, view, _html} = live(conn, ~p"/pipelines/#{pipeline}/flow")
    render_hook(view, "select_node", %{"path" => "before/1"})
    html = view |> element(@editor) |> render()

    assert html =~ ~s(value="steps:first:body")
    assert html =~ "first · Result"
    refute html =~ "not a step before this one"

    # The first step has nothing before it to read.
    render_hook(view, "select_node", %{"path" => "before/0"})
    refute view |> element(@editor) |> render() =~ "Step output"
  end

  test "a Respond step's From keeps its section's side after a change", %{
    conn: conn,
    tenant: tenant,
    pipeline: pipeline
  } do
    respond = %{
      "id" => "answer",
      "plugin" => "respond",
      "settings" => %{"body_from" => %{"in" => "request_headers", "name" => "x-a"}}
    }

    pipeline
    |> Ash.Changeset.for_update(:update, %{before: [respond]},
      authorize?: false,
      tenant: tenant.id
    )
    |> Ash.update!(tenant: tenant.id)

    {:ok, view, _html} = live(conn, ~p"/pipelines/#{pipeline}/flow")
    render_hook(view, "select_node", %{"path" => "before/0"})

    [id] =
      view
      |> element("#{@editor} [id$='-loc-source-address']")
      |> render()
      |> LazyHTML.from_fragment()
      |> LazyHTML.attribute("id")

    kinds = "#{@editor} [id$='-loc-source-in']"
    refute has_element?(view, "#{kinds} option[value='response_status']")

    # The flow hands the editor back the settings it reported, which once
    # left out the section's `direction`: Before then offered the response.
    view |> element("##{id}") |> render_change(%{"_target" => [id], id => "x-b"})

    refute has_element?(view, "#{kinds} option[value='response_status']")
    refute has_element?(view, "#{kinds} option[value='response_body']")
  end

  test "a step that handles an error is offered its fields, as the pipeline editor does", %{
    conn: conn,
    tenant: tenant,
    pipeline: pipeline
  } do
    handler = %{"id" => "handler", "plugin" => "fail", "settings" => %{"type" => "handled"}}

    pipeline
    |> Ash.Changeset.for_update(:update, %{on_error: [handler]},
      authorize?: false,
      tenant: tenant.id
    )
    |> Ash.update!(tenant: tenant.id)

    message = fn view ->
      [json] =
        view
        |> element("#{@editor} [id$='-message']")
        |> render()
        |> LazyHTML.from_fragment()
        |> LazyHTML.attribute("data-suggestions")

      json |> Jason.decode!() |> Enum.map(& &1["value"])
    end

    {:ok, view, _html} = live(conn, ~p"/pipelines/#{pipeline}/flow")
    render_hook(view, "select_node", %{"path" => "on_error/0"})
    assert "error.message" in message.(view)
    assert "client.subject" in message.(view)

    render_hook(view, "select_node", %{"path" => "before/0"})
    refute "error.message" in message.(view)
    assert "client.subject" in message.(view)
  end

  describe "a redraw while typing" do
    # The flow's draw of the last change is held back, as it is for the
    # moment after a change that the dry run's result can land in.
    defp hold_follow do
      ScopedEnv.put_test_override(:flow_follow_draft_ms, 60_000)
    end

    test "the flow's older copy of the step does not undo what was typed since", %{
      conn: conn,
      pipeline: pipeline
    } do
      view = conn |> open_deny(pipeline) |> edit_deny()
      typed(view, "first")
      settle(view.pid)

      hold_follow()
      typed(view, "second")

      # Anything else on the flow changing draws the details again, the
      # dry run's result for one.
      render_hook(view, "toggle_result", %{})

      assert has_element?(view, "#{@editor} [id$='-type'][value='second']")
    end

    test "the echo of an earlier change is not taken for someone else's", %{
      conn: conn,
      pipeline: pipeline,
      key: key
    } do
      view = conn |> open_deny(pipeline) |> edit_deny()
      hold_follow()
      typed(view, "first")
      typed(view, "second")

      # The draft is drawn as it stood at the first change.
      send(view.pid, {:flow_follow_draft, key})
      _ = :sys.get_state(view.pid)

      assert has_element?(view, "#{@editor} [id$='-type'][value='second']")
    end

    test "someone else's change to the step reaches the open editor", %{
      conn: conn,
      user: user,
      pipeline: pipeline,
      key: key
    } do
      view = conn |> open_deny(pipeline) |> edit_deny()
      typed(view, "mine")
      settle(view.pid)

      session = Sessions.lookup(key)
      holder = spawn_link(fn -> Process.sleep(:infinity) end)
      {:ok, participant_id, _snapshot} = Session.join(session, user, pid: holder)

      {:ok, _rev} =
        Session.apply(session, participant_id, %{
          "type" => "set_settings",
          "id" => "deny",
          "settings" => %{"type" => "theirs"}
        })

      settle(view.pid)

      assert_eventually(
        fn -> assert has_element?(view, "#{@editor} [id$='-type'][value='theirs']") end,
        timeout: 10_000
      )
    end
  end

  test "a draft whose session is busy does not hold the flow up: the saved pipeline is drawn", %{
    conn: conn,
    user: user,
    pipeline: pipeline,
    key: key
  } do
    # The page's reads of the draft (1 s each, twice before the first
    # render) and its edit mode's join (5 s, after it) give up sooner: the
    # session never answers here. The overrides reach only this test's
    # LiveView (`ScopedEnv`, through `$callers`).
    ScopedEnv.put_test_override(:flow_draft_read_ms, 200)
    ScopedEnv.put_test_override(:flow_draft_call_ms, 500)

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
    defp insert_step(session, participant_id, id) do
      {:ok, _rev} =
        Session.apply(session, participant_id, %{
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
      {:ok, participant_id, _snapshot} = Session.join(session, user)

      {:ok, view, _html} = live(conn, ~p"/pipelines/#{pipeline}/flow")
      refute has_element?(view, "[id='pipeline-flow-node-after/0']")

      insert_step(session, participant_id, "added")
      # The session told the page; let it take the message. Under a loaded
      # async phase the redraw can land after `settle/1`'s fixed wait.
      settle(view.pid)

      assert_eventually(
        fn -> assert has_element?(view, "[id='pipeline-flow-node-after/0']", "added") end,
        timeout: 10_000
      )
    end

    test "the Preview dry-runs the draft as it changes", %{
      conn: conn,
      user: user,
      tenant: tenant,
      pipeline: pipeline,
      key: key
    } do
      exchange =
        Alternera.ListFixtures.create_http_exchange(tenant, %{
          url: "https://step-edit.test/a"
        })

      {:ok, session} = Sessions.open(key, idle_ms: 60_000)
      {:ok, participant_id, _snapshot} = Session.join(session, user)

      {:ok, view, _html} = live(conn, ~p"/pipelines/#{pipeline}/flow?exchange=#{exchange.id}")
      assert has_element?(view, "[id='pipeline-flow-node-before/0'] .alternera-pill", "failed")

      {:ok, _rev} =
        Session.apply(session, participant_id, %{
          "type" => "set_node",
          "id" => "deny",
          "field" => "enabled",
          "value" => false
        })

      settle(view.pid)

      # The dry run runs again off the page's process (`FlowState.take_dry_run/2`),
      # after the follow timer: under a loaded async phase that can land after
      # `settle/1`'s fixed wait, so wait for the result itself.
      assert_eventually(
        fn ->
          render_async(view, 10_000)

          assert has_element?(
                   view,
                   "[id='pipeline-flow-node-before/0'] .alternera-pill",
                   "disabled"
                 )
        end,
        timeout: 10_000
      )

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
      {:ok, participant_id, _snapshot} = Session.join(session, user)
      {:ok, view, _html} = live(conn, ~p"/pipelines/#{pipeline}/flow")

      ScopedEnv.put_test_override(:flow_follow_draft_ms, 60_000)

      for id <- ~w(a b c), do: insert_step(session, participant_id, id)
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
            implementation: [%{"id" => "upstream", "type" => "upstream"}]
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

      client_ref = Sessions.key(tenant.id, :pipeline, caller.id)

      on_exit(fn ->
        if pid = Sessions.lookup(client_ref),
          do: DynamicSupervisor.terminate_child(Alternera.Editing.SessionSupervisor, pid)
      end)

      {:ok, session} = Sessions.open(client_ref, idle_ms: 60_000)
      {:ok, participant_id, _snapshot} = Session.join(session, user)

      {:ok, view, _html} = live(conn, ~p"/pipelines/#{caller}/flow")
      view |> element("#pipeline-flow-calls") |> render_click()
      assert has_element?(view, "[id='pipeline-flow-node-implementation/0'].alternera-flow-call")

      {:ok, _rev} =
        Session.apply(session, participant_id, %{
          "type" => "insert_node",
          "list" => "implementation",
          "index" => 0,
          "node" => %{"id" => "first", "plugin" => "fail", "settings" => %{}}
        })

      settle(view.pid)

      assert_eventually(
        fn ->
          refute has_element?(
                   view,
                   "[id='pipeline-flow-node-implementation/0'].alternera-flow-call"
                 )

          assert has_element?(
                   view,
                   "[id='pipeline-flow-node-implementation/1'].alternera-flow-call"
                 )
        end,
        timeout: 10_000
      )
    end

    test "a Workbench flow tab redraws as the user's draft changes while it is shown", %{
      conn: conn,
      user: user,
      pipeline: pipeline,
      key: key
    } do
      set_feature_flag(:workbench_enabled, true)
      {:ok, session} = Sessions.open(key, idle_ms: 60_000)
      {:ok, participant_id, _snapshot} = Session.join(session, user)

      {:ok, view, _html} =
        live_isolated(conn, AlterneraWeb.WorkbenchLive, session: %{})

      render_hook(view, "init", %{"url" => "http://localhost/pipelines", "stored" => nil})
      tab = "pipeline-flow:#{pipeline.id}"
      render_hook(view, "open", %{"item" => tab})
      canvas = AlterneraWeb.Workbench.item_dom_id(tab) <> "-flow"

      insert_step(session, participant_id, "added")
      settle(view.pid)

      assert_eventually(
        fn -> assert has_element?(view, "[id='#{canvas}-node-after/0']", "added") end,
        timeout: 10_000
      )
    end
  end

  # The editor contract gives every editor the tenant's other pipelines, not
  # only Call, For each and Async: a WebAssembly module binds the pipelines
  # it calls, and with none given its binding was a bare text input.
  test "a WebAssembly module step picks the pipelines it calls from the tenant's", %{
    conn: conn,
    tenant: tenant,
    user: user
  } do
    module = File.read!("test/fixtures/wasm_module/params.wasm")
    digest = Modules.digest(module)

    # Stored as an upload stores it, with what it declares: the editor
    # reads the parameters from the compiled module while this node holds
    # it, else from the stored declaration, and the compiled modules are
    # a cache every test shares, which another test's uploads can evict.
    {:ok, file} = ModuleFile.read(module)
    {:ok, uses} = Uses.parse(ModuleFile.custom(file, Uses.section()))

    {:ok, _stored} =
      Files.put(tenant.id, "wasm_module", module, %{"uses" => Uses.to_map(uses)},
        uploaded_by: user.id
      )

    create = fn name, before ->
      Pipeline
      |> Ash.Changeset.for_create(
        :create,
        %{
          tenant_id: tenant.id,
          name: name,
          host_pattern: "#{String.downcase(name)}-#{tenant.id}.example.com",
          before: before,
          implementation: [%{"id" => "upstream", "type" => "upstream"}]
        },
        authorize?: false,
        tenant: tenant.id
      )
      |> Ash.create!(tenant: tenant.id)
    end

    create.("Enrich", [])

    pipeline =
      create.("Module", [
        %{
          "id" => "module",
          "plugin" => "wasm_module",
          "settings" => %{
            "module" => %{"digest" => "sha256:#{digest}", "name" => "params.wasm"},
            "bindings" => %{
              "stores" => %{"sessions" => "sessions"},
              "pipelines" => %{"enrich" => "Enrich"},
              "variables" => %{"region" => "REGION"},
              "secrets" => %{"api_key" => "API_KEY"}
            },
            "source" => ~s({"do": "log"})
          }
        }
      ])

    {:ok, view, _html} = live(conn, ~p"/pipelines/#{pipeline}/flow")
    render_hook(view, "select_node", %{"path" => "before/0"})

    assert has_element?(view, "#{@editor} select[id$='-bind-pipelines-enrich'] option", "Enrich")
  end

  test "the step lists the other pipelines' Configuration steps that set its settings", %{
    conn: conn,
    tenant: tenant,
    pipeline: pipeline
  } do
    other =
      Pipeline
      |> Ash.Changeset.for_create(
        :create,
        %{
          tenant_id: tenant.id,
          name: "Fail defaults",
          host_pattern: "fail-defaults-#{tenant.id}.example.com",
          priority: 40,
          before: [
            %{
              "id" => "set-fail",
              "plugin" => "configuration",
              "settings" => %{"plugins" => %{"fail" => %{"message" => "go away"}}}
            }
          ],
          implementation: [%{"id" => "upstream", "type" => "upstream"}]
        },
        authorize?: false,
        tenant: tenant.id
      )
      |> Ash.create!(tenant: tenant.id)

    view = open_deny(conn, pipeline)

    assert has_element?(
             view,
             "#{@editor} [data-configured-key='message'] a[href='/pipelines/#{other.id}/flow']",
             "Fail defaults"
           )

    assert has_element?(view, "#{@editor} [data-configured-key='message']", "set-fail")
  end

  test "a step on the request head lists no pipeline after this one but a private one", %{
    conn: conn,
    tenant: tenant,
    pipeline: pipeline
  } do
    create = fn name, priority, plugins, extra ->
      Pipeline
      |> Ash.Changeset.for_create(
        :create,
        Map.merge(
          %{
            tenant_id: tenant.id,
            name: name,
            host_pattern: "step-edit-#{tenant.id}.example.com",
            priority: priority,
            before: [
              %{
                "id" => "#{name}-config",
                "plugin" => "configuration",
                "settings" => %{"plugins" => %{"fail" => plugins}}
              }
            ],
            implementation: [%{"id" => "upstream", "type" => "upstream"}]
          },
          extra
        ),
        authorize?: false,
        tenant: tenant.id
      )
      |> Ash.create!(tenant: tenant.id)
    end

    create.("outer", 40, %{"message" => "outer"}, %{})
    create.("inner", 60, %{"status" => 503}, %{})
    create.("helper", 90, %{"error_target" => "t"}, %{private: true})

    view = open_deny(conn, pipeline)

    assert has_element?(view, "#{@editor} [data-configured-key='message']", "outer-config")
    # Inner runs its Before after this one's; a private pipeline runs
    # wherever it is called.
    refute has_element?(view, "#{@editor} [data-configured-key='status']")
    assert has_element?(view, "#{@editor} [data-configured-key='error_target']", "helper-config")
  end
end
