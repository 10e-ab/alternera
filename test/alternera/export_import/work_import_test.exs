defmodule Alternera.ExportImport.WorkImportTest do
  @moduledoc """
  Tasks and the builder's plan travel with the requests (format version
  23, plan 072 phase 5): a task lands on the target's request or system
  with who does it and the minutes people recorded; the request keeps its
  section checks, estimate, decisions and the owners' yeses by system key; an
  import run twice leaves the tasks; one whose request is nowhere is
  refused, not the import.
  """
  use Alternera.DataCase, async: true

  alias Alternera.Conversations.Threads
  alias Alternera.ExportImport.{Archive, Importer, IntakeRecords, TenantResources, WorkRecords}
  alias Alternera.Intakes.Submissions
  alias Alternera.Intakes.Types
  alias Alternera.Landscape.People
  alias Alternera.Landscape.Systems
  alias Alternera.TestHelpers
  alias Alternera.Work.Tasks

  @fields [%{"key" => "purpose", "label" => "Purpose", "type" => "long_text"}]

  setup do
    source = TestHelpers.create_tenant()
    target = TestHelpers.create_tenant()
    source_admin = admin(source)
    target_admin = admin(target)

    {:ok, type} =
      Types.create(source.id, source_admin, %{key: "request", name: "Request"}, @fields)

    {:ok, request} = Submissions.start(source.id, source_admin, type.id, "Orders to ERP", %{})
    {:ok, request} = Submissions.save(request, source_admin, %{estimate_wanted: true})
    {:ok, erp} = Systems.create(source.id, source_admin, %{key: "erp", name: "ERP"})
    {:ok, sam} = People.create(source.id, source_admin, %{name: "Sam Cole"})

    {:ok, request} =
      Submissions.plan(request, source_admin, %{
        section_checks: %{"request" => %{"state" => "checked", "by" => "Admin"}},
        estimate: %{"agent" => 240, "until" => "5 working days"},
        decisions: "Orders wait while the ERP is down.",
        handover_draft: "Orders now reach the ERP.",
        yeses: %{erp.id => %{"by" => "Admin", "note" => "On the phone"}}
      })

    {:ok, mapped} =
      Tasks.add(source.id, source_admin, %{title: "Map the fields", intake_id: request.id})

    {:ok, _} = Tasks.finish(mapped, source_admin, 45)

    {:ok, key} =
      Tasks.add(source.id, source_admin, %{
        title: "Get a key",
        intake_id: request.id,
        assignee_person_id: sam.id,
        priority: :high,
        estimate_minutes: 90,
        steps: [%{"text" => "A test key works", "done" => true}],
        waits_on_ids: [mapped.id]
      })

    {:ok, comment} = Tasks.comment(key, source_admin, "Ask for the test tenant first.")
    sam_login = admin(source)
    # A task names a person of the target only when they are a member there.
    TestHelpers.create_membership(sam_login, target, "developer")
    {:ok, _} = Tasks.comment(key, sam_login, "It is ready.", comment.id)

    {:ok, _} =
      Tasks.add(source.id, source_admin, %{
        title: "Renew the certificate",
        system_id: erp.id,
        for_assistant: true
      })

    %{
      source: source,
      target: target,
      source_admin: source_admin,
      target_admin: target_admin,
      sam_login: sam_login,
      source_request: request
    }
  end

  defp admin(tenant) do
    user = TestHelpers.create_user(%{})
    TestHelpers.create_membership(user, tenant, "tenant_admin")
    %{user | current_tenant_id: tenant.id}
  end

  defp export!(tenant) do
    {:ok, records} = IntakeRecords.export(tenant.id, requests: true)
    {:ok, tasks} = WorkRecords.export(tenant.id)
    {:ok, resources} = TenantResources.export(tenant.id)

    {:ok, zip} =
      Archive.create_archive([], [], tenant,
        intake_records: Map.merge(records, tasks),
        tenant_resources: resources
      )

    zip
  end

  test "tasks and the request's plan land on the target", ctx do
    zip = export!(ctx.source)

    {:ok, preview} = Importer.validate(zip, ctx.target.id, mode: :create_only)
    assert preview.valid, inspect(preview.errors)
    assert preview.summary.work_tasks.create == 3, inspect(preview.warnings)

    {:ok, results} = Importer.apply_import(zip, ctx.target.id, :create_only)
    assert results.work_tasks.created == 3, inspect(results.work_tasks)

    {:ok, [request]} = Submissions.list(ctx.target.id, ctx.target_admin, %{})
    {:ok, request} = Submissions.get(ctx.target.id, ctx.target_admin, request.id)
    {:ok, erp} = Systems.get(ctx.target.id, ctx.target_admin, "erp")
    assert request.estimate["agent"] == 240
    assert request.decisions =~ "ERP is down"
    # The hand-over message not sent yet travels as it was written.
    assert request.handover_draft == "Orders now reach the ERP."
    assert %{"note" => "On the phone"} = request.yeses[erp.id]
    assert request.section_checks["request"]["state"] == "checked"
    # That its requester asked for an estimate travels; who accepted one does not.
    assert request.estimate_wanted
    assert request.estimate_accepted == nil

    {:ok, tasks} = Tasks.list(ctx.target.id, ctx.target_admin, %{intake_id: request.id})
    mapped = Enum.find(tasks, &(&1.title == "Map the fields"))
    assert mapped.state == :done
    assert Tasks.person_minutes(mapped) == 45
    {:ok, sam} = People.get(ctx.target.id, ctx.target_admin, "Sam Cole")
    key = Enum.find(tasks, &(&1.title == "Get a key"))
    assert key.assignee_person_id == sam.id
    assert key.priority == :high
    assert key.estimate_minutes == 90
    assert key.steps == [%{"text" => "A test key works", "done" => true}]
    # What it waits on is read through the new id of the task in the file.
    assert key.waits_on_ids == [mapped.id]

    {:ok, %{thread: entries}} = Tasks.details(ctx.target.id, ctx.target_admin, key.id)

    assert Enum.map(entries, &{&1.kind, &1.text}) == [
             {:added, "added it, given to Sam Cole"},
             {:comment, "Ask for the test tenant first."},
             {:comment, "It is ready."}
           ]

    [_added, asked, answered] = entries
    assert answered.parent_id == asked.id
    # The comments are in the request's conversation there, on the task.
    {:ok, messages} = Threads.messages(ctx.target.id, ctx.target_admin, {:intake, request.id})
    assert Enum.count(messages, &(&1.task_id == key.id)) == 2
    # A commenter who is neither the task's creator nor its assignee keeps
    # their login through the file.
    assert answered.user_id == ctx.sam_login.id

    assert {:ok, [%{for_assistant: true}]} =
             Tasks.list(ctx.target.id, ctx.target_admin, %{system_id: erp.id})

    {:ok, again} = Importer.apply_import(zip, ctx.target.id, :update_existing)
    assert again.work_tasks.unchanged == 3, inspect(again.work_tasks)
  end

  test "an update brings the tasks the tenant has up to the file and keeps its own", ctx do
    {:ok, _} = Importer.apply_import(export!(ctx.source), ctx.target.id, :create_only)

    {:ok, [request]} = Submissions.list(ctx.target.id, ctx.target_admin, %{})
    {:ok, tasks} = Tasks.list(ctx.target.id, ctx.target_admin, %{intake_id: request.id})
    key = Enum.find(tasks, &(&1.title == "Get a key"))

    # Written on the target: a task and a comment of its own.
    {:ok, own} =
      Tasks.add(ctx.target.id, ctx.target_admin, %{title: "Tell support", intake_id: request.id})

    {:ok, _} = Tasks.comment(key, ctx.target_admin, "Noted here.")

    # The source moves on: a task done with its time, a comment, a task
    # retitled, a new task that waits on one, and the request's plan.
    source_id = ctx.source_request.id
    {:ok, source_tasks} = Tasks.list(ctx.source.id, ctx.source_admin, %{intake_id: source_id})
    source_key = Enum.find(source_tasks, &(&1.title == "Get a key"))
    source_mapped = Enum.find(source_tasks, &(&1.title == "Map the fields"))
    {:ok, _} = Tasks.comment(source_key, ctx.source_admin, "The key arrived.")
    {:ok, _} = Tasks.finish(source_key, ctx.source_admin, 30)
    {:ok, _} = Tasks.edit(source_mapped, ctx.source_admin, %{title: "Map all the fields"})

    {:ok, _} =
      Tasks.add(ctx.source.id, ctx.source_admin, %{
        title: "Call the owner",
        intake_id: source_id,
        waits_on_ids: [source_key.id]
      })

    {:ok, source_request} = Submissions.get(ctx.source.id, ctx.source_admin, source_id)

    {:ok, _} =
      Submissions.plan(source_request, ctx.source_admin, %{decisions: "Orders are retried."})

    zip = export!(ctx.source)

    # Create only adds the new task and leaves the rest.
    {:ok, preview} = Importer.validate(zip, ctx.target.id, mode: :create_only)

    assert preview.summary.work_tasks == %{create: 1, update: 0, skip: 3},
           inspect(Enum.filter(preview.changes, &(&1.resource_type == "task")))

    assert preview.summary.requests == %{create: 0, update: 0, skip: 1}

    {:ok, preview} = Importer.validate(zip, ctx.target.id, mode: :update_existing)
    assert preview.valid, inspect(preview.errors)

    assert preview.summary.work_tasks == %{create: 1, update: 2, skip: 1},
           inspect(preview.warnings)

    assert preview.summary.requests == %{create: 0, update: 1, skip: 0}

    assert preview.changes
           |> Enum.filter(&(&1.resource_type == "task"))
           |> Enum.map(&{&1.action, &1.name})
           |> Enum.sort() == [
             {:create, "Call the owner"},
             {:update, "Get a key"},
             {:update, "Map all the fields"}
           ]

    {:ok, results} = Importer.apply_import(zip, ctx.target.id, :update_existing)
    assert results.requests.updated == 1, inspect(results.requests)

    assert %{created: 1, updated: 2, unchanged: 1, failed: 0} = results.work_tasks,
           inspect(results.work_tasks)

    {:ok, [%{id: request_id}]} = Submissions.list(ctx.target.id, ctx.target_admin, %{})
    assert request_id == request.id
    {:ok, request} = Submissions.get(ctx.target.id, ctx.target_admin, request.id)
    assert request.decisions == "Orders are retried."

    {:ok, tasks} = Tasks.list(ctx.target.id, ctx.target_admin, %{intake_id: request.id})

    assert tasks |> Enum.map(& &1.title) |> Enum.sort() ==
             ["Call the owner", "Get a key", "Map all the fields", "Tell support"]

    # The same tasks, brought up; the target's own task is still there.
    updated = Enum.find(tasks, &(&1.title == "Get a key"))
    assert updated.id == key.id
    assert updated.state == :done
    assert Tasks.person_minutes(updated) == 30
    assert Enum.find(tasks, &(&1.title == "Tell support")).id == own.id
    assert Enum.find(tasks, &(&1.title == "Call the owner")).waits_on_ids == [key.id]

    # The file's comments once each, and the one written here.
    {:ok, messages} = Threads.messages(ctx.target.id, ctx.target_admin, {:intake, request.id})

    assert messages |> Enum.filter(&(&1.task_id == key.id)) |> Enum.map(& &1.body) |> Enum.sort() ==
             ["Ask for the test tenant first.", "It is ready.", "Noted here.", "The key arrived."]

    {:ok, %{thread: entries}} = Tasks.details(ctx.target.id, ctx.target_admin, key.id)
    comments = for %{kind: :comment, text: text} <- entries, do: text
    assert Enum.sort(comments) == Enum.sort(Enum.uniq(comments))
    assert "The key arrived." in comments
    assert "Noted here." in comments

    # Brought up: the same file changes nothing more.
    {:ok, preview} = Importer.validate(zip, ctx.target.id, mode: :update_existing)
    assert preview.summary.work_tasks == %{create: 0, update: 0, skip: 4}
    {:ok, again} = Importer.apply_import(zip, ctx.target.id, :update_existing)
    assert %{created: 0, updated: 0, unchanged: 4} = again.work_tasks, inspect(again.work_tasks)
    assert again.requests.unchanged == 1, inspect(again.requests)
  end

  test "a task whose request is nowhere is refused", ctx do
    lost = %{
      "id" => Ecto.UUID.generate(),
      "title" => "Lost",
      "request" => %{"id" => Ecto.UUID.generate(), "title" => "Gone"}
    }

    results = WorkRecords.apply(%{}, [lost], ctx.target.id)
    assert results.work_tasks.failed == 1
    assert [error] = results.work_tasks.errors
    assert error =~ "its request \"Gone\" is neither here nor in the file"
  end
end
