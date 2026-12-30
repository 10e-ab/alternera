defmodule Alternera.Conversations.InboundTest do
  @moduledoc """
  Mail forwarded to Alternera (plan 072 phase 8): a system's and a
  request's address, a mail landing in the conversation with its
  attachment in files, a member's forward credited to the original sender,
  addresses nobody has counted as seen, and the endpoint's secret.
  """

  use AlterneraWeb.ConnCase, async: true

  import Alternera.TestHelpers

  alias Alternera.Accounts.MemberName
  alias Alternera.Conversations.{Inbound, MailLimits, Threads}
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

    assert {:ok, [%{subject: {:system, id}, message: message}]} = Inbound.receive_mail(raw, [to])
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

    {:ok, _} = Inbound.receive_mail(raw, [to])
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

    assert {:ok, [%{subject: {:intake, _}, message: message}]} = Inbound.receive_mail(raw, [to])
    assert message.author_name == "Sam Cole"
    assert message.author_person_id == ctx.sam.id
    assert message.forwarded_by == MemberName.shown(ctx.admin)

    {:ok, documents} = Threads.documents(ctx.tenant.id, ctx.admin, {:intake, request.id})
    assert [%{name: "api.pdf", message_id: message_id}] = documents
    assert message_id == message.id
  end

  test "a mail naming nothing here is refused", _ctx do
    assert {:error, :no_recipient} =
             Inbound.receive_mail(
               mail("nobody.nowhere@mail.test", "a@b.example", "x", "y"),
               ["nobody.nowhere@mail.test"]
             )
  end

  test "only the envelope says where a mail goes, whatever its headers name", ctx do
    other = create_tenant()
    other_admin = create_user(%{current_tenant_id: other.id})
    {:ok, sap} = Systems.create(other.id, other_admin, %{key: "sap", name: "SAP"})
    here = MailAddresses.for_system(ctx.tenant.id, ctx.erp)
    there = MailAddresses.for_system(other.id, sap)

    raw =
      mail(
        "#{here}, #{there}",
        "sam@example.com",
        "Hello",
        "Hi",
        "X-Original-To: #{there}\r\nDelivered-To: #{there}\r\nEnvelope-To: #{there}\r\n"
      )

    assert {:ok, [%{tenant_id: tenant_id}]} = Inbound.receive_mail(raw, [here])
    assert tenant_id == ctx.tenant.id
    assert {:ok, []} = Threads.messages(other.id, other_admin, {:system, sap.id})
  end

  test "a stranger who takes a known name is shown with their address", ctx do
    to = MailAddresses.for_system(ctx.tenant.id, ctx.erp)
    raw = mail(to, "Sam Cole <x@evil.example>", "Pay", "Now")

    assert {:ok, [%{message: message}]} = Inbound.receive_mail(raw, [to])
    assert message.author_name == "Sam Cole <x@evil.example>"
    assert message.author_person_id == nil
  end

  test "an encoded name is decoded and never read as an address", ctx do
    to = MailAddresses.for_system(ctx.tenant.id, ctx.erp)

    for {from, shown} <- [
          {"=?utf-8?Q?Ren=C3=A9e?= <r@new.example>", "Ren\u00E9e <r@new.example>"},
          {"=?utf-8?Q?sam=40example.com=2C?= <x@evil.example>",
           "sam@example.com, <x@evil.example>"},
          {"=?utf-8?Q?Sam_=3Csam=40example.com=3E?= <x@evil.example>",
           "Sam sam@example.com <x@evil.example>"}
        ] do
      assert {:ok, [%{message: message}]} = Inbound.receive_mail(mail(to, from, "x", "y"), [to])
      assert message.author_name == shown
      assert message.author_person_id == nil
    end
  end

  test "whoever is known here is shown by the name they have here", ctx do
    to = MailAddresses.for_system(ctx.tenant.id, ctx.erp)

    author = fn from, body ->
      {:ok, [%{message: message}]} = Inbound.receive_mail(mail(to, from, "x", body), [to])
      message
    end

    assert author.("Boss Admin <sam@example.com>", "y").author_name == "Sam Cole"

    member = create_user(%{name: "Dana Field", email: "dana-#{ctx.tenant.slug}@a.test"})
    create_membership(member, ctx.tenant, "developer")
    assert author.("Boss Admin <#{member.email}>", "y").author_name == "Dana Field"

    forward =
      "---------- Forwarded message ---------\r\nFrom: Big Boss <sam@example.com>\r\n\r\nHi"

    message = author.("Boss Admin <#{member.email}>", forward)
    assert message.author_name == "Sam Cole"
    assert message.forwarded_by == "Dana Field"
  end

  test "a mail that does not name one sender is refused", ctx do
    to = MailAddresses.for_system(ctx.tenant.id, ctx.erp)

    for from <- [
          "sam@example.com, x@evil.example",
          "x@evil.example\r\nFrom: sam@example.com",
          # An address in an encoded word is none: DMARC was not checked on it.
          "x@evil.example =?utf-8?Q?<sam@example.com>?=",
          "=?utf-8?Q?sam=40example.com?=",
          "x@evil.example <sam@example.com>",
          "x@evil.example (sam@example.com)",
          "nobody"
        ] do
      assert {:error, :no_sender} = Inbound.receive_mail(mail(to, from, "x", "y"), [to])
    end

    assert {:ok, []} = Threads.messages(ctx.tenant.id, ctx.admin, {:system, ctx.erp.id})
  end

  test "an automatic reply is refused, an automatic notice is not", ctx do
    to = MailAddresses.for_system(ctx.tenant.id, ctx.erp)
    auto = &mail(to, "sam@example.com", "Away", "Back Monday", "Auto-Submitted: #{&1}\r\n")

    assert {:error, :automatic_reply} = Inbound.receive_mail(auto.("Auto-Replied"), [to])
    assert {:ok, [_]} = Inbound.receive_mail(auto.("auto-generated"), [to])
    assert {:ok, [_]} = Inbound.receive_mail(auto.("no"), [to])

    for line <- ["X-Autoreply: yes", "X-Autorespond: away", "Precedence: auto_reply"] do
      raw = mail(to, "sam@example.com", "Away", "Back Monday", line <> "\r\n")
      assert {:error, :automatic_reply} = Inbound.receive_mail(raw, [to])
    end
  end

  test "what no person wrote is told apart from what one did", ctx do
    to = MailAddresses.for_system(ctx.tenant.id, ctx.erp)

    automatic = fn from, extra ->
      {:ok, mail} = Inbound.read(mail(to, from, "Hello", "Text", extra))
      mail.automatic
    end

    assert automatic.("sam@example.com", "") == nil
    assert automatic.("sam@example.com", "Auto-Submitted: no (a person)\r\n") == nil
    assert automatic.("sam@example.com", "Precedence: list\r\n") == nil
    assert automatic.("sam@example.com", "Auto-Submitted: auto-generated; a=b\r\n") == :notice
    assert automatic.("sam@example.com", "Precedence: Bulk\r\n") == :notice
    assert automatic.("sam@example.com", "Return-Path: <>\r\n") == :notice
    assert automatic.("noreply@example.com", "") == :notice
    assert automatic.("system-support@example.com", "") == nil
    assert automatic.("noreply@example.com", "Auto-Submitted: auto-replied\r\n") == :reply
  end

  test "past an hourly limit a mail is refused for now, for every address on it", ctx do
    {:ok, pay} = Systems.create(ctx.tenant.id, ctx.admin, %{key: "payments", name: "Payments"})
    erp_address = MailAddresses.for_system(ctx.tenant.id, ctx.erp)
    pay_address = MailAddresses.for_system(ctx.tenant.id, pay)
    raw = &mail(erp_address, &1, "Again", "And again")
    limit = MailLimits.limit(:received_from)

    for _ <- 1..limit do
      assert {:ok, _} = MailLimits.take(received_from: "#{ctx.tenant.id} sam@example.com")
    end

    assert {:error, :too_many} = Inbound.receive_mail(raw.("SAM@example.com"), [erp_address])
    assert {:ok, [_]} = Inbound.receive_mail(raw.("mia@example.com"), [erp_address])

    for _ <- 2..MailLimits.limit(:received_on) do
      assert {:ok, _} = MailLimits.take(received_on: ctx.erp.id)
    end

    # Nothing is added to Payments either, so the retry adds it once.
    assert {:error, :too_many} =
             Inbound.receive_mail(raw.("mia@example.com"), [erp_address, pay_address])

    assert {:ok, []} = Threads.messages(ctx.tenant.id, ctx.admin, {:system, pay.id})

    # A conversation strangers filled still takes mail from who is known.
    {:ok, _} = People.create(ctx.tenant.id, ctx.admin, %{name: "Jo", email: "jo@example.com"})
    assert {:ok, [_]} = Inbound.receive_mail(raw.("jo@example.com"), [erp_address])

    conn =
      build_conn()
      |> put_req_header("alternera-mail-secret", secret())
      |> put_req_header("alternera-mail-recipient", erp_address)
      |> put_req_header("alternera-mail-dmarc", "pass")
      |> put_req_header("content-type", "message/rfc822")
      |> post("/api/mail/inbound", raw.("mia@example.com"))

    assert json_response(conn, 429)["error"] =~ "Try again later"
  end

  defp secret,
    do: Application.fetch_env!(:alternera, AlterneraWeb.MailInboundController)[:secret]

  test "the endpoint needs the secret, the envelope and a DMARC pass", %{conn: conn} = ctx do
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

    post_mail = fn headers ->
      Enum.reduce(
        [{"alternera-mail-secret", "test-mail-secret"} | headers],
        put_req_header(build_conn(), "content-type", "message/rfc822"),
        fn {name, value}, conn -> put_req_header(conn, name, value) end
      )
      |> post("/api/mail/inbound", raw)
    end

    recipient = {"alternera-mail-recipient", to}

    # Nothing else logs from this module, so the level is this test's alone.
    Logger.put_module_level(AlterneraWeb.MailInboundController, :warning)
    on_exit(fn -> Logger.delete_module_level(AlterneraWeb.MailInboundController) end)

    log =
      ExUnit.CaptureLog.capture_log(fn ->
        assert %{"error" => "The header Alternera-Mail-Recipient is missing."} =
                 json_response(post_mail.([{"alternera-mail-dmarc", "pass"}]), 400)

        assert %{"error" => "The header Alternera-Mail-Dmarc is missing."} =
                 json_response(post_mail.([recipient]), 400)

        for verdict <- ["fail", "none", "", "pass, fail"] do
          assert %{"error" => "The sender could not be verified" <> _} =
                   json_response(post_mail.([recipient, {"alternera-mail-dmarc", verdict}]), 422)
        end
      end)

    assert log =~ "no Alternera-Mail-Recipient header"
    assert log =~ ~s(its DMARC verdict is "none", not pass)
    assert {:ok, []} = Threads.messages(ctx.tenant.id, ctx.admin, {:system, ctx.erp.id})

    assert %{"added_to" => [%{"kind" => "system"}]} =
             json_response(post_mail.([recipient, {"alternera-mail-dmarc", "Pass"}]), 202)
  end

  test "encoded words in headers are decoded" do
    assert Inbound.decode_words("=?UTF-8?B?w4VyZW5kZQ==?=") == "\u00C5rende"

    assert Inbound.decode_words("=?utf-8?Q?Ren=C3=A9e_Park?= <a@b.example>") ==
             "Renée Park <a@b.example>"

    assert Inbound.decode_words("=?iso-8859-1?Q?K=F6p?=") == "Köp"
    assert Inbound.decode_words("Plain") == "Plain"
  end
end
