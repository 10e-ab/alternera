defmodule Alternera.Work.TaskDetailsTest do
  @moduledoc """
  What a task says beyond its line: the steps and what it waits on
  kept in their shape, the estimate read from words, and
  the comments and activity recorded on it as it changes.
  """

  use Alternera.DataCase, async: true

  import Alternera.TestHelpers

  alias Alternera.Conversations.Threads
  alias Alternera.Intakes.Submissions
  alias Alternera.Intakes.Types
  alias Alternera.Landscape.People
  alias Alternera.SystemActor
  alias Alternera.Work.TaskEntry
  alias Alternera.Work.Tasks

  setup do
    tenant = create_tenant()
    admin = create_user(%{current_tenant_id: tenant.id})
    %{tenant: tenant, admin: admin}
  end

  defp request!(ctx) do
    {:ok, type} =
      Types.create(ctx.tenant.id, ctx.admin, %{key: "request", name: "Request"}, [
        %{"key" => "what", "label" => "What", "type" => "long_text"}
      ])

    Submissions.start(ctx.tenant.id, ctx.admin, type.id, "Orders to ERP", %{})
  end

  test "the lists keep their shape, and a task does not wait on itself", ctx do
    {:ok, other} = Tasks.add(ctx.tenant.id, ctx.admin, %{title: "Open the firewall"})

    {:ok, task} =
      Tasks.add(ctx.tenant.id, ctx.admin, %{
        title: "Get a key",
        priority: :high,
        estimate_minutes: 90,
        steps: [
          %{"text" => " A test key works "},
          %{"text" => "  "},
          %{"text" => %{"not" => "text"}},
          %{text: "Stored", done: true}
        ]
      })

    assert task.priority == :high
    assert task.estimate_minutes == 90

    assert task.steps == [
             %{"text" => "A test key works", "done" => false},
             %{"text" => "Stored", "done" => true}
           ]

    {:ok, task} = Tasks.edit(task, ctx.admin, %{waits_on_ids: [task.id, other.id, other.id]})
    assert task.waits_on_ids == [other.id]

    {:ok, details} = Tasks.details(ctx.tenant.id, ctx.admin, task.id)
    assert Enum.map(details.waits_on, & &1.id) == [other.id]
    assert details.blocks == []

    {:ok, details} = Tasks.details(ctx.tenant.id, ctx.admin, other.id)
    assert Enum.map(details.blocks, & &1.id) == [task.id]
  end

  test "more than 50 steps are refused, not cut", ctx do
    {:ok, task} = Tasks.add(ctx.tenant.id, ctx.admin, %{title: "Get a key"})
    steps = for n <- 1..51, do: %{"text" => "Step #{n}"}

    assert {:error, error} = Tasks.edit(task, ctx.admin, %{steps: steps})
    assert Exception.message(error) =~ "at most 50"
    assert {:ok, %{steps: kept}} = Tasks.edit(task, ctx.admin, %{steps: Enum.take(steps, 50)})
    assert length(kept) == 50
  end

  test "giving a task to someone else names the new person, not the one loaded", ctx do
    {:ok, mia} = People.create(ctx.tenant.id, ctx.admin, %{name: "Mia Ross"})
    {:ok, sam} = People.create(ctx.tenant.id, ctx.admin, %{name: "Sam Cole"})

    {:ok, task} =
      Tasks.add(ctx.tenant.id, ctx.admin, %{title: "Get a key", assignee_person_id: mia.id})

    {:ok, task} = Ash.load(task, [:assignee_person, :assignee_user], actor: ctx.admin)
    {:ok, _task} = Tasks.edit(task, ctx.admin, %{assignee_person_id: sam.id})

    {:ok, %{task: task}} = Tasks.details(ctx.tenant.id, ctx.admin, task.id)
    assert {:given, "gave it to Sam Cole"} in Enum.map(task.entries, &{&1.kind, &1.text})
  end

  test "an estimate is read from minutes or hours" do
    assert Tasks.parse_minutes("90") == {:ok, 90}
    assert Tasks.parse_minutes("2 h") == {:ok, 120}
    assert Tasks.parse_minutes("1 h 30") == {:ok, 90}
    assert Tasks.parse_minutes("1h30m") == {:ok, 90}
    assert Tasks.parse_minutes("1,5 h") == {:ok, 90}
    assert Tasks.parse_minutes("45 min") == {:ok, 45}
    assert Tasks.parse_minutes(" ") == {:ok, nil}
    assert Tasks.parse_minutes("soon") == :error
    assert Tasks.parse_minutes("1.5") == :error
  end

  test "what happens to a task is recorded on it, next to its comments", ctx do
    {:ok, mia} = People.create(ctx.tenant.id, ctx.admin, %{name: "Mia Ross"})
    {:ok, task} = Tasks.add(ctx.tenant.id, ctx.admin, %{title: "Get a key"})
    {:ok, task} = Tasks.edit(task, ctx.admin, %{assignee_person_id: mia.id})
    {:ok, task} = Tasks.edit(task, ctx.admin, %{due_on: ~D[2027-01-15]})
    {:ok, task} = Tasks.edit(task, ctx.admin, %{priority: :low})
    {:ok, _entry} = Tasks.comment(task, ctx.admin, "Ask for the test tenant first.")
    :ok = Tasks.remind(task, ctx.admin)
    {:ok, task} = Tasks.set_state(task, ctx.admin, :working)
    {:ok, _task} = Tasks.finish(task, ctx.admin, nil)

    {:ok, %{task: task}} = Tasks.details(ctx.tenant.id, ctx.admin, task.id)

    assert Enum.map(task.entries, &{&1.kind, &1.text}) == [
             {:added, "added it"},
             {:given, "gave it to Mia Ross"},
             {:due, "set it due 15 Jan 2027"},
             {:comment, "Ask for the test tenant first."},
             {:reminded, "reminded Mia Ross"},
             {:state, "started it"},
             {:state, "marked it done"}
           ]

    assert Enum.all?(task.entries, &(&1.user_id == ctx.admin.id))
    assert Enum.all?(task.entries, &is_binary(&1.author_name))
  end

  test "a comment on a request's task is part of the request's conversation", ctx do
    {:ok, request} = request!(ctx)

    {:ok, task} =
      Tasks.add(ctx.tenant.id, ctx.admin, %{title: "Get a key", intake_id: request.id})

    {:ok, asked} = Tasks.comment(task, ctx.admin, "Is the test tenant ready?")
    {:ok, answer} = Tasks.comment(task, ctx.admin, "Yes, since Monday.", asked.id)
    # A reply to a reply answers the same comment.
    {:ok, again} = Tasks.comment(task, ctx.admin, "Thanks.", answer.id)

    assert {asked.intake_id, asked.task_id} == {request.id, task.id}
    assert answer.reply_to_id == asked.id
    assert again.reply_to_id == asked.id

    {:ok, messages} = Threads.messages(ctx.tenant.id, ctx.admin, {:intake, request.id})

    assert Enum.filter(messages, &(&1.task_id == task.id)) |> Enum.map(& &1.body) ==
             ["Is the test tenant ready?", "Yes, since Monday.", "Thanks."]

    {:ok, %{thread: thread}} = Tasks.details(ctx.tenant.id, ctx.admin, task.id)

    assert Enum.map(thread, &{&1.kind, &1.text}) == [
             {:added, "added it"},
             {:comment, "Is the test tenant ready?"},
             {:comment, "Yes, since Monday."},
             {:comment, "Thanks."}
           ]

    # No comment stays on the task itself.
    {:ok, %{task: %{entries: entries}}} = Tasks.details(ctx.tenant.id, ctx.admin, task.id)
    refute Enum.any?(entries, &(&1.kind == :comment))

    {:ok, other} = Tasks.add(ctx.tenant.id, ctx.admin, %{title: "Other", intake_id: request.id})
    assert {:error, _} = Tasks.comment(other, ctx.admin, "Wrong place.", asked.id)

    # A deleted task leaves its comments as plain notes on the request:
    # no task to show, the replies still answering their comment.
    :ok = Tasks.delete(task, ctx.admin)
    {:ok, messages} = Threads.messages(ctx.tenant.id, ctx.admin, {:intake, request.id})
    kept = Enum.filter(messages, &(&1.id in [asked.id, answer.id, again.id]))

    assert Enum.map(kept, &{&1.task_id, &1.task}) == [{nil, nil}, {nil, nil}, {nil, nil}]
    assert Enum.map(kept, & &1.reply_to_id) == [nil, asked.id, asked.id]
  end

  test "a reply to a comment still kept on the task stays there with it", ctx do
    {:ok, request} = request!(ctx)

    {:ok, task} =
      Tasks.add(ctx.tenant.id, ctx.admin, %{title: "Get a key", intake_id: request.id})

    # As a version 25 file brings it: the comment is an entry on the task.
    old =
      Ash.create!(
        TaskEntry,
        %{task_id: task.id, kind: :comment, text: "Is the tenant ready?", author_name: "Sam"},
        action: :import,
        actor: SystemActor.new(),
        tenant: ctx.tenant.id
      )

    {:ok, reply} = Tasks.comment(task, ctx.admin, "Yes.", old.id)
    assert %TaskEntry{kind: :comment, parent_id: parent_id} = reply
    assert parent_id == old.id

    {:ok, %{thread: thread}} = Tasks.details(ctx.tenant.id, ctx.admin, task.id)
    assert Enum.find(thread, &(&1.text == "Yes.")).parent_id == old.id
  end

  test "a comment reaches the conversation of the person the task is given to", ctx do
    {:ok, mia} = People.create(ctx.tenant.id, ctx.admin, %{name: "Mia Ross"})

    {:ok, task} =
      Tasks.add(ctx.tenant.id, ctx.admin, %{title: "Get a key", assignee_person_id: mia.id})

    {:ok, _entry} = Tasks.comment(task, ctx.admin, "The test key works.")

    {:ok, messages} =
      Threads.messages(ctx.tenant.id, ctx.admin, {:person, mia.id})

    assert Enum.any?(messages, &(&1.body =~ "The test key works."))
  end
end
