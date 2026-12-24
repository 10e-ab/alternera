defmodule Alternera.ExportImport.WorkRelationsImportTest do
  @moduledoc """
  What a task belongs to besides its request or system travels with it:
  who added it (a member of the target by email), the version of its
  request it brings what was built up to, the change of its request it
  gets ready for and the alert it is about. The export's `other: true`
  carries the tasks on neither a request nor a system, and the preview
  counts a system as found only when the import writes it.
  """
  use Alternera.DataCase, async: true

  alias Alternera.Alerts.{About, Alert, Book}

  alias Alternera.ExportImport.{
    AlertRecords,
    Archive,
    Importer,
    IntakeRecords,
    TenantResources,
    WorkRecords
  }

  alias Alternera.Intakes.IntakeVersion
  alias Alternera.Intakes.Submissions
  alias Alternera.Intakes.Types
  alias Alternera.Landscape.Systems
  alias Alternera.SystemActor
  alias Alternera.TestHelpers
  alias Alternera.Work.Task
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

    {:ok, alert, :new} =
      Book.raise_alert(source.id, [About.system(erp)], SystemActor.new(), %{
        "title" => "Orders fail",
        "raised_by_kind" => :person
      })

    # A coming change of the request: it has no number until its day.
    {:ok, coming} =
      Ash.create(
        IntakeVersion,
        %{
          intake_id: request.id,
          state: :coming,
          starts_on: Date.add(Date.utc_today(), 30),
          why: "The ERP moves"
        },
        actor: SystemActor.new(),
        tenant: source.id
      )

    %{
      source: source,
      target: target,
      source_admin: source_admin,
      target_admin: target_admin,
      request: request,
      erp: erp,
      alert: alert,
      coming: coming
    }
  end

  defp admin(tenant) do
    user = TestHelpers.create_user(%{})
    TestHelpers.create_membership(user, tenant, "tenant_admin")
    %{user | current_tenant_id: tenant.id}
  end

  defp export!(tenant, task_opts \\ []) do
    {:ok, records} = IntakeRecords.export(tenant.id, requests: true)
    {:ok, tasks} = WorkRecords.export(tenant.id, task_opts)
    {:ok, alerts} = AlertRecords.export(tenant.id)
    {:ok, resources} = TenantResources.export(tenant.id)

    {:ok, zip} =
      Archive.create_archive([], [], tenant,
        intake_records: records |> Map.merge(tasks) |> Map.merge(alerts),
        tenant_resources: resources
      )

    zip
  end

  defp tasks(tenant) do
    Task |> Ash.read!(tenant: tenant.id, authorize?: false) |> Map.new(&{&1.title, &1})
  end

  defp add!(ctx, attrs) do
    {:ok, task} = Tasks.add(ctx.source.id, ctx.source_admin, attrs)
    task
  end

  test "who added it, its request version, its request change and its alert travel", ctx do
    add!(ctx, %{
      title: "Get ready",
      intake_id: ctx.request.id,
      request_version: 3,
      request_change_id: ctx.coming.id
    })

    add!(ctx, %{title: "Look into it", system_id: ctx.erp.id, alert_id: ctx.alert.id})

    {:ok, %{work_tasks: docs}} = WorkRecords.export(ctx.source.id)
    ready = Enum.find(docs, &(&1["title"] == "Get ready"))
    assert ready["created_by"] == to_string(ctx.source_admin.email)
    assert ready["request_version"] == 3
    assert %{"id" => id, "starts_on" => _, "created_at" => _} = ready["request_change"]
    assert id == ctx.coming.id
    look = Enum.find(docs, &(&1["title"] == "Look into it"))
    assert %{"key" => _, "opened_at" => _} = look["alert"]
    assert look["alert"]["id"] == ctx.alert.id

    # The one who added them is a member of the target too.
    TestHelpers.create_membership(ctx.source_admin, ctx.target, "log_viewer")
    zip = export!(ctx.source)

    {:ok, results} = Importer.apply_import(zip, ctx.target.id, :create_only)
    assert %{created: 2, failed: 0} = results.work_tasks, inspect(results.work_tasks)
    assert %{created: 1} = results.alerts

    assert %{"Get ready" => ready, "Look into it" => look} = tasks(ctx.target)
    assert ready.created_by_id == ctx.source_admin.id
    assert ready.request_version == 3

    # The request's revisions were written again here: the change is the
    # target's row, not the id the file had.
    [change] =
      IntakeVersion
      |> Ash.read!(tenant: ctx.target.id, authorize?: false)
      |> Enum.filter(&(&1.state == :coming))

    assert change.id != ctx.coming.id
    assert ready.request_change_id == change.id

    # The alert got a new id too, and was written before the task.
    [alert] = Ash.read!(Alert, tenant: ctx.target.id, authorize?: false)
    assert alert.id != ctx.alert.id
    assert look.alert_id == alert.id

    {:ok, again} = Importer.apply_import(zip, ctx.target.id, :update_existing)
    assert %{unchanged: 2, updated: 0} = again.work_tasks, inspect(again.work_tasks)
  end

  test "an update names them on a task imported before they travelled, and keeps its own",
       ctx do
    add!(ctx, %{title: "Look into it", system_id: ctx.erp.id, alert_id: ctx.alert.id})
    TestHelpers.create_membership(ctx.source_admin, ctx.target, "log_viewer")
    zip = export!(ctx.source)

    {:ok, _} = Importer.apply_import(zip, ctx.target.id, :create_only)
    %{"Look into it" => look} = tasks(ctx.target)

    # As an older import left it: nobody added it, about no alert.
    look
    |> Ash.Changeset.for_update(:import_update, %{alert_id: nil, created_by_id: nil},
      actor: SystemActor.new(),
      tenant: ctx.target.id
    )
    |> Ash.update!()

    {:ok, results} = Importer.apply_import(zip, ctx.target.id, :update_existing)
    assert %{updated: 1} = results.work_tasks, inspect(results.work_tasks)
    %{"Look into it" => look} = tasks(ctx.target)
    assert look.created_by_id == ctx.source_admin.id
    [alert] = Ash.read!(Alert, tenant: ctx.target.id, authorize?: false)
    assert look.alert_id == alert.id

    # A file that names no alert leaves the task's as it is.
    {:ok, %{work_tasks: [doc]}} = WorkRecords.export(ctx.source.id)

    results =
      WorkRecords.apply(%{}, [Map.delete(doc, "alert")], ctx.target.id, mode: :update_existing)

    assert %{unchanged: 1} = results.work_tasks
    assert tasks(ctx.target)["Look into it"].alert_id == alert.id
  end

  test "the preview counts a task whose alert the same file brings as an update", ctx do
    add!(ctx, %{title: "Look into it", system_id: ctx.erp.id, alert_id: ctx.alert.id})
    TestHelpers.create_membership(ctx.source_admin, ctx.target, "log_viewer")
    zip = export!(ctx.source)

    # The task lands without the alerts: it is about none here.
    {:ok, _} = Importer.apply_import(zip, ctx.target.id, :create_only, include_alerts: false)
    assert Ash.read!(Alert, tenant: ctx.target.id, authorize?: false) == []
    assert tasks(ctx.target)["Look into it"].alert_id == nil

    # With the alerts, apply writes the alert first and then names it on
    # the task: the preview says so.
    {:ok, preview} = Importer.validate(zip, ctx.target.id, mode: :update_existing)
    assert preview.summary.work_tasks.update == 1, inspect(preview.summary.work_tasks)

    # Without them there is nothing to name.
    {:ok, without} =
      Importer.validate(zip, ctx.target.id, mode: :update_existing, include_alerts: false)

    assert without.summary.work_tasks.update == 0, inspect(without.summary.work_tasks)

    {:ok, results} = Importer.apply_import(zip, ctx.target.id, :update_existing)
    assert %{updated: 1} = results.work_tasks, inspect(results.work_tasks)
    [alert] = Ash.read!(Alert, tenant: ctx.target.id, authorize?: false)
    assert tasks(ctx.target)["Look into it"].alert_id == alert.id
  end

  test "someone who is no member of the target is not named", ctx do
    add!(ctx, %{title: "Look into it", system_id: ctx.erp.id})

    {:ok, results} = Importer.apply_import(export!(ctx.source), ctx.target.id, :create_only)
    assert %{created: 1} = results.work_tasks
    assert is_nil(tasks(ctx.target)["Look into it"].created_by_id)
  end

  test "other: true carries the tasks on neither a request nor a system", ctx do
    add!(ctx, %{title: "On the request", intake_id: ctx.request.id})
    add!(ctx, %{title: "On the system", system_id: ctx.erp.id})
    add!(ctx, %{title: "Buy coffee"})

    titles = fn only ->
      {:ok, %{work_tasks: docs}} = WorkRecords.export(ctx.source.id, only: only)
      docs |> Enum.map(& &1["title"]) |> Enum.sort()
    end

    assert titles.(%{requests: [ctx.request.id], systems: [ctx.erp.id]}) ==
             ["On the request", "On the system"]

    assert titles.(%{requests: [ctx.request.id], systems: [ctx.erp.id], other: true}) ==
             ["Buy coffee", "On the request", "On the system"]

    assert titles.(%{other: true}) == ["Buy coffee"]
    assert titles.(%{other: false}) == []
  end

  test "the preview counts a system as found only when the import writes it", ctx do
    add!(ctx, %{title: "On the system", system_id: ctx.erp.id})
    zip = export!(ctx.source)

    {:ok, preview} = Importer.validate(zip, ctx.target.id, mode: :create_only)
    assert preview.summary.work_tasks.create == 1
    refute Enum.any?(preview.warnings, &(&1 =~ "its system erp"))

    # Systems unticked: the task has nothing to land on, as the apply finds.
    {:ok, preview} =
      Importer.validate(zip, ctx.target.id, mode: :create_only, include_systems: false)

    assert preview.summary.work_tasks.create == 0
    assert Enum.any?(preview.warnings, &(&1 =~ "its system erp is neither here nor in the file"))

    {:ok, results} =
      Importer.apply_import(zip, ctx.target.id, :create_only, include_systems: false)

    assert %{created: 0, failed: 1} = results.work_tasks
  end
end
