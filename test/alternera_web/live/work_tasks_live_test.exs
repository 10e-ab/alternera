defmodule AlterneraWeb.WorkTasksLiveTest do
  @moduledoc """
  The work after a request (plan 072 phase 5): the Work page's Requests
  grouped by who they wait for and its Tasks list; the builder's Review,
  Scope, Work and Hand over tabs on a submitted request, with Approve
  waiting for the checklist and the owner's yes; and the Tasks tabs of a
  system and a person.
  """

  use AlterneraWeb.ConnCase, async: true

  require Ash.Query

  import Phoenix.LiveViewTest
  import Alternera.TestHelpers

  alias Alternera.Conversations.Threads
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

  test "Approve waits for the review, the estimate and the owner's yes", ctx do
    {:ok, view, _html} = live(ctx.conn, "/requests/#{ctx.request.id}?tab=review")
    assert has_element?(view, "#request-review")
    assert has_element?(view, "#request-approve[disabled]")
    assert has_element?(view, "#owner-#{ctx.erp.id}")

    # A line not done yet goes to where it is done: the estimate on Scope,
    # the first section not checked on Review.
    view |> element("#check-estimate-go") |> render_click()
    assert assert_patch(view) =~ "tab=scope"
    assert_push_event(view, "request:scroll_to", %{id: "estimate-agent"})
    view |> element("#check-sections-go") |> render_click()
    assert assert_patch(view) =~ "tab=review"
    assert_push_event(view, "request:scroll_to", %{id: "review-request"})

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
    # The estimate is typed: text that is no length is refused under its
    # field, a length is kept as written and counted in working time.
    view |> form("#estimate-agent-form", %{"value" => "soon"}) |> render_submit()
    assert has_element?(view, "#estimate-agent-note", "Write a length")
    refute has_element?(view, "#check-estimate[data-ok]")

    view |> form("#estimate-agent-form", %{"value" => "1 week"}) |> render_submit()
    assert has_element?(view, "#estimate-agent[value='1 week']")
    assert has_element?(view, "#estimate-agent-note", "Counted as 40 h")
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
    {:ok, view, _html} = live(ctx.conn, "/requests/#{ctx.request.id}?tab=review")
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

    # The assistant's draft (plan_request's handover) is in the message
    # field, rendered from its Markdown; the builder's own edit is kept.
    {:ok, _} = Submissions.plan(request, ctx.admin, %{handover_draft: "It **runs**."})
    {:ok, view, _html} = live(ctx.conn, "/requests/#{ctx.request.id}?tab=handover")
    assert has_element?(view, "#handover-message-shown strong", "runs")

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
    assert has_element?(view, "#handover-done")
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
    assert has_element?(view, "#request-next-step-go", "Start building")

    {:ok, request} = Submissions.transition(request, ctx.admin, :built, "It runs")
    {:ok, view, _html} = live(ctx.conn, "/requests/#{ctx.request.id}?tab=request")
    refute has_element?(view, "#request-next-step")

    # A change after the build: what changed, and Start version 2.
    {:ok, _} =
      Versions.write(request, ctx.admin, %{"_title" => "Orders, faster"})

    {:ok, view, _html} = live(ctx.conn, "/requests/#{ctx.request.id}?tab=request")
    assert has_element?(view, "#request-next-step-changed", "Changed since version 1 was built")
    assert has_element?(view, "#request-what-changed")

    view |> element("#request-next-step-go", "Start version 2") |> render_click()
    {:ok, request} = Submissions.get(ctx.tenant.id, ctx.admin, ctx.request.id)
    assert request.status == :in_progress

    # The task to bring what was built up to version 2 is still open, so
    # the rebuild is not done yet; once it is, Hand over version 2.
    assert has_element?(view, "#request-next-step-go", "Show the tasks")

    {:ok, tasks} =
      Alternera.Work.Task
      |> Ash.Query.filter(intake_id == ^ctx.request.id and state != :done)
      |> Ash.read(actor: Alternera.SystemActor.new(), tenant: ctx.tenant.id)

    assert tasks != []
    for task <- tasks, do: {:ok, _} = Tasks.set_state(task, ctx.admin, :done)

    {:ok, view, _html} = live(ctx.conn, "/requests/#{ctx.request.id}?tab=request")
    assert has_element?(view, "#request-next-step-go", "Hand over version 2")
  end

  test "on a rebuild Hand over shows only the lines new since the last build", ctx do
    {:ok, _} =
      Versions.write(ctx.request, ctx.admin, %{
        "what_should_happen" => "- An order is sent\n- A sales order is created"
      })

    {:ok, request} = Submissions.get(ctx.tenant.id, ctx.admin, ctx.request.id)

    {:ok, request} =
      Submissions.plan(request, ctx.admin, %{yeses: %{ctx.erp.id => %{"by" => "Admin"}}})

    {:ok, request} = Submissions.transition(request, ctx.admin, :approved)
    {:ok, request} = Submissions.transition(request, ctx.admin, :built, "It runs")

    {:ok, _} =
      Versions.write(request, ctx.admin, %{
        "what_should_happen" =>
          "- An order is sent\n- A sales order is created\n- A failed order is tried once more"
      })

    {:ok, request} = Submissions.get(ctx.tenant.id, ctx.admin, ctx.request.id)
    {:ok, _} = Submissions.transition(request, ctx.admin, :in_progress)
    {:ok, view, _html} = live(ctx.conn, "/requests/#{ctx.request.id}?tab=handover")

    assert has_element?(view, "#handover-asked-2:not(.hidden)", "tried once more")
    assert has_element?(view, "#handover-asked-0.hidden[data-unchanged]")
    assert has_element?(view, "#handover-asked-1.hidden[data-unchanged]")

    assert has_element?(
             view,
             "#handover-asked-unchanged-toggle",
             "Show the 2 lines unchanged since version 1"
           )

    # The assistant is asked to fill the new line only.
    assert has_element?(view, "#handover-fill-checks", "Fill the checks with the assistant")

    prompt =
      Builder.checks_prompt(ctx.request, [
        "A failed order is tried once more"
      ])

    assert prompt =~ "- A failed order is tried once more"
    refute prompt =~ "An order is sent"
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
