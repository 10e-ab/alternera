defmodule AlterneraWeb.PipelinesLive.TestReviewTest do
  @moduledoc """
  Spec 067 S5 (T056): the failure review of pipeline tests
  (`PipelinesLive.TestReview`), opened from the Pipelines page's
  **Review failures**, a tree node's action and the editor's Tests panel.
  Each item shows a fresh run on the saved pipelines; **Accept new result**
  and **Ignore this field** (a header in this test, a body path in every
  test) make it pass; Previous and Next walk the queue to "All failures
  handled". A log viewer gets no entry, and two people in the review see
  each other.
  """

  # Review sessions live in the application-wide registry, but each is
  # keyed by its own test's tenant, and the licence override reaches them
  # through `$callers`, so tests share the registry without seeing each
  # other's.
  use AlterneraWeb.ConnCase, async: true

  # 10 s timed out on a busy CI runner.
  @async_ms 30_000

  import Phoenix.LiveViewTest
  import Alternera.TestHelpers

  alias Alternera.Licensing
  alias Alternera.ListFixtures
  alias Alternera.MaskingFixtures
  alias Alternera.Pipelines.Pipeline
  alias Alternera.Review.Sessions
  alias Alternera.Testing.IgnoreRuleMatcher
  alias Alternera.Testing.PipelineTest
  alias Alternera.Testing.PipelineTests
  alias Alternera.Testing.Review

  setup do
    tenant = create_tenant(%{name: "T#{System.unique_integer([:positive])}"})
    admin = MaskingFixtures.member(tenant, "tenant_admin", %{name: "Ada"})

    on_exit(fn ->
      if pid = Sessions.lookup(tenant.id),
        do: DynamicSupervisor.terminate_child(Alternera.Editing.SessionSupervisor, pid)
    end)

    {:ok, tenant: tenant, admin: admin}
  end

  # A pipeline whose After step sets X-Part, and a test saved from an
  # exchange it ran on.
  defp pipeline_with_test(ctx, host) do
    pipeline =
      Pipeline
      |> Ash.Changeset.for_create(:create, %{
        tenant_id: ctx.tenant.id,
        name: "p#{System.unique_integer([:positive])}",
        host_pattern: host,
        priority: 100,
        labels: %{"team" => "erp"},
        implementation: [%{"id" => "up", "type" => "upstream"}],
        after: [
          %{
            "id" => "tag",
            "plugin" => "rewrite",
            "settings" => %{"rewrites" => [%{"type" => "headers", "set" => %{"X-Part" => "1"}}]}
          }
        ]
      })
      |> Ash.create!(authorize?: false, tenant: ctx.tenant.id)

    exchange =
      ListFixtures.create_http_exchange(ctx.tenant, %{
        url: "http://#{host}/parts/1",
        direction: :reverse,
        request_headers: %{"accept" => "application/json"},
        status_code: 200,
        upstream: "called",
        applied_pipeline_ids: [pipeline.id],
        response_headers: %{"content-type" => "application/json"},
        original_response: %{"headers" => %{"content-type" => "application/json"}},
        response_storage_type: :inline_text,
        response_text_body: ~s({"partNo":"100000001D","stock":3}),
        response_body_size: 33
      })

    {:ok, test} =
      PipelineTests.save_from_exchange(exchange.id, pipeline.id, ctx.admin, ctx.tenant.id)

    {pipeline, test}
  end

  # The After step is gone: the test fails on X-Part, stored.
  defp break_header(ctx, pipeline) do
    pipeline
    |> Ash.Changeset.for_update(:update, %{after: []})
    |> Ash.update!(authorize?: false, tenant: ctx.tenant.id)

    {:ok, _run, _} = PipelineTests.run_scope({:pipeline, pipeline.id}, ctx.tenant.id)
  end

  # The recorded upstream answers another stock: the body fails on $.stock.
  defp break_body(ctx, pipeline, test) do
    [stub] = fresh(ctx, test).stubs

    stub
    |> Ash.Changeset.for_update(:update_answer, %{
      response_text_body: ~s({"partNo":"100000001D","stock":7})
    })
    |> Ash.update!(authorize?: false, tenant: ctx.tenant.id)

    {:ok, _run, _} = PipelineTests.run_scope({:pipeline, pipeline.id}, ctx.tenant.id)
  end

  defp fresh(ctx, test),
    do: Ash.get!(PipelineTest, test.id, tenant: ctx.tenant.id, authorize?: false, load: :stubs)

  defp stored_outcome(ctx, pipeline, test) do
    PipelineTests.latest_results([to_string(pipeline.id)], ctx.tenant.id)
    |> Map.fetch!(to_string(test.id))
    |> Map.fetch!(:outcome)
  end

  defp open_page(conn, path \\ "/pipelines") do
    {:ok, view, _html} = live(conn, path)
    view
  end

  defp outcome(view) do
    # `render_async/2` waits for the tasks running when it is called. A
    # verdict's task starts the rerun's task from its `handle_async/3`, so
    # the second call waits for that one (and costs nothing without it).
    render_async(view, @async_ms)
    render_async(view, @async_ms)

    [value] =
      view
      |> element("#pipeline-test-review-outcome")
      |> render()
      |> LazyHTML.from_fragment()
      |> LazyHTML.attribute("data-outcome")

    value
  end

  defp gate(on?) do
    Licensing.put_test_override(
      :features,
      Map.new(Licensing.configured_features()) |> Map.put(:collaborative_editing, on?)
    )
  end

  describe "opening the review" do
    setup ctx do
      {pipeline, test} = pipeline_with_test(ctx, "parts.example")
      break_header(ctx, pipeline)
      {:ok, pipeline: pipeline, saved: test, conn: log_in_user(ctx.conn, ctx.admin)}
    end

    test "from the page: the item runs, fails on the header, and Accept makes it pass", ctx do
      view = open_page(ctx.conn)
      view |> element("#pipelines-review-failures") |> render_click()

      assert has_element?(view, "#pipeline-test-review")
      refute has_element?(view, "#pipeline-test-review-position")
      assert has_element?(view, "#pipeline-test-review-pipeline", ctx.pipeline.name)
      assert outcome(view) == "failed"
      assert has_element?(view, "#pipeline-test-review-outcome", "Failed")
      assert has_element?(view, "#pipeline-test-review-headers", "Headers Changed")

      view |> element("#pipeline-test-review-accept") |> render_click()
      assert outcome(view) == "passed"
      assert has_element?(view, "#pipeline-test-review-passes", "Passes now")
      assert has_element?(view, "#pipeline-test-review-headers[data-handled=true]", "Updated")
      refute has_element?(view, "#pipeline-test-review-accept")
      assert stored_outcome(ctx, ctx.pipeline, ctx.saved) == :passed

      view |> element("#pipeline-test-review-next") |> render_click()

      assert has_element?(
               view,
               ~s(#pipeline-test-review-done[data-left="0"]),
               "All failures handled"
             )
    end

    test "from its address: the flow's Tests mode links here", ctx do
      path =
        "/pipelines?" <>
          URI.encode_query(%{
            "test_review" => "failures",
            "test_review_pipeline" => ctx.pipeline.id
          })

      view = open_page(ctx.conn, path)
      render(view)

      assert has_element?(view, "#pipeline-test-review")
      assert has_element?(view, "#pipeline-test-review-pipeline", ctx.pipeline.name)
    end

    test "from a tree node with failures", ctx do
      view = open_page(ctx.conn, "/pipelines?pipelines_group_by=team")
      view |> element("#pipelines-tree-node-review-0") |> render_click()

      refute has_element?(view, "#pipeline-test-review-position")
      assert outcome(view) == "failed"
    end

    test "Ignore a header in this test", ctx do
      view = open_page(ctx.conn)
      view |> element("#pipelines-review-failures") |> render_click()
      assert outcome(view) == "failed"

      # A header is ignored in this test only.
      assert has_element?(view, "#pipeline-test-review-ignore-0-test", "x-part")
      refute has_element?(view, "#pipeline-test-review-ignore-0-tenant")

      view |> element("#pipeline-test-review-ignore-0-test") |> render_click()
      assert outcome(view) == "passed"

      assert %{"headers" => %{"ignored" => [%{"name" => "x-part"}]}} =
               fresh(ctx, ctx.saved).ignored_diff_patterns
    end

    test "a test changed after it opened is refused, read and run again", ctx do
      view = open_page(ctx.conn)
      view |> element("#pipelines-review-failures") |> render_click()
      assert outcome(view) == "failed"
      before = fresh(ctx, ctx.saved)

      # Somebody ignores the header meanwhile, through a write that tells
      # nobody (a verdict's broadcast would reload the review first).
      {:ok, _} =
        PipelineTest.update(
          before,
          %{
            ignored_diff_patterns:
              IgnoreRuleMatcher.add_ignore_rule(before, "headers", %{"name" => "x-part"}),
            expected_updated_at: before.updated_at
          },
          actor: ctx.admin,
          tenant: ctx.tenant.id
        )

      view |> element("#pipeline-test-review-accept") |> render_click()
      assert outcome(view) == "passed"
      assert_push_event(view, "notification", %{type: "error", message: message})
      assert message =~ "changed this test after you opened it"
      assert fresh(ctx, ctx.saved).expectations == before.expectations
    end

    test "with nothing failing it says so and opens nothing", ctx do
      {:ok, _} =
        Review.ignore_pipeline_field(
          fresh(ctx, ctx.saved),
          {:header, "response_header", "x-part"},
          :test,
          actor: ctx.admin,
          tenant: ctx.tenant.id
        )

      view = open_page(ctx.conn)
      view |> element("#pipelines-review-failures") |> render_click()
      refute has_element?(view, "#pipeline-test-review")
      assert_push_event(view, "notification", %{type: "info", message: "No failures to review"})
    end
  end

  test "Ignore a body path in every test", ctx do
    {pipeline, test} = pipeline_with_test(ctx, "parts.example")
    break_body(ctx, pipeline, test)

    view = open_page(log_in_user(ctx.conn, ctx.admin))
    view |> element("#pipelines-review-failures") |> render_click()
    assert outcome(view) == "failed"

    assert has_element?(view, "#pipeline-test-review-ignore-0-tenant", "$.stock")
    view |> element("#pipeline-test-review-ignore-0-tenant") |> render_click()
    assert outcome(view) == "passed"

    tenant = Ash.get!(Alternera.Accounts.Tenant, ctx.tenant.id, authorize?: false)
    assert Enum.any?(tenant.assertion_ignored_field_patterns, &(&1["path"] == "$.stock"))
  end

  test "a test admin may ignore a body path in this test only", ctx do
    {pipeline, test} = pipeline_with_test(ctx, "parts.example")
    break_body(ctx, pipeline, test)

    test_admin = MaskingFixtures.member(ctx.tenant, "test_admin")
    view = open_page(log_in_user(ctx.conn, test_admin))
    view |> element("#pipelines-review-failures") |> render_click()
    assert outcome(view) == "failed"

    assert has_element?(view, "#pipeline-test-review-ignore-0-test", "$.stock")
    refute has_element?(view, "#pipeline-test-review-ignore-0-tenant")
  end

  test "laid out as Review Changes: updating the headers leaves the body", ctx do
    {pipeline, test} = pipeline_with_test(ctx, "a.example")
    break_header(ctx, pipeline)
    break_body(ctx, pipeline, test)

    view = open_page(log_in_user(ctx.conn, ctx.admin))
    view |> element("#pipelines-review-failures", "Review 1 failure") |> render_click()
    assert outcome(view) == "failed"
    refute has_element?(view, "#pipeline-test-review-position")
    assert has_element?(view, "#pipeline-test-review-headers", "Headers Changed")
    assert has_element?(view, "#pipeline-test-review-failures", "Body Changed")

    view |> element("#pipeline-test-review-update-headers") |> render_click()
    # Twice, for the reason `outcome/1` gives: the verdict starts the rerun.
    render_async(view, @async_ms)
    render_async(view, @async_ms)
    assert has_element?(view, "#pipeline-test-review-headers[data-handled=true]", "Updated")
    assert has_element?(view, "#pipeline-test-review-update-headers[disabled]")
    assert has_element?(view, "#pipeline-test-review-failures", "Body Changed")
    refute has_element?(view, "[data-handled=false]#pipeline-test-review-headers")
  end

  test "a page per step: the spy's names its step, the response's come last", ctx do
    {pipeline, test} = pipeline_with_test(ctx, "a.example")

    spy = %{
      "id" => Ash.UUID.generate(),
      "type" => "step_output",
      "enabled" => true,
      "pipeline_id" => pipeline.id,
      "step_id" => "up",
      "side" => "response",
      "part" => "status",
      "operator" => "equals",
      "value" => "418"
    }

    expectations = Map.update!(test.expectations, "assertions", &[spy | &1])

    {:ok, _test} =
      PipelineTest.accept_result(test, expectations, %{expected_updated_at: test.updated_at},
        authorize?: false,
        tenant: ctx.tenant.id
      )

    break_header(ctx, pipeline)

    view = open_page(log_in_user(ctx.conn, ctx.admin))
    view |> element("#pipelines-review-failures") |> render_click()
    assert outcome(view) == "failed"

    assert has_element?(view, "#pipeline-test-review-page", "up · Upstream")
    assert has_element?(view, "#pipeline-test-review-page-position", "Page 1 of 2")
    assert has_element?(view, "#pipeline-test-review-failures", "Output of up · Upstream changed")
    refute has_element?(view, "#pipeline-test-review-headers")

    view |> element("#pipeline-test-review-next") |> render_click()
    assert has_element?(view, "#pipeline-test-review-page", "Response")
    assert has_element?(view, "#pipeline-test-review-headers", "Headers Changed")
    refute has_element?(view, "#pipeline-test-review-failures", "Output of up")

    view |> element("#pipeline-test-review-previous") |> render_click()
    assert has_element?(view, "#pipeline-test-review-page-position", "Page 1 of 2")
  end

  test "the flow's other tabs link to the review, and closing it comes back", ctx do
    {pipeline, _test} = pipeline_with_test(ctx, "a.example")
    break_header(ctx, pipeline)
    conn = log_in_user(ctx.conn, ctx.admin)

    {:ok, view, _html} = live(conn, "/pipelines/#{pipeline.id}/flow")
    render_async(view, @async_ms)
    assert has_element?(view, "#pipeline-flow-review-failures", "Review 1 failure")

    view |> element("#pipeline-flow-mode-tests") |> render_click()
    refute has_element?(view, "#pipeline-flow-review-failures")
    assert has_element?(view, "#pipeline-flow-tests-review")

    page =
      open_page(
        conn,
        "/pipelines?test_review=failures&test_review_from=flow&test_review_tab=configuration&test_review_pipeline=#{pipeline.id}"
      )

    page |> element("#pipeline-test-review-close-x") |> render_click()
    assert_redirect(page, "/pipelines/#{pipeline.id}/flow")
  end

  test "closing a review opened from a Workbench tab stays on the page", ctx do
    {pipeline, _test} = pipeline_with_test(ctx, "a.example")
    break_header(ctx, pipeline)

    view =
      open_page(
        log_in_user(ctx.conn, ctx.admin),
        "/pipelines?test_review=failures&test_review_from=workbench&test_review_pipeline=#{pipeline.id}" <>
          "&pipeline_layout=horizontal"
      )

    view |> element("#pipeline-test-review-close-x") |> render_click()
    refute has_element?(view, "#pipeline-test-review")
    # The URL forgets the review, so a reload does not open it again.
    assert_patch(view, "/pipelines?pipeline_layout=horizontal")
  end

  test "the review finds a failure the stored result does not know of", ctx do
    {pipeline, test} = pipeline_with_test(ctx, "a.example")
    {:ok, _run, _} = PipelineTests.run_scope({:pipeline, pipeline.id}, ctx.tenant.id)

    pipeline
    |> Ash.Changeset.for_update(:update, %{after: []})
    |> Ash.update!(authorize?: false, tenant: ctx.tenant.id)

    view = open_page(log_in_user(ctx.conn, ctx.admin))
    view |> element("#pipelines-review-failures") |> render_click()
    assert has_element?(view, "#pipeline-test-review-name", test.name)
  end

  test "closing a review opened from the flow goes back to the flow", ctx do
    {pipeline, test} = pipeline_with_test(ctx, "a.example")
    break_header(ctx, pipeline)

    view =
      open_page(
        log_in_user(ctx.conn, ctx.admin),
        "/pipelines?test_review=failures&test_review_from=flow&test_review_tab=tests&test_review_pipeline=#{pipeline.id}" <>
          "&test_review_tests=#{test.id}"
      )

    assert has_element?(view, "#pipeline-test-review")
    view |> element("#pipeline-test-review-close-x") |> render_click()
    assert_redirect(view, "/pipelines/#{pipeline.id}/flow?pipeline_tab=tests")
  end

  test "in the Workbench the flow's review opens over it and closes back to the tab", ctx do
    {pipeline, test} = pipeline_with_test(ctx, "a.example")
    break_header(ctx, pipeline)
    set_feature_flag(:workbench_enabled, true)

    {:ok, view, _html} =
      live_isolated(log_in_user(ctx.conn, ctx.admin), AlterneraWeb.WorkbenchLive, session: %{})

    render_hook(view, "init", %{"url" => "http://localhost/pipelines", "stored" => nil})
    key = "pipeline-flow:#{pipeline.id}"
    render_hook(view, "open", %{"item" => key})
    render_async(view, @async_ms)

    button = "#" <> AlterneraWeb.Workbench.item_dom_id(key) <> "-flow-review-failures"
    assert has_element?(view, button, "Review 1 failure")

    view |> element(button) |> render_click()
    render_async(view, @async_ms)

    assert has_element?(view, "#pipeline-test-review-name", test.name)
    # The frame takes no Escape while the review is open: it would minimise the Workbench.
    refute has_element?(view, "#workbench-modal[phx-window-keydown]")

    view |> element("#pipeline-test-review-close-x") |> render_click()

    refute has_element?(view, "#pipeline-test-review")
    assert has_element?(view, "#workbench-tab-0-select")
    assert has_element?(view, "#workbench-modal[phx-window-keydown='minimise']")
  end

  test "a review the Workbench may not open leaves its frame closable", ctx do
    {pipeline, _test} = pipeline_with_test(ctx, "a.example")
    break_header(ctx, pipeline)
    set_feature_flag(:workbench_enabled, true)
    viewer = MaskingFixtures.member(ctx.tenant, "log_viewer")

    {:ok, view, _html} =
      live_isolated(log_in_user(ctx.conn, viewer), AlterneraWeb.WorkbenchLive, session: %{})

    render_hook(view, "init", %{"url" => "http://localhost/pipelines", "stored" => nil})
    render_hook(view, "open", %{"item" => "pipeline-flow:#{pipeline.id}"})
    render_async(view, @async_ms)

    render_hook(view, "open_test_review", %{
      "mode" => "failures",
      "pipeline" => pipeline.id,
      "tenant" => ctx.tenant.id
    })

    refute has_element?(view, "#pipeline-test-review")
    assert has_element?(view, "#workbench-modal[phx-window-keydown='minimise']")
  end

  test "Previous and Next walk the queue to its end", ctx do
    {first, _} = pipeline_with_test(ctx, "a.example")
    {second, _} = pipeline_with_test(ctx, "b.example")
    break_header(ctx, first)
    break_header(ctx, second)

    view = open_page(log_in_user(ctx.conn, ctx.admin))
    view |> element("#pipelines-review-failures") |> render_click()
    assert has_element?(view, "#pipeline-test-review-position", "1 of 2")
    assert has_element?(view, "#pipeline-test-review-previous[disabled]")
    assert outcome(view) == "failed"

    view |> element("#pipeline-test-review-next") |> render_click()
    assert has_element?(view, "#pipeline-test-review-position", "2 of 2")
    assert outcome(view) == "failed"

    view |> element("#pipeline-test-review-previous") |> render_click()
    assert has_element?(view, "#pipeline-test-review-position", "1 of 2")

    view |> element("#pipeline-test-review-next") |> render_click()
    view |> element("#pipeline-test-review-next") |> render_click()
    # Nothing was handled: the end says so, not "All failures handled".
    assert has_element?(
             view,
             ~s(#pipeline-test-review-done[data-left="2"]),
             "2 failures not handled"
           )

    refute has_element?(view, "#pipeline-test-review-done", "All failures handled")
    refute has_element?(view, "#pipeline-test-review-next")

    view |> element("#pipeline-test-review-previous") |> render_click()
    assert has_element?(view, "#pipeline-test-review-position", "2 of 2")
    view |> element("#pipeline-test-review-next") |> render_click()

    view |> element("#pipeline-test-review-close") |> render_click()
    refute has_element?(view, "#pipeline-test-review")
  end

  test "two people in the review see each other", ctx do
    gate(true)
    {first, _} = pipeline_with_test(ctx, "a.example")
    {second, _} = pipeline_with_test(ctx, "b.example")
    break_header(ctx, first)
    break_header(ctx, second)

    bob = MaskingFixtures.member(ctx.tenant, "tenant_admin", %{name: "Bob"})
    ada_view = open_page(log_in_user(build_conn(), ctx.admin))
    bob_view = open_page(log_in_user(build_conn(), bob))

    ada_view |> element("#pipelines-review-failures") |> render_click()
    # The click opens the review with `send_update`, which the page handles
    # after the click's reply: until a render waits for it, Ada's opening
    # (a run of the tests, the join, the claim) races Bob's, and when his
    # claim lands first he is the one on the first item.
    assert has_element?(ada_view, "#pipeline-test-review-position", "1 of 2")
    bob_view |> element("#pipelines-review-failures") |> render_click()

    # Bob's claim passes over the item Ada is on.
    assert has_element?(bob_view, "#pipeline-test-review-position", "2 of 2")

    # A session message reaches the page, which hands it on with
    # `send_update`: two round trips see it.
    for view <- [ada_view, bob_view] do
      render(view)
      render(view)
    end

    assert has_element?(
             ada_view,
             "#pipeline-test-review-presence [data-editing-participant]",
             "Bob"
           )

    assert has_element?(
             bob_view,
             "#pipeline-test-review-presence [data-editing-participant]",
             "Ada"
           )

    assert has_element?(ada_view, "#pipeline-test-review-presence [data-editing-place]", "2")

    render_async(ada_view, @async_ms)
    render_async(bob_view, @async_ms)
  end

  test "one person in two tabs: a verdict in one reloads the item in the other", ctx do
    gate(true)
    {pipeline, _test} = pipeline_with_test(ctx, "parts.example")
    break_header(ctx, pipeline)

    first = open_page(log_in_user(build_conn(), ctx.admin))
    second = open_page(log_in_user(build_conn(), ctx.admin))
    first |> element("#pipelines-review-failures") |> render_click()
    second |> element("#pipelines-review-failures") |> render_click()

    # One item: both tabs are on it.
    assert outcome(first) == "failed"
    assert outcome(second) == "failed"

    first |> element("#pipeline-test-review-accept") |> render_click()
    assert outcome(first) == "passed"

    # The verdict reaches the other tab through the page's `send_update`.
    render(second)
    render(second)
    assert outcome(second) == "passed"

    assert_push_event(second, "notification", %{type: "info", message: "Ada decided on this test"})

    # The tab that decided does not hear its own verdict as somebody else's.
    render(first)
    refute_push_event(first, "notification", %{type: "info"})
  end
end
