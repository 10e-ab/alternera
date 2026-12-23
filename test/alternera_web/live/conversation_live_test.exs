defmodule AlterneraWeb.ConversationLiveTest do
  @moduledoc """
  The Conversation and Documents tabs (plan 072 phase 4) on a request, a
  system and a person, and a document's page: adding a note and a pasted
  mail, applying the assistant's suggestion and seeing where the answer
  came from, a request's message on the system it names, uploading a file,
  writing a page in place, the brief, and the download.
  """

  use AlterneraWeb.ConnCase, async: true

  import Phoenix.LiveViewTest
  import Alternera.TestHelpers

  alias Alternera.Conversations.Threads
  alias Alternera.Intakes.Submissions
  alias Alternera.Intakes.Types
  alias Alternera.Landscape.People
  alias Alternera.Landscape.Systems
  alias Alternera.SystemActor

  setup %{conn: conn} do
    tenant = create_tenant()
    admin = create_user(%{current_tenant_id: tenant.id})
    {:ok, erp} = Systems.create(tenant.id, admin, %{key: "erp", name: "ERP"})
    {:ok, types} = Types.list(tenant.id, admin)
    type = Enum.find(types, &(&1.default_key == "new_integration"))

    {:ok, request} =
      Ash.create(
        Alternera.Intakes.Intake,
        %{intake_type_id: type.id, title: "Orders to the ERP"},
        action: :start,
        actor: admin,
        tenant: tenant.id
      )

    {:ok, request} =
      Submissions.save(request, admin, %{systems: [%{"id" => erp.id, "role" => "receives"}]})

    {:ok, sam} = People.create(tenant.id, admin, %{name: "Sam Cole"})

    %{
      conn: log_in_user(conn, admin),
      tenant: tenant,
      admin: admin,
      erp: erp,
      request: request,
      sam: sam
    }
  end

  defp assistant(user),
    do:
      Map.put(user, :__metadata__, %{
        api_key: %{conversation_id: Ecto.UUID.generate(), role: :tenant_admin}
      })

  test "a note and a pasted mail are added; the mail from someone in People shows on their page",
       ctx do
    {:ok, view, _html} = live(ctx.conn, "/requests/#{ctx.request.id}?tab=conversation")
    assert has_element?(view, "#request-messages-empty")

    view
    |> form("#request-messages-form", %{"message" => %{"body" => "Check the volume."}})
    |> render_submit()

    assert has_element?(view, ".alternera-message", "Check the volume.")

    view |> element("#request-messages-kind-said") |> render_click()
    view |> element("#request-messages-how-mail") |> render_click()

    view
    |> form("#request-messages-form", %{
      "message" => %{"who" => "Sam Cole", "subject" => "Re: Orders", "body" => "Fine by us."}
    })
    |> render_submit()

    assert has_element?(view, ".alternera-message", "Re: Orders")
    assert has_element?(view, "#request-tabs", "2")

    {:ok, person, _html} = live(ctx.conn, "/people/#{ctx.sam.id}?tab=conversation")
    assert has_element?(person, ".alternera-message", "Fine by us.")
    assert has_element?(person, ".alternera-message", "On: Orders to the ERP")

    {:ok, system, _html} = live(ctx.conn, "/systems/#{ctx.erp.id}?tab=conversation")
    assert has_element?(system, ".alternera-message", "Check the volume.")

    {:ok, requests, _html} = live(ctx.conn, "/systems/#{ctx.erp.id}?tab=requests")
    assert has_element?(requests, "#system-request-list", "Orders to the ERP")
  end

  test "a note is written in Markdown and shown rendered; an inbound mail reads as it was written",
       ctx do
    {:ok, view, _html} = live(ctx.conn, "/requests/#{ctx.request.id}?tab=conversation")

    # The composer is the Markdown editor, always open; its textarea is the
    # form's message[body].
    assert has_element?(view, "#request-messages-body[data-composer][phx-hook=ProseEdit]")
    assert has_element?(view, "#request-messages-body textarea[name='message[body]']")

    view
    |> form("#request-messages-form", %{
      "message" => %{"body" => "Check **the volume**:\n\n- orders\n- returns"}
    })
    |> render_submit()

    assert_push_event(view, "prose-reset", %{id: "request-messages-body", value: ""})
    assert has_element?(view, ".alternera-message .alternera-md strong", "the volume")
    assert has_element?(view, ".alternera-message .alternera-md li", "returns")

    view |> element("#request-messages-kind-said") |> render_click()
    view |> element("#request-messages-how-mail") |> render_click()

    view
    |> form("#request-messages-form", %{
      "message" => %{"who" => "Sam Cole", "subject" => "Re: Orders", "body" => "Fine by **us**."}
    })
    |> render_submit()

    # A mail a member wrote down was written in the composer: Markdown.
    {:ok, messages} = Threads.messages(ctx.tenant.id, ctx.admin, {:intake, ctx.request.id})
    written = Enum.find(messages, &(&1.kind == :mail))
    assert written.recorded_by
    assert has_element?(view, "#message-body-#{written.id} strong", "us")

    # A mail that came in from outside (added by the system, as
    # Conversations.Inbound does) is plain text, shown as it was.
    {:ok, inbound} =
      Threads.add_message(ctx.tenant.id, SystemActor.new(), {:intake, ctx.request.id}, %{
        kind: :mail,
        author_name: "Sam Cole",
        body: "Thanks,\n**not bold**"
      })

    {:ok, view, _html} = live(ctx.conn, "/requests/#{ctx.request.id}?tab=conversation")
    assert has_element?(view, "p#message-body-#{inbound.id}", "**not bold**")
    refute has_element?(view, "#message-body-#{inbound.id} strong")
  end

  test "an applied suggestion sets the answer and the page says where it came from", ctx do
    {:ok, mail} =
      Threads.add_message(ctx.tenant.id, ctx.admin, {:intake, ctx.request.id}, %{
        kind: :mail,
        author_name: "Sam Cole",
        body: "Keep orders while the ERP is down."
      })

    {:ok, mail} =
      Threads.suggest(mail, assistant(ctx.admin), [
        %{"answer" => "error_handling", "value" => "Keep the order and try again later."}
      ])

    [suggestion] = mail.suggestions

    {:ok, view, _html} = live(ctx.conn, "/requests/#{ctx.request.id}?tab=conversation")
    assert has_element?(view, "#suggestion-#{suggestion["id"]}")

    view |> element("#apply-#{suggestion["id"]}") |> render_click()
    refute has_element?(view, "#suggestion-#{suggestion["id"]}")
    assert has_element?(view, ".alternera-message-foot", "gave the answer to")

    {:ok, request} = Submissions.get(ctx.tenant.id, ctx.admin, ctx.request.id)
    assert request.answers["error_handling"] == "Keep the order and try again later."

    # Error handling's section is Technical details: it is written there.
    {:ok, page, _html} = live(ctx.conn, "/requests/#{ctx.request.id}?tab=technical")

    assert has_element?(
             page,
             "#request-prose-error_handling .alternera-source",
             "From Sam Cole's mail"
           )
  end

  test "a suggested long text is drawn before and after, line by line", ctx do
    {:ok, mail} =
      Threads.add_message(ctx.tenant.id, ctx.admin, {:intake, ctx.request.id}, %{
        kind: :mail,
        author_name: "Sam Cole",
        body: "Two steps now."
      })

    {:ok, mail} =
      Threads.suggest(mail, assistant(ctx.admin), [
        %{"answer" => "error_handling", "value" => "Keep the order.\n\nTry **again** later."}
      ])

    [suggestion] = mail.suggestions
    id = suggestion["id"]

    {:ok, view, _html} = live(ctx.conn, "/requests/#{ctx.request.id}?tab=conversation")
    assert has_element?(view, "#suggestion-#{id} .alternera-change-side-head", "After")
    assert has_element?(view, "#suggestion-#{id} [data-new] strong", "again")
  end

  test "documents: upload, write a page in place, add the brief, download", ctx do
    {:ok, view, _html} = live(ctx.conn, "/requests/#{ctx.request.id}?tab=documents")

    upload =
      file_input(view, "#request-documents-upload", :files, [
        %{name: "map.csv", content: "a,b\n", type: "text/csv"}
      ])

    render_upload(upload, "map.csv")
    assert has_element?(view, "#request-documents-table", "map.csv")

    view |> element("#request-documents-add-brief") |> render_click()
    assert has_element?(view, "#request-documents-table", "Brief: Orders to the ERP")

    assert {:error, {:live_redirect, %{to: "/documents/" <> page_id}}} =
             view |> element("#request-documents-write-page") |> render_click()

    {:ok, page, _html} = live(ctx.conn, "/documents/#{page_id}")
    assert has_element?(page, "#document-body")
    render_hook(page, "inline_save", %{"field" => "body", "value" => "Retry later."})
    render_hook(page, "inline_save", %{"field" => "name", "value" => "Decision"})
    {:ok, written} = Threads.get_document(ctx.tenant.id, ctx.admin, page_id)
    assert {written.name, written.body, written.drafted} == {"Decision", "Retry later.", false}

    {:ok, docs} = Threads.documents(ctx.tenant.id, ctx.admin, {:intake, ctx.request.id})
    csv = Enum.find(docs, &(&1.name == "map.csv"))
    conn = get(ctx.conn, "/documents/#{csv.id}/download")
    assert response(conn, 200) == "a,b\n"
    assert get_resp_header(conn, "x-content-type-options") == ["nosniff"]
    assert get_resp_header(conn, "content-security-policy") == ["default-src 'none'; sandbox"]
    assert get_resp_header(conn, "cross-origin-resource-policy") == ["same-origin"]

    brief = Enum.find(docs, &(&1.kind == :generated))
    {:ok, brief_page, _html} = live(ctx.conn, "/documents/#{brief.id}")
    assert has_element?(brief_page, "#document-generated", "Orders to the ERP")
  end

  test "an address from before the rename, ?tab=files, opens Documents", ctx do
    for {path, section} <- [
          {"/requests/#{ctx.request.id}", "#request-documents-tab"},
          {"/systems/#{ctx.erp.id}", "#system-documents-tab"},
          {"/people/#{ctx.sam.id}", "#person-documents-tab"}
        ] do
      {:ok, view, _html} = live(ctx.conn, path <> "?tab=files")
      assert has_element?(view, section), "#{path}?tab=files did not open Documents"

      {:ok, view, _html} = live(ctx.conn, path <> "?tab=documents")
      assert has_element?(view, section)
    end
  end

  test "a download names the uploader's type only when it is a plain type/subtype", ctx do
    for {given, served} <- [
          {"text/csv", "text/csv"},
          {"text/html\r\nX-Injected: 1", "application/octet-stream"},
          {"text/html; charset=utf-8", "application/octet-stream"},
          {nil, "application/octet-stream"}
        ] do
      {:ok, file} =
        Threads.upload(ctx.tenant.id, ctx.admin, {:system, ctx.erp.id}, %{
          name: "x.txt",
          data: "x",
          media_type: given
        })

      conn = get(ctx.conn, "/documents/#{file.id}/download")
      assert response(conn, 200) == "x"
      assert get_resp_header(conn, "content-type") == [served]
    end
  end

  test "a download's file name is safe in the header and kept in UTF-8", ctx do
    {:ok, file} =
      Threads.upload(ctx.tenant.id, ctx.admin, {:system, ctx.erp.id}, %{
        name: "Räk\"na\r\n\u0007.csv",
        data: "x"
      })

    conn = get(ctx.conn, "/documents/#{file.id}/download")

    assert get_resp_header(conn, "content-disposition") ==
             [~s(attachment; filename="R_k_na.csv"; filename*=UTF-8''R%C3%A4k%22na.csv)]
  end

  test "someone outside the tenant cannot download a file", ctx do
    {:ok, file} =
      Threads.upload(ctx.tenant.id, ctx.admin, {:system, ctx.erp.id}, %{
        name: "x.txt",
        data: "secret"
      })

    other_tenant = create_tenant()
    other = create_user(%{current_tenant_id: other_tenant.id})
    conn = build_conn() |> log_in_user(other) |> get("/documents/#{file.id}/download")
    assert conn.status == 404
  end
end
