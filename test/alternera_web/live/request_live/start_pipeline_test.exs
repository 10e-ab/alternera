defmodule AlterneraWeb.RequestLive.StartPipelineTest do
  @moduledoc """
  Start the pipeline on a request's Next step: a new pipeline or one that
  exists, and the steps before it, which may be skipped and brought back.
  """

  use AlterneraWeb.ConnCase, async: true

  import Alternera.SpecsFixtures
  import Alternera.TestHelpers
  import Phoenix.LiveViewTest

  alias Alternera.Assistant.RequestWork
  alias Alternera.Intakes.Drafts
  alias Alternera.Intakes.Plan
  alias Alternera.Intakes.StartPipeline
  alias Alternera.Intakes.Submissions
  alias Alternera.Intakes.Types
  alias Alternera.Landscape.Systems
  alias Alternera.Pipelines.Pipeline
  alias Alternera.Pipelines.RequestDraft

  setup %{conn: conn} do
    tenant = create_tenant()
    admin = member(tenant, "tenant_admin")

    {:ok, type} =
      Types.create(tenant.id, admin, %{key: "request", name: "Request"}, [
        %{"key" => "purpose", "label" => "Purpose", "type" => "long_text"}
      ])

    {:ok, erp} =
      Systems.create(tenant.id, admin, %{
        key: "erp",
        name: "ERP"
      })

    {:ok, _} = Systems.add_endpoint(erp, admin, %{host_pattern: "erp.example"})

    {:ok, request} = Submissions.start(tenant.id, admin, type.id, "Show stock", %{}, [])

    request
    |> Ecto.Changeset.change(
      status: :in_progress,
      systems: [%{"id" => erp.id, "role" => "receives"}],
      flows: [
        %{"name" => "Look up stock", "to" => [erp.id]},
        %{"name" => "Nightly count", "to" => []}
      ]
    )
    |> Alternera.Repo.update!()

    ctx = %{conn: log_in_user(conn, admin), tenant: tenant, admin: admin, id: request.id}
    Map.put(ctx, :request, request(ctx))
  end

  defp request(ctx) do
    {:ok, request} = Submissions.get(ctx.tenant.id, ctx.admin, ctx.id)
    request
  end

  defp open(ctx) do
    {:ok, view, _html} = live(ctx.conn, "/requests/#{ctx.id}")
    view
  end

  defp click(view, id), do: view |> element(id) |> render_click()

  defp pipelines(ctx), do: Ash.read!(Pipeline, tenant: ctx.tenant.id, authorize?: false)

  describe "the dialog" do
    test "creates a pipeline turned off, names it on the flow and takes its draft", ctx do
      view = open(ctx)
      assert has_element?(view, "#request-step-start_pipeline", "Start the pipeline")
      click(view, "#request-step-start_pipeline-skip")
      assert has_element?(view, "#request-next-step-headline", "Start the pipeline")
      assert has_element?(view, "#request-step-start_pipeline-text", "Look up stock")

      click(view, "#request-next-start-pipeline")
      assert has_element?(view, "#start-pipeline-name[value='Look up stock']")
      assert has_element?(view, "#start-pipeline-host[value='erp.example']")

      view |> form("#start-pipeline-form", start: %{name: "stock-lookup"}) |> render_submit()
      refute has_element?(view, "#start-pipeline-form")

      assert [%{name: "stock-lookup", host_pattern: "erp.example"} = pipeline] = pipelines(ctx)
      assert {pipeline.enabled, pipeline.private} == {false, false}
      assert [%{"pipeline_id" => id}, second] = request(ctx).flows
      assert id == pipeline.id
      refute Map.has_key?(second, "pipeline_id")

      # Untouched, and turned on for when it goes live.
      assert {:ok, [%{draft: draft}]} = Drafts.for_request(request(ctx), ctx.admin)
      assert draft.save_number == 0
      assert RequestDraft.attrs(draft.definition).enabled

      # The change is next; the other flow may be started meanwhile.
      assert has_element?(view, "#request-next-step-headline", "Change the draft")
      assert has_element?(view, "#request-step-start_pipeline-text", "Nightly count")
      assert has_element?(view, "#request-next-start-pipeline.alternera-btn-secondary")
    end

    test "another flow brings its own name and host, unless they were typed", ctx do
      view = open(ctx)
      render_click(view, "open_start_pipeline", %{})
      form = &(view |> form("#start-pipeline-form", start: &1) |> render_change())

      form.(%{flow: "1"})
      assert has_element?(view, "#start-pipeline-name[value='Nightly count']")
      refute has_element?(view, "#start-pipeline-host[value='erp.example']")

      form.(%{name: "mine"})
      form.(%{flow: "0"})
      assert has_element?(view, "#start-pipeline-name[value='mine']")
      assert has_element?(view, "#start-pipeline-host[value='erp.example']")
    end

    test "without a host the pipeline is private, so it matches nothing", ctx do
      {:ok, id} =
        StartPipeline.run(ctx.request, ctx.admin, hd(ctx.request.flows), {:new, "stock", " "})

      assert [%{id: ^id, private: true, enabled: false}] = pipelines(ctx)
    end

    test "takes one that exists, which stays as it is", ctx do
      pipeline = pipeline!(ctx.tenant, "stock")
      view = open(ctx)
      render_click(view, "open_start_pipeline", %{})
      click(view, "#start-pipeline-existing")

      view |> form("#start-pipeline-form", start: %{pipeline: "stoc"}) |> render_submit()
      assert has_element?(view, "#start-pipeline-error", "No pipeline is named stoc.")
      view |> form("#start-pipeline-form", start: %{pipeline: "stock"}) |> render_submit()

      assert [now] = pipelines(ctx)

      assert {now.id, now.revision, now.enabled} ==
               {pipeline.id, pipeline.revision, pipeline.enabled}

      assert {:ok, [_draft]} = Drafts.for_request(request(ctx), ctx.admin)
    end

    test "an error is said in the dialog alone", ctx do
      view = open(ctx)
      click(view, "#request-step-start_pipeline-skip")
      click(view, "#request-next-start-pipeline")
      click(view, "#start-pipeline-existing")
      view |> element("#start-pipeline-form") |> render_submit(%{"start" => %{"pipeline" => ""}})
      assert has_element?(view, "#start-pipeline-error", "Pick the pipeline.")
      refute has_element?(view, "#request-error")
    end

    test "says that only the draft is missing when the pipeline was named" do
      assert StartPipeline.refusal({:no_draft, :gone}) =~
               "its draft was not created. The pipeline no longer exists. Create it from"

      assert StartPipeline.refusal({:no_draft, :unknown}) =~ "not created. Create it from"
    end

    test "is not offered when the request is linked to a pipeline of its own", ctx do
      pipeline = pipeline!(ctx.tenant, "stock")
      {:ok, _} = Submissions.link(ctx.request, ctx.admin, :pipeline, pipeline.id)
      refute has_element?(open(ctx), "#request-step-start_pipeline")
    end

    test "leaves nothing behind when the flow changed or the host is refused", ctx do
      [flow, _] = ctx.request.flows
      changed = Map.put(flow, "name", "Older")

      assert {:error, :flow_changed} =
               StartPipeline.run(ctx.request, ctx.admin, changed, {:new, "stock", ""})

      assert {:error, :no_name} =
               StartPipeline.run(ctx.request, ctx.admin, flow, {:new, " ", ""})

      view = open(ctx)
      render_click(view, "open_start_pipeline", %{})
      view |> form("#start-pipeline-form", start: %{host: "erp.example:80"}) |> render_submit()
      assert has_element?(view, "#start-pipeline-error", "The pipeline was not started")
      assert has_element?(view, "#start-pipeline-host[value='erp.example:80']")
      assert pipelines(ctx) == []
    end

    test "is only a tenant admin's or a developer's", ctx do
      ctx = %{ctx | conn: log_in_user(build_conn(), member(ctx.tenant, "log_viewer"))}
      view = open(ctx)
      refute has_element?(view, "#request-next-start-pipeline")
      render_click(view, "open_start_pipeline", %{})
      refute has_element?(view, "#start-pipeline-form")
      render_click(view, "skip_step", %{"step" => "analyze"})
      assert Plan.skipped(request(ctx)) == []
    end
  end

  describe "skipping" do
    test "passes over one step, and takes it back", ctx do
      view = open(ctx)
      assert has_element?(view, "#request-next-step-headline", "Analyze")
      click(view, "#request-step-analyze-skip")
      assert has_element?(view, "#request-step-analyze", "(skipped)")
      assert has_element?(view, "#request-next-step-headline", "Make a plan")

      click(view, "#request-step-analyze-back")
      assert has_element?(view, "#request-next-step-headline", "Analyze")
      assert Plan.skipped(request(ctx)) == []
    end

    test "Skip to this passes over every step before the pipeline", ctx do
      view = open(ctx)
      assert has_element?(view, "#request-step-start_pipeline-skip", "Skip to this")
      click(view, "#request-step-start_pipeline-skip")
      assert has_element?(view, "#request-steps-done", "1 done, 4 skipped")

      assert Plan.skipped(request(ctx)) == ~w(analyze plan plan_tasks review)
      # There is no plan to go back to the review of, but the review itself is back.
      click(view, "#request-step-plan-back")
      assert has_element?(view, "#request-next-step-headline", "Make a plan")
    end

    test "a plan skipped before it is written leaves nothing to review", ctx do
      {:ok, request} =
        Submissions.plan(ctx.request, ctx.admin, Plan.skip_attrs(ctx.request, ["plan"], %{}))

      view = open(ctx)
      assert has_element?(view, "#request-step-review", "(skipped)")
      refute has_element?(view, "#request-step-review-back")
      # Nor is the assistant held to a review.
      assert RequestWork.plan_first(request, ctx.admin) == nil
      assert RequestWork.plan_first(ctx.request, ctx.admin) =~ "plan_request"
    end

    test "holds for the version being built, and only for steps that may be skipped", ctx do
      attrs = Plan.skip_attrs(ctx.request, ["review", "approve", "live"], %{})
      {:ok, request} = Submissions.plan(ctx.request, ctx.admin, attrs)
      assert Plan.skipped(request) == ["review"]
      assert Plan.skipped(%{request | build_number: 1}) == []

      view = open(ctx)
      refute has_element?(view, "#request-step-start-skip")
      refute has_element?(view, "#request-step-mark-skip")
    end
  end
end
