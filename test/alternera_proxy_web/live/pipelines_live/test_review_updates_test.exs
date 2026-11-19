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
        implementation: [%{"id" => "up", "type" => "upstream"}]
      })
      |> Ash.create!(authorize?: false, tenant: tenant.id)

    # Outside the staleness window (24 h): the saved answer is not a live
    # sample of its own. The newer exchange answers another stock.
    saved = exchange(tenant, pipeline, ~s({"partNo":"1","stock":3}), -2 * 86_400)
    {:ok, test} = PipelineTests.save_from_exchange(saved.id, pipeline.id, admin, tenant.id)
    exchange(tenant, pipeline, ~s({"partNo":"1","stock":7}), -60)

    # Compared in full: under the structure-only default another stock is
    # no update (`PipelineTestStructureStalenessTest`).
    test =
      test
      |> Ash.Changeset.for_update(:update, %{staleness: %{"compare" => "full"}})
      |> Ash.update!(authorize?: false, tenant: tenant.id)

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
      refute has_element?(view, "#pipeline-test-review-position")
      assert has_element?(view, "#pipeline-test-review-update-stub", "The upstream's answer")
    end

    # A verdict from outside the page (an MCP tool, the API, another tab)
    # reaches the tree too: `Review.settle_candidate/3` announces it on
    # `"pipeline_tests:<tenant>"`, not only the review the page has open.
    test "an update dismissed elsewhere leaves the tree's count", ctx do
      view = open_page(ctx.conn, "/pipelines?pipelines_group_by=team")
      assert has_element?(view, "#pipelines-tree-node-updates-0", "1 test with updates")
      assert has_element?(view, "#pipelines-review-updates")

      for candidate <- candidates(ctx) do
        assert {:ok, _} =
                 Review.dismiss_candidate(candidate.id, "Dismissed through the API",
                   actor: ctx.admin,
                   tenant: ctx.tenant.id
                 )
      end

      render_async(view, 10_000)
      refute has_element?(view, "#pipelines-tree-node-updates-0")
      refute has_element?(view, "#pipelines-review-updates")
    end

    # The table shows a row's tests in a column of their own, and reads them
    # again when an update is settled elsewhere.
    test "the table's Tests column shows the update and leaves it when dismissed elsewhere",
         ctx do
      table = open_page(ctx.conn, "/pipelines?pipelines_view=table")

      assert has_element?(
               table,
               "#pipeline-tests-#{ctx.pipeline.id}-updates",
               "1 test with updates"
             )

      for candidate <- candidates(ctx) do
        assert {:ok, _} =
                 Review.dismiss_candidate(candidate.id, "Dismissed through the API",
                   actor: ctx.admin,
                   tenant: ctx.tenant.id
                 )
      end

      render_async(table, 10_000)
      refute has_element?(table, "#pipeline-tests-#{ctx.pipeline.id}-updates")
    end

    # The flow's Tests tab counts the updates per test: the counts were once
    # read with the pipeline's id in place of its tests' ids, and so were none.
    # An open flow hears a verdict made anywhere and reads its counts again.
    test "the flow's Tests tab leaves the update dismissed elsewhere", ctx do
      {:ok, view, _html} = live(ctx.conn, ~p"/pipelines/#{ctx.pipeline}/flow?pipeline_tab=tests")
      render_async(view, 10_000)
      assert has_element?(view, "#pipeline-flow-test-#{ctx.saved.id}-updates", "1 update")
      # The list row says so too, without picking the test.
      assert has_element?(view, "#pipeline-flow-test-#{ctx.saved.id}-row-updates", "1 update")

      for candidate <- candidates(ctx) do
        assert {:ok, _} =
                 Review.dismiss_candidate(candidate.id, "Dismissed through the API",
                   actor: ctx.admin,
                   tenant: ctx.tenant.id
                 )
      end

      render_async(view, 10_000)
      refute has_element?(view, "#pipeline-flow-test-#{ctx.saved.id}-updates")
      refute has_element?(view, "#pipeline-flow-tests-review-updates")
    end

    # The same flow as a Workbench tab: the Workbench follows the tenant's
    # pipeline tests and offers their events to every tab.
    test "a Workbench flow tab's Tests leave the update dismissed elsewhere", ctx do
      set_feature_flag(:workbench_enabled, true)
      {:ok, view, _html} = live_isolated(ctx.conn, AlterneraProxyWeb.WorkbenchLive, session: %{})

      render_hook(view, "init", %{
        "url" => "http://localhost/pipelines?pipeline_tab=tests",
        "stored" => nil
      })

      render_hook(view, "open", %{"item" => "pipeline-flow:#{ctx.pipeline.id}"})
      render_async(view, 10_000)
      pill = "[id$='-test-#{ctx.saved.id}-updates']"
      assert has_element?(view, pill, "1 update")

      for candidate <- candidates(ctx) do
        assert {:ok, _} =
                 Review.dismiss_candidate(candidate.id, "Dismissed through the API",
                   actor: ctx.admin,
                   tenant: ctx.tenant.id
                 )
      end

      render_async(view, 10_000)
      refute has_element?(view, pill)
    end

    test "the flow's Tests tab shows the test's update and Review updates", ctx do
      {:ok, view, _html} = live(ctx.conn, ~p"/pipelines/#{ctx.pipeline}/flow?pipeline_tab=tests")
      render_async(view, 10_000)

      assert has_element?(view, "#pipeline-flow-tests-review-updates", "Review 1 update")
      assert has_element?(view, "#pipeline-flow-test-#{ctx.saved.id}-updates", "1 update")
      # The list row says so too, without picking the test.
      assert has_element?(view, "#pipeline-flow-test-#{ctx.saved.id}-row-updates", "1 update")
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

    test "a structure-only update says what it compared and lists the paths", ctx do
      Enum.each(candidates(ctx), &Ash.destroy!(&1, authorize?: false, tenant: ctx.tenant.id))

      ctx.saved
      |> Ash.Changeset.for_update(:update, %{staleness: %{"compare" => "structure"}})
      |> Ash.update!(authorize?: false, tenant: ctx.tenant.id)

      exchange(ctx.tenant, ctx.pipeline, ~s({"partNo":"1","stock":9,"bin":"A"}), -30)
      check!(ctx)

      view = open_review(ctx)

      assert has_element?(
               view,
               "#pipeline-test-review-update-summary",
               "compares the saved answer's structure only"
             )

      assert has_element?(view, "#pipeline-test-review-update-body", "+ $.bin")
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

  # An open flow reads its counts again for a check of one of its own
  # tests only: a scheduled scan sends one completion per test of the tenant.
  test "a flow's counts follow checks of its own tests only" do
    alias AlterneraProxyWeb.PipelinesLive.FlowTests

    state = %{tests: %{list: [%{id: "mine"}]}}
    assert FlowTests.concerns?(state, {:pipeline_test_staleness_complete, "mine", %{}})
    refute FlowTests.concerns?(state, {:pipeline_test_staleness_complete, "theirs", %{}})
    refute FlowTests.concerns?(%{tests: nil}, {:pipeline_test_staleness_complete, "mine", %{}})
    assert FlowTests.concerns?(state, {:pipeline_test_updates_changed})
    assert FlowTests.concerns?(state, {:pipeline_test_run, "run", %{}})
  end
end
