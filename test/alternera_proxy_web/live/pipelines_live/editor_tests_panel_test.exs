defmodule AlterneraProxyWeb.PipelinesLive.EditorTestsPanelTest do
  @moduledoc """
  Spec 067 S3 (T033–T035): the pipeline editor's **Tests** panel and the
  preview's **Save as pipeline test**. The panel lists the pipeline's
  tests; **Run all** runs them on the draft (a pass, then a failure with
  the expectation once a draft change breaks it); **Accept new result**
  makes it pass again; a test reading a `[REDACTED]` header carries a
  warning. A log viewer may run tests but gets neither Save, Accept nor
  Delete.
  """

  # async: false — the module-level Logger override below is process-global.
  use AlterneraProxyWeb.ConnCase, async: false

  import Phoenix.LiveViewTest
  import AlterneraProxy.TestHelpers

  alias AlterneraProxy.ListFixtures
  alias AlterneraProxy.MaskingFixtures
  alias AlterneraProxy.Pipelines.Pipeline
  alias AlterneraProxy.Testing.PipelineTest
  alias AlterneraProxy.Testing.PipelineTests

  @notify_timeout 5_000

  setup do
    for module <- [AlterneraProxyWeb.PipelinesLive.TestsPanel] do
      Logger.put_module_level(module, :warning)
      on_exit(fn -> Logger.delete_module_level(module) end)
    end

    tenant = create_tenant(%{name: "T#{System.unique_integer([:positive])}"})
    {:ok, tenant: tenant, admin: MaskingFixtures.member(tenant, "tenant_admin")}
  end

  defp add_pipeline(tenant, attrs) do
    Pipeline
    |> Ash.Changeset.for_create(
      :create,
      Map.merge(
        %{
          tenant_id: tenant.id,
          name: "p#{System.unique_integer([:positive])}",
          host_pattern: "parts.example",
          priority: 100,
          implementation: [%{"id" => "up", "plugin" => "upstream"}]
        },
        attrs
      )
    )
    |> Ash.create!(authorize?: false, tenant: tenant.id)
  end

  defp set_header(id, name, value),
    do: %{
      "id" => id,
      "plugin" => "rewrite",
      "settings" => %{"rewrites" => [%{"type" => "headers", "set" => %{name => value}}]}
    }

  defp exchange(tenant, pipeline, attrs \\ %{}) do
    ListFixtures.create_http_exchange(
      tenant,
      Map.merge(
        %{
          url: "http://parts.example/parts/1",
          direction: :reverse,
          request_headers: %{"accept" => "application/json"},
          status_code: 200,
          upstream: "called",
          applied_pipeline_ids: [pipeline.id],
          response_headers: %{"content-type" => "application/json", "x-part" => "1"},
          original_response: %{"headers" => %{"content-type" => "application/json"}},
          response_storage_type: :inline_text,
          response_text_body: ~s({"partNo":"100000001D"}),
          response_body_size: 23
        },
        attrs
      )
    )
  end

  defp link_exchange(pipeline, exchange) do
    pipeline
    |> Ash.Changeset.for_update(:update, %{source_exchange_id: exchange.id})
    |> Ash.update!(authorize?: false, tenant: pipeline.tenant_id)
  end

  defp open_tests(conn, pipeline) do
    {:ok, view, _html} = live(conn, "/pipelines/#{pipeline.id}/edit")
    view |> element("#pipeline-tests-toggle") |> render_click()
    assert has_element?(view, "#pipeline-tests")
    view
  end

  defp outcome(view, test) do
    render_async(view, 10_000)

    [value] =
      view
      |> element("#pipeline-test-#{test.id}-outcome")
      |> render()
      |> LazyHTML.from_fragment()
      |> LazyHTML.attribute("data-outcome")

    value
  end

  describe "a tenant admin" do
    setup %{conn: conn, tenant: tenant, admin: admin} do
      pipeline = add_pipeline(tenant, %{after: [set_header("tag", "X-Part", "1")]})
      ex = exchange(tenant, pipeline)
      {:ok, test} = PipelineTests.save_from_exchange(ex.id, pipeline.id, admin, tenant.id)
      {:ok, conn: log_in_user(conn, admin), pipeline: pipeline, saved: test, exchange: ex}
    end

    test "lists the test, runs it on the draft, and accepts a new result", ctx do
      view = open_tests(ctx.conn, ctx.pipeline)

      assert has_element?(view, "#pipeline-test-#{ctx.saved.id}", "GET /parts/1")
      assert outcome(view, ctx.saved) == "not_run"

      view |> element("#pipeline-tests-run-all") |> render_click()
      assert outcome(view, ctx.saved) == "passed"
      assert has_element?(view, "#pipeline-test-#{ctx.saved.id}-outcome", "Passed")

      # A draft change, not saved: the After step that sets X-Part is off.
      view |> element("#pipeline-step-after-0-enabled") |> render_click()
      view |> element("#pipeline-tests-run-all") |> render_click()

      assert outcome(view, ctx.saved) == "failed"
      assert has_element?(view, "#pipeline-test-#{ctx.saved.id}-failures", "x-part")

      refute Ash.get!(Pipeline, ctx.pipeline.id, authorize?: false, tenant: ctx.tenant.id).after ==
               []

      view |> element("#pipeline-test-#{ctx.saved.id}-accept") |> render_click()
      assert_push_event(view, "notification", %{type: "success"}, @notify_timeout)
      assert outcome(view, ctx.saved) == "passed"
      refute has_element?(view, "#pipeline-test-#{ctx.saved.id}-failures")
    end

    test "a draft that no longer matches says so", ctx do
      view = open_tests(ctx.conn, ctx.pipeline)

      view
      |> element("#pipeline-editor-form")
      |> render_change(%{
        "_target" => ["pipeline", "host_pattern"],
        "pipeline" => %{"host_pattern" => "other.example"}
      })

      view |> element("#pipeline-test-#{ctx.saved.id}-run") |> render_click()

      assert outcome(view, ctx.saved) == "stopped_matching"
      assert has_element?(view, "#pipeline-test-#{ctx.saved.id}-detail", "no longer matches")
    end

    test "deletes a test", ctx do
      view = open_tests(ctx.conn, ctx.pipeline)

      view |> element("#pipeline-test-#{ctx.saved.id}-delete") |> render_click()

      refute has_element?(view, "#pipeline-test-#{ctx.saved.id}")
      assert has_element?(view, "#pipeline-tests-empty")
      assert Ash.read!(PipelineTest, tenant: ctx.tenant.id, authorize?: false) == []
    end

    test "saves the preview's exchange as a test of this pipeline", ctx do
      link_exchange(ctx.pipeline, ctx.exchange)
      {:ok, view, _html} = live(ctx.conn, "/pipelines/#{ctx.pipeline.id}/edit")

      view |> element("#pipeline-preview-save-test") |> render_click()

      assert_push_event(view, "notification", %{type: "success"}, @notify_timeout)
      assert has_element?(view, "#pipeline-tests")

      assert [_, _] =
               Ash.read!(PipelineTest, tenant: ctx.tenant.id, authorize?: false)
    end
  end

  test "the empty state says how to save a test", %{conn: conn, tenant: tenant, admin: admin} do
    pipeline = add_pipeline(tenant, %{})
    view = open_tests(log_in_user(conn, admin), pipeline)

    assert has_element?(view, "#pipeline-tests-empty", "Save as pipeline test")
  end

  test "a [REDACTED] header a step reads is named in a warning",
       %{conn: conn, tenant: tenant, admin: admin} do
    choice = %{
      "type" => "choice",
      "id" => "auth",
      "branches" => [
        %{
          "when" => [
            %{
              "type" => "header",
              "name" => "authorization",
              "operator" => "equals",
              "value" => "[REDACTED]"
            }
          ],
          "steps" => [set_header("mark", "X-Branch", "redacted")]
        }
      ]
    }

    pipeline = add_pipeline(tenant, %{before: [choice]})
    ex = exchange(tenant, pipeline, %{request_headers: %{"authorization" => "[REDACTED]"}})
    {:ok, test} = PipelineTests.save_from_exchange(ex.id, pipeline.id, admin, tenant.id)

    view = open_tests(log_in_user(conn, admin), pipeline)

    assert has_element?(view, "#pipeline-test-#{test.id}-redacted", "authorization")
  end

  test "a log viewer can run tests but not save, accept or delete them",
       %{conn: conn, tenant: tenant, admin: admin} do
    pipeline = add_pipeline(tenant, %{after: [set_header("tag", "X-Part", "1")]})
    ex = exchange(tenant, pipeline)
    {:ok, test} = PipelineTests.save_from_exchange(ex.id, pipeline.id, admin, tenant.id)
    link_exchange(pipeline, ex)

    view = open_tests(log_in_user(conn, MaskingFixtures.member(tenant, "log_viewer")), pipeline)

    assert has_element?(view, "#pipeline-preview")
    refute has_element?(view, "#pipeline-preview-save-test")
    refute has_element?(view, "#pipeline-test-#{test.id}-delete")

    view |> element("#pipeline-tests-run-all") |> render_click()
    assert outcome(view, test) == "passed"
    refute has_element?(view, "#pipeline-test-#{test.id}-accept")
  end

  test "a viewer who sees recorded values masked sees a failure's values as tokens",
       %{conn: conn, tenant: tenant, admin: admin} do
    pipeline = add_pipeline(tenant, %{after: [set_header("tag", "X-Part", "1")]})
    ex = exchange(tenant, pipeline)
    {:ok, test} = PipelineTests.save_from_exchange(ex.id, pipeline.id, admin, tenant.id)

    pipeline
    |> Ash.Changeset.for_update(:update, %{after: [set_header("tag", "X-Part", "secret-2")]})
    |> Ash.update!(authorize?: false, tenant: tenant.id)

    viewer = MaskingFixtures.member(tenant, "log_viewer")
    assert AlterneraProxy.MaskingAccess.scope(viewer, tenant.id) != :unmasked

    view = open_tests(log_in_user(conn, viewer), pipeline)
    view |> element("#pipeline-tests-run-all") |> render_click()

    assert outcome(view, test) == "failed"
    # Each value whole as its token: the viewer tells the value seen from
    # the one expected without reading either.
    assert has_element?(
             view,
             "#pipeline-test-#{test.id}-failures",
             AlterneraProxy.MaskToken.token(tenant.id, "secret-2")
           )

    failures = view |> element("#pipeline-test-#{test.id}-failures") |> render()
    refute failures =~ "secret-2"
  end
end
