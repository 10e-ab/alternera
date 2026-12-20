defmodule AlterneraWeb.WorkTasksLiveTest do
  @moduledoc """
  The work after a request (plan 072 phase 5): the Work page's Requests
  grouped by who they wait for and its Tasks list; the builder's Review,
  Scope, Work and Hand over tabs on a submitted request, with Approve
  waiting for the checklist and the owner's yes; and the Tasks tabs of a
  system and a person.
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

  setup %{conn: conn} do
    tenant = create_tenant()
    admin = create_user(%{current_tenant_id: tenant.id})
    {:ok, erp} = Systems.create(tenant.id, admin, %{key: "erp", name: "ERP"})
    {:ok, types} = Types.list(tenant.id, admin)
    type = Enum.find(types, &(&1.default_key == "new_integration"))

    {:ok, request} =
      Ash.create(Alternera.Intakes.Intake, %{intake_type_id: type.id, title: "Orders to the ERP"},
        action: :start,
        actor: admin,
        tenant: tenant.id
      )

    {:ok, request} =
      Submissions.save(request, admin, %{systems: [%{"id" => erp.id, "role" => "receives"}]})

    {:ok, request} =
      request
      |> Ash.Changeset.for_update(:plan, %{}, authorize?: false)
      |> Ash.Changeset.force_change_attribute(:status, :submitted)
      # Submitted is version 1, as a real submit makes it.
      |> Ash.Changeset.force_change_attribute(:version, 1)
      |> Ash.Changeset.force_change_attribute(:decision_version, 1)
      |> Ash.update(authorize?: false)

    {:ok, sam} = People.create(tenant.id, admin, %{name: "Sam Cole"})
    {:ok, _} = People.set_part(sam, erp, admin, :decides)

    %{
      conn: log_in_user(conn, admin),
      tenant: tenant,
      admin: admin,
      erp: erp,
      request: request,
      sam: sam
    }
  end

  test "Work groups the requests by who they wait for, and lists the tasks", ctx do
    {:ok, _} =
      Tasks.add(ctx.tenant.id, ctx.admin, %{
        title: "Map the fields",
        intake_id: ctx.request.id,
        assignee_user_id: ctx.admin.id
      })

    {:ok, _} =
      Tasks.add(ctx.tenant.id, ctx.admin, %{
        title: "Get a key",
        intake_id: ctx.request.id,
        assignee_person_id: ctx.sam.id
      })

    {:ok, view, _html} = live(ctx.conn, "/work?whose=everyone")
    assert view |> element("#work-requests") |> render() =~ "Waiting for you"
    assert has_element?(view, "#request-row-#{ctx.request.id}")

    {:ok, view, _html} = live(ctx.conn, "/work?list=tasks&whose=everyone")
    table = view |> element("#work-tasks-table") |> render()
    assert table =~ "Yours"
    assert table =~ "Other people&#39;s"
    assert table =~ "Request: Orders to the ERP"

    [mine] =
      for {:ok, tasks} <- [Tasks.list(ctx.tenant.id, ctx.admin, %{})],
          t <- tasks,
          t.title == "Map the fields",
          do: t

    view |> element("#done-#{mine.id}") |> render_click()
    view |> form("#finish-#{mine.id}", %{"task" => mine.id, "minutes" => "20"}) |> render_submit()
    {:ok, mine} = Tasks.get(ctx.tenant.id, ctx.admin, mine.id)
    assert mine.state == :done
    assert Tasks.person_minutes(mine) == 20

    [theirs] =
      for {:ok, tasks} <- [Tasks.list(ctx.tenant.id, ctx.admin, %{})],
          t <- tasks,
          t.title == "Get a key",
          do: t

    view |> element("#remind-#{theirs.id}") |> render_click()
    {:ok, messages} = Threads.messages(ctx.tenant.id, ctx.admin, {:person, ctx.sam.id})
    assert Enum.any?(messages, &(&1.body =~ "Get a key"))
  end

  test "a task is added from the Work tab of a request", ctx do
    {:ok, view, _html} = live(ctx.conn, "/requests/#{ctx.request.id}?tab=work")
    view |> element("#request-tasks-add") |> render_click()

    view
    |> form("#request-tasks-add-form", %{
      "task" => %{"title" => "Draft the pipeline", "who" => "assistant"}
    })
    |> render_submit()

    assert {:ok, [%{title: "Draft the pipeline", for_assistant: true}]} =
             Tasks.list(ctx.tenant.id, ctx.admin, %{intake_id: ctx.request.id})
  end

  test "Approve waits for the review, the estimate and the owner's yes", ctx do
    {:ok, view, _html} = live(ctx.conn, "/requests/#{ctx.request.id}")
    assert has_element?(view, "#request-review")
    assert has_element?(view, "#request-approve[disabled]")
    assert has_element?(view, "#owner-#{ctx.erp.id}")

    for section <- ~w(request systems technical files) do
      view |> element("#review-#{section}-ok") |> render_click()
    end

    assert view |> element("#review-request-state") |> render() =~ "Looks right"

    view |> element("#review-files-ask-open") |> render_click()

    view
    |> form("#review-files-ask", %{
      "section" => "files",
      "question" => "Is there an example order?"
    })
    |> render_submit()

    assert view |> element("#review-files-state") |> render() =~ "Asked"
    view |> element("#review-files-ok") |> render_click()

    {:ok, _} = Submissions.plan(ctx.request, ctx.admin, %{flows: [%{"name" => "Order to ERP"}]})
    {:ok, view, _html} = live(ctx.conn, "/requests/#{ctx.request.id}?tab=scope")
    render_click(view, "estimate", %{"field" => "agent", "value" => "240"})
    assert has_element?(view, "#check-estimate[data-ok]")
    assert has_element?(view, "#request-approve[disabled]")

    view
    |> form("#record-yes-#{ctx.erp.id}", %{"system" => ctx.erp.id, "note" => "On the phone"})
    |> render_submit()

    refute has_element?(view, "#request-approve[disabled]")

    view |> element("#request-approve") |> render_click()
    {:ok, request} = Submissions.get(ctx.tenant.id, ctx.admin, ctx.request.id)
    assert request.status == :approved
    assert has_element?(view, "#request-start-building")
  end

  test "approving without the yes keeps the reason and tells the owner", ctx do
    {:ok, view, _html} = live(ctx.conn, "/requests/#{ctx.request.id}")
    view |> element("#open-waive") |> render_click()
    view |> form("#waive-yes", %{"reason" => "Sam is away; it only reads."}) |> render_submit()

    {:ok, request} = Submissions.get(ctx.tenant.id, ctx.admin, ctx.request.id)
    assert request.status == :approved
    assert request.yes_waived["reason"] =~ "only reads"
    {:ok, messages} = Threads.messages(ctx.tenant.id, ctx.admin, {:person, ctx.sam.id})
    assert Enum.any?(messages, &(&1.body =~ "without your yes"))
  end

  test "Hand over posts the message and marks the request built as of its version", ctx do
    {:ok, request} =
      Submissions.plan(ctx.request, ctx.admin, %{yeses: %{ctx.erp.id => %{"by" => "Admin"}}})

    {:ok, _} = Submissions.transition(request, ctx.admin, :approved)

    {:ok, view, _html} = live(ctx.conn, "/requests/#{ctx.request.id}?tab=handover")

    view
    |> form("#handover-form", %{"message" => "It runs. Orders arrive within seconds."})
    |> render_submit()

    {:ok, request} = Submissions.get(ctx.tenant.id, ctx.admin, ctx.request.id)
    assert request.status == :built
    assert request.built_version == 1
    assert has_element?(view, "#handover-done")
    {:ok, messages} = Threads.messages(ctx.tenant.id, ctx.admin, {:intake, ctx.request.id})
    assert Enum.any?(messages, &(&1.body =~ "It runs."))
  end

  test "a system and a person show their tasks", ctx do
    {:ok, _} =
      Tasks.add(ctx.tenant.id, ctx.admin, %{
        title: "Renew the certificate",
        system_id: ctx.erp.id,
        assignee_person_id: ctx.sam.id
      })

    {:ok, view, _html} = live(ctx.conn, "/systems/erp?tab=tasks")
    assert view |> element("#system-task-list-table") |> render() =~ "Renew the certificate"

    {:ok, view, _html} = live(ctx.conn, "/people/#{ctx.sam.id}?tab=tasks")
    assert view |> element("#person-task-list-table") |> render() =~ "Renew the certificate"
  end
end
