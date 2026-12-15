defmodule Alternera.Conversations.InboundTest do
  @moduledoc """
  Mail forwarded to Alternera (plan 072 phase 8): a system's and a
  request's address, a mail landing in the conversation with its
  attachment in files, a member's forward credited to the original sender,
  addresses nobody has counted as seen, and the endpoint's secret.
  """

  use AlterneraWeb.ConnCase, async: true

  import Alternera.TestHelpers

  alias Alternera.Conversations.{Inbound, Threads}
  alias Alternera.Intakes.Submissions
  alias Alternera.Intakes.Types
  alias Alternera.Landscape.{People, Systems}
  alias Alternera.MailAddresses

  setup do
    tenant = create_tenant()
    admin = create_user(%{current_tenant_id: tenant.id})
    {:ok, erp} = Systems.create(tenant.id, admin, %{key: "erp", name: "ERP"})
    {:ok, sam} = People.create(tenant.id, admin, %{name: "Sam Cole", email: "sam@example.com"})
    %{tenant: tenant, admin: admin, erp: erp, sam: sam}
  end

  defp mail(to, from, subject, body, extra \\ "") do
    """
    From: #{from}\r
    To: #{to}\r
    Cc: "Park, Jo" <j.park@carrier.example.net>, noreply@payments.example.com\r
    Subject: #{subject}\r
    Date: Thu, 10 Dec 2026 08:15:00 +0100\r
    MIME-Version: 1.0\r
    #{extra}Content-Type: text/plain; charset=utf-8\r
    \r
    #{body}\r
    """
  end

  test "addresses carry the key and the tenant's slug and parse back", ctx do
    address = MailAddresses.for_system(ctx.tenant.id, ctx.erp)
    assert address == "erp.#{ctx.tenant.slug}@mail.test"
    slug = ctx.tenant.slug
    assert {:ok, ^slug, {:system, "erp"}} = MailAddresses.parse(String.upcase(address))
    assert :error = MailAddresses.parse("erp@elsewhere.example")
  end

  test "a mail to a system lands in its conversation, by its sender in People", ctx do
    to = MailAddresses.for_system(ctx.tenant.id, ctx.erp)

    raw =
      mail(
        to,
        "Sam Cole <sam@example.com>",
        "The order API changes",
        "From Monday the API needs a key."
      )

    assert {:ok, [%{subject: {:system, id}, message: message}]} = Inbound.receive_mail(raw)
    assert id == ctx.erp.id
    assert message.kind == :mail
    assert message.author_person_id == ctx.sam.id
    assert message.subject == "The order API changes"
    assert message.body =~ "needs a key"
    assert DateTime.compare(message.said_at, ~U[2026-12-10 07:15:00Z]) == :eq

    {:ok, seen} = Inbound.seen(ctx.tenant.id, ctx.admin)

    assert seen |> Enum.map(&to_string(&1.address)) |> Enum.sort() == [
             "j.park@carrier.example.net",
             "noreply@payments.example.com"
           ]

    jo = Enum.find(seen, &(to_string(&1.address) == "j.park@carrier.example.net"))
    assert jo.name == "Park, Jo"
    refute jo.automatic
    assert Enum.find(seen, & &1.automatic)

    {:ok, _} = Inbound.receive_mail(raw)
    {:ok, seen} = Inbound.seen(ctx.tenant.id, ctx.admin)
    assert Enum.find(seen, &(to_string(&1.address) == "j.park@carrier.example.net")).count == 2

    {:ok, _ignored} = Inbound.ignore(jo, ctx.admin)
    {:ok, person} = Inbound.add_person(Enum.find(seen, & &1.automatic), ctx.admin)
    assert person.email == "noreply@payments.example.com"
    assert {:ok, []} = Inbound.seen(ctx.tenant.id, ctx.admin)
  end

  test "a member's forward is the original sender's, forwarded by the member; attachments go to files",
       ctx do
    {:ok, types} = Types.list(ctx.tenant.id, ctx.admin)
    type = Enum.find(types, &(&1.default_key == "new_integration"))

    {:ok, request} =
      Submissions.start(ctx.tenant.id, ctx.admin, type.id, "Orders", %{})

    to = MailAddresses.for_request(ctx.tenant.id, request)

    raw = """
    From: Admin <#{ctx.admin.email}>\r
    To: #{to}\r
    Subject: Fwd: Volumes\r
    MIME-Version: 1.0\r
    Content-Type: multipart/mixed; boundary="b1"\r
    \r
    --b1\r
    Content-Type: text/plain; charset=utf-8\r
    \r
    See below.\r
    \r
    ---------- Forwarded message ---------\r
    From: Sam Cole <sam@example.com>\r
    Subject: Volumes\r
    \r
    About 400 orders a day.\r
    --b1\r
    Content-Type: application/pdf; name="api.pdf"\r
    Content-Disposition: attachment; filename="api.pdf"\r
    Content-Transfer-Encoding: base64\r
    \r
    #{Base.encode64("%PDF-1.4 test")}\r
    --b1--\r
    """

    assert {:ok, [%{subject: {:intake, _}, message: message}]} = Inbound.receive_mail(raw)
    assert message.author_name == "Sam Cole"
    assert message.author_person_id == ctx.sam.id
    assert message.forwarded_by == "Admin"

    {:ok, documents} = Threads.documents(ctx.tenant.id, ctx.admin, {:intake, request.id})
    assert [%{name: "api.pdf", message_id: message_id}] = documents
    assert message_id == message.id
  end

  test "a mail naming nothing here is refused", _ctx do
    assert {:error, :no_recipient} =
             Inbound.receive_mail(mail("nobody.nowhere@mail.test", "a@b.example", "x", "y"))
  end

  test "the endpoint needs the secret", %{conn: conn} = ctx do
    to = MailAddresses.for_system(ctx.tenant.id, ctx.erp)
    raw = mail(to, "sam@example.com", "Hello", "Hi")

    assert conn
           |> put_req_header("content-type", "message/rfc822")
           |> post("/api/mail/inbound", raw)
           |> json_response(400)

    assert build_conn()
           |> put_req_header("content-type", "message/rfc822")
           |> put_req_header("alternera-mail-secret", "wrong-secret-xx")
           |> post("/api/mail/inbound", raw)
           |> json_response(401)

    assert %{"added_to" => [%{"kind" => "system"}]} =
             build_conn()
             |> put_req_header("content-type", "message/rfc822")
             |> put_req_header("alternera-mail-secret", "test-mail-secret")
             |> post("/api/mail/inbound", raw)
             |> json_response(202)
  end

  test "encoded words in headers are decoded" do
    assert Inbound.decode_words("=?UTF-8?B?w4VyZW5kZQ==?=") == "\u00C5rende"

    assert Inbound.decode_words("=?utf-8?Q?Ren=C3=A9e_Park?= <a@b.example>") ==
             "Renée Park <a@b.example>"

    assert Inbound.decode_words("=?iso-8859-1?Q?K=F6p?=") == "Köp"
    assert Inbound.decode_words("Plain") == "Plain"
  end
end
