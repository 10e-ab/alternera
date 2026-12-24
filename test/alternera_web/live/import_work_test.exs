defmodule AlterneraWeb.ImportWorkTest do
  @moduledoc """
  The import page with an Export all with work archive: an Include tick
  for the request types and one for the requests with their
  conversations and tasks (the alerts have their own:
  `ImportAlertsTest`), their counts in the preview, and a
  Results card per group. Unticking Requests and tasks leaves the whole
  group out of the preview and of the import.
  """

  use AlterneraWeb.ConnCase, async: true
  import Phoenix.LiveViewTest
  import Alternera.TestHelpers

  alias Alternera.Conversations.Threads

  alias Alternera.ExportImport.{
    Archive,
    ConversationRecords,
    Importer,
    IntakeRecords,
    WorkRecords
  }

  alias Alternera.Intakes.Submissions
  alias Alternera.Intakes.Types
  alias Alternera.MaskingFixtures
  alias Alternera.Work.Tasks

  @fields [%{"key" => "purpose", "label" => "Purpose", "type" => "long_text"}]

  setup do
    source = create_tenant()
    target = create_tenant()
    admin = MaskingFixtures.member(source, "tenant_admin")

    {:ok, type} = Types.create(source.id, admin, %{key: "request", name: "Request"}, @fields)
    {:ok, request} = Submissions.start(source.id, admin, type.id, "Orders to ERP", %{})

    {:ok, _message} =
      Threads.add_message(source.id, admin, {:intake, request.id}, %{body: "Which fields?"})

    {:ok, _task} = Tasks.add(source.id, admin, %{title: "Map the fields", intake_id: request.id})

    {:ok,
     source: source,
     source_admin: admin,
     target: target,
     target_admin: MaskingFixtures.member(target, "tenant_admin")}
  end

  defp archive(tenant, opts) do
    {:ok, records} = IntakeRecords.export(tenant.id, opts)

    records =
      if opts[:requests] do
        {:ok, tasks} = WorkRecords.export(tenant.id)
        {:ok, conversations} = ConversationRecords.export(tenant.id)
        records |> Map.merge(tasks) |> Map.merge(conversations)
      else
        records
      end

    {:ok, zip} = Archive.create_archive([], [], tenant, intake_records: records)
    zip
  end

  defp preview(conn, user, zip) do
    conn = log_in_user(conn, user)
    {:ok, view, _html} = live(conn, "/import")

    view
    |> file_input("#import-upload-form", :import_file, [
      %{name: "export.zip", content: zip, type: "application/zip"}
    ])
    |> render_upload("export.zip")

    view |> element("#import-upload-form") |> render_submit()
    view
  end

  defp source_requests(ctx) do
    {:ok, requests} = Submissions.list(ctx.source.id, ctx.source_admin, %{})
    requests
  end

  defp requests(ctx) do
    {:ok, requests} = Submissions.list(ctx.target.id, ctx.target_admin, %{})
    requests
  end

  test "the request types and the requests each have a tick, counts and a Results card",
       %{conn: conn} = ctx do
    view = preview(conn, ctx.target_admin, archive(ctx.source, requests: true))

    assert has_element?(view, "#import-include-request_types[checked]")
    assert has_element?(view, "#import-include-work[checked]")

    assert has_element?(view, "#import-work-request_types td[data-count='create']", "1")
    assert has_element?(view, "#import-work-requests td[data-count='create']", "1")
    assert has_element?(view, "#import-work-work_tasks td[data-count='create']", "1")
    assert has_element?(view, "#import-work-conversation_messages td[data-count='create']", "1")
    # The type, the request, its task and its message.
    assert has_element?(view, "#import-preview-tiles p", ~r/^\s*4\s*$/)

    view |> element("button[phx-click='apply_import']") |> render_click()

    assert has_element?(view, "#import-results-request_types", "Created: 1")
    assert has_element?(view, "#import-results-requests", "Created: 1")
    assert has_element?(view, "#import-results-work_tasks", "Created: 1")
    assert has_element?(view, "#import-results-conversation_messages", "Created: 1")
    refute has_element?(view, "#import-results-requests[data-failed]")

    assert [%{title: "Orders to ERP"} = request] = requests(ctx)
    assert {:ok, [_task]} = Tasks.list(ctx.target.id, ctx.target_admin, %{intake_id: request.id})
  end

  test "an update counts what the tenant has and the file changed under Changed",
       %{conn: conn} = ctx do
    {:ok, _} =
      Importer.apply_import(archive(ctx.source, requests: true), ctx.target.id, :create_only)

    # The source moves on: its plan, its task and one more message.
    [request] = source_requests(ctx)
    {:ok, _} = Submissions.plan(request, ctx.source_admin, %{decisions: "Orders are retried."})
    {:ok, [task]} = Tasks.list(ctx.source.id, ctx.source_admin, %{intake_id: request.id})
    {:ok, _} = Tasks.set_state(task, ctx.source_admin, :working)

    {:ok, _} =
      Threads.add_message(ctx.source.id, ctx.source_admin, {:intake, request.id}, %{
        body: "All of them."
      })

    view = preview(conn, ctx.target_admin, archive(ctx.source, requests: true))

    # Create only: what the tenant has is skipped, whatever the file says.
    assert has_element?(view, "#import-work-requests td[data-count='update']", "0")
    assert has_element?(view, "#import-work-requests td[data-count='skip']", "1")
    assert has_element?(view, "#import-work-work_tasks td[data-count='skip']", "1")
    assert has_element?(view, "#import-work-conversation_messages td[data-count='create']", "1")

    view |> form("#import-mode-form", %{"mode" => "update_existing"}) |> render_change()

    assert has_element?(view, "#import-work-requests td[data-count='update']", "1")
    assert has_element?(view, "#import-work-requests td[data-count='skip']", "0")
    assert has_element?(view, "#import-work-work_tasks td[data-count='update']", "1")
    assert has_element?(view, "#import-work-conversation_messages td[data-count='create']", "1")
    assert has_element?(view, "#import-work-conversation_messages td[data-count='skip']", "1")

    view |> element("button[phx-click='apply_import']") |> render_click()

    assert has_element?(view, "#import-results-requests", "Updated: 1")
    assert has_element?(view, "#import-results-work_tasks", "Updated: 1")
    assert has_element?(view, "#import-results-conversation_messages", "Created: 1")

    assert [%{decisions: "Orders are retried."} = request] = requests(ctx)

    assert {:ok, [%{state: :working}]} =
             Tasks.list(ctx.target.id, ctx.target_admin, %{intake_id: request.id})
  end

  test "unticking Requests and tasks leaves them out of the preview and the import",
       %{conn: conn} = ctx do
    view = preview(conn, ctx.target_admin, archive(ctx.source, requests: true))

    view |> element("#import-include-work") |> render_click()

    # The tick stays, to take the group back in.
    assert has_element?(view, "#import-include-work:not([checked])")
    assert has_element?(view, "#import-work-request_types td[data-count='create']", "1")
    refute has_element?(view, "#import-work-requests")
    refute has_element?(view, "#import-work-work_tasks")
    refute has_element?(view, "#import-work-conversation_messages")
    assert has_element?(view, "#import-preview-tiles p", ~r/^\s*1\s*$/)

    view |> element("button[phx-click='apply_import']") |> render_click()

    assert has_element?(view, "#import-results-request_types", "Created: 1")
    refute has_element?(view, "#import-results-requests")
    refute has_element?(view, "#import-results-work_tasks")
    assert requests(ctx) == []
  end

  test "unticking Request types leaves the types out", %{conn: conn} = ctx do
    view = preview(conn, ctx.target_admin, archive(ctx.source, []))

    assert has_element?(view, "#import-include-request_types[checked]")
    # An Export all without work carries no requests: no tick for them.
    refute has_element?(view, "#import-include-work")

    view |> element("#import-include-request_types") |> render_click()

    assert has_element?(view, "#import-include-request_types:not([checked])")
    refute has_element?(view, "#import-work")

    view |> element("button[phx-click='apply_import']") |> render_click()

    refute has_element?(view, "#import-results-request_types")
    {:ok, types} = Types.list(ctx.target.id, ctx.target_admin)
    refute "request" in Enum.map(types, & &1.key)
  end
end
