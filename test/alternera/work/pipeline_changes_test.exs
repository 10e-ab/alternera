defmodule Alternera.Work.PipelineChangesTest do
  @moduledoc """
  Pipeline revisions linked to the task they were made for
  (`Work.PipelineChanges`): a save links its revision to the person's one
  working task, or the assistant's task in its conversation; with several
  working tasks the request whose flow runs the pipeline decides; a person
  links and unlinks afterwards; a task's links read as revision ranges.
  """

  use Alternera.DataCase, async: true

  import Alternera.TestHelpers

  alias Alternera.Assistant.Conversations
  alias Alternera.Intakes.Submissions
  alias Alternera.Intakes.Types
  alias Alternera.PipelineFactory
  alias Alternera.Work.PipelineChanges
  alias Alternera.Work.Tasks

  setup do
    tenant = create_tenant()
    admin = create_user(%{current_tenant_id: tenant.id})
    {:ok, types} = Types.list(tenant.id, admin)
    type = Enum.find(types, &(&1.default_key == "new_integration"))
    pipeline = PipelineFactory.insert_pipeline(%{tenant_id: tenant.id, name: "orders-to-erp"})

    request = fn title, flows ->
      {:ok, request} =
        Ash.create(Alternera.Intakes.Intake, %{intake_type_id: type.id, title: title},
          action: :start,
          actor: admin,
          tenant: tenant.id
        )

      {:ok, request} = Submissions.save(request, admin, %{flows: flows})
      request
    end

    %{tenant: tenant, admin: admin, pipeline: pipeline, request: request}
  end

  defp working_task(ctx, request, attrs \\ %{}) do
    {:ok, task} =
      Tasks.add(
        ctx.tenant.id,
        ctx.admin,
        Map.merge(
          %{title: "Build it", intake_id: request.id, assignee_user_id: ctx.admin.id},
          attrs
        )
      )

    {:ok, task} = Tasks.set_state(task, ctx.admin, :working)
    task
  end

  defp save(ctx, pipeline, actor, description) do
    {:ok, pipeline} =
      Ash.update(pipeline, %{description: description},
        actor: actor,
        tenant: ctx.tenant.id,
        authorize?: false
      )

    pipeline
  end

  defp links(ctx, pipeline),
    do: PipelineChanges.for_pipeline(ctx.tenant.id, pipeline.id, ctx.admin)

  test "a save links its revision to the person's one working task", ctx do
    task = working_task(ctx, ctx.request.("Orders", []))

    pipeline = save(ctx, ctx.pipeline, ctx.admin, "First change")
    assert pipeline.revision == 2
    assert %{2 => [link]} = links(ctx, pipeline)
    assert link.task_id == task.id
    assert link.how == :saved

    # A save that changes nothing takes no revision and links nothing.
    {:ok, same} =
      Ash.update(pipeline, %{description: "First change"},
        actor: ctx.admin,
        tenant: ctx.tenant.id,
        authorize?: false
      )

    assert same.revision == 2
    assert map_size(links(ctx, pipeline)) == 1

    pipeline = save(ctx, pipeline, ctx.admin, "Second change")

    assert [%{from: 1, to: 3, revisions: [2, 3]}] =
             PipelineChanges.for_task(task, ctx.admin)

    assert [%{build: nil, ranges: [%{from: 1, to: 3}]}] =
             PipelineChanges.for_request(ctx.tenant.id, [task.id], ctx.admin)

    assert pipeline.revision == 3
  end

  test "no working task, or one that is not started, links nothing", ctx do
    {:ok, _not_started} =
      Tasks.add(ctx.tenant.id, ctx.admin, %{
        title: "Later",
        intake_id: ctx.request.("Orders", []).id,
        assignee_user_id: ctx.admin.id
      })

    save(ctx, ctx.pipeline, ctx.admin, "A change")
    assert links(ctx, ctx.pipeline) == %{}
  end

  test "with several working tasks, the one whose request's flow runs the pipeline", ctx do
    runs = ctx.request.("Orders", [%{"name" => "Orders", "pipeline_id" => ctx.pipeline.id}])
    other = ctx.request.("Invoices", [])
    task = working_task(ctx, runs)
    _other_task = working_task(ctx, other)

    pipeline = save(ctx, ctx.pipeline, ctx.admin, "A change")
    assert %{2 => [%{task_id: task_id}]} = links(ctx, pipeline)
    assert task_id == task.id

    # Two that both run it: no guess.
    _third =
      working_task(
        ctx,
        ctx.request.("Returns", [%{"name" => "Returns", "pipeline_id" => ctx.pipeline.id}])
      )

    pipeline = save(ctx, pipeline, ctx.admin, "Another change")
    refute Map.has_key?(links(ctx, pipeline), 3)
  end

  test "the assistant's save goes to its task in its conversation", ctx do
    _persons = working_task(ctx, ctx.request.("Orders", []))
    starter = create_user(%{is_super_admin: true})
    create_membership(starter, ctx.tenant, "tenant_admin")

    {:ok, conversation} =
      Conversations.start(%{starter | current_tenant_id: ctx.tenant.id}, ctx.tenant.id)

    assistant =
      Map.put(ctx.admin, :__metadata__, %{
        api_key: %{conversation_id: conversation.id, role: :tenant_admin}
      })

    {:ok, task} =
      Tasks.add(ctx.tenant.id, ctx.admin, %{
        title: "Draft the pipeline",
        intake_id: ctx.request.("Invoices", []).id,
        for_assistant: true
      })

    {:ok, task} = Tasks.start_by_assistant(task, assistant)

    pipeline = save(ctx, ctx.pipeline, assistant, "The assistant's change")
    assert %{2 => [%{task_id: task_id, how: :saved}]} = links(ctx, pipeline)
    assert task_id == task.id
  end

  test "a person links a revision afterwards and takes a link away", ctx do
    pipeline = save(ctx, ctx.pipeline, ctx.admin, "Saved without a task")
    assert links(ctx, pipeline) == %{}

    {:ok, task} =
      Tasks.add(ctx.tenant.id, ctx.admin, %{
        title: "Fix it",
        intake_id: ctx.request.("Orders", []).id
      })

    assert {:ok, link} =
             PipelineChanges.link(
               ctx.tenant.id,
               %{task_id: task.id, pipeline_id: pipeline.id, revision: 2},
               ctx.admin
             )

    assert link.how == :by_hand
    assert link.linked_by_id == ctx.admin.id

    # Linking it again keeps the one link.
    assert {:ok, _same} =
             PipelineChanges.link(
               ctx.tenant.id,
               %{task_id: task.id, pipeline_id: pipeline.id, revision: 2},
               ctx.admin
             )

    assert %{2 => [_one]} = links(ctx, pipeline)

    assert :ok = PipelineChanges.unlink(ctx.tenant.id, link.id, ctx.admin)
    assert links(ctx, pipeline) == %{}
  end

  test "a request's work is grouped by the build its revisions went into", ctx do
    task = working_task(ctx, ctx.request.("Orders", []))
    pipeline = save(ctx, ctx.pipeline, ctx.admin, "First")
    Process.sleep(5)
    built_at = DateTime.utc_now()
    Process.sleep(5)
    _pipeline = save(ctx, pipeline, ctx.admin, "Second")

    assert [
             %{build: nil, ranges: [%{from: 2, to: 3, task: %{id: task_id}}]},
             %{build: 1, ranges: [%{from: 1, to: 2}]}
           ] = PipelineChanges.for_request(ctx.tenant.id, [task.id], ctx.admin, [{built_at, 1}])

    assert task_id == task.id
    assert PipelineChanges.for_request(ctx.tenant.id, [], ctx.admin, []) == []
  end
end
