defmodule Alternera.Work.TasksTest do
  @moduledoc """
  The task list (plan 072 phase 5): one assignee at a time, finishing with
  people's minutes, the assistant's tasks started and finished from its
  conversation with its time read from that conversation, who may change
  a task, and the owner's yes before a request is approved.
  """

  use Alternera.DataCase, async: true

  import Alternera.TestHelpers

  alias Alternera.Assistant.Conversations
  alias Alternera.Intakes.Submissions
  alias Alternera.Intakes.Types
  alias Alternera.Landscape.ExternalSystem
  alias Alternera.Landscape.People
  alias Alternera.Landscape.Systems
  alias Alternera.Work.Tasks

  setup do
    tenant = create_tenant()
    admin = create_user(%{current_tenant_id: tenant.id})
    {:ok, erp} = Systems.create(tenant.id, admin, %{key: "erp", name: "ERP"})
    {:ok, types} = Types.list(tenant.id, admin)
    type = Enum.find(types, &(&1.default_key == "new_integration"))

    {:ok, request} =
      Ash.create(Alternera.Intakes.Intake, %{intake_type_id: type.id, title: "Orders"},
        action: :start,
        actor: admin,
        tenant: tenant.id
      )

    {:ok, request} =
      Submissions.save(request, admin, %{systems: [%{"id" => erp.id, "role" => "receives"}]})

    {:ok, request} = Submissions.get(tenant.id, admin, request.id)
    %{tenant: tenant, admin: admin, erp: erp, request: request}
  end

  defp assistant(user, conversation_id),
    do:
      Map.put(user, :__metadata__, %{
        api_key: %{conversation_id: conversation_id, role: :tenant_admin}
      })

  test "a task is given to one of a user, a person or the assistant", ctx do
    {:ok, sam} = People.create(ctx.tenant.id, ctx.admin, %{name: "Sam Cole"})

    {:ok, task} =
      Tasks.add(ctx.tenant.id, ctx.admin, %{
        title: "Get a key",
        intake_id: ctx.request.id,
        assignee_person_id: sam.id
      })

    assert task.assignee_person_id == sam.id
    assert task.created_by_id == ctx.admin.id

    {:ok, task} = Tasks.edit(task, ctx.admin, %{for_assistant: true})
    assert task.for_assistant
    assert is_nil(task.assignee_person_id)

    {:ok, task} = Tasks.edit(task, ctx.admin, %{assignee_user_id: ctx.admin.id})
    refute task.for_assistant
    assert task.assignee_user_id == ctx.admin.id

    assert {:ok, [listed]} = Tasks.list(ctx.tenant.id, ctx.admin, %{intake_id: ctx.request.id})
    assert listed.id == task.id
    assert {:ok, [_]} = Tasks.list(ctx.tenant.id, ctx.admin, %{person: {sam.id, ctx.admin.id}})
  end

  test "a task names nothing of another tenant", ctx do
    other = create_tenant()
    other_admin = create_user(%{current_tenant_id: other.id})
    {:ok, their_system} = Systems.create(other.id, other_admin, %{key: "crm", name: "CRM"})
    {:ok, their_person} = People.create(other.id, other_admin, %{name: "Ada Park"})
    {:ok, their_task} = Tasks.add(other.id, other_admin, %{title: "Theirs"})

    changed_at = fn ->
      Ash.get!(ExternalSystem, their_system.id, authorize?: false, tenant: other.id).changed_at
    end

    before = changed_at.()

    foreign = [
      system_id: their_system.id,
      assignee_person_id: their_person.id,
      assignee_user_id: other_admin.id,
      waits_on_ids: [their_task.id],
      intake_id: Ecto.UUID.generate(),
      alert_id: Ecto.UUID.generate()
    ]

    for {field, id} <- foreign do
      assert {:error, %Ash.Error.Invalid{} = error} =
               Tasks.add(ctx.tenant.id, ctx.admin, %{field => id, title: "Peek"}),
             "#{field}"

      assert Exception.message(error) =~ "this tenant"
    end

    assert changed_at.() == before

    # Nor does a part that reaches its record through a row of the other tenant.
    {:ok, on_it} = Tasks.add(other.id, other_admin, %{title: "On it", system_id: their_system.id})

    before = changed_at.()

    Alternera.Work.TimeEntry
    |> Ash.Changeset.for_create(:import, %{task_id: on_it.id, minutes: 5},
      tenant: ctx.tenant.id,
      authorize?: false
    )
    |> Ash.create(authorize?: false)

    assert changed_at.() == before
    {:ok, task} = Tasks.add(ctx.tenant.id, ctx.admin, %{title: "Ours"})

    for field <- [:assignee_person_id, :assignee_user_id, :waits_on_ids] do
      assert {:error, _} = Tasks.edit(task, ctx.admin, %{field => foreign[field]})
    end

    assert changed_at.() == before
  end

  test "finishing records people's minutes; opening again clears done", ctx do
    {:ok, task} =
      Tasks.add(ctx.tenant.id, ctx.admin, %{title: "Map the fields", intake_id: ctx.request.id})

    {:ok, done} = Tasks.finish(task, ctx.admin, 45)
    assert done.state == :done
    assert done.done_at && done.started_at

    {:ok, [task]} = Tasks.list(ctx.tenant.id, ctx.admin, %{intake_id: ctx.request.id})
    assert Tasks.person_minutes(task) == 45
    assert Tasks.totals(ctx.tenant.id, [task]) == %{agent: 0, people: 45}

    {:ok, again} = Tasks.set_state(task, ctx.admin, :not_started)
    assert is_nil(again.done_at)
    assert Tasks.open_count(ctx.tenant.id, ctx.admin, %{intake_id: ctx.request.id}) == 1
  end

  test "the assistant starts its task from its conversation, and its time is that conversation's",
       ctx do
    # A super admin may start a conversation in the test configuration.
    starter = create_user(%{is_super_admin: true})
    create_membership(starter, ctx.tenant, "tenant_admin")

    {:ok, conversation} =
      Conversations.start(
        %{starter | current_tenant_id: ctx.tenant.id},
        ctx.tenant.id
      )

    {:ok, task} =
      Tasks.add(ctx.tenant.id, ctx.admin, %{
        title: "Draft the pipeline",
        intake_id: ctx.request.id,
        for_assistant: true
      })

    assert Tasks.brief(task) =~ "start_task"

    assert {:error, _} = Tasks.start_by_assistant(task, ctx.admin)
    {:ok, task} = Tasks.start_by_assistant(task, assistant(ctx.admin, conversation.id))
    assert task.state == :working
    assert task.conversation_id == conversation.id

    for ms <- [90_000, 30_001] do
      {:ok, _} =
        Ash.create(
          Alternera.Assistant.Message,
          %{conversation_id: conversation.id, kind: :result, stats: %{"duration_ms" => ms}},
          authorize?: false
        )
    end

    assert Tasks.agent_minutes(ctx.tenant.id, [task]) == %{task.id => 3}

    {:ok, task} =
      Tasks.finish_by_assistant(
        task,
        assistant(ctx.admin, conversation.id),
        "Drafted fulfil-order.",
        false
      )

    assert task.state == :done
    assert task.result == "Drafted fulfil-order."
  end

  test "a member changes only their own or the assistant's tasks", ctx do
    member = create_user()
    create_membership(member, ctx.tenant, :log_viewer)

    {:ok, admins} =
      Tasks.add(ctx.tenant.id, ctx.admin, %{title: "Admin's", assignee_user_id: ctx.admin.id})

    assert {:error, _} = Tasks.set_state(admins, member, :done)

    {:ok, theirs} =
      Tasks.add(ctx.tenant.id, member, %{title: "Theirs", assignee_user_id: member.id})

    assert {:ok, %{state: :working}} = Tasks.set_state(theirs, member, :working)
  end

  test "a developer changes and deletes a task that is not theirs", ctx do
    developer = create_user()
    create_membership(developer, ctx.tenant, :developer)

    {:ok, admins} =
      Tasks.add(ctx.tenant.id, ctx.admin, %{title: "Admin's", assignee_user_id: ctx.admin.id})

    assert {:ok, %{title: "Renamed"}} = Tasks.edit(admins, developer, %{title: "Renamed"})
    assert {:ok, %{state: :working} = task} = Tasks.set_state(admins, developer, :working)
    assert :ok = Tasks.delete(task, developer)
  end

  test "a request whose system has someone who decides waits for their yes, or a reason", ctx do
    {:ok, sam} = People.create(ctx.tenant.id, ctx.admin, %{name: "Sam Cole"})
    {:ok, _} = People.set_part(sam, ctx.erp, ctx.admin, :decides)
    {:ok, request} = Submissions.get(ctx.tenant.id, ctx.admin, ctx.request.id)
    {:ok, request} = force_submitted(request)

    assert {:error, error} = Submissions.transition(request, ctx.admin, :approved)
    assert Exception.message(error) =~ "Sam Cole"

    {:ok, request} =
      Submissions.plan(request, ctx.admin, %{
        yes_waived: %{"reason" => "Sam is away; the change is small."}
      })

    assert {:ok, %{status: :approved}} = Submissions.transition(request, ctx.admin, :approved)
  end

  test "a system that takes no approval without a yes refuses the reason", ctx do
    {:ok, sam} = People.create(ctx.tenant.id, ctx.admin, %{name: "Sam Cole"})
    {:ok, _} = People.set_part(sam, ctx.erp, ctx.admin, :decides)
    {:ok, _} = Systems.update(ctx.erp, ctx.admin, %{requires_yes: true})
    {:ok, request} = Submissions.get(ctx.tenant.id, ctx.admin, ctx.request.id)
    {:ok, request} = force_submitted(request)

    {:ok, request} =
      Submissions.plan(request, ctx.admin, %{yes_waived: %{"reason" => "In a hurry."}})

    assert {:error, _} = Submissions.transition(request, ctx.admin, :approved)

    {:ok, request} =
      Submissions.plan(request, ctx.admin, %{
        yeses: %{ctx.erp.id => %{"by" => "Admin", "note" => "On the phone"}}
      })

    assert {:ok, %{status: :approved}} = Submissions.transition(request, ctx.admin, :approved)
  end

  defp force_submitted(request) do
    request
    |> Ash.Changeset.for_update(:plan, %{}, authorize?: false)
    |> Ash.Changeset.force_change_attribute(:status, :submitted)
    |> Ash.update(authorize?: false)
  end
end
