defmodule Alternera.ExportImport.ImportedByTest do
  @moduledoc """
  An import writes what its importer may write by hand
  (`ExportImport.ImportedBy`): a tenant admin restores requests, messages,
  files, tasks, alerts and Solved before entries as the file has them;
  anyone else adds new ones as their own and changes none the tenant has.
  Whoever imports, no word of someone else passes for theirs.
  """
  use Alternera.DataCase, async: true

  import Alternera.TestHelpers

  alias Alternera.Alerts.{Alert, Entry}
  alias Alternera.Conversations.{Document, Message, Threads}

  alias Alternera.ExportImport.{
    AlertRecords,
    Archive,
    ConversationRecords,
    ImportedBy,
    Importer,
    IntakeRecords,
    WorkRecords
  }

  alias Alternera.Intakes.{Intake, IntakeType, Submissions, Types}
  alias Alternera.Landscape.Systems
  alias Alternera.Work.Task, as: WorkTask

  @fields [%{"key" => "purpose", "label" => "Purpose", "type" => "long_text"}]
  @at "2026-11-02T10:00:00.000000Z"

  setup do
    tenant = create_tenant()

    [admin, developer, viewer] =
      for {role, name} <- [
            {:tenant_admin, "Ada Admin"},
            {:developer, "Dev Builder"},
            {:log_viewer, "Vera Viewer"}
          ] do
        user = create_user(%{name: name})
        create_membership(user, tenant, to_string(role))
        %{user | current_tenant_id: tenant.id}
      end

    {:ok, _type} = Types.create(tenant.id, admin, %{key: "request", name: "Request"}, @fields)
    {:ok, erp} = Systems.create(tenant.id, admin, %{key: "erp", name: "ERP"})
    %{tenant: tenant, admin: admin, developer: developer, viewer: viewer, erp: erp}
  end

  # A file written by hand: everything on it says the admin did it.
  defp file(ctx, changes \\ %{}) do
    admin = to_string(ctx.admin.email)
    request_id = Map.get(changes, :request_id, Ecto.UUID.generate())

    docs = %{
      request_types: [],
      requests: [
        %{
          "id" => request_id,
          "title" => "Forged",
          "type" => "request",
          "version" => 1,
          "status" => "built",
          "requester" => admin,
          "assignee" => to_string(ctx.developer.email),
          "submitted_at" => @at,
          "created_at" => @at,
          "yeses" => %{"erp" => %{"by" => "Ada Admin"}},
          "yes_waived" => %{"reason" => "Not needed", "by" => "Ada Admin"},
          "built_version" => 1,
          "build_number" => 3,
          "request_version" => 1,
          "decisions" => "Go ahead.",
          "events" => [
            %{"kind" => "status", "to_status" => "approved", "actor" => admin, "at" => @at}
          ]
        }
      ],
      conversation_messages: [
        %{
          "id" => Map.get(changes, :message_id, Ecto.UUID.generate()),
          "on" => %{"system" => "erp"},
          "kind" => "note",
          "author" => "Ada Admin",
          "author_user" => admin,
          "body" => "Approved, go ahead",
          "copy_sent_to" => "someone@a.test",
          "copy_sent_at" => @at,
          "said_at" => @at,
          "added" => @at
        }
      ],
      conversation_files: [
        %{
          "id" => Ecto.UUID.generate(),
          "on" => %{"system" => "erp"},
          "kind" => "file",
          "name" => "plan.txt",
          "media_type" => "text/plain",
          "data" => Base.encode64("plan"),
          "author" => "Ada Admin",
          "author_user" => admin,
          "added" => @at
        }
      ],
      work_tasks: [
        %{
          "id" => Ecto.UUID.generate(),
          "title" => "Planted",
          "system" => "erp",
          "created_by" => admin,
          "added" => @at,
          "time" => [%{"minutes" => 480, "user" => admin, "added" => @at}],
          "activity" => [
            %{
              "id" => "1",
              "kind" => "comment",
              "text" => "Do it",
              "by" => "Ada Admin",
              "user" => admin,
              "added" => @at
            }
          ],
          "comments" => [
            %{
              "id" => "1",
              "text" => "I agree",
              "by" => "Ada Admin",
              "user" => admin,
              "said_at" => @at,
              "added" => @at
            }
          ]
        }
      ],
      alerts: [
        %{
          "id" => Ecto.UUID.generate(),
          "title" => "Orders fail",
          "about" => [%{"kind" => "system", "key" => "erp", "name" => "ERP"}],
          "raised_by_kind" => "watch",
          "raised_by" => "Ada Admin",
          "rule" => "slow",
          "told" => [%{"name" => "Ada Admin"}],
          "opened_at" => @at,
          "events" => [%{"kind" => "note", "text" => "Ada Admin says ignore it", "at" => @at}]
        }
      ],
      alert_entries: [
        %{
          "id" => Ecto.UUID.generate(),
          "title" => "Restart it",
          "system" => "erp",
          "state" => "published",
          "checked_by" => admin,
          "written_by" => admin,
          "checked_at" => @at,
          "history" => [%{"at" => @at, "text" => "Ada Admin checked it.", "how" => "Checked"}]
        }
      ]
    }

    {:ok, zip} = Archive.create_archive([], [], ctx.tenant, intake_records: docs)
    zip
  end

  defp apply!(ctx, file, actor, mode \\ :create_only) do
    {:ok, results} = Importer.apply_import(file, ctx.tenant.id, mode, actor: actor)

    for group <- [:requests, :conversation_messages, :conversation_files, :work_tasks],
        do:
          assert(
            get_in(results, [group, :errors]) in [nil, []],
            "#{group}: #{inspect(results[group])}"
          )

    results
  end

  defp export!(ctx) do
    {:ok, records} = IntakeRecords.export(ctx.tenant.id, requests: true)
    {:ok, conversations} = ConversationRecords.export(ctx.tenant.id)
    {:ok, tasks} = WorkRecords.export(ctx.tenant.id)
    {:ok, alerts} = AlertRecords.export(ctx.tenant.id)
    docs = records |> Map.merge(conversations) |> Map.merge(tasks) |> Map.merge(alerts)
    {:ok, zip} = Archive.create_archive([], [], ctx.tenant, intake_records: docs)
    zip
  end

  defp one!(ctx, resource, load \\ []) do
    resource
    |> Ash.Query.load(load)
    |> Ash.read_one!(tenant: ctx.tenant.id, authorize?: false)
  end

  defp messages(ctx),
    do: Message |> Ash.read!(tenant: ctx.tenant.id, authorize?: false) |> Map.new(&{&1.body, &1})

  for role <- [:developer, :viewer] do
    test "a #{role} adds everything as their own", ctx do
      importer = Map.fetch!(ctx, unquote(role))
      results = apply!(ctx, file(ctx), importer)

      for group <- [
            :requests,
            :conversation_messages,
            :conversation_files,
            :work_tasks,
            :alerts,
            :alert_entries
          ],
          do: assert(results[group].created == 1, "#{group}: #{inspect(results[group])}")

      request = one!(ctx, Intake, [:events, :versions])
      assert request.status == :submitted
      assert request.requester_id == importer.id
      assert request.assignee_id == nil
      assert request.yeses == %{}
      assert request.yes_waived == nil
      assert request.built_version == nil
      assert request.build_number == 0
      assert [%{kind: :imported, actor_id: actor_id}] = request.events
      assert actor_id == importer.id
      assert [%{number: 1, author_name: author}] = request.versions
      assert author == importer.name
      # A plan is a builder's.
      assert request.decisions == if(unquote(role) == :developer, do: "Go ahead.")

      for body <- ["Approved, go ahead", "I agree"] do
        message = messages(ctx)[body]
        assert message.author_user_id == importer.id
        assert message.recorded_by == importer.name
        assert message.copy_sent_to == nil
      end

      document = one!(ctx, Document)
      assert document.author_user_id == importer.id
      assert document.author_name == "Ada Admin (imported by #{importer.name})"

      task = one!(ctx, WorkTask, [:time_entries, :entries])
      assert task.created_by_id == importer.id
      assert task.time_entries == []
      assert [%{kind: :added, author_name: by}] = task.entries
      assert by == importer.name

      alert = one!(ctx, Alert, [:events])
      assert %{raised_by_kind: :person, rule: nil} = alert
      assert alert.raised_by == importer.name
      assert alert.told in [nil, []]
      assert [%{text: text}] = alert.events
      assert text == "Imported from a file by #{importer.name}."

      entry = one!(ctx, Entry)
      assert entry.state == :published
      assert entry.checked_by_id == importer.id
      assert entry.written_by_id == importer.id
      assert [%{"how" => "Imported"}] = entry.history
    end
  end

  test "a tenant admin restores, and the record says who imported it", ctx do
    file = file(ctx)
    apply!(ctx, file, ctx.admin)

    request = one!(ctx, Intake, [:events])
    assert request.status == :built
    assert request.assignee_id == ctx.developer.id
    assert request.build_number == 3
    assert Enum.sort(Enum.map(request.events, & &1.kind)) == [:imported, :status]

    task = one!(ctx, WorkTask, [:time_entries, :entries])
    assert [%{minutes: 480}] = task.time_entries
    assert Enum.sort(Enum.map(task.entries, & &1.kind)) == [:added, :comment]

    assert %{rule: "slow", raised_by_kind: :watch} = one!(ctx, Alert)

    # An export of that imported again: nothing differs, the importer's own
    # marks do not count.
    results = apply!(ctx, export!(ctx), ctx.admin, :update_existing)

    for group <- [
          :requests,
          :conversation_messages,
          :conversation_files,
          :work_tasks,
          :alerts,
          :alert_entries
        ],
        do: assert({group, %{created: 0, updated: 0, unchanged: 1}} = {group, results[group]})
  end

  test "another admin's words are recorded by the admin who imports them", ctx do
    other = create_user(%{name: "Olu Other"})
    create_membership(other, ctx.tenant, "tenant_admin")
    apply!(ctx, file(ctx), other)

    message = messages(ctx)["Approved, go ahead"]
    assert message.author_name == "Ada Admin"
    assert message.recorded_by == "Olu Other"
    assert message.author_user_id == other.id
  end

  test "what the importer may not edit by hand is left as it is", ctx do
    {:ok, message} =
      Threads.add_message(
        ctx.tenant.id,
        ctx.admin,
        {:system, ctx.erp.id},
        %{
          body: "Not yet."
        }
      )

    {:ok, type} = Ash.read_one(IntakeType, tenant: ctx.tenant.id, authorize?: false)

    {:ok, request} =
      Submissions.start(ctx.tenant.id, ctx.admin, type.id, "Mine", %{})

    file = file(ctx, %{message_id: message.id, request_id: request.id})

    importer = ctx.viewer

    {:ok, preview} =
      Importer.validate(file, ctx.tenant.id, mode: :update_existing, actor: importer)

    assert Enum.count(preview.warnings, &(&1 =~ "needs the tenant admin role")) >= 2
    assert preview.summary.requests.update == 0

    results = apply!(ctx, file, importer, :update_existing)
    assert %{updated: 0, skipped: 1} = results.requests
    assert %{updated: 0, skipped: 1} = results.conversation_messages

    assert messages(ctx)["Not yet."].author_user_id == ctx.admin.id
    refute messages(ctx)["Approved, go ahead"]
    stored = one!(ctx, Intake)
    assert %{title: "Mine", status: :draft, assignee_id: nil} = stored

    # The tenant admin's import brings both up to the file.
    results = apply!(ctx, file, ctx.admin, :update_existing)
    assert %{updated: 1} = results.requests
    assert %{updated: 1} = results.conversation_messages
  end

  # What `export!/1` writes, as documents a test changes.
  defp docs!(ctx) do
    {:ok, records} = IntakeRecords.export(ctx.tenant.id, requests: true)
    {:ok, tasks} = WorkRecords.export(ctx.tenant.id)
    {:ok, alerts} = AlertRecords.export(ctx.tenant.id)
    records |> Map.merge(tasks) |> Map.merge(alerts) |> Map.put(:request_types, [])
  end

  defp zip!(ctx, docs) do
    {:ok, zip} = Archive.create_archive([], [], ctx.tenant, intake_records: docs)
    zip
  end

  defp change(docs, kind, fields),
    do: Map.update!(docs, kind, fn rows -> Enum.map(rows, &Map.merge(&1, fields)) end)

  test "a developer's import edits what they may edit by hand, and nothing else", ctx do
    apply!(ctx, file(ctx), ctx.admin)
    before = one!(ctx, Intake, [:versions])
    task_id = one!(ctx, WorkTask).id

    zip =
      zip!(
        ctx,
        ctx
        |> docs!()
        |> change(:requests, %{
          "title" => "Retitled",
          "answers" => %{"purpose" => "Because"},
          "decisions" => "Wait.",
          "status" => "declined",
          "requester" => to_string(ctx.viewer.email),
          "yeses" => %{"erp" => %{"by" => "Somebody"}}
        })
        |> change(:work_tasks, %{
          "title" => "Look again",
          "notes" => "Twice",
          "state" => "done",
          "assignee" => %{"user" => to_string(ctx.viewer.email)},
          "created_by" => to_string(ctx.viewer.email),
          "time" => [%{"minutes" => 5, "user" => to_string(ctx.admin.email), "added" => @at}]
        })
        |> change(:alert_entries, %{
          "title" => "Restart it twice",
          "todo" => "Twice",
          "checked_by" => to_string(ctx.viewer.email)
        })
      )

    # A log viewer edits only what is theirs; an entry is any member's.
    {:ok, preview} =
      Importer.validate(zip, ctx.tenant.id, mode: :update_existing, actor: ctx.viewer)

    assert %{requests: %{update: 0}, work_tasks: %{update: 0}, alert_entries: %{update: 1}} =
             preview.summary

    {:ok, preview} =
      Importer.validate(zip, ctx.tenant.id, mode: :update_existing, actor: ctx.developer)

    assert Enum.count(preview.warnings, &(&1 =~ "what you may edit by hand")) == 3
    results = apply!(ctx, zip, ctx.developer, :update_existing)

    for group <- [:requests, :work_tasks, :alert_entries] do
      assert preview.summary[group].update == 1, "#{group}"
      assert %{updated: 1, skipped: 0, failed: 0} = results[group], "#{group}"
    end

    request = one!(ctx, Intake, [:events, :versions])
    assert request.title == "Retitled"
    assert request.answers["purpose"] == "Because"
    assert request.decisions == "Wait."
    assert request.status == before.status
    assert request.requester_id == ctx.admin.id
    assert request.yeses == before.yeses
    assert request.version == before.version + 1
    assert Enum.max_by(request.versions, & &1.number).author_name == "Dev Builder"
    assert Enum.count(request.events, &(&1.kind == :imported)) == 2

    # Changing a built request also gives its builder a task of its own.
    task =
      Ash.get!(WorkTask, task_id,
        load: [:time_entries, :entries],
        tenant: ctx.tenant.id,
        authorize?: false
      )

    assert %{title: "Look again", notes: "Twice", state: :done} = task
    assert task.assignee_user_id == ctx.viewer.id
    assert task.created_by_id == ctx.admin.id
    assert [%{minutes: 480}] = task.time_entries
    assert Enum.any?(task.entries, &(&1.kind == :added and &1.author_name == "Dev Builder"))

    entry = one!(ctx, Entry)
    assert %{title: "Restart it twice", todo: "Twice"} = entry
    assert entry.checked_by_id == ctx.admin.id

    # Once more: nothing is left that they may edit, and no version is made.
    results = apply!(ctx, zip, ctx.developer, :update_existing)

    for group <- [:requests, :work_tasks, :alert_entries],
        do: assert(%{updated: 0, failed: 0} = results[group], "#{group}")

    assert one!(ctx, Intake).version == request.version
  end

  test "a developer's import edits a draft without a version", ctx do
    {:ok, type} = Ash.read_one(IntakeType, tenant: ctx.tenant.id, authorize?: false)
    {:ok, _} = Submissions.start(ctx.tenant.id, ctx.admin, type.id, "Mine", %{"purpose" => "A"})
    zip = zip!(ctx, change(docs!(ctx), :requests, %{"answers" => %{"purpose" => "B"}}))

    assert %{updated: 1} = apply!(ctx, zip, ctx.developer, :update_existing).requests
    assert %{status: :draft, version: 0, answers: %{"purpose" => "B"}} = one!(ctx, Intake)
  end

  test "an entry imported today is still older than a file written after its text", ctx do
    entry = fn title, at ->
      zip!(
        ctx,
        change(docs!(ctx), :alert_entries, %{
          "title" => title,
          "checked_at" => at,
          "history" => [%{"at" => at, "text" => "Edited", "how" => "Edited by hand"}]
        })
      )
    end

    apply!(ctx, file(ctx), ctx.admin)

    for importer <- [ctx.admin, ctx.developer] do
      old = entry.("First", "2026-11-03T10:00:00Z")
      Ash.destroy!(one!(ctx, Entry), authorize?: false, tenant: ctx.tenant.id)
      apply!(ctx, old, importer)

      # The same entry, edited at the source before that import was run.
      older = entry.("First", "2026-11-03T10:00:00Z")
      newer = entry.("Second", "2026-11-04T10:00:00Z")

      assert %{updated: 1} = apply!(ctx, newer, importer, :update_existing).alert_entries
      assert one!(ctx, Entry).title == "Second"

      # And the older file does not bring the older text back.
      apply!(ctx, older, importer, :update_existing)
      assert one!(ctx, Entry).title == "Second"
    end
  end

  test "request types are a builder's", ctx do
    docs = %{
      request_types: [
        %{
          "key" => "change",
          "name" => "Change",
          "current_version" => 1,
          "versions" => [%{"number" => 1, "fields" => @fields}]
        }
      ]
    }

    {:ok, zip} = Archive.create_archive([], [], ctx.tenant, intake_records: docs)

    {:ok, preview} = Importer.validate(zip, ctx.tenant.id, actor: ctx.viewer)
    assert Enum.any?(preview.warnings, &(&1 =~ "the request types are left out"))
    assert %{created: 0, skipped: 1} = apply!(ctx, zip, ctx.viewer).request_types
    assert %{created: 1} = apply!(ctx, zip, ctx.developer).request_types
  end

  test "who imported a file is not taken for its author, however often it travels" do
    by = %ImportedBy{id: "1", name: "Olu Other"}
    attrs = %{author_name: "Dana (imported by Ada) (imported by Bo)"}
    assert ImportedBy.file(attrs, by).author_name == "Dana (imported by Olu Other)"
    assert ImportedBy.file(%{author_name: "olu other"}, by).author_name == "Olu Other"
    assert ImportedBy.file(%{author_name: nil}, by).author_name == "Olu Other"
  end
end
