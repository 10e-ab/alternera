defmodule AlterneraWeb.SaidByTest do
  @moduledoc """
  Writing down what someone else said ("Someone said" in a conversation):
  who from People (a new name added by an admin, kept as typed for anyone
  else), how and when, the "Recorded by" line, the copy mailed to them
  with its reply address, a mail never copied, mail off, a person's page
  split into what they said and what is about them, the member's own time
  zone, a person named by id or address, and the hourly limits on copies:
  per member, per person, and none from a log viewer.
  """

  use AlterneraWeb.ConnCase, async: true

  import Phoenix.LiveViewTest
  import Alternera.TestHelpers

  alias Alternera.Conversations.Threads
  alias Alternera.Intakes.Types
  alias Alternera.Landscape.People
  alias Alternera.SystemSettings

  setup %{conn: conn} do
    tenant = create_tenant()
    admin = create_user(%{current_tenant_id: tenant.id, name: "Tom Baker"})
    {:ok, types} = Types.list(tenant.id, admin)
    type = Enum.find(types, &(&1.default_key == "new_integration"))

    {:ok, request} =
      Ash.create(
        Alternera.Intakes.Intake,
        %{intake_type_id: type.id, title: "Stock levels every 5 minutes"},
        action: :start,
        actor: admin,
        tenant: tenant.id
      )

    {:ok, sam} =
      People.create(tenant.id, admin, %{
        name: "Sam Cole",
        title: "Head of logistics systems",
        email: "sam.cole#{System.unique_integer([:positive])}@example.com",
        # A copy follows the person's choice for conversations, which is
        # the morning summary by default; these tests are about the copy
        # sent at once.
        mail_conversation: :at_once
      })

    drain()

    %{
      conn: log_in_user(conn, admin),
      tenant: tenant,
      admin: admin,
      request: request,
      sam: sam
    }
  end

  defp drain do
    receive do
      {:email, _} -> drain()
    after
      0 -> :ok
    end
  end

  # `count` people in People with an address each, so one member's copies
  # are not held back by any one person's limit.
  defp people(tenant_id, actor, count) do
    for n <- 1..count do
      {:ok, person} =
        People.create(tenant_id, actor, %{
          name: "Person #{n}",
          email: "person#{n}.#{System.unique_integer([:positive])}@example.com",
          mail_conversation: :at_once
        })

      person
    end
  end

  defp said(view, how, message) do
    view |> element("#request-messages-kind-said") |> render_click()
    view |> element("#request-messages-how-#{how}") |> render_click()

    # The copy box shows once Who names someone with an address.
    view
    |> form("#request-messages-form", %{"message" => Map.take(message, ["who"])})
    |> render_change()

    view |> form("#request-messages-form", %{"message" => message}) |> render_submit()
  end

  test "what Sam said on a call is theirs, recorded by the member, and mailed to them", ctx do
    {:ok, view, _html} = live(ctx.conn, "/requests/#{ctx.request.id}?tab=conversation")
    view |> element("#request-messages-kind-said") |> render_click()

    view
    |> form("#request-messages-form", %{"message" => %{"who" => "sam cole"}})
    |> render_change()

    assert has_element?(
             view,
             "#request-messages-who-hint",
             "In People: Head of logistics systems"
           )

    assert has_element?(view, "#request-messages-copy[checked]")

    said(view, "call", %{
      "who" => "sam cole",
      "day" => "2026-12-16",
      "time" => "14:30",
      "copy" => "true",
      "body" => "Every 5 minutes is fine, but not between 01:00 and 03:00."
    })

    {:ok, [message]} = Threads.messages(ctx.tenant.id, ctx.admin, {:intake, ctx.request.id})
    assert message.kind == :call
    assert message.author_name == "Sam Cole"
    assert message.author_person_id == ctx.sam.id
    assert message.recorded_by == "Tom Baker"
    assert message.said_at == ~U[2026-12-16 14:30:00.000000Z]
    assert message.copy_sent_to == ctx.sam.email

    assert has_element?(view, "#message-#{message.id}", "On a call")
    assert has_element?(view, "#message-#{message.id}", "16 Dec, 14:30")
    assert has_element?(view, "#recorded-#{message.id}", "Recorded by Tom Baker")
    assert has_element?(view, "#recorded-#{message.id}", "Sam Cole was mailed a copy")

    assert_receive {:email, %{subject: "What you said on a call on 16 Dec"} = mail}
    assert mail.to == [{"Sam Cole", ctx.sam.email}]
    assert mail.text_body =~ "Tom Baker wrote down what you said on a call on 16 Dec at 14:30 UTC"
    assert mail.text_body =~ "about the request Stock levels every 5 minutes"
    assert mail.text_body =~ "> Every 5 minutes is fine"
    # An answer goes to the request's own address, so it lands here.
    {"", reply_to} = mail.reply_to
    assert reply_to =~ ~r/^req-/
    assert mail.text_body =~ "Your answer goes to the same conversation, in your name."
  end

  test "a member's own name, typed in another case, is their own word", ctx do
    {:ok, message} =
      Threads.add_message(ctx.tenant.id, ctx.admin, {:intake, ctx.request.id}, %{
        kind: :note,
        body: "Mine.",
        author_name: "tom baker"
      })

    assert message.recorded_by == nil
  end

  test "a long or multi-line recorder name goes into From as one short line", ctx do
    long = create_user(%{name: "Kim\nBerg " <> String.duplicate("x", 100)})
    create_membership(long, ctx.tenant, "tenant_admin")

    {:ok, _message, :sent} =
      Threads.record_said(ctx.tenant.id, long, {:intake, ctx.request.id}, %{
        name: "Sam Cole",
        how: :call,
        body: "Short From.",
        copy: true
      })

    assert_receive {:email, %{subject: "What you said" <> _, from: {from, _address}}}
    [_sender, recorder] = String.split(from, ", for ", parts: 2)
    refute recorder =~ "\n"
    assert String.length(recorder) == 60
    assert recorder =~ ~r/^Kim Berg x+…$/
  end

  test "a person's id names them however it is cased", ctx do
    {:ok, message, :none} =
      Threads.record_said(ctx.tenant.id, ctx.admin, {:intake, ctx.request.id}, %{
        name: String.upcase(ctx.sam.id),
        how: :call,
        body: "By id."
      })

    assert message.author_person_id == ctx.sam.id
    assert message.author_name == "Sam Cole"
  end

  test "a CRLF body is quoted line by line in both parts of the copy", ctx do
    {:ok, _message, :sent} =
      Threads.record_said(ctx.tenant.id, ctx.admin, {:intake, ctx.request.id}, %{
        name: "Sam Cole",
        how: :call,
        body: "First line.\r\nSecond line.",
        copy: true
      })

    assert_receive {:email, %{subject: "What you said" <> _} = mail}
    assert mail.text_body =~ "> First line.\n> Second line."
    refute mail.text_body =~ "\r"
    assert mail.html_body =~ "First line.<br>Second line."
  end

  test "without the copy ticked, nothing is mailed and the line says so", ctx do
    {:ok, view, _html} = live(ctx.conn, "/requests/#{ctx.request.id}?tab=conversation")

    said(view, "meeting", %{
      "who" => "Sam Cole",
      "day" => "2026-12-15",
      "time" => "09:00",
      "copy" => "false",
      "body" => "Summer at the earliest."
    })

    {:ok, [message]} = Threads.messages(ctx.tenant.id, ctx.admin, {:intake, ctx.request.id})
    assert message.kind == :meeting
    assert message.copy_sent_to == nil
    assert has_element?(view, "#recorded-#{message.id}", "Sam Cole was not sent a copy")
    refute_received {:email, _}
  end

  test "a mail is never copied and keeps its subject", ctx do
    {:ok, view, _html} = live(ctx.conn, "/requests/#{ctx.request.id}?tab=conversation")
    view |> element("#request-messages-kind-said") |> render_click()
    view |> element("#request-messages-how-mail") |> render_click()
    refute has_element?(view, "#request-messages-copy")

    said(view, "mail", %{
      "who" => "Sam Cole",
      "day" => "2026-12-14",
      "time" => "08:00",
      "subject" => "Re: stock",
      "body" => "Yes, every 5 minutes."
    })

    {:ok, [message]} = Threads.messages(ctx.tenant.id, ctx.admin, {:intake, ctx.request.id})
    assert {message.kind, message.subject, message.copy_sent_to} == {:mail, "Re: stock", nil}
    assert has_element?(view, "#recorded-#{message.id}", "Recorded by Tom Baker")
    refute_received {:email, _}
  end

  test "an admin's new name is added to People; a member's stays a name", ctx do
    {:ok, view, _html} = live(ctx.conn, "/requests/#{ctx.request.id}?tab=conversation")
    view |> element("#request-messages-kind-said") |> render_click()

    view
    |> form("#request-messages-form", %{"message" => %{"who" => "Jamie Fox"}})
    |> render_change()

    assert has_element?(view, "#request-messages-who-hint", "added when you press Add")
    assert has_element?(view, "#request-messages-no-copy", "Jamie Fox has no mail address")

    said(view, "chat", %{"who" => "Jamie Fox", "body" => "We can test on Friday."})
    assert {:ok, %{} = jamie} = People.get(ctx.tenant.id, ctx.admin, "Jamie Fox")

    {:ok, [message]} = Threads.messages(ctx.tenant.id, ctx.admin, {:intake, ctx.request.id})
    assert {message.kind, message.author_person_id} == {:chat, jamie.id}

    member = create_user(%{name: "Lee Park"})
    create_membership(member, ctx.tenant, "log_viewer")

    assert {:ok, message, :none} =
             Threads.record_said(ctx.tenant.id, member, {:intake, ctx.request.id}, %{
               name: "Robin Gray",
               how: :call,
               body: "Not before January."
             })

    assert {message.author_name, message.author_person_id, message.recorded_by} ==
             {"Robin Gray", nil, "Lee Park"}

    assert {:ok, nil} = People.get(ctx.tenant.id, ctx.admin, "Robin Gray")

    # A copy asked for with no one in People to send it to says so.
    assert {:ok, _message, {:not_sent, :no_person}} =
             Threads.record_said(ctx.tenant.id, member, {:intake, ctx.request.id}, %{
               name: "Robin Gray",
               how: :call,
               body: "Copy, please.",
               copy: true
             })
  end

  test "nothing written adds nobody to People", ctx do
    assert {:error, "Write what was said"} =
             Threads.record_said(ctx.tenant.id, ctx.admin, {:intake, ctx.request.id}, %{
               name: "Jamie Fox",
               how: :call,
               body: "  "
             })

    assert {:ok, nil} = People.get(ctx.tenant.id, ctx.admin, "Jamie Fox")
  end

  test "a day and time that do not read are refused", ctx do
    {:ok, view, _html} = live(ctx.conn, "/requests/#{ctx.request.id}?tab=conversation")
    said(view, "call", %{"who" => "Sam Cole", "day" => "", "time" => "", "body" => "Hi"})
    assert has_element?(view, "#request-messages-add-error", "When must be a day and a time")
    # By the composer, where Add was pressed, and read out.
    assert has_element?(view, "#request-messages-add-error[role=alert] + #request-messages-form")
  end

  test "without mail there is no copy to offer", ctx do
    SystemSettings.put_test_override(:email, %{enabled: false})
    on_exit(fn -> SystemSettings.delete_test_override(:email) end)

    {:ok, view, _html} = live(ctx.conn, "/requests/#{ctx.request.id}?tab=conversation")
    view |> element("#request-messages-kind-said") |> render_click()

    view
    |> form("#request-messages-form", %{"message" => %{"who" => "Sam Cole"}})
    |> render_change()

    refute has_element?(view, "#request-messages-copy")
    assert has_element?(view, "#request-messages-no-copy", "mail is off")
  end

  test "Sam's page shows what Sam said, or what is about Sam", ctx do
    {:ok, _message} =
      Threads.add_message(ctx.tenant.id, ctx.admin, {:person, ctx.sam.id}, %{
        kind: :note,
        body: "Prefers a call to a mail."
      })

    {:ok, _message, :none} =
      Threads.record_said(ctx.tenant.id, ctx.admin, {:intake, ctx.request.id}, %{
        name: "Sam Cole",
        how: :call,
        body: "The batch runs at night."
      })

    {:ok, view, _html} = live(ctx.conn, "/people/#{ctx.sam.id}?tab=conversation")
    assert has_element?(view, "#person-messages-filter-said[aria-checked=true]")
    assert has_element?(view, ".alternera-message", "The batch runs at night.")
    assert has_element?(view, ".alternera-message", "On: Stock levels every 5 minutes")
    refute has_element?(view, ".alternera-message", "Prefers a call")

    view |> element("#person-messages-filter-about") |> render_click()
    assert has_element?(view, ".alternera-message", "Prefers a call")
    refute has_element?(view, ".alternera-message", "The batch runs at night.")

    # On their own page, Someone said starts with them.
    view |> element("#person-messages-filter-said") |> render_click()
    view |> element("#person-messages-kind-said") |> render_click()
    assert has_element?(view, "#person-messages-who[value='Sam Cole']")

    view
    |> form("#person-messages-form", %{
      "message" => %{"copy" => "false", "body" => "Back on Monday."}
    })
    |> render_submit()

    assert has_element?(view, ".alternera-message", "Back on Monday.")
    assert has_element?(view, "#person-messages-filter-said[aria-checked=true]")
  end

  test "mail that arrives by itself is not recorded by anyone", ctx do
    {:ok, message} =
      Threads.add_message(
        ctx.tenant.id,
        Alternera.SystemActor.new(),
        {:intake, ctx.request.id},
        %{
          kind: :mail,
          author_name: "Sam Cole",
          body: "Arrived by itself."
        }
      )

    assert message.recorded_by == nil

    {:ok, own} =
      Threads.add_message(ctx.tenant.id, ctx.admin, {:intake, ctx.request.id}, %{
        kind: :note,
        author_name: "Tom Baker",
        body: "My own."
      })

    assert own.recorded_by == nil
  end

  test "When is the member's own time, kept as UTC and shown back in their zone", ctx do
    stockholm = create_user(%{name: "Kim Berg", timezone: "Europe/Stockholm"})
    create_membership(stockholm, ctx.tenant, "tenant_admin")
    conn = log_in_user(build_conn(), stockholm)

    {:ok, view, _html} = live(conn, "/requests/#{ctx.request.id}?tab=conversation")

    said(view, "call", %{
      "who" => "Sam Cole",
      "day" => "2026-12-16",
      "time" => "14:30",
      "copy" => "true",
      "body" => "Local time."
    })

    {:ok, [message]} = Threads.messages(ctx.tenant.id, ctx.admin, {:intake, ctx.request.id})
    assert message.said_at == ~U[2026-12-16 13:30:00.000000Z]
    assert has_element?(view, "#message-#{message.id}", "16 Dec, 14:30")
    assert_receive {:email, %{subject: "What you said on a call" <> _, text_body: text}}
    assert text =~ "on 16 Dec at 14:30 CET"
  end

  test "a person's tab opens on About when they said nothing yet", ctx do
    {:ok, _message} =
      Threads.add_message(ctx.tenant.id, ctx.admin, {:person, ctx.sam.id}, %{
        kind: :note,
        body: "Prefers a call to a mail."
      })

    {:ok, view, _html} = live(ctx.conn, "/people/#{ctx.sam.id}?tab=conversation")
    assert has_element?(view, "#person-messages-filter-about[aria-checked=true]")
    assert has_element?(view, ".alternera-message", "Prefers a call")

    view |> element("#person-messages-filter-said") |> render_click()
    assert has_element?(view, "#person-messages-empty", "Nothing said by Sam")
  end

  test "an id or an address names someone in People and is never added as a name", ctx do
    subject = {:intake, ctx.request.id}

    assert {:ok, by_id, :none} =
             Threads.record_said(ctx.tenant.id, ctx.admin, subject, %{
               name: ctx.sam.id,
               how: :chat,
               body: "By id."
             })

    assert {by_id.author_name, by_id.author_person_id} == {"Sam Cole", ctx.sam.id}

    assert {:ok, by_address, :none} =
             Threads.record_said(ctx.tenant.id, ctx.admin, subject, %{
               name: String.upcase(ctx.sam.email),
               how: :chat,
               body: "By address."
             })

    assert by_address.author_person_id == ctx.sam.id

    assert {:ok, unknown, :none} =
             Threads.record_said(ctx.tenant.id, ctx.admin, subject, %{
               name: "nobody@example.com",
               how: :chat,
               body: "Unknown address."
             })

    assert {unknown.author_name, unknown.author_person_id} == {"nobody@example.com", nil}

    {:ok, team} = People.create(ctx.tenant.id, ctx.admin, %{name: "Ops@home"})

    assert {:ok, %{author_person_id: team_id}, :none} =
             Threads.record_said(ctx.tenant.id, ctx.admin, subject, %{
               name: "ops@home",
               how: :chat,
               body: "A name with an @."
             })

    assert team_id == team.id
    assert {:ok, nil} = People.get(ctx.tenant.id, ctx.admin, "nobody@example.com")

    assert {:error, "No one in People has the id " <> _} =
             Threads.record_said(ctx.tenant.id, ctx.admin, subject, %{
               name: Ecto.UUID.generate(),
               how: :chat,
               body: "Unknown id."
             })

    {:ok, people} = People.list(ctx.tenant.id, ctx.admin)
    assert people |> Enum.map(& &1.name) |> Enum.sort() == ["Ops@home", "Sam Cole"]
  end

  test "copy_sent is never open to an actor, so no one clears their own copies", ctx do
    {:ok, message, :sent} =
      Threads.record_said(ctx.tenant.id, ctx.admin, {:intake, ctx.request.id}, %{
        name: "Sam Cole",
        how: :call,
        body: "Mine.",
        copy: true
      })

    assert {:error, %Ash.Error.Forbidden{}} =
             Ash.update(message, %{copy_sent_to: nil, copy_sent_at: nil},
               action: :copy_sent,
               actor: ctx.admin,
               tenant: ctx.tenant.id
             )
  end

  test "the copy limit counts a member's copies in every tenant", ctx do
    other = create_tenant(%{name: "Second tenant"})
    create_membership(ctx.admin, other, "tenant_admin")
    {:ok, types} = Types.list(other.id, ctx.admin)
    type = Enum.find(types, &(&1.default_key == "new_integration"))

    {:ok, request} =
      Ash.create(
        Alternera.Intakes.Intake,
        %{intake_type_id: type.id, title: "Elsewhere"},
        action: :start,
        actor: ctx.admin,
        tenant: other.id
      )

    {:ok, _robin} =
      People.create(other.id, ctx.admin, %{
        name: "Robin Gray",
        email: "robin.gray@example.com",
        mail_conversation: :at_once
      })

    say = fn tenant_id, subject, name ->
      Threads.record_said(tenant_id, ctx.admin, subject, %{
        name: name,
        how: :call,
        body: "Here and there.",
        copy: true
      })
    end

    for person <- people(ctx.tenant.id, ctx.admin, 20),
        do:
          assert(
            {:ok, _message, :sent} = say.(ctx.tenant.id, {:intake, ctx.request.id}, person.name)
          )

    assert {:ok, _message, {:not_sent, :member_limit}} =
             say.(other.id, {:intake, request.id}, "Robin Gray")
  end

  test "a name two people share links to neither, so no copy goes to the wrong one", ctx do
    {:ok, _other} =
      People.create(ctx.tenant.id, ctx.admin, %{name: "SAM COLE", email: "other.sam@example.com"})

    {:ok, view, _html} = live(ctx.conn, "/requests/#{ctx.request.id}?tab=conversation")
    view |> element("#request-messages-kind-said") |> render_click()

    view
    |> form("#request-messages-form", %{"message" => %{"who" => "sam cole"}})
    |> render_change()

    assert has_element?(view, "#request-messages-who-hint", "More than one person")
    assert has_element?(view, "#request-messages-no-copy", "more than one person")
    refute has_element?(view, "#request-messages-copy")

    assert {:ok, message, {:not_sent, :no_person}} =
             Threads.record_said(ctx.tenant.id, ctx.admin, {:intake, ctx.request.id}, %{
               name: "Sam Cole",
               how: :call,
               body: "Which Sam?",
               copy: true
             })

    assert {message.author_name, message.author_person_id} == {"Sam Cole", nil}
    refute_received {:email, %{subject: "What you said" <> _}}
    {:ok, people} = People.list(ctx.tenant.id, ctx.admin)
    assert length(people) == 2
  end

  test "deleting what the copies were on gives no copies back", ctx do
    {:ok, types} = Types.list(ctx.tenant.id, ctx.admin)
    type = Enum.find(types, &(&1.default_key == "new_integration"))

    say = fn ->
      request =
        Ash.create!(
          Alternera.Intakes.Intake,
          %{intake_type_id: type.id, title: "Thrown away"},
          action: :start,
          actor: ctx.admin,
          tenant: ctx.tenant.id
        )

      {:ok, message, copy} =
        Threads.record_said(ctx.tenant.id, ctx.admin, {:intake, request.id}, %{
          name: "Sam Cole",
          how: :call,
          body: "Again.",
          copy: true
        })

      {request, message, copy}
    end

    for _ <- 1..5 do
      {request, message, :sent} = say.()
      assert :ok = Threads.delete_message(message, ctx.admin)
      assert :ok = Ash.destroy(request, actor: ctx.admin, tenant: ctx.tenant.id)
    end

    assert {_request, _message, {:not_sent, :person_limit}} = say.()
  end

  test "a copy kept for the morning counts like one sent", ctx do
    {:ok, _} = People.update(ctx.sam, ctx.admin, %{mail_conversation: :summary})

    say = fn ->
      {:ok, _message, copy} =
        Threads.record_said(ctx.tenant.id, ctx.admin, {:intake, ctx.request.id}, %{
          name: "Sam Cole",
          how: :call,
          body: "In the morning.",
          copy: true
        })

      copy
    end

    for _ <- 1..5, do: assert(say.() == :queued)
    assert say.() == {:not_sent, :person_limit}
  end

  test "one member mails at most 20 copies an hour", ctx do
    subject = {:intake, ctx.request.id}
    [last | people] = people(ctx.tenant.id, ctx.admin, 21)

    say = fn name ->
      Threads.record_said(ctx.tenant.id, ctx.admin, subject, %{
        name: name,
        how: :call,
        body: "Again.",
        copy: true
      })
    end

    for person <- people, do: assert({:ok, _message, :sent} = say.(person.name))
    assert {:ok, message, {:not_sent, :member_limit}} = say.(last.name)
    assert message.copy_sent_to == nil
  end

  test "one person is mailed at most 5 copies an hour, from every member together", ctx do
    subject = {:intake, ctx.request.id}
    other_admin = create_user(%{name: "Kim Lane"})
    create_membership(other_admin, ctx.tenant, "developer")

    say = fn actor ->
      Threads.record_said(ctx.tenant.id, actor, subject, %{
        name: "Sam Cole",
        how: :call,
        body: "Once more.",
        copy: true
      })
    end

    for _ <- 1..3, do: assert({:ok, _message, :sent} = say.(ctx.admin))
    for _ <- 1..2, do: assert({:ok, _message, :sent} = say.(other_admin))
    drain()

    assert {:ok, message, {:not_sent, :person_limit}} = say.(other_admin)
    assert message.copy_sent_to == nil
    refute_received {:email, %{subject: "What you said" <> _}}

    # The composer says which limit held the copy back.
    {:ok, view, _html} = live(ctx.conn, "/requests/#{ctx.request.id}?tab=conversation")

    said(view, "call", %{
      "who" => "Sam Cole",
      "copy" => "true",
      "body" => "One more time."
    })

    assert has_element?(
             view,
             "#request-messages-notice",
             "No copy: Sam Cole was mailed 5 copies in the last hour."
           )

    assert has_element?(view, "#request-messages-notice[role=status] + #request-messages-form")

    # The address is the person, whatever its case and in any tenant.
    other = create_tenant(%{name: "Third tenant"})
    create_membership(ctx.admin, other, "tenant_admin")
    {:ok, types} = Types.list(other.id, ctx.admin)
    type = Enum.find(types, &(&1.default_key == "new_integration"))

    {:ok, request} =
      Ash.create(
        Alternera.Intakes.Intake,
        %{intake_type_id: type.id, title: "Elsewhere"},
        action: :start,
        actor: ctx.admin,
        tenant: other.id
      )

    {:ok, _sam} =
      People.create(other.id, ctx.admin, %{
        name: "Sam Cole",
        email: String.upcase(ctx.sam.email),
        mail_conversation: :at_once
      })

    assert {:ok, _message, {:not_sent, :person_limit}} =
             Threads.record_said(other.id, ctx.admin, {:intake, request.id}, %{
               name: "Sam Cole",
               how: :call,
               body: "Elsewhere.",
               copy: true
             })
  end

  test "a log viewer records what was said but mails no copy", ctx do
    viewer = create_user(%{name: "Lee Park"})
    create_membership(viewer, ctx.tenant, "log_viewer")
    refute Threads.may_copy?(ctx.tenant.id, viewer)
    assert Threads.may_copy?(ctx.tenant.id, ctx.admin)

    assert {:ok, message, {:not_sent, :may_not_copy}} =
             Threads.record_said(ctx.tenant.id, viewer, {:intake, ctx.request.id}, %{
               name: "Sam Cole",
               how: :call,
               body: "Viewed, not mailed.",
               copy: true
             })

    assert {message.author_person_id, message.recorded_by, message.copy_sent_to} ==
             {ctx.sam.id, "Lee Park", nil}

    refute_received {:email, %{subject: "What you said" <> _}}

    {:ok, view, _html} =
      live(log_in_user(build_conn(), viewer), "/requests/#{ctx.request.id}?tab=conversation")

    view |> element("#request-messages-kind-said") |> render_click()

    view
    |> form("#request-messages-form", %{"message" => %{"who" => "Sam Cole"}})
    |> render_change()

    refute has_element?(view, "#request-messages-copy")
    assert has_element?(view, "#request-messages-no-copy", "only an admin can mail one")
  end

  test "a message no member can be counted for sends no copy", ctx do
    assert {:ok, message, {:not_sent, :no_member}} =
             Threads.record_said(ctx.tenant.id, %{system: true}, {:intake, ctx.request.id}, %{
               name: "Sam Cole",
               how: :call,
               body: "From the system.",
               copy: true
             })

    assert message.copy_sent_to == nil
    refute_received {:email, %{subject: "What you said" <> _}}
  end

  test "copies asked for at once never pass the limit", ctx do
    subject = {:intake, ctx.request.id}

    results =
      1..30
      |> Task.async_stream(
        fn _ ->
          Threads.record_said(ctx.tenant.id, ctx.admin, subject, %{
            name: "Sam Cole",
            how: :call,
            body: "At once.",
            copy: true
          })
        end,
        max_concurrency: 30,
        timeout: :infinity
      )
      |> Enum.map(fn {:ok, {:ok, _message, outcome}} -> outcome end)

    # One person: their limit of 5 holds however many ask at once.
    assert Enum.count(results, &(&1 == :sent)) <= 5
  end

  test "copies to many people asked for at once never pass the member's limit", ctx do
    subject = {:intake, ctx.request.id}

    results =
      people(ctx.tenant.id, ctx.admin, 30)
      |> Task.async_stream(
        fn person ->
          Threads.record_said(ctx.tenant.id, ctx.admin, subject, %{
            name: person.name,
            how: :call,
            body: "At once, to many.",
            copy: true
          })
        end,
        max_concurrency: 30,
        timeout: :infinity
      )
      |> Enum.map(fn {:ok, {:ok, _message, outcome}} -> outcome end)

    assert Enum.count(results, &(&1 == :sent)) <= 20
    assert Enum.all?(results, &(&1 in [:sent, {:not_sent, :member_limit}]))
  end
end
