defmodule AlterneraProxyWeb.PipelinesLive.TestReviewUpdatesTest do
  @moduledoc """
  Spec 067 S7 (T067): staleness on a pipeline test's stubs, in the UI. The
  editor's Tests panel checks a test (**Check staleness**) and shows its
  **Update** pill; the Pipelines page shows the tests with updates per
  pipeline and per tree node. **Review updates** (the panel, the page, a
  node) opens `TestReview`'s update mode: **Update the saved answer**,
  **Ignore this field** and **Dismiss** settle the item. A log viewer sees
  the badges and nothing to act with; without `test_staleness` there is no
  Check staleness.
  """

  # async: false — review sessions live in the application-wide registry,
  # and the licence override reaches the LiveView through `$callers`.
  use AlterneraProxyWeb.ConnCase, async: false

  import Phoenix.LiveViewTest
  import AlterneraProxy.TestHelpers

  alias AlterneraProxy.Licensing
  alias AlterneraProxy.ListFixtures
  alias AlterneraProxy.MaskingFixtures
  alias AlterneraProxy.Pipelines.Pipeline
  alias AlterneraProxy.Review.Sessions
  alias AlterneraProxy.Testing.PipelineTests
  alias AlterneraProxy.Testing.PipelineTestStub
  alias AlterneraProxy.Testing.Review
  alias AlterneraProxy.Testing.TestUpdateCandidate
  alias AlterneraProxy.Workers.TestStalenessChecker

  require Ash.Query

  setup do
    tenant = create_tenant(%{name: "T#{System.unique_integer([:positive])}"})
    admin = MaskingFixtures.member(tenant, "tenant_admin", %{name: "Ada"})

    on_exit(fn ->
      if pid = Sessions.lookup(tenant.id),
        do: DynamicSupervisor.terminate_child(AlterneraProxy.Editing.SessionSupervisor, pid)
    end)

    pipeline =
      Pipeline
      |> Ash.Changeset.for_create(:create, %{
        tenant_id: tenant.id,
        name: "p#{System.unique_integer([:positive])}",
        host_pattern: "parts.example",
        priority: 100,
        labels: %{"team" => "erp"},
        implementation: [%{"id" => "up", "plugin" => "upstream"}]
      })
      |> Ash.create!(authorize?: false, tenant: tenant.id)

    # Outside the staleness window (24 h): the saved answer is not a live
    # sample of its own. The newer exchange answers another stock.
    saved = exchange(tenant, pipeline, ~s({"partNo":"1","stock":3}), -2 * 86_400)
    {:ok, test} = PipelineTests.save_from_exchange(saved.id, pipeline.id, admin, tenant.id)
    exchange(tenant, pipeline, ~s({"partNo":"1","stock":7}), -60)

    {:ok, tenant: tenant, admin: admin, pipeline: pipeline, saved: test}
  end

  defp exchange(tenant, pipeline, body, offset_s) do
    exchange =
      ListFixtures.create_http_exchange(tenant, %{
        url: "http://parts.example/parts/1",
        method: "GET",
        direction: :reverse,
        request_headers: %{"accept" => "application/json", "host" => "parts.example"},
        status_code: 200,
        upstream: "called",
        applied_pipeline_ids: [pipeline.id],
        response_headers: %{"content-type" => "application/json"},
        response_content_type: "application/json",
        response_storage_type: :inline_text,
        response_text_body: body,
        response_body_size: byte_size(body),
        requested_at: DateTime.add(DateTime.utc_now(), offset_s, :second)
      })

    # The staleness window reads `created_at`.
    import Ecto.Query

    AlterneraProxy.Repo.update_all(
      from(e in AlterneraProxy.Proxy.HttpExchange, where: e.id == ^exchange.id),
      set: [created_at: DateTime.add(DateTime.utc_now(), offset_s, :second)]
    )

    exchange
  end

  defp check!(ctx) do
    assert %{candidates_created: created} =
             TestStalenessChecker.check_pipeline_test(ctx.saved.id, ctx.tenant.id)

    assert created >= 1
    :ok
  end

  defp stub(ctx) do
    PipelineTestStub
    |> Ash.Query.filter(pipeline_test_id == ^ctx.saved.id and kind == :upstream)
    |> Ash.read_one!(tenant: ctx.tenant.id, authorize?: false)
  end

  defp candidates(ctx) do
    stub_id = stub(ctx).id

    TestUpdateCandidate
    |> Ash.Query.filter(pipeline_test_stub_id == ^stub_id)
    |> Ash.read!(tenant: ctx.tenant.id, authorize?: false)
  end

  defp open_page(conn, path \\ "/pipelines") do
    {:ok, view, _html} = live(conn, path)
    view
  end

  defp open_panel(conn, ctx) do
    view = open_page(conn, "/pipelines/#{ctx.pipeline.id}/edit")
    view |> element("#pipeline-tests-toggle") |> render_click()
    view
  end

  # Opens the update review from the page and waits for nothing: an
  # update item runs nothing on opening.
  defp open_review(ctx) do
    view = open_page(log_in_user(ctx.conn, ctx.admin), "/pipelines?pipelines_group_by=team")
    assert has_element?(view, "#pipelines-tree-node-updates-0")
    view |> element("#pipelines-review-updates") |> render_click()
    assert has_element?(view, "#pipeline-test-review")
    view
  end

  # A verdict runs off the LiveView process; the page reads the badges
  # again on the message the review sends it.
  defp settle(view) do
    render_async(view, 10_000)
    render(view)
  end

  describe "the Tests panel" do
    test "Check staleness finds the update and shows the badge", ctx do
      view = open_panel(log_in_user(ctx.conn, ctx.admin), ctx)
      row = "#pipeline-test-#{ctx.saved.id}"

      refute has_element?(view, "#{row}-updates")
      refute has_element?(view, "#pipeline-tests-review-updates")

      view |> element("#{row}-staleness") |> render_click()
      render_async(view, 10_000)

      assert_push_event(view, "notification", %{type: "info", message: "1 update found"})
      assert has_element?(view, "#{row}-updates", "1 update")
      assert has_element?(view, "#pipeline-tests-review-updates", "Review 1 update")
      assert [_candidate] = candidates(ctx)
    end

    test "Review updates opens the review on this pipeline's updates", ctx do
      check!(ctx)
      view = open_panel(log_in_user(ctx.conn, ctx.admin), ctx)

      assert has_element?(view, "#pipeline-test-#{ctx.saved.id}-updates", "1 update")
      view |> element("#pipeline-tests-review-updates") |> render_click()

      assert has_element?(view, "#pipeline-test-review", "Review update")
      assert has_element?(view, "#pipeline-test-review-position", "1 of 1")
      assert has_element?(view, "#pipeline-test-review-name", ctx.saved.name)
      assert has_element?(view, "#pipeline-test-review-pipeline", ctx.pipeline.name)
      assert has_element?(view, "#pipeline-test-review-update-stub", "The upstream's answer")
      assert has_element?(view, "#pipeline-test-review-update-status", "Unchanged (200)")
      assert has_element?(view, "#pipeline-test-review-update-body", "stock")
      assert has_element?(view, "#pipeline-test-review-update-ignore-0-test", "$.stock")
      assert has_element?(view, "#pipeline-test-review-update-answer")
      assert has_element?(view, "#pipeline-test-review-dismiss")
      refute has_element?(view, "#pipeline-test-review-accept")
    end

    test "without test_staleness there is no Check staleness", ctx do
      Licensing.put_test_override(:features, %{test_staleness: false})
      on_exit(fn -> Licensing.delete_test_override(:features) end)

      view = open_panel(log_in_user(ctx.conn, ctx.admin), ctx)
      assert has_element?(view, "#pipeline-test-#{ctx.saved.id}-run")
      refute has_element?(view, "#pipeline-test-#{ctx.saved.id}-staleness")
    end
  end

  describe "the Pipelines page" do
    setup ctx do
      check!(ctx)
      {:ok, conn: log_in_user(ctx.conn, ctx.admin)}
    end

    test "shows the tests with updates per pipeline and opens the review", ctx do
      table = open_page(ctx.conn, "/pipelines?pipelines_view=table")

      assert has_element?(
               table,
               "#pipeline-tests-#{ctx.pipeline.id}-updates",
               "1 test with updates"
             )

      view = open_page(ctx.conn)

      view |> element("#pipelines-review-updates") |> render_click()
      assert has_element?(view, "#pipeline-test-review", "Review update")
      assert has_element?(view, "#pipeline-test-review-name", ctx.saved.name)
    end

    test "a tree node shows its count and reviews its updates", ctx do
      view = open_page(ctx.conn, "/pipelines?pipelines_group_by=team")
      assert has_element?(view, "#pipelines-tree-node-updates-0", "1 test with updates")
      render_click(view, "toggle_labels_node", %{"path" => "0"})
      assert has_element?(view, "#pipeline-tree-tests-#{ctx.pipeline.id}-updates")

      view |> element("#pipelines-tree-node-review-updates-0") |> render_click()
      assert has_element?(view, "#pipeline-test-review-position", "1 of 1")
      assert has_element?(view, "#pipeline-test-review-update-stub", "The upstream's answer")
    end
  end

  describe "verdicts" do
    setup ctx do
      check!(ctx)
      :ok
    end

    test "Update the saved answer takes the newer answer and the badge goes", ctx do
      view = open_review(ctx)
      view |> element("#pipeline-test-review-update-answer") |> render_click()
      settle(view)

      assert_push_event(view, "notification", %{
        type: "success",
        message: "Saved answer updated; the test ran again"
      })

      assert has_element?(view, "#pipeline-test-review-done", "All updates handled")
      assert Enum.all?(candidates(ctx), &(&1.applied_at != nil))
      assert stub(ctx).response_text_body == ~s({"partNo":"1","stock":7})

      refute has_element?(view, "#pipelines-review-updates")
      refute has_element?(view, "#pipelines-tree-node-updates-0")
    end

    test "Ignore $.stock in this test dismisses the update by the sweep", ctx do
      view = open_review(ctx)
      view |> element("#pipeline-test-review-update-ignore-0-test") |> render_click()
      settle(view)

      assert has_element?(view, "#pipeline-test-review-done", "All updates handled")
      assert Enum.all?(candidates(ctx), &(&1.dismissed_at != nil))
      assert stub(ctx).response_text_body == ~s({"partNo":"1","stock":3})
    end

    test "Dismiss keeps the saved answer", ctx do
      view = open_review(ctx)
      view |> element("#pipeline-test-review-dismiss") |> render_click()
      settle(view)

      assert has_element?(view, "#pipeline-test-review-done", "All updates handled")
      assert [candidate] = candidates(ctx)
      assert candidate.dismissed_at
      assert candidate.dismissed_reason == "Dismissed from the pipeline test review"
      assert stub(ctx).response_text_body == ~s({"partNo":"1","stock":3})
    end

    test "a settled update drops out of a review opened before it", ctx do
      view = open_review(ctx)
      [candidate] = candidates(ctx)

      # Unannounced: a broadcast verdict would reload the review first.
      Review.dismiss_candidate(candidate.id, "elsewhere",
        actor: ctx.admin,
        tenant: ctx.tenant.id,
        notify: false
      )

      view |> element("#pipeline-test-review-dismiss") |> render_click()
      settle(view)

      assert_push_event(view, "notification", %{
        type: "info",
        message: "Somebody already handled this update"
      })

      assert has_element?(view, "#pipeline-test-review-done", "All updates handled")
    end
  end

  test "a log viewer sees the badges and has nothing to act with", ctx do
    check!(ctx)
    viewer = log_in_user(ctx.conn, MaskingFixtures.member(ctx.tenant, "log_viewer"))

    view = open_page(viewer, "/pipelines?pipelines_group_by=team")
    assert has_element?(view, "#pipelines-tree-node-updates-0")
    refute has_element?(view, "#pipelines-review-updates")
    refute has_element?(view, "#pipelines-tree-node-review-updates-0")

    render_click(view, "review_pipeline_test_updates", %{})
    render_click(view, "node_review_test_updates", %{"path" => "0"})
    refute has_element?(view, "#pipeline-test-review")

    editor = open_panel(viewer, ctx)
    row = "#pipeline-test-#{ctx.saved.id}"
    assert has_element?(editor, "#{row}-updates", "1 update")
    refute has_element?(editor, "#{row}-staleness")
    refute has_element?(editor, "#pipeline-tests-review-updates")

    editor
    |> with_target("[id^='pipeline-editor-component-']")
    |> render_click("tests_check_staleness", %{"id" => ctx.saved.id})

    editor
    |> with_target("[id^='pipeline-editor-component-']")
    |> render_click("tests_review_updates", %{})

    render_async(editor, 10_000)
    refute has_element?(editor, "#pipeline-test-review")
    assert [candidate] = candidates(ctx)
    assert is_nil(candidate.dismissed_at) and is_nil(candidate.applied_at)
  end
end
