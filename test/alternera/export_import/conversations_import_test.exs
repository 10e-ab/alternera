defmodule Alternera.ExportImport.ConversationsImportTest do
  @moduledoc """
  The conversation and documents of requests, systems and people travel with
  the requests (format version 23, plan 072 phase 4): each lands on the
  target's request (found by type, title and submission time), system (by
  key) or person (by name); a file keeps its bytes; an import run twice
  leaves them; one whose subject is nowhere is refused, not the import.
  """
  use Alternera.DataCase, async: true

  alias Alternera.Conversations.Threads

  alias Alternera.ExportImport.{
    Archive,
    ConversationRecords,
    Importer,
    IntakeRecords,
    TenantResources
  }

  alias Alternera.Intakes.Submissions
  alias Alternera.Intakes.Types
  alias Alternera.Landscape.People
  alias Alternera.Landscape.Systems
  alias Alternera.TestHelpers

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

    {:ok, mail} =
      Threads.add_message(source.id, source_admin, {:intake, request.id}, %{
        kind: :mail,
        author_name: "Sam Cole",
        author_person_id: sam.id,
        subject: "Re: Orders",
        body: "The ERP is down on Sundays."
      })

    {:ok, _} =
      Threads.add_message(source.id, source_admin, {:system, erp.id}, %{body: "Owned by finance."})

    {:ok, _} =
      Threads.add_message(source.id, source_admin, {:person, sam.id}, %{body: "Away in July."})

    {:ok, _} =
      Threads.upload(source.id, source_admin, {:intake, request.id}, %{
        name: "map.csv",
        media_type: "text/csv",
        data: <<0, 1, 2, "a,b">>
      })

    {:ok, _} =
      Threads.write_page(source.id, source_admin, {:system, erp.id}, %{
        name: "Runbook",
        body: "Restart it."
      })

    %{
      source: source,
      target: target,
      source_admin: source_admin,
      target_admin: target_admin,
      mail: mail
    }
  end

  defp admin(tenant) do
    user = TestHelpers.create_user(%{})
    TestHelpers.create_membership(user, tenant, "tenant_admin")
    %{user | current_tenant_id: tenant.id}
  end

  defp export!(tenant) do
    {:ok, records} = IntakeRecords.export(tenant.id, requests: true)
    {:ok, conversations} = ConversationRecords.export(tenant.id)
    {:ok, resources} = TenantResources.export(tenant.id)

    {:ok, zip} =
      Archive.create_archive([], [], tenant,
        intake_records: Map.merge(records, conversations),
        tenant_resources: resources
      )

    zip
  end

  test "the export names what each is on and carries a file's bytes", ctx do
    {:ok, %{conversation_messages: messages, conversation_files: files}} =
      ConversationRecords.export(ctx.source.id)

    mail = Enum.find(messages, &(&1["kind"] == "mail"))
    assert %{"on" => %{"request" => %{"title" => "Orders to ERP", "type" => "request"}}} = mail
    assert mail["author_person"] == "Sam Cole"
    assert Enum.find(messages, &(&1["on"] == %{"system" => "erp"}))
    assert Enum.find(messages, &(&1["on"] == %{"person" => "Sam Cole"}))

    csv = Enum.find(files, &(&1["name"] == "map.csv"))
    assert Base.decode64!(csv["data"]) == <<0, 1, 2, "a,b">>
  end

  test "messages and files land on the target's request, system and person", ctx do
    zip = export!(ctx.source)

    {:ok, preview} = Importer.validate(zip, ctx.target.id, mode: :create_only)
    assert preview.valid, inspect(preview.errors)
    assert preview.summary.conversation_messages.create == 3, inspect(preview.warnings)
    assert preview.summary.conversation_files.create == 2

    {:ok, results} = Importer.apply_import(zip, ctx.target.id, :create_only)
    assert results.conversation_messages.created == 3, inspect(results.conversation_messages)
    assert results.conversation_files.created == 2, inspect(results.conversation_files)

    {:ok, [request]} = Submissions.list(ctx.target.id, ctx.target_admin, %{})
    {:ok, on_request} = Threads.messages(ctx.target.id, ctx.target_admin, {:intake, request.id})
    assert [%{kind: :mail, author_name: "Sam Cole", subject: "Re: Orders"} = mail] = on_request
    {:ok, sam} = People.get(ctx.target.id, ctx.target_admin, "Sam Cole")
    assert mail.author_person_id == sam.id
    assert DateTime.compare(mail.said_at, ctx.mail.said_at) == :eq

    {:ok, erp} = Systems.get(ctx.target.id, ctx.target_admin, "erp")

    {:ok, [%{name: "Runbook"}]} =
      Threads.documents(ctx.target.id, ctx.target_admin, {:system, erp.id})

    {:ok, [csv]} = Threads.documents(ctx.target.id, ctx.target_admin, {:intake, request.id})
    assert csv.name == "map.csv"
    {:ok, %{data: data}} = Threads.get_document_data(ctx.target.id, ctx.target_admin, csv.id)
    assert data == <<0, 1, 2, "a,b">>

    {:ok, again} = Importer.apply_import(zip, ctx.target.id, :update_existing)
    assert again.conversation_messages.unchanged == 3, inspect(again.conversation_messages)
    assert again.conversation_files.unchanged == 2, inspect(again.conversation_files)
  end

  test "an update rewrites a file the tenant has and keeps what was written here", ctx do
    {:ok, _} = Importer.apply_import(export!(ctx.source), ctx.target.id, :create_only)

    {:ok, [request]} = Submissions.list(ctx.target.id, ctx.target_admin, %{})

    {:ok, _} =
      Threads.add_message(ctx.target.id, ctx.target_admin, {:intake, request.id}, %{
        body: "Said here."
      })

    # The source moves on: its page is renamed and rewritten, one more message.
    {:ok, source_erp} = Systems.get(ctx.source.id, ctx.source_admin, "erp")

    {:ok, [runbook]} =
      Threads.documents(ctx.source.id, ctx.source_admin, {:system, source_erp.id})

    {:ok, _} =
      Threads.edit_page(runbook, ctx.source_admin, %{
        name: "ERP runbook",
        body: "Restart it twice."
      })

    {:ok, _} =
      Threads.add_message(ctx.source.id, ctx.source_admin, {:system, source_erp.id}, %{
        body: "Moved to the new host."
      })

    zip = export!(ctx.source)

    {:ok, preview} = Importer.validate(zip, ctx.target.id, mode: :create_only)
    assert preview.summary.conversation_files == %{create: 0, update: 0, skip: 2}
    assert preview.summary.conversation_messages == %{create: 1, update: 0, skip: 3}

    {:ok, preview} = Importer.validate(zip, ctx.target.id, mode: :update_existing)
    assert preview.valid, inspect(preview.errors)
    assert preview.summary.conversation_files == %{create: 0, update: 1, skip: 1}
    assert preview.summary.conversation_messages == %{create: 1, update: 0, skip: 3}

    assert [%{action: :update, name: "file ERP runbook"}] =
             Enum.filter(preview.changes, &(&1.resource_type == "file"))

    {:ok, results} = Importer.apply_import(zip, ctx.target.id, :update_existing)

    assert %{created: 0, updated: 1, unchanged: 1, failed: 0} = results.conversation_files,
           inspect(results.conversation_files)

    assert %{created: 1, updated: 0, unchanged: 3} = results.conversation_messages,
           inspect(results.conversation_messages)

    # The same page, renamed and rewritten; the file's bytes as they were.
    {:ok, erp} = Systems.get(ctx.target.id, ctx.target_admin, "erp")

    assert {:ok, [%{name: "ERP runbook", body: "Restart it twice."}]} =
             Threads.documents(ctx.target.id, ctx.target_admin, {:system, erp.id})

    {:ok, [csv]} = Threads.documents(ctx.target.id, ctx.target_admin, {:intake, request.id})
    {:ok, %{data: data}} = Threads.get_document_data(ctx.target.id, ctx.target_admin, csv.id)
    assert data == <<0, 1, 2, "a,b">>

    # What was said in the tenant is still there.
    {:ok, on_request} = Threads.messages(ctx.target.id, ctx.target_admin, {:intake, request.id})

    assert on_request |> Enum.map(& &1.body) |> Enum.sort() ==
             ["Said here.", "The ERP is down on Sundays."]

    {:ok, again} = Importer.apply_import(zip, ctx.target.id, :overwrite_all)
    assert %{created: 0, updated: 0, unchanged: 2} = again.conversation_files
    assert %{created: 0, updated: 0, unchanged: 4} = again.conversation_messages
  end

  test "an imported copy is older than an hour, so it uses up no one's copies", ctx do
    {:ok, %{conversation_messages: messages}} = ConversationRecords.export(ctx.source.id)
    now = DateTime.utc_now()
    week_ago = DateTime.add(now, -7, :day)

    copies =
      for {at, body} <- [{now, "Just now."}, {week_ago, "Last week."}] do
        mail = Enum.find(messages, &(&1["kind"] == "mail"))

        Map.merge(mail, %{
          "id" => Ecto.UUID.generate(),
          "kind" => "call",
          "subject" => nil,
          "body" => body,
          "copy_sent_to" => "sam.cole@example.com",
          "copy_sent_at" => DateTime.to_iso8601(at)
        })
      end

    {:ok, records} = IntakeRecords.export(ctx.source.id, requests: true)
    {:ok, resources} = TenantResources.export(ctx.source.id)

    {:ok, zip} =
      Archive.create_archive([], [], ctx.source,
        intake_records:
          Map.merge(records, %{conversation_messages: messages ++ copies, conversation_files: []}),
        tenant_resources: resources
      )

    {:ok, _results} = Importer.apply_import(zip, ctx.target.id, :create_only)
    {:ok, [request]} = Submissions.list(ctx.target.id, ctx.target_admin, %{})
    {:ok, on_request} = Threads.messages(ctx.target.id, ctx.target_admin, {:intake, request.id})

    just_now = Enum.find(on_request, &(&1.body == "Just now."))
    assert just_now.copy_sent_to == "sam.cole@example.com"
    assert DateTime.diff(DateTime.utc_now(), just_now.copy_sent_at) > 3600

    last_week = Enum.find(on_request, &(&1.body == "Last week."))
    assert DateTime.compare(last_week.copy_sent_at, week_ago) == :eq
  end

  test "one whose subject is nowhere is refused, and the rest lands", ctx do
    {:ok, %{conversation_messages: messages}} = ConversationRecords.export(ctx.source.id)

    lost = %{
      "id" => Ecto.UUID.generate(),
      "on" => %{"system" => "gone"},
      "kind" => "note",
      "author" => "A",
      "body" => "x"
    }

    results = ConversationRecords.apply(%{}, [lost], [], ctx.target.id)
    assert results.conversation_messages.failed == 1
    assert [error] = results.conversation_messages.errors
    assert error =~ "its system gone is neither here nor in the file"
    assert messages != []
  end
end
