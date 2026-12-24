defmodule Alternera.ExportImport.WorkImportTest do
  @moduledoc """
  Tasks and the builder's plan travel with the requests (format version
  23, plan 072 phase 5): a task lands on the target's request or system
  with who does it and the minutes people recorded; the request keeps its
  review, estimate, decisions and the owners' yeses by system key; an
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
    {:ok, erp} = Systems.create(source.id, source_admin, %{key: "erp", name: "ERP"})
    {:ok, sam} = People.create(source.id, source_admin, %{name: "Sam Cole"})

    {:ok, request} =
      Submissions.plan(request, source_admin, %{
        review: %{"request" => %{"state" => "checked", "by" => "Admin"}},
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
    {:ok, _} = Tasks.comment(key, sam_login, "It is ready.", comment.id)

    {:ok, _} =
      Tasks.add(source.id, source_admin, %{
        title: "Renew the certificate",
        system_id: erp.id,
        for_assistant: true
      })

    %{source: source, target: target, target_admin: target_admin, sam_login: sam_login}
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
    assert request.review["request"]["state"] == "checked"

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
