defmodule AlterneraWeb.WorkTasksLiveTest do
  @moduledoc """
  The work after a request (plan 072 phase 5): the Work page's Requests
  grouped by who they wait for and its Tasks list; the builder's Check request
  (the sections the request says something in), Work and Plan (the
  estimate and what was agreed) tabs on a submitted request and the build from the
  Next step card, with Approve
  waiting for the checklist and the owner's yes; and the Tasks tabs of a
  system and a person.
  """

  use AlterneraWeb.ConnCase, async: true

  require Ash.Query

  import Phoenix.LiveViewTest
  import Alternera.SpecsFixtures, only: [planned!: 2]
  import Alternera.TestHelpers

  alias Alternera.Conversations.Threads
  alias Alternera.Intakes.Plan
  alias Alternera.Intakes.ScenarioChanges
  alias Alternera.Intakes.Submissions
  alias Alternera.Intakes.Types
  alias Alternera.Intakes.Versions
  alias Alternera.Landscape.People
  alias Alternera.Landscape.Systems
  alias Alternera.Work.Tasks
  alias AlterneraWeb.RequestLive.Builder

  setup %{conn: conn} do
    tenant = create_tenant()
    admin = create_user(%{current_tenant_id: tenant.id})
    {:ok, erp} = Systems.create(tenant.id, admin, %{key: "erp", name: "ERP"})
    {:ok, types} = Types.list(tenant.id, admin)
    type = Enum.find(types, &(&1.default_key == "new_integration"))

    # Asked for by someone else than the one who builds it: a request its
    # requester builds has nothing to check and no confirmation.
    asker = member!(tenant, "log_viewer", "Ada Asker")

    {:ok, request} =
      Ash.create(Alternera.Intakes.Intake, %{intake_type_id: type.id, title: "Orders to the ERP"},
        action: :start,
        actor: asker,
        tenant: tenant.id
      )

    {:ok, request} =
      Submissions.save(request, asker, %{systems: [%{"id" => erp.id, "role" => "receives"}]})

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
      sam: sam,
      asker: asker
    }
  end

  defp member!(tenant, role, name) do
    user = create_user(%{name: name})
    create_membership(user, tenant, role)

    Ash.update!(user, %{current_tenant_id: tenant.id},
      action: :set_current_tenant,
      authorize?: false
    )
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

  test "a draft shows its tasks once it has any", ctx do
    {:ok, draft} =
      ctx.request
      |> Ash.Changeset.for_update(:plan, %{}, authorize?: false)
      |> Ash.Changeset.force_change_attribute(:status, :draft)
      |> Ash.update(authorize?: false)

    {:ok, view, _html} = live(ctx.conn, "/requests/#{draft.id}?tab=work")
    refute has_element?(view, "#request-work")

    {:ok, _} =
      Tasks.add(ctx.tenant.id, ctx.admin, %{title: "Map the fields", intake_id: draft.id})

    {:ok, view, _html} = live(ctx.conn, "/requests/#{draft.id}?tab=work")
    assert has_element?(view, "#request-work")
    assert render(view) =~ "Map the fields"

    # When the last task goes, so does Tasks.
    {:ok, [task]} = Tasks.list(ctx.tenant.id, ctx.admin, %{intake_id: draft.id})
    :ok = Tasks.delete(task, ctx.admin)
    send(view.pid, {:tasks_changed, {:intake, draft.id}})
    assert_patch(view)
    refute has_element?(view, "#request-work")
  end

  test "a task opens on its own page, where its details are kept and it is talked about",
       ctx do
    {:ok, other} =
      Tasks.add(ctx.tenant.id, ctx.admin, %{title: "Open the firewall", intake_id: ctx.request.id})

    {:ok, task} =
      Tasks.add(ctx.tenant.id, ctx.admin, %{
        title: "Get a key",
        intake_id: ctx.request.id,
        assignee_person_id: ctx.sam.id
      })

    {:ok, view, _html} = live(ctx.conn, "/requests/#{ctx.request.id}?tab=work")
    assert has_element?(view, "#request-rail")

    # Opening a task is a step in the browser's history: it is in the address.
    view |> element("#open-#{task.id}") |> render_click()
    assert_patch(view, "/requests/#{ctx.request.id}?tab=work&task=#{task.id}")
    assert has_element?(view, "#request-tasks-task-title", "Get a key")
    # The task takes the right-hand column's width.
    refute has_element?(view, "#request-rail")

    # Back to the list (the address without the task) closes it, and
    # Forward opens it again.
    render_patch(view, "/requests/#{ctx.request.id}?tab=work")
    refute has_element?(view, "#request-tasks-task-title")
    assert has_element?(view, "#request-rail")
    render_patch(view, "/requests/#{ctx.request.id}?tab=work&task=#{task.id}")
    assert has_element?(view, "#request-tasks-task-title", "Get a key")

    # All tasks takes the task out of the address.
    view |> element("#request-tasks-task-back") |> render_click()
    assert_patch(view, "/requests/#{ctx.request.id}?tab=work")
    refute has_element?(view, "#request-tasks-task-title")
    view |> element("#open-#{task.id}") |> render_click()
    assert_patch(view, "/requests/#{ctx.request.id}?tab=work&task=#{task.id}")

    view
    |> form("#request-tasks-task-add-step", %{step: %{text: "A test key works"}})
    |> render_submit()

    view |> element("#request-tasks-task-step-0-box") |> render_click()
    assert has_element?(view, "#request-tasks-task-steps", "1 of 1")

    view
    |> form("#request-tasks-task-properties-form", %{
      task: %{priority: "high", estimate: "1 h 30"}
    })
    |> render_change()

    view
    |> form("#request-tasks-task-add-wait", %{wait: %{id: other.id}})
    |> render_change()

    assert has_element?(view, "#request-tasks-task-waits-on", "Open the firewall")

    view
    |> form("#request-tasks-task-comment", %{comment: %{text: "Ask Sam for the test tenant."}})
    |> render_submit()

    assert has_element?(view, "#request-tasks-task-activity", "Ask Sam for the test tenant.")

    {:ok, task} = Tasks.get(ctx.tenant.id, ctx.admin, task.id)
    assert task.priority == :high
    assert task.estimate_minutes == 90
    assert task.steps == [%{"text" => "A test key works", "done" => true}]
    assert task.waits_on_ids == [other.id]

    # The comment is in the request's conversation, marked with the task.
    assert has_element?(view, "#request-tasks-task-activity-where", "request's conversation")
    {:ok, messages} = Threads.messages(ctx.tenant.id, ctx.admin, {:intake, ctx.request.id})
    comment = Enum.find(messages, &(&1.task_id == task.id))
    assert comment.body == "Ask Sam for the test tenant."

    view
    |> form("#reply-form-#{comment.id}", %{comment: %{text: "Done, since Monday."}})
    |> render_submit()

    assert has_element?(
             view,
             "#task-entry-#{comment.id} [data-kind=reply]",
             "Done, since Monday."
           )

    # The conversation shows each one on the task, the reply as a reply.
    {:ok, conversation, _html} =
      live(ctx.conn, "/requests/#{ctx.request.id}?tab=conversation")

    assert has_element?(conversation, "#message-task-#{comment.id}", "On task: Get a key")
    {:ok, messages} = Threads.messages(ctx.tenant.id, ctx.admin, {:intake, ctx.request.id})
    reply = Enum.find(messages, &(&1.reply_to_id == comment.id))
    assert has_element?(conversation, "#message-reply-#{reply.id}", "Reply to")

    # Its "On task" opens the task on the request's Tasks section.
    {:ok, opened, _html} =
      live(ctx.conn, "/requests/#{ctx.request.id}?tab=work&task=#{task.id}")

    assert has_element?(opened, "#request-tasks-task-title", "Get a key")

    # An estimate that cannot be read says so and keeps the one before.
    view
    |> form("#request-tasks-task-properties-form", %{task: %{estimate: "soon"}})
    |> render_change()

    assert has_element?(view, "#request-tasks-error", "estimate")
    assert {:ok, %{estimate_minutes: 90}} = Tasks.get(ctx.tenant.id, ctx.admin, task.id)

    view |> element("#request-tasks-task-back") |> render_click()
    assert has_element?(view, "#request-rail")
    assert has_element?(view, "#open-#{task.id}")
  end

  test "a click on a task's result under its title opens the task", ctx do
    {:ok, task} =
      Tasks.add(ctx.tenant.id, ctx.admin, %{title: "Get a key", intake_id: ctx.request.id})

    {:ok, _} = Tasks.set_state(task, ctx.admin, :done, "Made the key.")

    {:ok, view, _html} = live(ctx.conn, "/requests/#{ctx.request.id}?tab=work")
    view |> element("#result-#{task.id}", "Made the key.") |> render_click()
    assert has_element?(view, "#request-tasks-task-title", "Get a key")
  end

  test "a task's notes and result are Markdown: shown rendered, the notes a form field",
       ctx do
    {:ok, task} =
      Tasks.add(ctx.tenant.id, ctx.admin, %{title: "Get a key", intake_id: ctx.request.id})

    {:ok, view, _html} = live(ctx.conn, "/requests/#{ctx.request.id}?tab=work&task=#{task.id}")
    notes = "#request-tasks-task-notes-#{task.id}"

    # Empty: the box that starts the writing, and the editor's textarea
    # is the form's field.
    assert has_element?(view, "#{notes}[phx-hook=ProseEdit] #{notes}-empty")
    assert has_element?(view, "#{notes}-editor textarea[name='task[notes]']")

    view
    |> form("#request-tasks-task-text-form", %{
      task: %{
        title: "Get a key",
        notes: "Ask **Sam**:\n\n- the test tenant\n- [the wiki](https://wiki.example)"
      }
    })
    |> render_change()

    assert {:ok, %{notes: "Ask **Sam**:" <> _}} = Tasks.get(ctx.tenant.id, ctx.admin, task.id)
    assert has_element?(view, "#{notes}-shown strong", "Sam")
    assert has_element?(view, "#{notes}-shown li", "the test tenant")
    assert has_element?(view, ~s(#{notes}-shown a[href="https://wiki.example"][target=_blank]))
    assert has_element?(view, "#{notes}[data-markdown*='**Sam**']")

    {:ok, _} =
      Tasks.set_state(
        task,
        ctx.admin,
        :done,
        "Made the key.\n\n| Env | Key |\n|---|---|\n| test | `k1` |"
      )

    {:ok, view, _html} = live(ctx.conn, "/requests/#{ctx.request.id}?tab=work&task=#{task.id}")
    assert has_element?(view, "#request-tasks-task-result-text.alternera-md td code", "k1")

    # It says whose report it is and when it was written, and offers no editor.
    assert has_element?(view, "#request-tasks-task-result", "The assistant's report")

    assert has_element?(
             view,
             "#request-tasks-task-result-by",
             "Written when it finished the task"
           )

    refute has_element?(view, "#request-tasks-task-result textarea")
  end

  test "comments and replies are written in Markdown and shown rendered", ctx do
    {:ok, task} =
      Tasks.add(ctx.tenant.id, ctx.admin, %{title: "Get a key", intake_id: ctx.request.id})

    {:ok, view, _html} = live(ctx.conn, "/requests/#{ctx.request.id}?tab=work&task=#{task.id}")
    assert has_element?(view, "#request-tasks-task-comment-body[data-composer]")

    view
    |> form("#request-tasks-task-comment", %{comment: %{text: "Use the **test** tenant."}})
    |> render_submit()

    assert_push_event(view, "prose-reset", %{id: "request-tasks-task-comment-body"})
    assert has_element?(view, "#request-tasks-task-activity .alternera-md strong", "test")

    {:ok, messages} = Threads.messages(ctx.tenant.id, ctx.admin, {:intake, ctx.request.id})
    comment = Enum.find(messages, &(&1.task_id == task.id))
    assert has_element?(view, "#reply-body-#{comment.id}[data-composer]")

    view
    |> form("#reply-form-#{comment.id}", %{comment: %{text: "- done\n- *checked*"}})
    |> render_submit()

    reply_box = "reply-body-#{comment.id}"
    assert_push_event(view, "prose-reset", %{id: ^reply_box})
    assert has_element?(view, "#task-entry-#{comment.id} [data-kind=reply] li em", "checked")
  end

  test "a task is added from the Work tab of a request", ctx do
    {:ok, view, _html} = live(ctx.conn, "/requests/#{ctx.request.id}?tab=work")
    view |> element("#request-tasks-add") |> render_click()
    assert has_element?(view, "#request-tasks-notes[data-composer] textarea[name='task[notes]']")

    view
    |> form("#request-tasks-add-form", %{
      "task" => %{"title" => "Draft the pipeline", "who" => "assistant", "notes" => "**Soon**"}
    })
    |> render_submit()

    assert {:ok, [%{title: "Draft the pipeline", for_assistant: true, notes: "**Soon**"}]} =
             Tasks.list(ctx.tenant.id, ctx.admin, %{intake_id: ctx.request.id})
  end

  test "a task to bring the request up to a version says which version", ctx do
    {:ok, task} =
      Ash.create(
        Alternera.Work.Task,
        %{title: "Bring it up to date", intake_id: ctx.request.id, request_version: 3},
        action: :add,
        actor: Alternera.SystemActor.new(),
        tenant: ctx.tenant.id
      )

    {:ok, view, _html} = live(ctx.conn, "/requests/#{ctx.request.id}?tab=work")
    assert view |> element("#version-#{task.id}") |> render() =~ "For version 3"

    {:ok, view, _html} =
      live(ctx.conn, "/requests/#{ctx.request.id}?tab=work&task=#{task.id}")

    assert has_element?(view, "[id$='-task-version']", "For version 3")
  end

  test "a task opened on the Tasks tab links to its request; on the request it does not", ctx do
    {:ok, task} =
      Ash.create(
        Alternera.Work.Task,
        %{title: "Ask the ERP team", intake_id: ctx.request.id},
        action: :add,
        actor: Alternera.SystemActor.new(),
        tenant: ctx.tenant.id
      )

    link = "[id$='-comes-from'][href^='/requests/#{ctx.request.id}']"
    {:ok, view, _html} = live(ctx.conn, "/work?list=tasks&task=#{task.id}")
    assert has_element?(view, link, "Request: ")

    # `tasks`, the section's name, opens it as `work` does.
    {:ok, view, _html} = live(ctx.conn, "/requests/#{ctx.request.id}?tab=tasks&task=#{task.id}")
    assert has_element?(view, "[id$='-task-head-actions']")
    refute has_element?(view, "[id$='-comes-from']")
  end

  test "Work's Tasks tab has New task, which opens the task form", ctx do
    {:ok, view, _html} = live(ctx.conn, "/work?list=tasks")
    refute has_element?(view, "#new-request")
    refute has_element?(view, "#work-tasks-add-form")

    view |> element("#new-task") |> render_click()
    assert has_element?(view, "#work-tasks-add-form")
    # Its title takes the focus when it opens, which scrolls it into view
    # below a long list.
    assert view |> element("#work-tasks-title") |> render() =~
             ~s(phx-mounted="[[&quot;focus&quot;)

    {:ok, requests, _html} = live(ctx.conn, "/work")
    assert has_element?(requests, "#new-request")
    refute has_element?(requests, "#new-task")
  end

  test "Approve waits for the sections checked, the flows and the owner's yes, not for an estimate",
       ctx do
    {:ok, view, _html} = live(ctx.conn, "/requests/#{ctx.request.id}?tab=check")
    assert has_element?(view, "#request-check")
    assert has_element?(view, "#request-step-check[aria-current=step]", "0 of 2 sections checked")
    assert has_element?(view, "#request-step-approve:not([data-done])")
    refute has_element?(view, "#request-approve")
    assert has_element?(view, "#owner-#{ctx.erp.id}")

    # An estimate is optional: no line for it, and nothing about it in the
    # Next step card.
    refute has_element?(view, "#request-step-estimate")
    refute has_element?(view, "#request-estimate-chip")

    # A line not done yet goes to where it is done: the first section not
    # checked on Check request, the flows on Landscape.
    view |> element("#request-step-flows-go") |> render_click()
    assert assert_patch(view) =~ "tab=systems"
    assert_push_event(view, "request:scroll_to", %{id: "request-flows"})
    assert has_element?(view, "#request-flows")
    view |> element("#request-next-check") |> render_click()
    assert assert_patch(view) =~ "tab=check"
    assert_push_event(view, "request:scroll_to", %{id: "check-request"})

    # The request names a system and nothing else: those two are asked about.
    for section <- ~w(request systems) do
      view |> element("#check-#{section}-ok") |> render_click()
    end

    assert view |> element("#check-request-state") |> render() =~ "Looks right"
    assert has_element?(view, "#request-step-check[data-done]")

    view |> element("#check-systems-ask-open") |> render_click()

    view
    |> form("#check-systems-ask", %{
      "section" => "systems",
      "question" => "Is there a test ERP?"
    })
    |> render_submit()

    assert view |> element("#check-systems-state") |> render() =~ "Asked"
    assert has_element?(view, "#request-step-check-text", "1 of 2 sections checked")
    view |> element("#check-systems-ok") |> render_click()
    assert has_element?(view, "#request-step-check[data-done]")

    {:ok, _} = Submissions.plan(ctx.request, ctx.admin, %{flows: [%{"name" => "Order to ERP"}]})
    {:ok, view, _html} = live(ctx.conn, "/requests/#{ctx.request.id}?tab=check")
    assert has_element?(view, "#request-step-flows[data-done]")
    refute has_element?(view, "#request-approve")

    view
    |> form("#record-yes-#{ctx.erp.id}", %{"system" => ctx.erp.id, "note" => "On the phone"})
    |> render_submit()

    view |> element("#request-approve:not([disabled])") |> render_click()
    {:ok, request} = Submissions.get(ctx.tenant.id, ctx.admin, ctx.request.id)
    assert request.status == :approved
    assert has_element?(view, "#request-start-building")
  end

  test "there is no Scope tab: its address opens Landscape; Check request holds only its sections",
       ctx do
    {:ok, view, _html} = live(ctx.conn, "/requests/#{ctx.request.id}?tab=scope")
    assert has_element?(view, "#request-tabs button[aria-current=page]", "Landscape")
    refute has_element?(view, "#request-tabs button[phx-value-tab=scope]")
    refute has_element?(view, "#request-scope")
    assert has_element?(view, "#request-flows")

    {:ok, view, _html} = live(ctx.conn, "/requests/#{ctx.request.id}?tab=check")
    assert has_element?(view, "#request-check #check-request")
    refute has_element?(view, "#request-estimate")
    refute has_element?(view, "#scope-decisions-section")
  end

  test "Plan is the builder's: the analysis and the plan are kept there, and nobody else opens it",
       ctx do
    {:ok, view, _html} = live(ctx.conn, "/requests/#{ctx.request.id}?tab=plan")
    assert has_element?(view, "#request-tabs button[aria-current=page]", "Plan")
    assert has_element?(view, "#request-plan #request-estimate")
    assert has_element?(view, "#request-plan #scope-decisions-heading", "The plan")
    assert has_element?(view, "#scope-decisions", "What changes where")

    render_hook(view, "inline_save", %{"field" => "decisions", "value" => "Orders go nightly."})

    {:ok, request} = Submissions.get(ctx.tenant.id, ctx.admin, ctx.request.id)
    assert request.decisions == "Orders go nightly."
    assert has_element?(view, "#scope-decisions", "Orders go nightly.")

    render_hook(view, "inline_save", %{"field" => "analysis", "value" => "Typed by hand."})
    assert has_element?(view, "#request-analysis", "Typed by hand.")

    # The requester, who does not build it, lands on Landscape as for Check request.
    conn = log_in_user(build_conn(), ctx.asker)

    # "review" was the tab's key once: it is no tab now.
    for tab <- ~w(plan check review) do
      {:ok, theirs, _html} = live(conn, "/requests/#{ctx.request.id}?tab=#{tab}")
      assert has_element?(theirs, "#request-tabs button[aria-current=page]", "Landscape")
      refute has_element?(theirs, "#request-tabs button[phx-value-tab=#{tab}]")
      refute has_element?(theirs, "#request-plan")
    end
  end

  test "while the plan waits for its review it stands first, with its tasks and one blue button",
       ctx do
    ctx.request |> Ecto.Changeset.change(status: :in_progress) |> Alternera.Repo.update!()
    long = String.duplicate("What the traffic shows. ", 40)

    {:ok, _} =
      Submissions.plan(ctx.request, ctx.admin, %{analysis: long, decisions: "Send them."})

    {:ok, _} =
      Tasks.add(ctx.tenant.id, ctx.admin, %{
        title: "Map the fields",
        intake_id: ctx.request.id,
        for_assistant: true
      })

    # Elsewhere the card leads to the plan; there, its button is the review.
    {:ok, view, _html} = live(ctx.conn, "/requests/#{ctx.request.id}?tab=work")
    view |> element("#request-next-plan.alternera-btn-primary", "Open the plan") |> render_click()
    refute has_element?(view, "#request-next-plan")
    assert has_element?(view, "#request-plan-task-list li", "Map the fields")
    assert has_element?(view, "#request-plan-task-list li", "The assistant")
    assert has_element?(view, "#request-changed-plan ~ #request-changed-analysis")
    assert has_element?(view, "#request-changed-analysis ~ #request-changed-estimate")
    refute has_element?(view, "#request-analysis-fold[open]")
    assert has_element?(view, "#request-plan-right.alternera-btn-secondary")

    view
    |> element("#request-next-plan-right.alternera-btn-primary", "The plan looks right")
    |> render_click()

    assert has_element?(view, "#request-plan-review", "Reviewed by")
    refute has_element?(view, "#request-plan-task-list")
    {:ok, view, _html} = live(ctx.conn, "/requests/#{ctx.request.id}?tab=plan")
    assert has_element?(view, "#request-analysis-fold[open]")
  end

  test "a person reviews the plan and its tasks together, on the page, and only who builds it",
       ctx do
    request =
      ctx.request |> Ecto.Changeset.change(status: :approved) |> Alternera.Repo.update!()

    {:ok, _} =
      Submissions.plan(request, ctx.admin, %{analysis: "By hand.", decisions: "Send them."})

    {:ok, view, _html} = live(ctx.conn, "/requests/#{ctx.request.id}?tab=plan")

    # A person's word on it, refused when the text is not the one they read.
    render_click(view, "plan_right", %{"seen" => "older"})
    assert has_element?(view, "#request-plan-right")
    view |> element("#request-plan-right", "The plan looks right") |> render_click()
    assert has_element?(view, "#request-plan-review", "Reviewed by")
    refute has_element?(view, "#request-plan-right")

    # A task added since: read again. That none are needed is said on the card.
    {:ok, _} =
      Tasks.add(ctx.tenant.id, ctx.admin, %{title: "Map the fields", intake_id: ctx.request.id})

    {:ok, view, _html} = live(ctx.conn, "/requests/#{ctx.request.id}?tab=plan")
    assert has_element?(view, "#request-plan-tasks", "1 task")
    assert has_element?(view, "#request-plan-right")
    render_click(view, "no_tasks", %{})
    {:ok, request} = Submissions.get(ctx.tenant.id, ctx.admin, ctx.request.id)
    assert %{"tasks" => %{"state" => "none"}} = request.section_checks

    # The events write nothing for who does not build it.
    {:ok, theirs, _html} =
      live(log_in_user(build_conn(), ctx.asker), "/requests/#{ctx.request.id}")

    {:ok, tasks} = Tasks.list(ctx.tenant.id, ctx.admin, %{intake_id: ctx.request.id})

    for {event, params} <- [
          {"plan_right", %{"seen" => Plan.seen(request, tasks)}},
          {"inline_save", %{"field" => "analysis", "value" => "Theirs"}}
        ],
        do: render_click(theirs, event, params)

    {:ok, after_them} = Submissions.get(ctx.tenant.id, ctx.admin, ctx.request.id)
    assert after_them.analysis == "By hand."
    refute Plan.reviewed?(after_them, tasks)
  end

  test "the builder gives the estimate on Plan; everyone sees it as a chip, and each change is kept",
       ctx do
    {:ok, view, _html} = live(ctx.conn, "/requests/#{ctx.request.id}?tab=plan")

    # Optional: asked for nowhere else, and no chip until it is given.
    assert has_element?(view, "#request-estimate #estimate-lede", "Optional.")
    assert has_element?(view, "#estimate-give", "Save estimate")
    refute has_element?(view, "#request-estimate-chip")
    refute has_element?(view, "#request-step-estimate")
    refute has_element?(view, "#estimate-change")

    view
    |> form("#estimate-form", %{"estimate" => %{"until" => "", "agent" => ""}})
    |> render_submit()

    assert has_element?(view, "#estimate-error", "at least one")

    # Text that is no length is refused under its field.
    view |> form("#estimate-form", %{"estimate" => %{"agent" => "soon"}}) |> render_submit()
    assert has_element?(view, "#estimate-agent-note", "Write a length")

    view
    |> form("#estimate-form", %{
      "estimate" => %{"until" => "5 working days", "agent" => "4 hours", "people" => "3 hours"}
    })
    |> render_submit()

    {:ok, request} = Submissions.get(ctx.tenant.id, ctx.admin, ctx.request.id)

    assert %{"until" => "5 working days", "agent" => 240, "people" => 180} = request.estimate
    assert [%{kind: :estimated}] = Enum.filter(request.events, &(&1.kind == :estimated))
    # An estimate asks nobody for a yes and makes no version.
    assert request.version == 1 and request.decision_version == 1

    refute has_element?(view, "#estimate-form")
    assert has_element?(view, "#request-estimate-chip", "In production in 5 working days")
    assert has_element?(view, "#request-estimate-by", "estimated it on")
    assert has_element?(view, "#request-estimate-values", "4 hours")

    # Changed in place; the same again records nothing.
    view |> element("#estimate-change") |> render_click()
    assert has_element?(view, "#estimate-until[value='5 working days']")
    view |> element("#estimate-cancel") |> render_click()
    refute has_element?(view, "#estimate-form")

    view |> element("#estimate-change") |> render_click()

    view
    |> form("#estimate-form", %{"estimate" => %{"until" => "5 working days"}})
    |> render_submit()

    {:ok, request} = Submissions.get(ctx.tenant.id, ctx.admin, ctx.request.id)
    refute Enum.any?(request.events, &(&1.kind == :estimate_changed))

    view |> element("#estimate-change") |> render_click()

    view
    |> form("#estimate-form", %{"estimate" => %{"until" => "8 working days"}})
    |> render_submit()

    assert has_element?(
             view,
             "#request-estimate-chip",
             "In production in 8 working days · changed"
           )

    assert has_element?(view, "#request-estimate-changed")

    # The chip opens the history at the estimate's newest line.
    {:ok, request} = Submissions.get(ctx.tenant.id, ctx.admin, ctx.request.id)
    [changed] = Enum.filter(request.events, &(&1.kind == :estimate_changed))
    view |> element("#request-estimate-chip-go") |> render_click()
    assert assert_patch(view) =~ "tab=result"
    assert_push_event(view, "request:scroll_to", %{id: "request-event-" <> _})

    assert has_element?(
             view,
             "#request-event-#{changed.id}",
             "changed the estimate: in production in 8 working days (was 5 working days)"
           )

    assert has_element?(
             view,
             "#request-history",
             "estimated: in production in 5 working days, 4 hours of agent time, 3 hours of people's time"
           )

    # The requester reads it and changes nothing.
    {:ok, theirs, _html} =
      live(log_in_user(build_conn(), ctx.asker), "/requests/#{ctx.request.id}")

    assert has_element?(theirs, "#request-estimate-chip", "In production in 8 working days")

    assert has_element?(
             theirs,
             "#request-estimate-chip-go[title*='8 working days, 4 hours of agent time']"
           )

    refute has_element?(theirs, "#request-estimate")
    refute has_element?(theirs, "#request-step-estimate")
    refute has_element?(theirs, "#estimate-change")
  end

  test "someone who asked for the request and builds it has nothing to check off", ctx do
    {:ok, mine} =
      Ash.create(
        Alternera.Intakes.Intake,
        %{intake_type_id: ctx.request.intake_type_id, title: "My own"},
        action: :start,
        actor: ctx.admin,
        tenant: ctx.tenant.id
      )

    {:ok, mine} =
      mine
      |> Ash.Changeset.for_update(:plan, %{}, authorize?: false)
      |> Ash.Changeset.force_change_attribute(:status, :submitted)
      |> Ash.Changeset.force_change_attribute(:version, 1)
      |> Ash.Changeset.force_change_attribute(:decision_version, 1)
      |> Ash.Changeset.force_change_attribute(:systems, [
        %{"id" => ctx.erp.id, "role" => "receives"}
      ])
      |> Ash.update(authorize?: false)

    {:ok, view, _html} = live(ctx.conn, "/requests/#{mine.id}?tab=check")

    assert has_element?(view, "#request-check-self", "You asked for this yourself")
    refute has_element?(view, "#request-check [id^=check-]")
    refute has_element?(view, "#request-check-left-out")
    refute has_element?(view, "#scope-decisions-section")
    refute has_element?(view, "#request-step-check")
    refute has_element?(view, "#request-step-estimate")
    assert has_element?(view, "#request-step-flows[aria-current=step]")
    refute view |> element("#request-tabs button[phx-value-tab=check]") |> render() =~ " of "

    # Given to someone else to build, it is checked as any other.
    builder = member!(ctx.tenant, "developer", "Bo Builder")
    {:ok, _} = Submissions.assign(mine, ctx.admin, builder.id)
    {:ok, view, _html} = live(ctx.conn, "/requests/#{mine.id}?tab=check")
    assert has_element?(view, "#check-request")
    assert has_element?(view, "#request-step-check[aria-current=step]")
  end

  test "the requester asks for an estimate before the build; the builder gives it and they accept it",
       ctx do
    # Asked for on What is asked, by the requester.
    asker_conn = log_in_user(build_conn(), ctx.asker)
    {:ok, theirs, _html} = live(asker_conn, "/requests/#{ctx.request.id}?tab=request")
    assert has_element?(theirs, "#request-estimate-wanted:not([checked])")
    assert has_element?(theirs, "#request-estimate-wanted-note", "you accept it before the build")
    refute has_element?(theirs, "#request-estimate-chip")

    theirs |> form("#request-estimate-wanted-form", %{"wanted" => "true"}) |> render_change()

    {:ok, request} = Submissions.get(ctx.tenant.id, ctx.admin, ctx.request.id)
    assert request.estimate_wanted
    assert has_element?(theirs, "#request-estimate-wanted[checked]")
    assert has_element?(theirs, "#request-estimate-chip", "Estimate asked for")
    assert has_element?(theirs, "#request-step-estimate[data-mine=false]", "Give an estimate")
    refute has_element?(theirs, "#estimate-open-plan")

    # The builder is sent to the plan, and approval waits for the requester.
    {:ok, view, _html} = live(ctx.conn, "/requests/#{request.id}")
    assert has_element?(view, "#request-step-estimate[data-mine=true]", "Give an estimate")
    assert has_element?(view, "#request-estimate-step", "Ada Asker asked for one")
    refute has_element?(view, "#request-approve")

    view |> element("#estimate-open-plan") |> render_click()
    assert assert_patch(view) =~ "tab=plan"
    assert_push_event(view, "request:scroll_to", %{id: "estimate-until"})

    assert has_element?(
             view,
             "#estimate-lede",
             "Ada Asker asked for an estimate before the build"
           )

    view
    |> form("#estimate-form", %{
      "estimate" => %{"until" => "5 working days", "agent" => "4 hours"}
    })
    |> render_submit()

    waits = "#request-step-estimate[data-mine=false]:not([data-done])"
    assert has_element?(view, waits, "Accept the estimate")
    assert has_element?(view, "#plan-estimate-waiting", "Waiting for Ada Asker")
    refute has_element?(view, "#estimate-accept")

    # The requester accepts it.
    {:ok, theirs, _html} = live(asker_conn, "/requests/#{request.id}")

    assert has_element?(
             theirs,
             "#request-step-estimate[aria-current=step]",
             "Accept the estimate"
           )

    assert has_element?(theirs, "#estimate-to-accept", "5 working days")
    assert has_element?(theirs, "#estimate-to-accept", "4 hours")
    refute has_element?(theirs, "#estimate-changed-since")
    theirs |> element("#estimate-accept") |> render_click()

    assert has_element?(theirs, "#request-step-estimate[data-done]")
    refute has_element?(theirs, "#estimate-accept")
    assert has_element?(theirs, "#request-estimate-chip", "· accepted")

    {:ok, request} = Submissions.get(ctx.tenant.id, ctx.admin, request.id)
    assert %{"name" => "Ada Asker"} = Submissions.estimate_accepted(request)
    assert Enum.any?(request.events, &(&1.kind == :estimate_accepted))

    {:ok, view, _html} = live(ctx.conn, "/requests/#{request.id}?tab=plan")
    assert has_element?(view, "#request-step-estimate[data-done]")
    assert has_element?(view, "#plan-estimate-accepted", "Ada Asker accepted the estimate on")

    # A change of the estimate asks the requester again.
    view |> element("#estimate-change") |> render_click()

    view
    |> form("#estimate-form", %{"estimate" => %{"until" => "8 working days"}})
    |> render_submit()

    assert has_element?(view, waits)
    assert has_element?(view, "#plan-estimate-waiting", "again")
    refute has_element?(view, "#request-estimate-chip", "· accepted")

    {:ok, theirs, _html} = live(asker_conn, "/requests/#{request.id}")
    assert has_element?(theirs, "#estimate-changed-since", "It changed since you accepted it.")
    theirs |> element("#estimate-accept") |> render_click()
    assert has_element?(theirs, "#request-step-estimate[data-done]")

    # A developer who neither asked nor builds it only reads who waits.
    developer = member!(ctx.tenant, "developer", "Dev Other")
    {:ok, request} = Submissions.assign(request, ctx.admin, ctx.admin.id)
    {:ok, request} = Submissions.plan(request, ctx.admin, %{estimate: %{"until" => "9 days"}})
    {:ok, others, _html} = live(log_in_user(build_conn(), developer), "/requests/#{request.id}")
    render_hook(others, "accept_estimate", %{})
    {:ok, request} = Submissions.get(ctx.tenant.id, ctx.admin, request.id)
    assert Submissions.estimate_accepted(request) == nil
  end

  test "a requester who can build accepts the estimate of the one who builds it", ctx do
    {:ok, type} = Types.get(ctx.tenant.id, ctx.admin, ctx.request.intake_type_id)
    dee = member!(ctx.tenant, "developer", "Dee Dev")

    {:ok, theirs} =
      Ash.create(
        Alternera.Intakes.Intake,
        %{intake_type_id: type.id, title: "Invoices", estimate_wanted: true},
        action: :start,
        actor: dee,
        tenant: ctx.tenant.id
      )

    {:ok, theirs} =
      theirs
      |> Ash.Changeset.for_update(:plan, %{}, authorize?: false)
      |> Ash.Changeset.force_change_attribute(:status, :submitted)
      |> Ash.Changeset.force_change_attribute(:version, 1)
      |> Ash.update(authorize?: false)

    {:ok, theirs} = Submissions.assign(theirs, ctx.admin, ctx.admin.id)
    {:ok, theirs} = Submissions.plan(theirs, ctx.admin, %{estimate: %{"until" => "5 days"}})

    # The requester builds too, but did not build this one: they accept.
    {:ok, view, _html} = live(log_in_user(build_conn(), dee), "/requests/#{theirs.id}")
    assert has_element?(view, "#request-step-estimate[data-mine=true]", "Accept the estimate")
    view |> element("#estimate-accept") |> render_click()
    assert has_element?(view, "#request-step-estimate[data-done]")
    {:ok, theirs} = Submissions.get(ctx.tenant.id, ctx.admin, theirs.id)
    assert %{"name" => "Dee Dev"} = Submissions.estimate_accepted(theirs)

    # The one who builds it waits, and has no button.
    {:ok, theirs} = Submissions.plan(theirs, ctx.admin, %{estimate: %{"until" => "6 days"}})
    {:ok, builders, _html} = live(ctx.conn, "/requests/#{theirs.id}")
    assert has_element?(builders, "#request-step-estimate[data-mine=false]")
    refute has_element?(builders, "#estimate-accept")
  end

  test "whoever asks and builds is asked for no estimate and accepts none", ctx do
    {:ok, type} = Types.get(ctx.tenant.id, ctx.admin, ctx.request.intake_type_id)

    {:ok, mine} =
      Ash.create(
        Alternera.Intakes.Intake,
        %{intake_type_id: type.id, title: "Invoices", estimate_wanted: true},
        action: :start,
        actor: ctx.admin,
        tenant: ctx.tenant.id
      )

    # A draft has no builder yet: it may still be given to someone else.
    {:ok, view, _html} = live(ctx.conn, "/requests/#{mine.id}?tab=request")
    assert has_element?(view, "#request-estimate-wanted[checked]")

    {:ok, mine} =
      mine
      |> Ash.Changeset.for_update(:plan, %{}, authorize?: false)
      |> Ash.Changeset.force_change_attribute(:status, :submitted)
      |> Ash.Changeset.force_change_attribute(:version, 1)
      |> Ash.Changeset.force_change_attribute(:decision_version, 1)
      |> Ash.update(authorize?: false)

    {:ok, view, _html} = live(ctx.conn, "/requests/#{mine.id}?tab=request")
    refute has_element?(view, "#request-estimate-wanted")
    refute has_element?(view, "#request-step-estimate")
    refute has_element?(view, "#request-estimate-chip")

    {:ok, view, _html} = live(ctx.conn, "/requests/#{mine.id}?tab=plan")
    assert has_element?(view, "#estimate-lede", "Optional.")
  end

  test "the requester confirms what someone else built; a later build is confirmed anew", ctx do
    {:ok, request} =
      Submissions.plan(ctx.request, ctx.admin, %{yeses: %{ctx.erp.id => %{"by" => "Admin"}}})

    {:ok, request} = Submissions.transition(request, ctx.admin, :approved)
    {:ok, request} = Submissions.transition(request, ctx.admin, :in_progress)

    {:ok, view, _html} = live(ctx.conn, "/requests/#{request.id}")
    refute has_element?(view, "#request-confirmation")

    {:ok, _built} = Submissions.transition(request, ctx.admin, :built)

    # A developer who did not ask waits for the requester.
    developer = member!(ctx.tenant, "developer", "Dev Other")
    {:ok, others, _html} = live(log_in_user(build_conn(), developer), "/requests/#{request.id}")

    assert has_element?(
             others,
             "#request-step-confirm[data-mine=false]",
             "The requester does this."
           )

    refute has_element?(others, "#request-confirm")
    render_hook(others, "confirm", %{})
    assert {:ok, %{confirmed: nil}} = Submissions.get(ctx.tenant.id, ctx.admin, request.id)

    {:ok, theirs, _html} = live(log_in_user(build_conn(), ctx.asker), "/requests/#{request.id}")
    assert has_element?(theirs, "#request-next-step #request-confirm", "Works as asked")
    theirs |> element("#request-confirm") |> render_click()

    assert has_element?(theirs, "#request-next-done", "Version 1 is built.")
    refute has_element?(theirs, "#request-confirm")

    {:ok, confirmed} = Submissions.get(ctx.tenant.id, ctx.admin, request.id)
    assert %{"name" => "Ada Asker", "version" => 1} = confirmed.confirmed
    assert confirmed.status == :built
    assert Enum.any?(confirmed.events, &(&1.kind == :confirmed))

    {:ok, others, _html} = live(log_in_user(build_conn(), developer), "/requests/#{request.id}")
    assert has_element?(others, "#request-next-done", "Nothing is left to do.")
  end

  test "Check request asks only about the sections the request says something in", ctx do
    {:ok, view, _html} = live(ctx.conn, "/requests/#{ctx.request.id}?tab=check")

    # A system and nothing else: the request itself and Landscape.
    assert has_element?(view, "#check-request")
    assert has_element?(view, "#check-systems")
    refute has_element?(view, "#check-features")
    refute has_element?(view, "#check-technical")
    refute has_element?(view, "#check-files")
    assert has_element?(view, "#request-tabs button[phx-value-tab=check]", "0 of 2")
    assert has_element?(view, "#request-step-check-text", "0 of 2 sections checked")

    assert view |> element("#request-check-left-out") |> render() =~
             "Not asked about: Technical details and Documents and examples, which this request leaves empty; Features, which it does not change."

    view |> element("#check-request-ok") |> render_click()
    assert has_element?(view, "#request-tabs button[phx-value-tab=check]", "1 of 2")

    # A technical answer, a scenario and a document: three more to check.
    {:ok, _} = Versions.write(ctx.request, ctx.admin, %{"authentication" => "An API key"})
    {:ok, request} = Submissions.get(ctx.tenant.id, ctx.admin, ctx.request.id)

    {:ok, _} =
      ScenarioChanges.add(request, ctx.admin, %{
        feature: "Orders",
        text: "A failed order is tried once more"
      })

    {:ok, _} =
      Threads.write_page(ctx.tenant.id, ctx.admin, {:intake, ctx.request.id}, %{
        name: "Example order",
        body: "An order."
      })

    {:ok, view, _html} = live(ctx.conn, "/requests/#{ctx.request.id}?tab=check")

    for section <- ~w(request systems features technical files) do
      assert has_element?(view, "#check-#{section}")
    end

    refute has_element?(view, "#request-check-left-out")
    assert has_element?(view, "#request-tabs button[phx-value-tab=check]", "1 of 5")
    assert has_element?(view, "#check-features-facts", "1 scenario added")
    assert has_element?(view, "#check-features-facts", "0 of 1 proven")

    view |> element("#check-features-ok") |> render_click()
    assert view |> element("#check-features-state") |> render() =~ "Looks right"
    assert has_element?(view, "#request-step-check-text", "2 of 5 sections checked")

    # Its Read it opens the Features tab.
    view |> element("#check-features button[phx-value-tab=features]") |> render_click()
    assert assert_patch(view) =~ "tab=features"
  end

  test "a check of a section no longer asked about is not counted; its question still waits",
       ctx do
    stamp = %{"by" => "Admin", "at" => "2026-12-01T10:00:00Z"}

    {:ok, _} =
      Submissions.plan(ctx.request, ctx.admin, %{
        section_checks: %{
          "request" => Map.put(stamp, "state", "checked"),
          "systems" => Map.put(stamp, "state", "checked"),
          "technical" => Map.put(stamp, "state", "checked"),
          "files" => Map.merge(stamp, %{"state" => "asked", "question" => "An example?"})
        }
      })

    {:ok, view, _html} = live(ctx.conn, "/requests/#{ctx.request.id}?tab=check")

    assert has_element?(view, "#request-tabs button[phx-value-tab=check]", "2 of 2")
    refute has_element?(view, "#check-technical")

    # The question on Documents still waits, and keeps its card to be settled on.
    assert has_element?(view, "#request-step-check-text", "A question waits for an answer.")
    assert has_element?(view, "#check-files-state", "Asked")
    view |> element("#request-next-check") |> render_click()
    assert_push_event(view, "request:scroll_to", %{id: "check-files"})

    view |> element("#check-files-ok") |> render_click()
    assert has_element?(view, "#request-step-check[data-done]")
    refute has_element?(view, "#check-files")
    assert has_element?(view, "#request-tabs button[phx-value-tab=check]", "2 of 2")
  end

  test "the request's builder adds a flow on Landscape after the submit, as a new version",
       ctx do
    builder = create_user()
    create_membership(builder, ctx.tenant, "developer")

    builder =
      Ash.update!(builder, %{current_tenant_id: ctx.tenant.id},
        action: :set_current_tenant,
        authorize?: false
      )

    {:ok, _} = Submissions.assign(ctx.request, ctx.admin, builder.id)
    conn = log_in_user(build_conn(), builder)

    {:ok, view, _html} = live(conn, "/requests/#{ctx.request.id}?tab=systems")
    assert has_element?(view, "#request-tabs button[phx-value-tab=check]")
    view |> element("#add-flow") |> render_click()

    view
    |> form("#request-add-flow-form",
      flow: %{name: "Order to ERP", from: "", to: "", pipeline_id: ""}
    )
    |> render_submit()

    {:ok, request} = Submissions.get(ctx.tenant.id, ctx.admin, ctx.request.id)
    assert [%{"name" => "Order to ERP"}] = request.flows
    assert request.version == 2
    # Flows are not among what changes the deciders' decision.
    assert request.decision_version == 1
    assert has_element?(view, "#request-flow-0", "Order to ERP")
    assert has_element?(view, "#request-flow-0-edit")

    view |> element("#request-flow-0 button[phx-click=remove_flow]") |> render_click()
    # Folded into the same revision: one person's changes close together are one.
    assert {:ok, %{flows: []}} = Submissions.get(ctx.tenant.id, ctx.admin, ctx.request.id)
  end

  test "approving without the yes keeps the reason and tells the owner", ctx do
    {:ok, view, _html} = live(ctx.conn, "/requests/#{ctx.request.id}?tab=check")
    view |> element("#open-waive") |> render_click()
    view |> form("#waive-yes", %{"reason" => "Sam is away; it only reads."}) |> render_submit()

    {:ok, request} = Submissions.get(ctx.tenant.id, ctx.admin, ctx.request.id)
    assert request.status == :approved
    assert request.yes_waived["reason"] =~ "only reads"
    {:ok, messages} = Threads.messages(ctx.tenant.id, ctx.admin, {:person, ctx.sam.id})
    assert Enum.any?(messages, &(&1.body =~ "without your yes"))
  end

  test "Mark version 1 as built posts the message and marks the request built as of its version",
       ctx do
    {:ok, request} =
      Submissions.plan(ctx.request, ctx.admin, %{yeses: %{ctx.erp.id => %{"by" => "Admin"}}})

    {:ok, request} = Submissions.transition(request, ctx.admin, :approved)
    {:ok, request} = Submissions.transition(request, ctx.admin, :in_progress)
    planned!(request, ctx.admin)

    # The assistant's draft (plan_request's handover) is in the message
    # field of the build dialog, rendered from its Markdown; the builder's
    # own edit is kept.
    {:ok, request} = Submissions.get(ctx.tenant.id, ctx.admin, ctx.request.id)
    {:ok, _} = Submissions.plan(request, ctx.admin, %{handover_draft: "It **runs**."})
    {:ok, view, _html} = live(ctx.conn, "/requests/#{ctx.request.id}?tab=result")
    refute has_element?(view, "#handover-form")

    # A request without a spec writes its scenarios nowhere.
    assert has_element?(view, "#request-build-writes", "names no spec")
    view |> element("#request-build-open", "Mark version 1 as built") |> render_click()
    assert has_element?(view, "#request-build-modal #handover-message-shown strong", "runs")

    view
    |> form("#handover-form", %{"message" => "It runs. Orders arrive within seconds."})
    |> render_change()

    {:ok, request} = Submissions.get(ctx.tenant.id, ctx.admin, ctx.request.id)
    assert request.handover_draft == "It runs. Orders arrive within seconds."

    view
    |> form("#handover-form", %{"message" => "It runs. Orders arrive within seconds."})
    |> render_submit()

    {:ok, request} = Submissions.get(ctx.tenant.id, ctx.admin, ctx.request.id)
    assert request.status == :built
    assert request.built_version == 1
    assert request.handover_draft == nil
    refute has_element?(view, "#request-build-modal")
    assert has_element?(view, "#request-built-done", "Built as version 1")
    {:ok, messages} = Threads.messages(ctx.tenant.id, ctx.admin, {:intake, ctx.request.id})
    assert Enum.any?(messages, &(&1.body =~ "It runs."))

    # Changes shows the message as Markdown under Built.
    {:ok, request} = Submissions.transition(request, ctx.admin, :in_progress)
    {:ok, _} = Submissions.transition(request, ctx.admin, :built, "It **runs** now.")
    {:ok, view, _html} = live(ctx.conn, "/requests/#{ctx.request.id}?tab=changes")
    assert has_element?(view, "[id^='change-move-'][id$='-note'] strong", "runs")
  end

  test "Next step says what to do: start building, then after a change start version 2",
       ctx do
    {:ok, request} =
      Submissions.plan(ctx.request, ctx.admin, %{yeses: %{ctx.erp.id => %{"by" => "Admin"}}})

    {:ok, request} = Submissions.transition(request, ctx.admin, :approved)

    {:ok, view, _html} = live(ctx.conn, "/requests/#{ctx.request.id}?tab=request")
    assert has_element?(view, "#request-start-building", "Start building")

    {:ok, request} = Submissions.transition(request, ctx.admin, :built, "It runs")
    {:ok, view, _html} = live(ctx.conn, "/requests/#{ctx.request.id}?tab=request")
    # Nothing left to build: the card holds only the requester's confirmation.
    refute has_element?(view, "#request-start-building")
    assert has_element?(view, "#request-next-step #request-confirm")

    # A change after the build: what changed, and Start version 2.
    {:ok, _} =
      Versions.write(request, ctx.admin, %{"_title" => "Orders, faster"})

    {:ok, view, _html} = live(ctx.conn, "/requests/#{ctx.request.id}?tab=request")
    assert has_element?(view, "#request-next-step-changed", "Changed since version 1 was built")
    assert has_element?(view, "#request-what-changed")

    view |> element("#request-start-building", "Start version 2") |> render_click()
    {:ok, request} = Submissions.get(ctx.tenant.id, ctx.admin, ctx.request.id)
    assert request.status == :in_progress

    # The plan comes first here too. The task to bring what was built up to
    # version 2 is a step only before Go live, and stops nothing.
    assert has_element?(view, "#request-step-analyze[aria-current=step]")
    refute has_element?(view, "#request-step-tasks")
    planned!(request, ctx.admin)
    {:ok, view, _html} = live(ctx.conn, "/requests/#{ctx.request.id}?tab=request")
    assert has_element?(view, "#request-step-tasks-go", "Finish the tasks (1 left)")
    assert has_element?(view, "#request-step-mark[aria-current=step]")

    {:ok, tasks} =
      Alternera.Work.Task
      |> Ash.Query.filter(intake_id == ^ctx.request.id and state != :done)
      |> Ash.read(actor: Alternera.SystemActor.new(), tenant: ctx.tenant.id)

    assert tasks != []
    for task <- tasks, do: {:ok, _} = Tasks.set_state(task, ctx.admin, :done)

    {:ok, view, _html} = live(ctx.conn, "/requests/#{ctx.request.id}?tab=request")
    refute has_element?(view, "#request-step-tasks")
    assert has_element?(view, "#request-next-step #request-build-open", "Mark version 2 as built")
  end

  test "open tasks are no step while the building goes on; the assistant is asked for the missing tests",
       ctx do
    {:ok, request} =
      ScenarioChanges.add(ctx.request, ctx.admin, %{
        feature: "Orders",
        text: "A failed order is tried once more"
      })

    {:ok, request} =
      Submissions.plan(request, ctx.admin, %{yeses: %{ctx.erp.id => %{"by" => "Admin"}}})

    {:ok, request} = Submissions.transition(request, ctx.admin, :approved)
    {:ok, request} = Submissions.transition(request, ctx.admin, :in_progress)

    {:ok, _} =
      Tasks.add(ctx.tenant.id, ctx.admin, %{title: "Map the fields", intake_id: ctx.request.id})

    planned!(request, ctx.admin)

    {:ok, view, _html} = live(ctx.conn, "/requests/#{ctx.request.id}?tab=request")

    # Marking it as built comes last, once everything is proven.
    assert has_element?(view, "#request-step-write[aria-current=step]", "has no test yet.")
    refute has_element?(view, "#request-step-tasks")
    refute has_element?(view, "#request-build-open")

    # The assistant is asked for the tests of what is not proven.
    assert has_element?(view, "#request-agree-ask-tests", "Ask for the test first")

    prompt =
      Builder.tests_prompt(ctx.request, ["A failed order is tried once more (No test yet)"])

    assert prompt =~ "- A failed order is tried once more (No test yet)"
    assert prompt =~ ctx.request.id
    assert prompt =~ "plan_request"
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

  test "a task lists the pipeline revisions made for it, and one is linked by hand", ctx do
    pipeline =
      Alternera.PipelineFactory.insert_pipeline(%{
        tenant_id: ctx.tenant.id,
        name: "orders-to-erp"
      })

    {:ok, task} =
      Tasks.add(ctx.tenant.id, ctx.admin, %{title: "Map the orders", intake_id: ctx.request.id})

    {:ok, view, _html} = live(ctx.conn, "/requests/#{ctx.request.id}?tab=work&task=#{task.id}")
    assert has_element?(view, "#request-tasks-task-pipelines-empty")

    # Cancel closes the form and links nothing.
    view |> element("#request-tasks-task-pipelines-add") |> render_click()
    view |> element("#request-tasks-task-pipelines-cancel") |> render_click()
    refute has_element?(view, "#request-tasks-task-pipelines-form")
    assert has_element?(view, "#request-tasks-task-pipelines-add")

    view |> element("#request-tasks-task-pipelines-add") |> render_click()

    view
    |> form("#request-tasks-task-pipelines-form", %{
      "pipeline_id" => pipeline.id,
      "from" => "1",
      "to" => "1"
    })
    |> render_submit()

    assert has_element?(view, "#request-tasks-task-pipeline-#{pipeline.id}", "orders-to-erp")
    assert has_element?(view, "#request-tasks-task-pipeline-#{pipeline.id}", "Linked by hand")

    assert has_element?(
             view,
             "#request-tasks-task-pipeline-#{pipeline.id}-compare[data-workbench-open*='#{pipeline.id}']"
           )

    # The request lists it too, under the build it goes into: none yet.
    {:ok, view, _html} = live(ctx.conn, "/requests/#{ctx.request.id}?tab=pipelines")
    assert has_element?(view, "#request-tabs button[phx-value-tab=pipelines]", "Pipeline changes")
    assert has_element?(view, "#request-pipeline-work-coming", "Not built yet")

    assert has_element?(
             view,
             "#request-pipeline-work-coming-#{task.id}-#{pipeline.id}",
             "Map the orders"
           )
  end

  test "a developer changes, links and deletes a task that is not theirs", ctx do
    pipeline =
      Alternera.PipelineFactory.insert_pipeline(%{
        tenant_id: ctx.tenant.id,
        name: "orders-to-erp"
      })

    {:ok, task} =
      Tasks.add(ctx.tenant.id, ctx.admin, %{
        title: "Map the orders",
        intake_id: ctx.request.id,
        assignee_user_id: ctx.admin.id
      })

    developer = member!(ctx, "developer")
    viewer = member!(ctx, "log_viewer")

    # A member who only reads gets the task as text, with nothing to link
    # or delete.
    conn = log_in_user(build_conn(), viewer)
    {:ok, view, _html} = live(conn, "/work?list=tasks&whose=everyone&task=#{task.id}")
    assert has_element?(view, "#work-tasks-task-title", "Map the orders")
    refute has_element?(view, "#work-tasks-task-delete")
    refute has_element?(view, "#work-tasks-task-pipelines-add")

    conn = log_in_user(build_conn(), developer)
    {:ok, view, _html} = live(conn, "/work?list=tasks&whose=everyone&task=#{task.id}")
    assert has_element?(view, "#work-tasks-task-delete")

    view |> element("#work-tasks-task-pipelines-add") |> render_click()

    view
    |> form("#work-tasks-task-pipelines-form", %{
      "pipeline_id" => pipeline.id,
      "from" => "1",
      "to" => "1"
    })
    |> render_submit()

    assert has_element?(view, "#work-tasks-task-pipeline-#{pipeline.id}", "Linked by hand")

    view |> element("#work-tasks-task-delete") |> render_click()
    assert {:ok, []} = Tasks.list(ctx.tenant.id, ctx.admin, %{intake_id: ctx.request.id})
  end

  defp member!(ctx, role) do
    user = create_user()
    create_membership(user, ctx.tenant, role)

    Ash.update!(user, %{current_tenant_id: ctx.tenant.id},
      action: :set_current_tenant,
      authorize?: false
    )
  end
end
