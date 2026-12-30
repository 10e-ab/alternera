defmodule AlterneraWeb.PipelinesLive.FlowRequestDraftTest do
  @moduledoc """
  A request's draft of a pipeline in the flow (`PipelinesLive.FlowRequestDraft`),
  on its page and in the Workbench: the switcher between Live, Saved and the
  open requests' drafts (`FlowVersions`), a save that writes the draft and
  never the pipeline, whatever the layout, the tests written for a request
  and the pipeline's own running on the draft, and what is the live
  pipeline's alone left out.

  Sessions are keyed by each test's own tenant, so the application's
  registry and supervisor are shared without one test seeing another's.
  """

  use AlterneraWeb.ConnCase, async: true

  import Phoenix.LiveViewTest
  import Alternera.ListFixtures, only: [create_http_exchange: 2]
  import Alternera.LogLevelHelpers, only: [raise_module_level: 2]
  import Alternera.TestHelpers

  alias Alternera.DraftTokenFixtures
  alias Alternera.Editing.Session
  alias Alternera.Editing.Sessions
  alias Alternera.Intakes.Drafts
  alias Alternera.Intakes.Submissions
  alias Alternera.Intakes.Types
  alias Alternera.MaskingFixtures
  alias Alternera.Pipelines.Engine
  alias Alternera.Pipelines.Pipeline
  alias Alternera.Pipelines.Releases
  alias Alternera.Pipelines.RequestDraft
  alias Alternera.Testing.PipelineTest
  alias Alternera.Testing.PipelineTests
  alias AlterneraWeb.PipelinesLive.FlowRequestDraft
  alias AlterneraWeb.PipelinesLive.FlowTestActions
  alias AlterneraWeb.Workbench.PipelineTestEditorItem
  alias AlterneraWeb.WorkbenchLive

  setup %{conn: conn} do
    tenant = create_tenant(%{name: "T#{System.unique_integer([:positive])}"})
    admin = MaskingFixtures.member(tenant, "tenant_admin")

    {:ok, type} =
      Types.create(tenant.id, admin, %{key: "request", name: "Request"}, [
        %{"key" => "purpose", "label" => "Purpose", "type" => "long_text"}
      ])

    pipeline =
      Pipeline
      |> Ash.Changeset.for_create(:create, %{
        tenant_id: tenant.id,
        name: "Orders #{System.unique_integer([:positive])}",
        host_pattern: "orders.example",
        priority: 50,
        implementation: [%{"id" => "up", "type" => "upstream"}],
        after: [tag("1")]
      })
      |> Ash.create!(authorize?: false, tenant: tenant.id)

    ctx = %{tenant: tenant, admin: admin, type: type, pipeline: pipeline}
    request = request!(ctx, "Retry of a failed line")
    {:ok, draft} = Drafts.take(request, pipeline.id, admin)

    on_exit(fn ->
      for {{tenant_id, _kind, _id}, pid} <-
            Registry.select(Alternera.Editing.SessionRegistry, [
              {{:"$1", :"$2", :_}, [], [{{:"$1", :"$2"}}]}
            ]),
          tenant_id == tenant.id,
          do: DynamicSupervisor.terminate_child(Alternera.Editing.SessionSupervisor, pid)
    end)

    {:ok, Map.merge(ctx, %{conn: log_in_user(conn, admin), request: request, draft: draft})}
  end

  defp tag(value) do
    %{
      "id" => "tag",
      "plugin" => "rewrite",
      "settings" => %{"rewrites" => [%{"type" => "headers", "set" => %{"x-part" => value}}]}
    }
  end

  defp request!(ctx, title) do
    {:ok, request} = Submissions.start(ctx.tenant.id, ctx.admin, ctx.type.id, title, %{}, [])
    {:ok, request} = Submissions.get(ctx.tenant.id, ctx.admin, request.id)
    {:ok, _link} = Submissions.link(request, ctx.admin, :pipeline, ctx.pipeline.id)
    {:ok, request} = Submissions.get(ctx.tenant.id, ctx.admin, request.id)
    request
  end

  # A private pipeline the request drafts, and the `count` that call it.
  defp called_by(ctx, count) do
    line = DraftTokenFixtures.flow!(ctx.tenant, "shop · line", :private, [])
    call = DraftTokenFixtures.call(line)

    main =
      for n <- 1..count do
        name = "shop · POST /orders #{n}"
        DraftTokenFixtures.flow!(ctx.tenant, name, "orders.example", [call])
      end

    {:ok, _link} = Submissions.link(ctx.request, ctx.admin, :pipeline, line.id)
    {:ok, _draft} = Drafts.take(ctx.request, line.id, ctx.admin)
    Engine.clear_cache(ctx.tenant.id)
    {line, main}
  end

  defp decline!(ctx) do
    {:ok, request} = Submissions.submit(ctx.request, ctx.admin, %{})
    {:ok, _request} = Submissions.transition(request, ctx.admin, :declined)
  end

  defp stored(ctx, resource, id),
    do: Ash.get!(resource, id, authorize?: false, tenant: ctx.tenant.id)

  defp pipeline(ctx), do: stored(ctx, Pipeline, ctx.pipeline.id)
  defp definition(ctx), do: stored(ctx, RequestDraft, ctx.draft.id).definition

  # The draft holds the header another value.
  defp write_draft(ctx, value) do
    {:ok, session, me, _snapshot} =
      Sessions.open_and_join(
        Sessions.key(ctx.tenant.id, :request_draft, ctx.draft.id),
        ctx.admin,
        [],
        idle_ms: 60_000
      )

    {:ok, _rev} =
      Session.apply(session, me, %{
        "type" => "set_settings",
        "id" => "tag",
        "settings" => tag(value)["settings"]
      })

    {:ok, _saved} = Session.commit(session, me)
    Session.leave(session, me)
    stored(ctx, RequestDraft, ctx.draft.id)
  end

  defp exchange(ctx) do
    create_http_exchange(ctx.tenant, %{
      url: "http://orders.example/orders/1",
      status_code: 200,
      upstream: "called",
      applied_pipeline_ids: [ctx.pipeline.id],
      response_headers: %{"content-type" => "application/json", "x-part" => "1"},
      original_response: %{"headers" => %{"content-type" => "application/json"}},
      response_storage_type: :inline_text,
      response_text_body: ~s({"a":1}),
      response_body_size: 7
    })
  end

  defp saved_test(ctx, exchange, opts \\ []) do
    {:ok, test} =
      PipelineTests.save_from_exchange(
        exchange.id,
        ctx.pipeline.id,
        ctx.admin,
        ctx.tenant.id,
        opts
      )

    test
  end

  defp draft_path(ctx, more \\ ""),
    do: "/pipelines/#{ctx.pipeline.id}/flow?request_draft=#{ctx.request.id}#{more}"

  defp flow(view), do: :sys.get_state(view.pid).socket.assigns.flow

  defp outcome(view, test) do
    render_async(view, 10_000)

    view
    |> element("#pipeline-flow-test-#{test.id}-result")
    |> render()
    |> LazyHTML.from_fragment()
    |> LazyHTML.attribute("data-outcome")
    |> List.first()
  end

  describe "the switcher" do
    test "is not drawn for a pipeline with nothing but Live", ctx do
      :ok = Drafts.discard(ctx.draft, ctx.admin)
      {:ok, view, _html} = live(ctx.conn, ~p"/pipelines/#{ctx.pipeline}/flow")
      assert has_element?(view, "#pipeline-flow")
      refute has_element?(view, "#pipeline-flow-versions")
    end

    test "names Live and each open request's draft, and goes between them", ctx do
      {:ok, view, _html} = live(ctx.conn, ~p"/pipelines/#{ctx.pipeline}/flow")

      assert has_element?(view, "#pipeline-flow-versions-shown", "Live")
      assert has_element?(view, "#pipeline-flow-version-live[aria-current]", "handles traffic")
      refute has_element?(view, "#pipeline-flow-version-saved")

      entry = "#pipeline-flow-version-draft-#{ctx.request.id}"
      assert has_element?(view, entry, "Draft of Retry of a failed line")
      assert has_element?(view, entry, "from version 1 · up to date")

      {:ok, view, _html} = view |> element(entry) |> render_click() |> follow_redirect(ctx.conn)

      assert has_element?(
               view,
               "#pipeline-flow-versions-shown",
               "Draft of Retry of a failed line"
             )

      assert has_element?(view, "#pipeline-flow-request-draft", "no traffic runs it")
      assert flow(view).pipeline.__metadata__.request_draft.draft.id == ctx.draft.id
    end

    test "says Saved apart from Live with release control", ctx do
      {:ok, tenant} = Releases.turn_on(ctx.tenant, ctx.admin)
      assert Releases.control?(tenant.id)

      # Turning it on releases what is saved: a later save is not live.
      ctx.pipeline
      |> Ash.Changeset.for_update(:update, %{priority: 60})
      |> Ash.update!(authorize?: false, tenant: tenant.id)

      {:ok, view, _html} = live(ctx.conn, ~p"/pipelines/#{ctx.pipeline}/flow")

      assert has_element?(
               view,
               "#pipeline-flow-version-saved[aria-current]",
               "Saved, not released"
             )

      live = element(view, "#pipeline-flow-version-live", "version 1")
      {:ok, view, _html} = live |> render_click() |> follow_redirect(ctx.conn)
      assert has_element?(view, "#pipeline-flow-version-live[aria-current]")
      assert has_element?(view, "#pipeline-flow-version-saved", "version 2")
      refute has_element?(view, "#pipeline-flow-edit")
    end

    test "follows a draft taken and one discarded elsewhere", ctx do
      {:ok, view, _html} = live(ctx.conn, ~p"/pipelines/#{ctx.pipeline}/flow")

      other = request!(ctx, "A second look")
      {:ok, _draft} = Drafts.take(other, ctx.pipeline.id, ctx.admin)
      assert render(view) =~ "Draft of A second look"

      :ok = Drafts.discard(ctx.draft, ctx.admin)
      refute render(view) =~ "Draft of Retry of a failed line"
    end

    test "says how far behind the draft is, once the pipeline was saved", ctx do
      {:ok, view, _html} = live(ctx.conn, draft_path(ctx))

      ctx.pipeline
      |> Ash.Changeset.for_update(:update, %{priority: 60})
      |> Ash.update!(authorize?: false, tenant: ctx.tenant.id)

      _ = render(view)
      assert has_element?(view, "#pipeline-flow-request-draft", "1 behind")
    end
  end

  describe "the draft's flow" do
    test "offers its alert rules, and what the live pipeline is told apart", ctx do
      {:ok, view, _html} = live(ctx.conn, draft_path(ctx, "&pipeline_tab=alerts"))

      assert flow(view).details_tab == :alerts
      assert has_element?(view, "#pipeline-flow-alerts-draft-note")
      assert has_element?(view, "#pipeline-flow-mode-tests")
    end

    test "offers the executions, and requests to send through the draft", ctx do
      {:ok, view, _html} = live(ctx.conn, draft_path(ctx, "&pipeline_tab=executions"))

      assert flow(view).details_tab == :executions
      assert flow(view).can_replay?
    end

    test "a new request is sent through it from Configuration", ctx do
      {:ok, view, _html} = live(ctx.conn, draft_path(ctx))
      assert flow(view).executions == nil

      view |> element("#pipeline-flow-send-request") |> render_click()
      view |> element("#pipeline-flow-replay-picker-new") |> render_click()

      item = "replay:new?pipeline=#{ctx.pipeline.id}&request_draft=#{ctx.request.id}"
      assert_push_event(view, "workbench:open", %{item: ^item})
    end

    test "a private pipeline's is sent through the main flow that calls it", ctx do
      {line, main} = called_by(ctx, 1)
      path = "/pipelines/#{line.id}/flow?request_draft=#{ctx.request.id}"
      {:ok, view, _html} = live(ctx.conn, path)
      refute has_element?(view, "#pipeline-flow-send-request")

      view
      |> element("#pipeline-flow-send-through", "Send through POST /orders 1")
      |> render_click()

      assert has_element?(
               view,
               "#pipeline-flow-replay-picker",
               "Send through shop · POST /orders 1"
             )

      view |> element("#pipeline-flow-replay-picker-new") |> render_click()
      item = "replay:new?pipeline=#{hd(main).id}&run_draft=#{ctx.request.id}"
      assert_push_event(view, "workbench:open", %{item: ^item})

      # Not one of its main flows.
      render_hook(view, "flow_send_through", %{"pipeline" => ctx.pipeline.id})
      refute has_element?(view, "#pipeline-flow-replay-picker")

      # A draft nothing calls has no button.
      for flow <- main do
        flow
        |> Ash.Changeset.for_update(:update, %{
          implementation: [%{"id" => "u", "type" => "upstream"}]
        })
        |> Ash.update!(authorize?: false, tenant: ctx.tenant.id)
      end

      Engine.clear_cache(ctx.tenant.id)
      {:ok, view, _html} = live(ctx.conn, path)
      assert has_element?(view, "#pipeline-flow-private")
      refute has_element?(view, "#pipeline-flow-through")
    end

    test "of several main flows one is picked from a menu, in every layout", ctx do
      {line, main} = called_by(ctx, 2)

      for layout <- ["", "&layout=text"] do
        path = "/pipelines/#{line.id}/flow?request_draft=#{ctx.request.id}#{layout}"
        {:ok, view, _html} = live(ctx.conn, path)

        for flow <- main,
            do:
              assert(has_element?(view, "#pipeline-flow-send-through-#{flow.id}", "POST /orders"))

        view |> element("#pipeline-flow-send-through-#{List.last(main).id}") |> render_click()
        view |> element("#pipeline-flow-replay-picker-new") |> render_click()
        item = "replay:new?pipeline=#{List.last(main).id}&run_draft=#{ctx.request.id}"
        assert_push_event(view, "workbench:open", %{item: ^item})
      end
    end

    test "the saved private pipeline is sent through them too, with Live", ctx do
      {line, main} = called_by(ctx, 1)
      path = "/pipelines/#{line.id}/flow"

      for layout <- ["", "?layout=text"] do
        {:ok, view, _html} = live(ctx.conn, path <> layout)
        button = element(view, "button#pipeline-flow-send-through", "Send through POST /orders 1")
        render_click(button)
        assert has_element?(view, "#pipeline-flow-replay-picker", "Send through shop · POST")
        view |> element("#pipeline-flow-replay-picker-new") |> render_click()
        item = "replay:new?pipeline=#{hd(main).id}&through=#{line.id}"
        assert_push_event(view, "workbench:open", %{item: ^item})
      end

      # Several: a menu. An earlier version, and one nothing calls: no button.
      second =
        DraftTokenFixtures.flow!(ctx.tenant, "shop · PUT /orders", "orders.example", [
          DraftTokenFixtures.call(line)
        ])

      Engine.clear_cache(ctx.tenant.id)
      {:ok, view, _html} = live(ctx.conn, path)

      for flow <- [second | main],
          do: assert(has_element?(view, "#pipeline-flow-send-through-#{flow.id}"))

      line
      |> Ash.Changeset.for_update(:update, %{priority: 60})
      |> Ash.update!(authorize?: false, tenant: ctx.tenant.id)

      {:ok, view, _html} = live(ctx.conn, path <> "?revision=1")
      refute has_element?(view, "#pipeline-flow-through")

      alone = DraftTokenFixtures.flow!(ctx.tenant, "shop · alone", :private, [])
      Engine.clear_cache(ctx.tenant.id)
      {:ok, view, _html} = live(ctx.conn, "/pipelines/#{alone.id}/flow")
      assert has_element?(view, "#pipeline-flow-private")
      refute has_element?(view, "#pipeline-flow-through")
    end

    test "who may not send has no button on the saved private pipeline", ctx do
      {line, [main]} = called_by(ctx, 1)
      viewer = create_user()
      create_membership(viewer, ctx.tenant, "log_viewer")
      {:ok, view, _html} = live(log_in_user(build_conn(), viewer), "/pipelines/#{line.id}/flow")
      assert has_element?(view, "#pipeline-flow-private")
      refute has_element?(view, "#pipeline-flow-through")
      render_hook(view, "flow_send_through", %{"pipeline" => main.id})
      refute has_element?(view, "#pipeline-flow-replay-picker")
    end

    test "its preview calls the request's other drafts, and follows them", ctx do
      {line, [main]} = called_by(ctx, 1)
      {:ok, _link} = Submissions.link(ctx.request, ctx.admin, :pipeline, main.id)
      {:ok, _draft} = Drafts.take(ctx.request, main.id, ctx.admin)
      path = "/pipelines/#{main.id}/flow?request_draft=#{ctx.request.id}"
      {:ok, view, _html} = live(ctx.conn, path)
      drafts = flow(view).request_drafts
      assert %{role: :request, name: "shop · line"} = drafts[line.id]

      {:ok, %{draft: draft}} = Drafts.fetch(ctx.request.id, line.id, ctx.admin, ctx.tenant.id)
      :ok = Drafts.discard(draft, ctx.admin)
      render(view)
      refute Map.has_key?(flow(view).request_drafts, line.id)
    end

    test "a request that holds none leads to the pipeline's own flow", ctx do
      other = request!(ctx, "Holds nothing")

      assert {:error, {:live_redirect, %{to: to, flash: flash}}} =
               live(ctx.conn, "/pipelines/#{ctx.pipeline.id}/flow?request_draft=#{other.id}")

      assert to == "/pipelines/#{ctx.pipeline.id}/flow"
      assert flash["error"] =~ "holds no draft"
    end

    test "discarded while it is open, it leads to the pipeline's own flow", ctx do
      {:ok, view, _html} = live(ctx.conn, draft_path(ctx))
      :ok = Drafts.discard(ctx.draft, ctx.admin)
      assert_redirect(view, "/pipelines/#{ctx.pipeline.id}/flow", 1_000)
    end

    test "gone while it is open, it keeps the link's tenant", ctx do
      {:ok, view, _html} = live(ctx.conn, draft_path(ctx, "&tenant_id=#{ctx.tenant.id}"))
      :ok = Drafts.discard(ctx.draft, ctx.admin)
      {path, _flash} = assert_redirect(view, 1_000)
      assert path == "/pipelines/#{ctx.pipeline.id}/flow?tenant_id=#{ctx.tenant.id}"
    end

    test "is put into the pipeline from its own flow, which then shows the pipeline", ctx do
      write_draft(ctx, "2")
      {:ok, view, _html} = live(ctx.conn, draft_path(ctx))

      button = element(view, "#pipeline-flow-into-pipeline", "Make it live")
      assert render(button) =~ "changes at once"
      render_click(button)
      flash = assert_redirect(view, "/pipelines/#{ctx.pipeline.id}/flow", 1_000)
      assert flash["info"] =~ "is in the pipeline now"
      assert [%{"settings" => %{"rewrites" => [%{"set" => set}]}}] = pipeline(ctx).after
      assert set["x-part"] == "2"
    end

    test "is not put into the pipeline while it is behind, nor from the pipeline", ctx do
      ctx.pipeline
      |> Ash.Changeset.for_update(:update, %{priority: 60})
      |> Ash.update!(authorize?: false, tenant: ctx.tenant.id)

      {:ok, view, _html} = live(ctx.conn, draft_path(ctx))
      refute has_element?(view, "#pipeline-flow-into-pipeline")
      assert has_element?(view, "#pipeline-flow-up-to-date")
      {:ok, view, _html} = live(ctx.conn, ~p"/pipelines/#{ctx.pipeline}/flow")
      refute has_element?(view, "#pipeline-flow-up-to-date")
      refute has_element?(view, "#pipeline-flow-into-pipeline")
    end

    test "a click made on an older draft than the one stored is refused", ctx do
      {:ok, view, _html} = live(ctx.conn, draft_path(ctx))
      read = DateTime.to_iso8601(ctx.draft.updated_at)
      write_draft(ctx, "2")
      render_hook(view, "flow_put_into_pipeline", %{"read" => read})
      assert {:error, notice} = flow(view).edit_notice
      assert notice =~ "saved after this page read it"
      assert stored(ctx, RequestDraft, ctx.draft.id)
    end

    test "a test with unsaved changes stays open when someone puts the draft in", ctx do
      held = saved_test(ctx, exchange(ctx), request_draft: ctx.draft)
      {:ok, view, _html} = live(ctx.conn, draft_path(ctx, "&pipeline_tab=tests"))
      render_async(view, 10_000)
      view |> element("#pipeline-flow-test-#{held.id}-pick") |> render_click()
      view |> element("#pipeline-flow-test-edit") |> render_click()
      view |> form("#pipeline-flow-pte-heading-form", %{"name" => "Half done"}) |> render_change()

      {:ok, _result} = Drafts.put_into_pipeline(ctx.draft, ctx.admin)
      path = assert_patch(view)
      assert path =~ "/pipelines/#{ctx.pipeline.id}/flow?pipeline_tab=tests"

      assert_push_event(view, "notification", %{message: message})
      assert message =~ "Your unsaved changes to the test are still here."
      state = flow(view)
      assert FlowRequestDraft.row(state) == nil
      assert %{request_draft: nil, draft: %{"name" => "Half done"}} = state.tests.editing
      assert has_element?(view, "#pipeline-flow-pte-name[value='Half done']")
    end

    test "is brought up to date from its own flow, open in the editor", ctx do
      saved_test(ctx, exchange(ctx), request_draft: ctx.draft)
      write_draft(ctx, "2")
      {:ok, view, _html} = live(ctx.conn, draft_path(ctx))
      refute has_element?(view, "#pipeline-flow-up-to-date")

      ctx.pipeline
      |> Ash.Changeset.for_update(:update, %{priority: 60})
      |> Ash.update!(authorize?: false, tenant: ctx.tenant.id)

      _ = render(view)
      view |> element("#pipeline-flow-up-to-date") |> render_click()
      view |> element("#pipeline-flow-update-bring") |> render_click()
      render_async(view, 5_000)
      assert has_element?(view, "#pipeline-flow-update-done", "up to date with version 2")

      # Its test, run on the result: one that fails is said as a warning.
      assert has_element?(
               view,
               "#pipeline-flow-update-tests.border-l-amber-500",
               "The one test did not pass on the draft."
             )

      view |> element("#pipeline-flow-update-close") |> render_click()

      assert %{"priority" => 60, "after" => [%{"settings" => settings}]} = definition(ctx)
      assert settings == tag("2")["settings"]
      state = flow(view)
      assert state.pipeline.priority == 60
      refute state.draft.dirty?
      assert has_element?(view, "#pipeline-flow-into-pipeline", "Make it live")
    end

    test "of a declined request is read only", ctx do
      decline!(ctx)
      {:ok, view, _html} = live(ctx.conn, draft_path(ctx))

      assert has_element?(view, "#pipeline-flow-request-draft", "read only")
      refute has_element?(view, "#pipeline-flow-edit")
    end

    test "of a request declined while it is open becomes read only", ctx do
      {:ok, view, _html} = live(ctx.conn, draft_path(ctx, "&edit=true"))
      assert has_element?(view, "#pipeline-flow-edit-bar")
      decline!(ctx)
      _ = render(view)

      assert has_element?(view, "#pipeline-flow-request-draft", "read only")
      refute has_element?(view, "#pipeline-flow-edit-bar")
      refute has_element?(view, "#pipeline-flow-edit")
    end

    test "leads back to the request in the draft's tenant", ctx do
      {:ok, view, _html} = live(ctx.conn, draft_path(ctx))

      [href] =
        view
        |> element("#pipeline-flow-request-draft a")
        |> render()
        |> LazyHTML.from_fragment()
        |> LazyHTML.attribute("href")

      assert href =~ "/requests/#{ctx.request.id}?"
      assert URI.decode_query(URI.parse(href).query)["tenant_id"] == ctx.tenant.id
    end

    test "Edit and Save on the canvas write the draft, never the pipeline", ctx do
      before = pipeline(ctx)
      {:ok, view, _html} = live(ctx.conn, draft_path(ctx, "&edit=true"))
      assert has_element?(view, "#pipeline-flow-edit-bar")

      # Someone in the same draft changes a step; the flow draws and saves it.
      key = Sessions.key(ctx.tenant.id, :request_draft, ctx.draft.id)
      {:ok, session, me, _snapshot} = Sessions.open_and_join(key, ctx.admin, [], [])

      {:ok, _rev} =
        Session.apply(session, me, %{
          "type" => "set_settings",
          "id" => "tag",
          "settings" => tag("2")["settings"]
        })

      send(view.pid, {:flow_follow_draft, key})
      _ = render(view)
      view |> element("#pipeline-flow-edit-save") |> render_click()

      assert render(view) =~ "Saved to the draft of Retry of a failed line. Nothing is live."
      assert [%{"settings" => settings}] = definition(ctx)["after"]
      assert settings == tag("2")["settings"]
      assert pipeline(ctx).updated_at == before.updated_at
      assert pipeline(ctx).after == before.after
    end

    test "a save in Parallel writes the draft, never the pipeline", ctx do
      before = pipeline(ctx)
      {:ok, view, _html} = live(ctx.conn, draft_path(ctx))
      view |> element("#pipeline-flow-layout-parallel") |> render_click()

      view
      |> form("#pipeline-editor-form", %{"pipeline" => %{"priority" => "70"}})
      |> render_submit()

      _ = render(view)
      assert definition(ctx)["priority"] == 70
      assert pipeline(ctx).priority == before.priority
      assert pipeline(ctx).revision == before.revision
      assert flow(view).pipeline.priority == 70
      assert has_element?(view, "#pipeline-editor-form")
    end
  end

  describe "the tests" do
    setup ctx do
      exchange = exchange(ctx)
      own = saved_test(ctx, exchange)
      draft = write_draft(ctx, "2")
      held = saved_test(ctx, exchange, request_draft: draft)
      {:ok, own: own, held: held, exchange: exchange}
    end

    test "of the request and of the pipeline run on the draft", ctx do
      {:ok, view, _html} = live(ctx.conn, draft_path(ctx, "&pipeline_tab=tests"))

      assert has_element?(view, "#pipeline-flow-tests-summary", "the request's draft")
      assert has_element?(view, "#pipeline-flow-test-#{ctx.held.id}-for-request")
      refute has_element?(view, "#pipeline-flow-test-#{ctx.own.id}-for-request")

      # The pipeline's own test expects x-part 1; the draft answers 2.
      assert outcome(view, ctx.own) == "failed"
      assert outcome(view, ctx.held) == "passed"
      refute has_element?(view, "#pipeline-flow-tests-schedule")
    end

    test "of a closed request are shown and run, not changed", ctx do
      {:ok, view, _html} = live(ctx.conn, draft_path(ctx, "&pipeline_tab=tests"))
      assert flow(view).tests.can_write?
      open = flow(view)
      decline!(ctx)
      _ = render(view)
      refute flow(view).tests.can_write?
      assert outcome(view, ctx.held) == "passed"

      # A flow that has not heard of it yet is refused.
      refused = FlowTestActions.accept(open, to_string(ctx.held.id), ctx.admin)
      assert {:error, "The request is closed" <> _} = refused.tests.notice

      assert %PipelineTest{} =
               Ash.get!(PipelineTest, ctx.held.id,
                 authorize?: false,
                 tenant: ctx.tenant.id,
                 action: :any
               )

      item = %{current_user: ctx.admin, tenant_id: ctx.tenant.id}
      assert {:ok, %{read_only: true}} = PipelineTestEditorItem.load(to_string(ctx.held.id), item)
    end

    test "Parallel offers no save as a test of the pipeline", ctx do
      {:ok, view, _html} =
        live(ctx.conn, draft_path(ctx, "&exchange=#{ctx.exchange.id}&pipeline_layout=parallel"))

      assert has_element?(view, "#pipeline-editor-form")
      refute render(view) =~ "save_pipeline_test"
    end

    test "of the pipeline are not changed from the draft", ctx do
      {:ok, view, _html} = live(ctx.conn, draft_path(ctx, "&pipeline_tab=tests"))
      render_async(view, 10_000)

      refute has_element?(view, "#pipeline-flow-test-#{ctx.own.id}-accept")
      view |> element("#pipeline-flow-test-#{ctx.own.id}-pick") |> render_click()
      refute has_element?(view, "#pipeline-flow-test-edit")

      for event <- ~w(flow_test_accept flow_test_delete flow_test_edit) do
        render_click(view, event, %{"id" => ctx.own.id})
      end

      assert render(view) =~ "change it on the pipeline"
      assert flow(view).tests.editing == nil
      assert stored(ctx, PipelineTest, ctx.own.id).updated_at == ctx.own.updated_at

      view |> element("#pipeline-flow-test-#{ctx.held.id}-pick") |> render_click()
      assert has_element?(view, "#pipeline-flow-test-edit")
    end

    test "made from the draft's flow belong to the request", ctx do
      {:ok, view, _html} = live(ctx.conn, draft_path(ctx, "&pipeline_tab=tests"))
      render_click(view, "flow_test_new", %{})
      assert flow(view).tests.editing.request_draft.id == ctx.draft.id

      ids = Enum.map(flow(view).tests.list, & &1.id)
      {:ok, view, _html} = live(ctx.conn, draft_path(ctx, "&exchange=#{ctx.exchange.id}"))
      view |> element("#pipeline-flow-mode-tests") |> render_click()
      view |> element("#pipeline-flow-tests-save-preview") |> render_click()

      assert [new] = Enum.reject(flow(view).tests.list, &(&1.id in ids))
      assert to_string(new.request_draft_id) == ctx.draft.id
    end

    test "Run and save keeps the results with the draft", ctx do
      {:ok, view, _html} = live(ctx.conn, draft_path(ctx, "&pipeline_tab=tests"))
      view |> element("#pipeline-flow-tests-run-saved") |> render_click()
      render_async(view, 10_000)

      ids = [ctx.pipeline.id]
      drafts = PipelineTests.latest_results(ids, ctx.tenant.id, ctx.draft.id)
      assert drafts[ctx.held.id].outcome == :passed
      assert drafts[ctx.own.id].outcome == :failed
      assert PipelineTests.latest_results(ids, ctx.tenant.id) == %{}
    end

    test "for open requests are a group of their own on the pipeline", ctx do
      {:ok, _run, _results} =
        PipelineTests.run_scope(
          {:request_draft, stored(ctx, RequestDraft, ctx.draft.id)},
          ctx.tenant.id,
          trigger: :manual,
          actor: ctx.admin
        )

      {:ok, view, _html} =
        live(ctx.conn, ~p"/pipelines/#{ctx.pipeline}/flow?pipeline_tab=tests")

      assert outcome(view, ctx.own) == "passed"
      refute has_element?(view, "#pipeline-flow-test-#{ctx.held.id}")
      assert has_element?(view, "#pipeline-flow-tests-requests", "For open requests")
      {:ok, other, _html} = live(ctx.conn, ~p"/pipelines/#{ctx.pipeline}/flow?pipeline_tab=tests")
      assert has_element?(view, "#pipeline-flow-tests-requests-test-#{ctx.held.id}", "Passed")

      {:ok, view, _html} =
        view
        |> element("#pipeline-flow-tests-requests-#{ctx.request.id}")
        |> render_click()
        |> follow_redirect(ctx.conn)

      assert has_element?(view, "#pipeline-flow-test-#{ctx.held.id}")

      # An open list of the pipeline's tests has it once the draft is in.
      refute has_element?(other, "#pipeline-flow-test-#{ctx.held.id}")
      draft = stored(ctx, RequestDraft, ctx.draft.id)
      {:ok, _result} = Drafts.put_into_pipeline(draft, ctx.admin)
      render_async(other, 5_000)
      assert has_element?(other, "#pipeline-flow-test-#{ctx.held.id}")
    end
  end

  describe "the Workbench" do
    setup do
      raise_module_level(WorkbenchLive, :info)
      :ok
    end

    defp workbench(conn, items) do
      {:ok, view, _html} = live_isolated(conn, WorkbenchLive, session: %{})
      render_hook(view, "init", %{"url" => "http://localhost/pipelines", "stored" => nil})
      for item <- items, do: render_hook(view, "open", %{"item" => item})
      view
    end

    defp tabs(view), do: :sys.get_state(view.pid).socket.assigns.tabs.tabs

    test "a draft is a tab of its own beside the pipeline's, which closes with it", ctx do
      own = "pipeline-flow:#{ctx.pipeline.id}"
      held = own <> "?request_draft=#{ctx.request.id}"
      view = workbench(ctx.conn, [own, held, held <> "&pipeline_tab=tests"])

      assert Enum.map(tabs(view), & &1.key) |> Enum.sort() == [own, held]
      _ = render(view)
      assert %{state: state} = Enum.find(tabs(view), &(&1.key == held))
      assert state.details_tab == :tests
      assert render(view) =~ "Draft · #{ctx.pipeline.name} (Retry of a failed line)"

      {:ok, _result} = Drafts.put_into_pipeline(ctx.draft, ctx.admin)
      _ = render(view)
      assert_push_event(view, "notification", %{type: "success", message: message})
      assert message =~ "is in the pipeline now"
      assert Enum.map(tabs(view), & &1.key) == [own]
    end

    test "its tab with an unsaved test becomes the pipeline's, also beside the pipeline's", ctx do
      held = saved_test(ctx, exchange(ctx), request_draft: ctx.draft)
      own = "pipeline-flow:#{ctx.pipeline.id}"
      key = own <> "?request_draft=#{ctx.request.id}"

      views =
        for items <- [[key], [own, key]] do
          view = workbench(ctx.conn, items)
          render_hook(view, "open", %{"item" => key <> "&pipeline_tab=tests"})
          render_async(view, 10_000)
          view |> element("[id$='-test-#{held.id}-pick']") |> render_click()
          view |> element("[id$='-test-edit']") |> render_click()
          view |> form("[id$='-pte-heading-form']", %{"name" => "Half done"}) |> render_change()
          view
        end

      {:ok, _result} = Drafts.put_into_pipeline(ctx.draft, ctx.admin)

      assert [[^own], [_one, _two]] =
               for(
                 view <- views,
                 do: (_ = render(view)) && view |> tabs() |> Enum.map(& &1.key) |> Enum.sort()
               )

      for view <- views do
        assert Enum.any?(
                 tabs(view),
                 &match?(%{state: %{tests: %{editing: %{draft: %{"name" => "Half done"}}}}}, &1)
               )
      end
    end

    test "a test tab of the draft becomes the pipeline's when the draft goes in", ctx do
      held = saved_test(ctx, exchange(ctx), request_draft: ctx.draft)
      new = "pipeline-test:new?pipeline=#{ctx.pipeline.id}&request_draft=#{ctx.draft.id}"
      view = workbench(ctx.conn, ["pipeline-test:#{held.id}", new])
      drafts = fn -> for %{state: state} <- tabs(view), do: state.request_draft end
      assert [%RequestDraft{}, %RequestDraft{}] = drafts.()

      {:ok, _result} = Drafts.put_into_pipeline(ctx.draft, ctx.admin)
      _ = render(view)
      assert drafts.() == [nil, nil]

      assert %{state: %{test: test}} =
               Enum.find(tabs(view), &(&1.key == "pipeline-test:#{held.id}"))

      assert test.request_draft_id == nil
    end

    test "its Send request says what is not saved, and refuses a draft no request reaches", ctx do
      exchange = exchange(ctx)
      item = "replay:#{exchange.id}?pipeline=#{ctx.pipeline.id}&request_draft=#{ctx.request.id}"
      callout = "#p0-replay-pipeline-callout"
      key = Sessions.key(ctx.tenant.id, :request_draft, ctx.draft.id)
      {:ok, session, me, _} = Sessions.open_and_join(key, ctx.admin, [], idle_ms: 60_000)

      {:ok, _rev} =
        Session.apply(session, me, %{
          "type" => "set_settings",
          "id" => "tag",
          "settings" => tag("7")["settings"]
        })

      view = workbench(ctx.conn, [item])
      assert has_element?(view, callout, "Runs the draft of")
      assert has_element?(view, callout, "not saved")

      {:ok, _saved} = Session.commit(session, me)
      Session.leave(session, me)
      _ = render(view)
      refute has_element?(view, callout, "not saved")

      for {change, words} <- [
            {%{"enabled" => false}, "switches the pipeline off"},
            {%{"enabled" => true, "private" => true}, "makes the pipeline private"}
          ] do
        RequestDraft
        |> stored_as(ctx, change)
        |> Ash.update!(tenant: ctx.tenant.id)

        view |> element("form[id$='-replay-form']") |> render_submit()
        assert render(view) =~ words
      end
    end

    defp stored_as(resource, ctx, change) do
      draft = stored(ctx, resource, ctx.draft.id)

      Ash.Changeset.for_update(
        draft,
        :update,
        %{definition: Map.merge(draft.definition, change)},
        actor: ctx.admin
      )
    end

    test "a save in Parallel writes the draft, never the pipeline", ctx do
      item = "pipeline-flow:#{ctx.pipeline.id}?request_draft=#{ctx.request.id}"
      view = workbench(ctx.conn, [item])
      view |> element("[id$='-flow-layout-parallel']") |> render_click()

      view
      |> form("#p0-pipeline-editor-form", %{"pipeline" => %{"priority" => "70"}})
      |> render_submit()

      _ = render(view)
      assert definition(ctx)["priority"] == 70
      assert pipeline(ctx).priority == 50
      # Its unsaved changes are no other flow's preview.
      assert [%{state: %{parallel: %{called_drafts: called}}}] = tabs(view)
      assert called == %{}
    end
  end

  describe "History in the draft" do
    @list "#pipeline-flow-history-list"
    @panel "#pipeline-flow-history"

    defp history(ctx, query \\ "") do
      {:ok, view, _html} = live(ctx.conn, draft_path(ctx, "&pipeline_tab=history" <> query))
      view
    end

    # The pipeline itself, saved by someone else.
    defp save_pipeline(ctx, attrs) do
      ctx
      |> pipeline()
      |> Ash.Changeset.for_update(:update, attrs, tenant: ctx.tenant.id, actor: ctx.admin)
      |> Ash.update!()
    end

    test "opens on what the draft changes, above the pipeline's versions", ctx do
      write_draft(ctx, "2")
      view = history(ctx)

      assert has_element?(view, "#pipeline-flow-mode-history[aria-current='page']")
      assert has_element?(view, "#{@list} li:first-child[data-revision='draft']", "Draft")
      assert has_element?(view, "#{@list} [data-revision='draft'][aria-current='true']")
      assert has_element?(view, "#{@list} [data-revision='1']", "current")

      assert has_element?(view, "#{@panel} h2", "Revision 1 → draft")
      assert has_element?(view, "#pipeline-flow-history-steps", "tag")
      assert has_element?(view, "#pipeline-flow-history-steps", "changed")
      refute has_element?(view, "#pipeline-flow-history-behind")

      view |> element("#pipeline-flow-history-text") |> render_click()
      assert has_element?(view, "#pipeline-flow-history-text-diff", "x-part")
    end

    test "says so when the draft changes nothing", ctx do
      assert has_element?(
               history(ctx),
               "#pipeline-flow-history-unchanged",
               "the draft is the same as revision 1"
             )
    end

    test "what the pipeline changed since is not the draft's", ctx do
      write_draft(ctx, "2")
      save_pipeline(ctx, %{after: [tag("1"), %{tag("9") | "id" => "later"}]})
      view = history(ctx)

      assert has_element?(view, "#{@panel} h2", "Revision 1 → draft")
      assert has_element?(view, "#pipeline-flow-history-behind", "saved once")
      assert has_element?(view, "#pipeline-flow-history-up-to-date")
      refute has_element?(view, "#pipeline-flow-history-removed")

      # Compared with the pipeline as it is now, asked for.
      view |> element("#pipeline-flow-history-compare-1") |> render_click()
      view |> element("#pipeline-flow-history-compare-2") |> render_click()
      assert has_element?(view, "#{@panel} h2", "Revision 2 → draft")
      assert has_element?(view, "#pipeline-flow-history-removed", "later")
      assert has_element?(view, "#pipeline-flow-history-behind", "as if the draft had taken it")
    end

    test "draws a version read only, and changes neither pipeline nor draft", ctx do
      write_draft(ctx, "2")
      save_pipeline(ctx, %{priority: 60})
      before = {pipeline(ctx).revision, definition(ctx)}
      view = history(ctx)

      for revision <- [1, 2] do
        view |> element("#pipeline-flow-history-pick-#{revision}") |> render_click()
        assert has_element?(view, "#{@panel} h2", "Revision #{revision}")
        refute has_element?(view, "#pipeline-flow-history-restore")
        refute has_element?(view, "#pipeline-flow-revision")
        refute has_element?(view, "#pipeline-flow-history-task-choose")
        assert flow(view).pipeline.priority == if(revision == 1, do: 50, else: 60)
        assert flow(view).draft == nil
        refute FlowRequestDraft.drawn?(flow(view))
      end

      for {event, params} <- [
            {"flow_history_restore", %{"revision" => "1"}},
            {"flow_history_link", %{"revision" => "1", "task_id" => Ecto.UUID.generate()}},
            {"flow_history_unlink", %{"id" => Ecto.UUID.generate()}}
          ] do
        render_click(view, event, params)
        assert {:error, _why} = flow(view).edit_notice
      end

      # The pipeline as it is now is drawn: no edit reaches it or the draft.
      for {event, params} <- [
            {"flow_edit", %{}},
            {"flow_add_label", %{"label" => %{"key" => "team", "value" => "orders"}}},
            {"flow_remove", %{"path" => "after/0"}},
            {"flow_save", %{}}
          ],
          do: render_click(view, event, params)

      assert {pipeline(ctx).revision, definition(ctx)} == before

      # Back on the draft, and out of History: the draft is drawn.
      view |> element("#pipeline-flow-history-pick-draft") |> render_click()
      assert has_element?(view, "#{@panel} h2", "Revision 1 → draft")

      view |> element("#pipeline-flow-history-pick-1") |> render_click()
      view |> element("#pipeline-flow-mode [phx-value-tab='configuration']") |> render_click()
      assert FlowRequestDraft.drawn?(flow(view))
      assert flow(view).pipeline.priority == 50
      assert has_element?(view, "#pipeline-flow-request-draft")
    end

    test "follows a save of the draft and of the pipeline", ctx do
      view = history(ctx)
      assert has_element?(view, "#pipeline-flow-history-unchanged")

      write_draft(ctx, "2")
      render(view)
      assert has_element?(view, "#pipeline-flow-history-steps", "tag")

      save_pipeline(ctx, %{priority: 60})
      render(view)
      assert has_element?(view, "#{@list} [data-revision='2']", "current")
      assert has_element?(view, "#pipeline-flow-history-behind", "saved once")
      assert has_element?(view, "#{@panel} h2", "Revision 1 → draft")
      refute has_element?(view, "#pipeline-flow-history-meta")

      # Brought up to date, it is compared with the revision it now stands on.
      {:ok, preview} = Drafts.up_to_date(stored(ctx, RequestDraft, ctx.draft.id), %{})
      {:ok, _draft} = Drafts.bring_up_to_date(preview, ctx.admin)
      render(view)
      assert has_element?(view, "#{@panel} h2", "Revision 2 → draft")
      refute has_element?(view, "#pipeline-flow-history-behind")
      assert has_element?(view, "#pipeline-flow-history-steps", "tag")
    end

    test "in Parallel the editor holds the draft, marked", ctx do
      write_draft(ctx, "2")
      view = history(ctx, "&pipeline_layout=parallel")

      assert has_element?(view, ~s|[data-pipeline-step][data-step-id="tag"][data-diff="changed"]|)

      # A version is on the canvas, as in the pipeline's own History.
      view |> element("#pipeline-flow-history-pick-1") |> render_click()
      assert has_element?(view, ".hidden #pipeline-flow-parallel #pipeline-editor-form")

      view |> element("#pipeline-flow-history-pick-draft") |> render_click()
      refute has_element?(view, ".hidden #pipeline-flow-parallel")
      assert has_element?(view, ~s|[data-pipeline-step][data-step-id="tag"][data-diff="changed"]|)
    end
  end
end
