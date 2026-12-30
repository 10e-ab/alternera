defmodule Alternera.Landscape.PersonMailTest do
  @moduledoc """
  What a person is sent by mail, and when (`Landscape.PersonMail`): each
  kind at once, in the morning summary or not at all; the summary as one
  mail on a working morning; the three-day reminder; and every sender that
  goes through it (requests, conversations, alerts, a changed part).
  """

  # async: false: the licensing and mail-settings overrides are
  # process-global, and every test here sends with them on.
  use Alternera.DataCase, async: false

  import Alternera.PictureFixtures
  import Alternera.TestHelpers
  import Swoosh.TestAssertions

  alias Alternera.Accounts.UserTenantMembership
  alias Alternera.Alerts.{About, Book}
  alias Alternera.Conversations.{MailLimits, Threads}
  alias Alternera.Intakes.{Intake, Types}
  alias Alternera.Intakes.Mail, as: RequestMail
  alias Alternera.Landscape.{MailItem, People, PersonMail, Pictures, Systems}
  alias Alternera.Licensing
  alias Alternera.Repo
  alias Alternera.SystemActor
  alias Alternera.SystemSettings
  alias Alternera.Work.Tasks

  require Ash.Query

  setup do
    Licensing.put_test_override(:features, %{people_mail: true})

    SystemSettings.put_test_override(:email, %{
      enabled: true,
      sender_name: "Alternera",
      sender_address: "alternera@example.com"
    })

    on_exit(fn ->
      Licensing.delete_test_override(:features)
      SystemSettings.delete_test_override(:email)
    end)

    tenant = create_tenant()
    admin = create_user(%{current_tenant_id: tenant.id, name: "Tom Baker"})
    {:ok, erp} = Systems.create(tenant.id, admin, %{key: "erp", name: "ERP"})
    {:ok, pay} = Systems.create(tenant.id, admin, %{key: "payments", name: "Payments"})

    sam = person!(tenant, admin, "Sam Cole")
    {:ok, _} = People.set_part(sam, erp, admin, :decides)
    {:ok, _} = People.set_part(sam, pay, admin, :is_told)
    {:ok, sam} = People.get(tenant.id, admin, sam.id)
    drain()

    %{tenant: tenant, admin: admin, erp: erp, pay: pay, sam: sam}
  end

  defp person!(tenant, admin, name, attrs \\ %{}) do
    email = "#{name |> String.downcase() |> String.replace(" ", ".")}@example.com"
    {:ok, person} = People.create(tenant.id, admin, Map.merge(%{name: name, email: email}, attrs))
    person
  end

  defp drain do
    receive do
      {:email, _} -> drain()
    after
      0 -> :ok
    end
  end

  defp items(person) do
    MailItem
    |> Ash.Query.filter(person_id == ^person.id)
    |> Ash.read!(actor: SystemActor.new())
  end

  defp request!(ctx, title, systems, requester \\ nil) do
    {:ok, types} = Types.list(ctx.tenant.id, ctx.admin)
    type = Enum.find(types, &(&1.default_key == "new_integration"))

    Ash.create!(
      Intake,
      %{
        title: title,
        intake_type_id: type.id,
        source_text: "Please. " <> title,
        requester_id: (requester || ctx.admin).id,
        systems: Enum.map(systems, &%{"id" => &1.id, "role" => "receives"})
      },
      action: :ask,
      actor: SystemActor.new(),
      tenant: ctx.tenant.id
    )
  end

  describe "timing and telling" do
    test "the defaults are the ones a new person starts with", ctx do
      assert PersonMail.timing(ctx.sam, :waiting) == :at_once
      assert PersonMail.timing(ctx.sam, :reminder) == :at_once
      assert PersonMail.timing(ctx.sam, :conversation) == :summary
      assert PersonMail.timing(ctx.sam, :alert_decided) == :at_once
      assert PersonMail.timing(ctx.sam, :alert_told) == :summary
      assert PersonMail.timing(ctx.sam, :alert_over) == :summary
      assert PersonMail.timing(ctx.sam, :request_done) == :at_once
    end

    test "the reminder goes as waiting goes, and not at all when either is off", ctx do
      assert PersonMail.timing(%{ctx.sam | mail_waiting: :summary}, :reminder) == :summary
      assert PersonMail.timing(%{ctx.sam | mail_waiting: :off}, :reminder) == :off
      assert PersonMail.timing(%{ctx.sam | mail_reminder: false}, :reminder) == :off
    end

    test "at once sends now, the summary keeps it, off does nothing", ctx do
      item = %{subject: "Hello there", text: "A line.", path: "/guest"}

      assert PersonMail.tell(ctx.sam, :waiting, item) == :sent
      assert_email_sent(subject: "Hello there", to: [{"Sam Cole", "sam.cole@example.com"}])

      assert PersonMail.tell(ctx.sam, :conversation, item) == :queued
      assert [%{kind: :conversation, sent_at: nil}] = items(ctx.sam)

      assert PersonMail.tell(%{ctx.sam | mail_request_done: :off}, :request_done, item) == :off
      assert_no_email_sent()
    end

    test "without licensing, mail or an address nothing goes, and it says why", ctx do
      item = %{subject: "Hello"}
      no_address = person!(ctx.tenant, ctx.admin, "Ann Reed", %{email: nil})
      assert PersonMail.tell(no_address, :waiting, item) == {:not_sent, :no_address}

      SystemSettings.put_test_override(:email, %{enabled: false, sender_address: nil})
      assert PersonMail.tell(ctx.sam, :waiting, item) == {:not_sent, :mail_off}

      Licensing.put_test_override(:features, %{people_mail: false})
      assert PersonMail.tell(ctx.sam, :conversation, item) == {:not_sent, :not_licensed}
      assert items(ctx.sam) == []
      assert_no_email_sent()
    end

    test "the person sets their own mail with their login; another member may not", ctx do
      user = create_user(%{name: "Sam Cole"})
      {:ok, sam} = People.update(ctx.sam, ctx.admin, %{user_id: user.id})

      assert {:ok, %{mail_conversation: :off}} =
               People.set_mail(sam, user, %{mail_conversation: :off})

      stranger = create_user()
      assert {:error, _} = People.set_mail(sam, stranger, %{mail_conversation: :at_once})
    end
  end

  describe "the morning" do
    test "a working day's 07 hour in the mail time zone, and no other" do
      monday_7 = ~U[2026-12-14 07:30:00Z]
      assert PersonMail.morning?(monday_7)
      refute PersonMail.morning?(~U[2026-12-14 08:00:00Z])
      refute PersonMail.morning?(~U[2026-12-19 07:30:00Z])

      Application.put_env(:alternera, :mail_time_zone, "Europe/Stockholm")
      on_exit(fn -> Application.delete_env(:alternera, :mail_time_zone) end)
      refute PersonMail.morning?(monday_7)
      assert PersonMail.morning?(~U[2026-12-14 06:30:00Z])
    end

    test "the summary is one mail with all of it, sent once", ctx do
      PersonMail.tell(ctx.sam, :conversation, %{subject: "Tom wrote about ERP", text: "Hi"})
      PersonMail.tell(ctx.sam, :alert_told, %{subject: "Alert ALR-1 about Payments: slow"})

      assert PersonMail.send_summaries() == 1

      assert_email_sent(fn mail ->
        assert mail.subject == "Your morning summary: 2 things"
        assert mail.text_body =~ "Alerts\n\nAlert ALR-1 about Payments: slow"
        assert mail.text_body =~ "Conversations\n\nTom wrote about ERP\nHi"
      end)

      assert Enum.all?(items(ctx.sam), & &1.sent_at)
      assert PersonMail.send_summaries() == 0
      assert_no_email_sent()
    end

    test "what was turned off since is left out of the summary", ctx do
      PersonMail.tell(ctx.sam, :conversation, %{subject: "Tom wrote about ERP"})
      {:ok, _} = People.update(ctx.sam, ctx.admin, %{mail_conversation: :off})

      assert PersonMail.send_summaries() == 0
      assert_no_email_sent()
      assert [%{sent_at: %DateTime{}}] = items(ctx.sam)
    end
  end

  describe "requests" do
    test "a request that names a system asks its decider by mail", ctx do
      request!(ctx, "Orders into the ERP", [ctx.erp])
      assert_email_sent(subject: "Waiting for your yes: Orders into the ERP")
    end

    test "a decider who takes no such mail is not mailed", ctx do
      {:ok, _} = People.update(ctx.sam, ctx.admin, %{mail_waiting: :off})
      request!(ctx, "Orders into the ERP", [ctx.erp])
      assert_no_email_sent()
    end

    test "built tells the people with a part, each as they chose", ctx do
      mia = person!(ctx.tenant, ctx.admin, "Mia Ross", %{mail_request_done: :summary})
      {:ok, _} = People.set_part(mia, ctx.erp, ctx.admin, :is_told)
      request = request!(ctx, "Orders into the ERP", [ctx.erp])
      drain()

      RequestMail.status_changed(%{request | status: :built}, :in_progress)

      assert_email_sent(
        subject: "Built: Orders into the ERP",
        to: [{"Sam Cole", "sam.cole@example.com"}]
      )

      assert [%{kind: :request_done, subject: "Built: Orders into the ERP"}] = items(mia)
    end

    test "what has waited three days is reminded once, then not for three days", ctx do
      request = request!(ctx, "Orders into the ERP", [ctx.erp])
      drain()

      four_days_ago = DateTime.add(DateTime.utc_now(), -4 * 86_400, :second)

      Repo.query!("UPDATE intakes SET decision_changed_at = $1 WHERE id = $2", [
        four_days_ago,
        Ecto.UUID.dump!(request.id)
      ])

      assert RequestMail.send_reminders() == 1
      assert_email_sent(subject: "Still waiting for you: Orders into the ERP")
      assert RequestMail.send_reminders() == 0
      assert_no_email_sent()
    end
  end

  describe "conversations" do
    test "a mail at once from someone with a photo carries it inline", ctx do
      mia = person!(ctx.tenant, ctx.admin, "Mia Ross")

      {:ok, _} =
        Pictures.set(mia, ctx.admin, %{"kind" => "image", "image" => png(40, 40)})

      item = %{
        subject: "Mia wrote",
        text: "See <this>: \"https://example.com/a?b=1&c=2\".",
        path: "/guest",
        from_person_id: mia.id
      }

      assert PersonMail.tell(ctx.sam, :waiting, item) == :sent

      assert_email_sent(fn mail ->
        assert mail.text_body =~ "See <this>:"
        assert mail.html_body =~ ~s(src="cid:photo")
        assert mail.html_body =~ "See &lt;this&gt;:"

        assert mail.html_body =~
                 ~s(&quot;<a href="https://example.com/a?b=1&amp;c=2" style="color:#2563eb">https://example.com/a?b=1&amp;c=2</a>&quot;)

        assert [%{type: :inline, cid: "photo", content_type: "image/png"}] = mail.attachments
      end)

      plain = %{item | from_person_id: ctx.sam.id}
      assert PersonMail.tell(ctx.sam, :waiting, plain) == :sent

      assert_email_sent(fn mail ->
        assert mail.html_body == nil
        assert mail.attachments == []
      end)
    end

    test "someone writing tells the people in it, never the writer", ctx do
      mia = person!(ctx.tenant, ctx.admin, "Mia Ross", %{mail_conversation: :at_once})
      {:ok, _} = People.set_part(mia, ctx.erp, ctx.admin, :looks_after)

      {:ok, _} =
        Threads.add_message(ctx.tenant.id, ctx.admin, {:system, ctx.erp.id}, %{
          kind: :note,
          body: "The ERP is down on Sunday."
        })

      assert_email_sent(fn mail ->
        assert mail.to == [{"Mia Ross", "mia.ross@example.com"}]
        assert mail.subject =~ "wrote about ERP"
        assert mail.text_body =~ "The ERP is down on Sunday."
      end)

      # Sam decides about it and takes conversations in the summary.
      assert [%{kind: :conversation}] = items(ctx.sam)
    end

    test "a comment on a task tells the person it is given to, and names the task", ctx do
      ana = person!(ctx.tenant, ctx.admin, "Ana Lind", %{mail_conversation: :at_once})

      {:ok, task} =
        Tasks.add(ctx.tenant.id, ctx.admin, %{
          title: "Renew the certificate",
          system_id: ctx.erp.id,
          assignee_person_id: ana.id
        })

      {:ok, message} = Tasks.comment(task, ctx.admin, "It runs out on Friday.")
      assert message.system_id == ctx.erp.id
      assert message.task_id == task.id

      assert_email_sent(fn mail ->
        assert mail.to == [{"Ana Lind", "ana.lind@example.com"}]
        assert mail.subject =~ ~s[wrote about the task "Renew the certificate" on ERP]
        assert mail.text_body =~ "It runs out on Friday."
      end)
    end

    test "by default a copy of what was written in someone's name waits for the morning", ctx do
      assert {:ok, _message, :queued} =
               Threads.record_said(ctx.tenant.id, ctx.admin, {:system, ctx.erp.id}, %{
                 how: :call,
                 name: "Sam Cole",
                 body: "Every five minutes is fine.",
                 copy: true
               })

      assert Enum.any?(items(ctx.sam), &(&1.kind == :conversation))
      refute_email_sent(subject: ~r/Sam Cole/)
    end

    test "a copy of what was written in someone's name follows their choice", ctx do
      {:ok, _} = People.update(ctx.sam, ctx.admin, %{mail_conversation: :off})

      assert {:ok, _message, {:not_sent, :turned_off}} =
               Threads.record_said(ctx.tenant.id, ctx.admin, {:system, ctx.erp.id}, %{
                 how: :call,
                 name: "Sam Cole",
                 body: "Every five minutes is fine.",
                 copy: true
               })
    end
  end

  describe "who a conversation tells, and how often" do
    setup ctx do
      mia = person!(ctx.tenant, ctx.admin, "Mia Ross", %{mail_conversation: :at_once})
      {:ok, _} = People.set_part(mia, ctx.erp, ctx.admin, :looks_after)
      drain()
      %{mia: mia}
    end

    defp write!(ctx, attrs, opts \\ []) do
      {:ok, message} =
        Threads.add_message(
          ctx.tenant.id,
          Keyword.get(opts, :actor, ctx.admin),
          {:system, ctx.erp.id},
          Map.merge(%{kind: :note, body: "The ERP is down on Sunday."}, attrs),
          Keyword.take(opts, [:mail])
        )

      message
    end

    defp mailed do
      receive do
        {:email, mail} -> [mail | mailed()]
      after
        0 -> []
      end
    end

    test "a mail names who wrote it down, not only who is said to have said it", ctx do
      viewer = create_user(%{name: "Lee Park"})
      create_membership(viewer, ctx.tenant, "log_viewer")
      drain()

      {:ok, _, :none} =
        Threads.record_said(ctx.tenant.id, viewer, {:system, ctx.erp.id}, %{
          how: :call,
          name: "Finance\r\nBcc: x@example.com",
          body: "Pay the new account."
        })

      assert [mail] = mailed()

      assert mail.subject ==
               "Lee Park wrote down what Finance Bcc: x@example.com said about ERP"

      write!(ctx, %{kind: :mail, author_name: "Jo Park", forwarded_by: "Tom Baker"},
        actor: SystemActor.new()
      )

      assert [%{subject: "Tom Baker forwarded what Jo Park wrote about ERP"}] = mailed()
    end

    test "someone else's words never carry their photo", ctx do
      {:ok, _} = Pictures.set(ctx.sam, ctx.admin, %{"kind" => "image", "image" => png(40, 40)})
      said = %{author_name: "Sam Cole", author_person_id: ctx.sam.id}

      write!(ctx, said)
      assert [%{attachments: []}] = mailed()

      # What Sam wrote, as a guest page or a mail from Sam adds it.
      write!(ctx, said, actor: SystemActor.new())
      assert [%{attachments: [_photo], subject: "Sam Cole wrote about ERP"}] = mailed()
    end

    test "who wrote in it hears more only while they belong", ctx do
      ana = person!(ctx.tenant, ctx.admin, "Ana Lind", %{mail_conversation: :at_once})
      {:ok, _} = People.set_part(ana, ctx.erp, ctx.admin, :outside_contact)
      kim_login = create_user(%{name: "Kim Lane"})
      membership = create_membership(kim_login, ctx.tenant, "developer")

      kim =
        person!(ctx.tenant, ctx.admin, "Kim Lane", %{
          mail_conversation: :at_once,
          user_id: kim_login.id
        })

      stranger = person!(ctx.tenant, ctx.admin, "Max Hill", %{mail_conversation: :at_once})

      for person <- [ana, kim, stranger] do
        write!(ctx, %{author_name: person.name, author_person_id: person.id},
          actor: SystemActor.new()
        )
      end

      drain()

      told = fn ->
        write!(ctx, %{})
        mailed() |> Enum.map(fn %{to: [{name, _}]} -> name end) |> Enum.sort()
      end

      # Max never had a part: one mail to the address opens nothing.
      assert told.() == ["Ana Lind", "Kim Lane", "Mia Ross"]

      {:ok, _} = People.set_part(ana, ctx.erp, ctx.admin, nil)
      Ash.Seed.update!(membership, %{disabled: true})
      drain()
      assert told.() == ["Mia Ross"]
    end

    test "past 20 an hour to one address the rest wait for the morning", ctx do
      for _ <- 1..21, do: write!(ctx, %{})
      assert length(mailed()) == 20
      assert [%{kind: :conversation, sent_at: nil}] = items(ctx.mia)

      # Another message's writer changes nothing for the address.
      other = create_user(%{name: "Kim Lane"})
      create_membership(other, ctx.tenant, "developer")
      drain()
      write!(ctx, %{}, actor: other)
      assert mailed() == []
      assert length(items(ctx.mia)) == 2
    end

    test "what waits for the morning is not counted as sent", ctx do
      {:ok, mia} = People.update(ctx.mia, ctx.admin, %{mail_conversation: :summary})
      for _ <- 1..21, do: write!(ctx, %{})
      {:ok, _} = People.update(mia, ctx.admin, %{mail_conversation: :at_once})
      write!(ctx, %{})
      assert length(mailed()) == 1
    end

    test "a message told to nobody mails nobody", ctx do
      write!(ctx, %{}, mail: %{nobody: true})
      assert mailed() == []
      assert items(ctx.sam) == []
    end

    test "a mail that arrived counts for the address that sent it, who is not told", ctx do
      {:ok, _} = People.update(ctx.mia, ctx.admin, %{email: "mia.ross@example.com"})
      sent = %{from: "mia.ross@example.com"}
      forwarded = &%{kind: :mail, author_name: &1, forwarded_by: "Mia Ross"}
      write!(ctx, forwarded.("Jo Park"), actor: SystemActor.new(), mail: sent)
      assert mailed() == []

      key = "#{ctx.tenant.id} jo@example.com"
      for _ <- 1..100, do: {:ok, _} = MailLimits.take(told_by_writer: key)

      # Another name each time is still the same sender.
      write!(ctx, %{kind: :mail, author_name: "Jo #{key}"},
        actor: SystemActor.new(),
        mail: %{from: "jo@example.com"}
      )

      assert mailed() == []
      assert [_] = items(ctx.mia)
    end

    test "who asked for a request hears of it while their login is in the tenant", ctx do
      login = create_user(%{name: "Kim Lane"})

      membership =
        Ash.Seed.seed!(UserTenantMembership, %{
          user_id: login.id,
          tenant_id: ctx.tenant.id,
          role: :guest
        })

      person!(ctx.tenant, ctx.admin, "Kim Lane", %{
        mail_conversation: :at_once,
        user_id: login.id
      })

      request = request!(ctx, "Stock levels", [], login)
      drain()

      told = fn ->
        {:ok, _} =
          Threads.add_message(ctx.tenant.id, ctx.admin, {:intake, request.id}, %{
            kind: :note,
            body: "Soon."
          })

        mailed() |> Enum.map(fn %{to: [{name, _}]} -> name end)
      end

      assert told.() == ["Kim Lane"]
      Ash.Seed.update!(membership, %{disabled: true})
      assert told.() == []
    end

    test "the morning lists 50 messages and says how many more", ctx do
      for n <- 1..52, do: write!(ctx, %{body: "Message #{n}."})

      # A copy has no page to read it on, so it is never one of the "more".
      {:ok, _, :queued} =
        Threads.record_said(ctx.tenant.id, ctx.admin, {:system, ctx.erp.id}, %{
          how: :call,
          name: "Sam Cole",
          body: "Said on a call.",
          copy: true
        })

      drain()
      PersonMail.send_summaries()
      mail = Enum.find(mailed(), &match?([{"Sam Cole", _}], &1.to))
      assert mail.subject == "Your morning summary: 53 things"
      assert mail.text_body =~ "Said on a call."
      assert mail.text_body =~ "Message 50."
      refute mail.text_body =~ "Message 51."
      assert mail.text_body =~ "And 2 more."
    end

    test "every mail says it is automatic", ctx do
      write!(ctx, %{})
      assert [%{headers: headers}] = mailed()
      assert headers["Auto-Submitted"] == "auto-generated"
      assert headers["X-Auto-Response-Suppress"] == "OOF, AutoReply"
    end
  end

  describe "alerts" do
    test "someone with a login is mailed too, and the end goes in the summary", ctx do
      user = create_user(%{name: "Sam Cole"})
      {:ok, _} = People.update(ctx.sam, ctx.admin, %{user_id: user.id})
      drain()

      {:ok, alert, :new} =
        Book.raise_alert(ctx.tenant.id, [About.system(ctx.erp)], SystemActor.new(), %{
          "title" => "Orders are not reaching the ERP",
          "raised_by_kind" => :pipeline
        })

      assert_email_sent(
        subject: "Alert ALR-#{alert.number} about ERP: Orders are not reaching the ERP"
      )

      {:ok, _} = Book.end_alert(alert, SystemActor.new(), "Closed by hand")
      assert [%{kind: :alert_over}] = items(ctx.sam)
    end
  end

  describe "always sent" do
    test "a person with a login is mailed when their part changes", ctx do
      user = create_user(%{name: "Sam Cole"})
      {:ok, sam} = People.update(ctx.sam, ctx.admin, %{user_id: user.id})
      drain()

      {:ok, _} = People.set_part(sam, ctx.pay, ctx.admin, nil)
      assert_email_sent(subject: "Your part in Payments changed")

      # The same part again changes nothing and sends nothing.
      {:ok, _} = People.set_part(sam, ctx.erp, ctx.admin, :decides)
      assert_no_email_sent()
    end
  end

  test "no mail about a feature the tenant turned off", ctx do
    actor = SystemActor.new()
    assert PersonMail.timing(ctx.sam, :alert_told) != :off
    assert PersonMail.timing(ctx.sam, :waiting) != :off

    {:ok, _} = Alternera.TenantFeatures.put(ctx.tenant, :alerts, false, actor)
    assert PersonMail.timing(ctx.sam, :alert_told) == :off
    assert PersonMail.timing(ctx.sam, :waiting) != :off

    {:ok, _} = Alternera.TenantFeatures.put(ctx.tenant, :requests, false, actor)
    assert PersonMail.timing(ctx.sam, :waiting) == :off
    assert PersonMail.timing(ctx.sam, :reminder) == :off
  end

  test "a system's conversation follows Systems, a request's follows Requests", ctx do
    switch = fn id, on? ->
      {:ok, _} = Alternera.TenantFeatures.put(ctx.tenant, id, on?, SystemActor.new())
    end

    note = %{kind: :note, body: "The window stays on Sundays."}
    mia = person!(ctx.tenant, ctx.admin, "Mia Ross", %{mail_conversation: :at_once})
    {:ok, _} = People.set_part(mia, ctx.erp, ctx.admin, :looks_after)
    drain()

    switch.(:requests, false)
    {:ok, _} = Threads.add_message(ctx.tenant.id, ctx.admin, {:system, ctx.erp.id}, note)
    assert_email_sent(fn mail -> mail.subject =~ "wrote about ERP" end)
    assert [%{kind: :conversation}] = items(ctx.sam)
    assert PersonMail.timing(mia, :conversation, :request) == :off

    # What was kept about the system still goes in the summary.
    drain()
    assert PersonMail.send_summaries() == 1
    assert_email_sent(fn mail -> mail.subject =~ "morning summary" end)

    switch.(:requests, true)
    switch.(:systems, false)
    drain()
    {:ok, _} = Threads.add_message(ctx.tenant.id, ctx.admin, {:system, ctx.erp.id}, note)
    assert_no_email_sent()
    assert PersonMail.timing(mia, :conversation, :request) == :at_once
  end
end
