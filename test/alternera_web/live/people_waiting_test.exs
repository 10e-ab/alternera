defmodule AlterneraWeb.PeopleWaitingTest do
  @moduledoc """
  What waits on a person and when they were last heard from
  (`Work.Waiting`): the People list's two columns, and on the person's
  page the "Last heard from" chip, the "Waiting on" rail card and "Write
  to".
  """

  use AlterneraWeb.ConnCase, async: true

  import Phoenix.LiveViewTest
  import Alternera.TestHelpers

  alias Alternera.Conversations.Threads
  alias Alternera.Intakes.Submissions
  alias Alternera.Intakes.Types
  alias Alternera.Landscape.People
  alias Alternera.Landscape.Systems
  alias Alternera.Work.Tasks
  alias Alternera.Work.Waiting

  setup %{conn: conn} do
    tenant = create_tenant()
    admin = create_user(%{current_tenant_id: tenant.id})
    {:ok, erp} = Systems.create(tenant.id, admin, %{key: "erp", name: "ERP"})
    {:ok, sam} = People.create(tenant.id, admin, %{name: "Sam Cole"})
    {:ok, _} = People.set_part(sam, erp, admin, :decides)
    {:ok, mia} = People.create(tenant.id, admin, %{name: "Mia Ross"})

    {:ok, types} = Types.list(tenant.id, admin)
    type = Enum.find(types, &(&1.default_key == "new_integration"))

    {:ok, request} =
      Ash.create(Alternera.Intakes.Intake, %{intake_type_id: type.id, title: "Orders"},
        action: :start,
        actor: admin,
        tenant: tenant.id
      )

    {:ok, request} =
      Submissions.save(request, admin, %{systems: [%{"id" => erp.id, "role" => "receives"}]})

    # Submitted, as the requester would: the shipped type's required
    # answers are not the point here.
    Alternera.Repo.query!("UPDATE intakes SET status = 'submitted' WHERE id = $1", [
      Ecto.UUID.dump!(request.id)
    ])

    %{
      conn: log_in_user(conn, admin),
      tenant: tenant,
      admin: admin,
      erp: erp,
      sam: sam,
      mia: mia,
      request: request
    }
  end

  test "a task, a late one and a yes a request waits for are counted", ctx do
    {:ok, _} =
      Tasks.add(ctx.tenant.id, ctx.admin, %{
        title: "Confirm the maintenance window",
        system_id: ctx.erp.id,
        assignee_person_id: ctx.sam.id,
        due_on: Date.add(Date.utc_today(), -1)
      })

    waiting = Waiting.on(ctx.tenant.id, ctx.admin, [ctx.sam, ctx.mia])

    assert Waiting.words(waiting[ctx.sam.id]) == "1 task, 1 yes, late"
    refute Map.has_key?(waiting, ctx.mia.id)
    assert Waiting.words([]) == "Nothing"

    assert ["Confirm the maintenance window", "A yes to \"Orders\""] =
             Enum.map(waiting[ctx.sam.id], &Waiting.line/1)
  end

  test "a question waits for its answer by when each was said", ctx do
    # The requester, as a person with a sign-in.
    requester = %{ctx.mia | user_id: ctx.admin.id}

    {:ok, _asked} =
      Threads.add_message(ctx.tenant.id, ctx.admin, {:intake, ctx.request.id}, %{
        kind: :question,
        body: "Which fields does an order carry?"
      })

    # Recorded after the question, but said the day before it (a mail
    # brought in later): it does not answer the question.
    {:ok, _old} =
      Threads.add_message(ctx.tenant.id, ctx.admin, {:intake, ctx.request.id}, %{
        kind: :note,
        body: "The order number and the lines.",
        said_at: DateTime.add(DateTime.utc_now(), -1, :day)
      })

    waiting = Waiting.on(ctx.tenant.id, ctx.admin, [requester])
    assert "An answer on \"Orders\"" in Enum.map(waiting[ctx.mia.id], &Waiting.line/1)

    {:ok, _now} =
      Threads.add_message(ctx.tenant.id, ctx.admin, {:intake, ctx.request.id}, %{
        kind: :note,
        body: "Order number, lines and the delivery address."
      })

    waiting = Waiting.on(ctx.tenant.id, ctx.admin, [requester])
    refute Enum.any?(Map.get(waiting, ctx.mia.id, []), &(&1.kind == :answer))
  end

  test "a yes once given no longer waits", ctx do
    Alternera.Repo.query!("UPDATE intakes SET yeses = $1 WHERE id = $2", [
      %{ctx.erp.id => %{"by" => "Sam Cole"}},
      Ecto.UUID.dump!(ctx.request.id)
    ])

    assert Waiting.on(ctx.tenant.id, ctx.admin, [ctx.sam]) == %{}
  end

  test "last heard from is the newest thing they said, and how", ctx do
    assert Waiting.last_heard(ctx.tenant.id, ctx.admin, [ctx.sam]) == %{}

    {:ok, _message, _} =
      Threads.record_said(ctx.tenant.id, ctx.admin, {:system, ctx.erp.id}, %{
        how: :call,
        name: "Sam Cole",
        body: "Every five minutes is fine."
      })

    # A mail from three days ago, recorded after the call: the newest said
    # counts, not the last recorded.
    {:ok, _message, _} =
      Threads.record_said(ctx.tenant.id, ctx.admin, {:system, ctx.erp.id}, %{
        how: :mail,
        name: "Sam Cole",
        body: "Can we talk about the schedule?",
        said_at: DateTime.add(DateTime.utc_now(), -3, :day)
      })

    heard = Waiting.last_heard(ctx.tenant.id, ctx.admin, [ctx.sam, ctx.mia])
    assert %{kind: :call} = heard[ctx.sam.id]
    refute Map.has_key?(heard, ctx.mia.id)

    today = Date.utc_today()
    assert Waiting.heard_words(heard[ctx.sam.id], today) == "Today, on a call"

    assert Waiting.heard_words(%{at: ~U[2026-12-10 08:15:00Z], kind: :mail}, ~D[2026-12-19]) ==
             "10 Dec, by mail"

    assert Waiting.heard_words(%{at: ~U[2025-12-10 08:15:00Z], kind: :note}, ~D[2026-12-19]) ==
             "10 Dec 2025, in Alternera"
  end

  test "the People list shows both columns", ctx do
    Threads.record_said(ctx.tenant.id, ctx.admin, {:system, ctx.erp.id}, %{
      how: :meeting,
      name: "Sam Cole",
      body: "No new integrations on the old order screens."
    })

    {:ok, view, _html} = live(ctx.conn, "/people")

    assert has_element?(view, "#person-waiting-#{ctx.sam.id}", "1 yes")
    assert has_element?(view, "#person-heard-#{ctx.sam.id}", "Today, in a meeting")
    assert has_element?(view, "#person-waiting-#{ctx.mia.id}", "Nothing")
    assert has_element?(view, "#person-heard-#{ctx.mia.id}", "-")
  end

  test "a person's page says what waits on them and when they were heard from", ctx do
    Threads.record_said(ctx.tenant.id, ctx.admin, {:system, ctx.erp.id}, %{
      how: :mail,
      name: "Sam Cole",
      body: "Fine by us."
    })

    {:ok, view, _html} = live(ctx.conn, "/people/#{ctx.sam.id}")

    assert has_element?(view, "#person-heard", "Today, by mail")
    assert has_element?(view, "#person-waiting", "A yes to \"Orders\"")

    assert has_element?(
             view,
             ~s(#person-waiting a[href="/requests/#{ctx.request.id}"])
           )

    view |> element("#person-write-to") |> render_click()
    assert_patch(view, "/people/#{ctx.sam.id}?tab=conversation")
    assert has_element?(view, "#person-conversation")
  end

  test "nobody waiting and never heard from shows neither", ctx do
    {:ok, view, _html} = live(ctx.conn, "/people/#{ctx.mia.id}")

    refute has_element?(view, "#person-heard")
    refute has_element?(view, "#person-waiting")
    assert has_element?(view, "#person-write-to", "Write to Mia")
  end
end
