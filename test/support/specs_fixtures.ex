defmodule Alternera.SpecsFixtures do
  @moduledoc """
  What the specs tests build on: members of a tenant by role, a pipeline,
  its tests and their stored results.
  """

  # Test support reaches across the boundaries, so it is a boundary of its
  # own that is not checked (see `Alternera.PipelineFactory`).
  use Boundary, top_level?: true, check: [in: false, out: false]

  alias Alternera.Intakes.Plan
  alias Alternera.Intakes.ScenarioChanges
  alias Alternera.Intakes.Submissions
  alias Alternera.Intakes.TestAgreements
  alias Alternera.PipelineFactory
  alias Alternera.TestHelpers
  alias Alternera.Testing.PipelineTest
  alias Alternera.Testing.PipelineTestFingerprint
  alias Alternera.Testing.PipelineTestResult
  alias Alternera.Testing.PipelineTestRun
  alias Alternera.Work.Tasks

  @doc "A fresh user who is a member of `tenant` in `role`."
  def member(tenant, role) do
    user = TestHelpers.create_user(%{})
    TestHelpers.create_membership(user, tenant, role)
    %{user | current_tenant_id: tenant.id}
  end

  @doc "A pipeline of the tenant."
  def pipeline!(tenant, name),
    do: PipelineFactory.insert_pipeline(%{tenant_id: tenant.id, name: name})

  @doc "A pipeline test of `pipeline`."
  def pipeline_test!(pipeline, name, attrs \\ %{}) do
    Ash.create!(
      PipelineTest,
      Map.merge(
        %{
          pipeline_id: pipeline.id,
          name: name,
          input: %{"method" => "POST", "url" => "http://crm.example/quotations"}
        },
        attrs
      ),
      authorize?: false,
      tenant: pipeline.tenant_id
    )
  end

  @doc "A stored result of `test`, as it is now, with `outcome`, in a run of its own."
  def result!(test, outcome, detail \\ nil) do
    now =
      Ash.get!(PipelineTest, test.id,
        action: :any,
        load: :stubs,
        authorize?: false,
        tenant: test.tenant_id
      )

    run =
      Ash.create!(PipelineTestRun, %{trigger: :manual, scope: %{"all" => true}},
        authorize?: false,
        tenant: test.tenant_id
      )

    Ash.create!(
      PipelineTestResult,
      %{
        run_id: run.id,
        pipeline_test_id: test.id,
        pipeline_id: test.pipeline_id,
        outcome: outcome,
        detail: detail,
        fingerprint: PipelineTestFingerprint.of(now)
      },
      authorize?: false,
      tenant: test.tenant_id
    )
  end

  @doc "The request with an analysis, a plan and no tasks but those it has, reviewed."
  def planned!(request, actor) do
    stamp = %{"by" => "Ada Asker", "at" => "2026-12-01T10:00:00Z"}
    {:ok, tasks} = Tasks.list(request.tenant_id, actor, %{intake_id: request.id})

    {:ok, request} =
      Submissions.plan(request, actor, %{analysis: "Typed by hand.", decisions: "Send them."})

    {:ok, request} = Submissions.plan(request, actor, Plan.no_tasks_attrs(request, stamp))
    {:ok, attrs} = Plan.reviewed_attrs(request, tasks, Plan.seen(request, tasks), stamp)
    {:ok, request} = Submissions.plan(request, actor, attrs)
    request
  end

  @doc "`pipeline` saved, as a builder's change of it."
  def save_pipeline!(pipeline, name) do
    pipeline
    |> Ash.Changeset.for_update(:update, %{name: name})
    |> Ash.update!(authorize?: false, tenant: pipeline.tenant_id)
  end

  @doc """
  The request with every scenario a build looks at proven, by the shortest
  way: one without a test gets a note, and `actor`, whose word it is, says
  that each is right. A test's own result is the caller's to store.
  """
  def proven!(request, actor) do
    {:ok, entries, _tests} = ScenarioChanges.judged(request)

    request =
      for %{standing: :no_test, id: id} <- entries, reduce: request do
        request ->
          {:ok, request} =
            ScenarioChanges.set_proof(request, actor, id, %{note: "Seen on live traffic"})

          request
      end

    {:ok, entries, _tests} = ScenarioChanges.judged(request)

    case for(entry <- entries, TestAgreements.to_agree?(entry.standing), do: entry) do
      [] ->
        :ok

      waiting ->
        {:ok, _} = TestAgreements.agree(request, actor, Map.new(waiting, &{&1.id, &1.seen}))
    end

    {:ok, request} = Submissions.get(request.tenant_id, actor, request.id)
    request
  end
end
