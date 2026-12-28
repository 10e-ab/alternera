defmodule AlterneraWeb.RequestLive.LiveChangesTest do
  @moduledoc """
  An open request page follows what others change on the request, without a
  reload: through the assistant's tools, on another page, or by a worker
  (`Intakes.LiveChanges`). It marks each changed part with who changed it
  (`RequestLive.ChangedMarks`), says so at the part's entry in the menu while
  another section is open, and keeps what the reader has open.
  """

  use AlterneraWeb.ConnCase, async: true

  import Alternera.SpecsFixtures, only: [member: 2]
  import Alternera.TestHelpers
  import Phoenix.LiveViewTest

  alias Alternera.Assistant.Conversations
  alias Alternera.Conversations.Threads
  alias Alternera.Intakes.LiveChanges
  alias Alternera.Intakes.Submissions
  alias Alternera.Intakes.Types
  alias Alternera.Mcp.ConversationTools
  alias Alternera.Mcp.IntakeTools
  alias Alternera.Mcp.PipelinesTools
  alias Alternera.Mcp.WorkTools
  alias Alternera.Pipelines.Pipeline
  alias Alternera.Testing.PipelineTest
  alias Alternera.Work.Tasks
  alias AlterneraWeb.RequestLive.ChangedMarks

  setup %{conn: conn} do
    tenant = create_tenant(%{name: "T#{System.unique_integer([:positive])}"})
    # The assistant is for a superadmin here: no tenant has it on.
    admin = create_user(%{is_super_admin: true})
    create_membership(admin, tenant, "tenant_admin")
    admin = %{admin | current_tenant_id: tenant.id}

    {:ok, type} =
      Types.create(tenant.id, admin, %{key: "request", name: "Request"}, [
        %{"key" => "purpose", "label" => "Purpose", "type" => "long_text"}
      ])

    pipeline =
      Pipeline
      |> Ash.Changeset.for_create(:create, %{
        tenant_id: tenant.id,
        name: "orders-to-erp",
        host_pattern: "orders.example",
        implementation: [%{"id" => "up", "type" => "upstream"}]
      })
      |> Ash.create!(authorize?: false, tenant: tenant.id)

    {:ok, request} =
      Submissions.start(tenant.id, admin, type.id, "Retry", %{"purpose" => "Orders"}, [])

    row = %{"kind" => "added", "text" => "A locked line is tried again", "feature" => "Retry"}
    {:ok, _} = Submissions.plan(request, admin, %{scenario_changes: [row]})
    {:ok, _} = Submissions.link(request, admin, :pipeline, pipeline.id)

    {:ok, request} = Submissions.get(tenant.id, admin, request.id)
    {:ok, request} = Submissions.submit(request, admin, %{})
    request = request |> Ecto.Changeset.change(status: :approved) |> Alternera.Repo.update!()
    {:ok, request} = Submissions.get(tenant.id, admin, request.id)
    {:ok, _request} = Submissions.transition(request, admin, :in_progress)

    {:ok, conversation} = Conversations.start(admin, tenant.id, intake_id: request.id)
    key = %{role: :tenant_admin, tenant_id: tenant.id, conversation_id: conversation.id}
    assistant = %{admin | __metadata__: Map.put(admin.__metadata__ || %{}, :api_key, key)}

    %{
      conn: log_in_user(conn, admin),
      tenant: tenant,
      admin: admin,
      assistant: assistant,
      pipeline: pipeline,
      id: request.id
    }
  end

  defp open(ctx, tab, user \\ nil) do
    conn = if user, do: log_in_user(build_conn(), user), else: ctx.conn
    {:ok, view, _html} = live(conn, "/requests/#{ctx.id}?tab=#{tab}")
    view
  end

  # A call of the assistant's, in this process: no page's own.
  defp call!(ctx, module, tool, args) do
    {:ok, result} =
      module
      |> Ash.ActionInput.for_action(tool, args, actor: ctx.assistant, tenant: ctx.tenant.id)
      |> Ash.run_action()

    result
  end

  defp plan!(ctx, args), do: call!(ctx, WorkTools, :plan_request, Map.put(args, :request, ctx.id))

  defp rewrite!(ctx, analysis) do
    read = ctx |> fetch() |> Map.fetch!(:updated_at) |> DateTime.to_iso8601()
    plan!(ctx, %{analysis: analysis, expected_updated_at: read})
  end

  # Until the page has read what was announced to it.
  defp settled(view, fun, tries \\ 60) do
    cond do
      fun.() ->
        true

      tries == 0 ->
        flunk("the page never showed it:\n" <> (view |> render() |> String.slice(0, 200)))

      true ->
        Process.sleep(25)
        settled(view, fun, tries - 1)
    end
  end

  defp shows(view, selector, text \\ nil),
    do:
      settled(view, fn ->
        if text, do: has_element?(view, selector, text), else: has_element?(view, selector)
      end)

  defp fetch(ctx) do
    {:ok, request} = Submissions.get(ctx.tenant.id, ctx.admin, ctx.id)
    request
  end

  describe "what the assistant changes shows on an open page" do
    test "the analysis and the plan, with the next step", ctx do
      view = open(ctx, "plan")
      assert has_element?(view, "#request-next-step-headline", "Analyze")

      plan!(ctx, %{analysis: "The line is sent once."})
      shows(view, "#request-analysis-text", "The line is sent once.")
      shows(view, "#request-next-step-headline", "Make a plan")
      assert has_element?(view, "#request-changed-analysis[data-changed-by='The assistant']")
      assert has_element?(view, "#request-changed-analysis [data-changed-pill]", "changed")
      refute has_element?(view, "#request-changed-plan [data-changed-pill]")
      assert has_element?(view, "#request-changed-said", "The assistant changed the analysis.")

      plan!(ctx, %{decisions: "Try twice."})
      shows(view, "#scope-decisions", "Try twice.")
      shows(view, "#request-next-step-headline", "Create the tasks")
      shows(view, "#request-changed-plan [data-changed-pill]")
    end

    test "the tasks and their count in the menu, and a task that is done", ctx do
      view = open(ctx, "work")
      other = open(ctx, "systems")

      for title <- ~w(One Two Three),
          do: call!(ctx, WorkTools, :add_task, %{title: title, request: ctx.id})

      for page <- [view, other], do: shows(page, "#request-tabs-work", "0 of 3")
      shows(view, "#request-tasks", "Three")
      shows(view, "#request-changed-tasks [data-changed-pill]")

      # Elsewhere the menu says it, in words, until the section is opened.
      shows(other, "#request-tabs-work-changed", "changed")
      other |> element("#request-tabs-work") |> render_click()
      refute has_element?(other, "#request-tabs-work-changed")
      assert has_element?(other, "#request-changed-tasks [data-changed-pill]")
      # Seen once is seen, also when the reader goes on before it has faded.
      other |> element("#request-tabs-systems") |> render_click()
      refute has_element?(other, "#request-tabs-work-changed")

      {:ok, [task | _]} = Tasks.list(ctx.tenant.id, ctx.admin, %{intake_id: ctx.id})
      call!(ctx, WorkTools, :update_task, %{task: task.id, state: :done})
      for page <- [view, other], do: shows(page, "#request-tabs-work", "1 of 3")
    end

    test "a draft, its save and its discard", ctx do
      view = open(ctx, "draft")
      ids = %{request: ctx.id, pipeline_id: ctx.pipeline.id}
      plan!(ctx, %{decisions: "Try twice.", no_tasks: true})
      started = call!(ctx, IntakeTools, :create_pipeline_draft, Map.put(ids, :without_plan, true))
      shows(view, "#request-tabs-draft", "1")
      shows(view, "#request-changed-drafts[data-changed-by='The assistant']")
      assert started

      read = call!(ctx, PipelinesTools, :get_pipeline_text, ids)
      text = String.replace(read.text, ~r/^name: .*$/m, "\\0\ndescription: Retries")

      call!(
        ctx,
        PipelinesTools,
        :save_pipeline_text,
        Map.merge(ids, %{text: text, expected_updated_at: to_string(read.updated_at)})
      )

      shows(view, "#request-drafts", "saved")

      call!(ctx, IntakeTools, :discard_pipeline_draft, ids)
      settled(view, fn -> not has_element?(view, "#request-tabs-draft", "1") end)
    end

    test "a test written for a scenario", ctx do
      view = open(ctx, "features")
      ids = %{request: ctx.id, pipeline_id: ctx.pipeline.id, without_plan: true}
      call!(ctx, IntakeTools, :create_pipeline_draft, ids)

      yaml = """
      - name: tried again
        request: {method: GET, url: http://orders.example/}
        answers: [{kind: upstream, status_code: 200, response_body: '{}'}]
        expectations:
          assertions:
            - {type: status_code, operator: equals, value: 200}
      """

      call!(ctx, PipelinesTools, :save_pipeline_text, %{
        request: ctx.id,
        pipeline_id: ctx.pipeline.id,
        tests: yaml
      })

      shows(view, "#request-changed-features[data-changed-by='The assistant']")
      [test] = Ash.read!(PipelineTest, action: :any, authorize?: false, tenant: ctx.tenant.id)
      [%{"id" => scenario}] = fetch(ctx).scenario_changes
      plan!(ctx, %{scenarios: [%{"id" => scenario, "tests" => [test.id]}]})
      shows(view, "#request-features", "tried again")
    end

    test "a link, an answer, the status and the stage line", ctx do
      view = open(ctx, "result")
      spec = %{request: ctx.id, kind: :pipeline, target: ctx.pipeline.id}
      call!(ctx, IntakeTools, :unlink_request, Map.take(spec, [:request, :kind, :target]))
      shows(view, "#request-changed-links[data-changed-by='The assistant']")
      call!(ctx, IntakeTools, :link_request, spec)
      shows(view, "#request-changed-links", "orders-to-erp")

      call!(ctx, IntakeTools, :update_request, %{
        request: ctx.id,
        title: "Retry a locked line",
        answers: %{"purpose" => "Every order arrives"}
      })

      shows(view, "h1", "Retry a locked line")
      shows(view, "#request-tabs-request-changed")

      view |> element("#request-tabs-request") |> render_click()
      assert has_element?(view, "#request-prose", "Every order arrives")

      # A person's step: the assistant takes none back.
      colleague = member(ctx.tenant, "tenant_admin")
      {:ok, _} = Submissions.transition(fetch(ctx), colleague, :declined)
      shows(view, "#request-declined")
      shows(view, "#request-status", "Declined")
      settled(view, fn -> has_element?(view, "#request-changed-said", "changed the status.") end)
    end

    test "the conversation and the documents", ctx do
      view = open(ctx, "conversation")

      call!(ctx, ConversationTools, :add_message, %{
        on: "request",
        id: ctx.id,
        kind: :question,
        body: "Which status does it answer?"
      })

      shows(view, "#request-changed-messages", "Which status does it answer?")
      shows(view, "#request-changed-messages [data-changed-pill]")

      {:ok, _} =
        Threads.upload(ctx.tenant.id, ctx.assistant, {:intake, ctx.id}, %{
          name: "errors.txt",
          media_type: "text/plain",
          data: "ORDER_LOCKED: try again"
        })

      shows(view, "#request-tabs-documents-changed")
      view |> element("#request-tabs-documents") |> render_click()
      assert has_element?(view, "#request-changed-documents", "errors.txt")
    end
  end

  describe "who is told" do
    test "another person by name, and not the one who did it, on either of their pages", ctx do
      colleague = member(ctx.tenant, "tenant_admin")
      mine = open(ctx, "plan")
      also_mine = open(ctx, "plan")
      theirs = open(ctx, "plan", colleague)

      render_hook(mine, "inline_save", %{"field" => "analysis", "value" => "Sent once."})

      name = Submissions.user_name(ctx.admin)
      shows(theirs, "#request-analysis-text", "Sent once.")
      shows(theirs, "#request-changed-analysis [data-changed-pill]", name)
      shows(also_mine, "#request-analysis-text", "Sent once.")

      for page <- [mine, also_mine] do
        assert has_element?(page, "#request-analysis-text", "Sent once.")
        refute has_element?(page, "[data-changed-pill]")
      end
    end

    test "once per part, and gone after a while, however often it changes", ctx do
      view = open(ctx, "plan")
      :ok = LiveChanges.subscribe(ctx.id)
      %{socket: %{assigns: %{rev: before}}} = :sys.get_state(view.pid)
      began = System.monotonic_time(:millisecond)

      for n <- 1..10, do: rewrite!(ctx, "Draft #{n} of it.")
      shows(view, "#request-analysis-text", "Draft 10 of it.")
      Process.sleep(300)

      %{socket: %{assigns: %{rev: rev, changed_marks: marks}}} = :sys.get_state(view.pid)
      took = System.monotonic_time(:millisecond) - began
      # Ten changes, each announced, read at most once every 250 ms, however
      # long the writes took.
      for _ <- 1..10, do: assert_received({:request_changed, _, %{parts: [:analysis]}})
      assert (rev - before) in 1..(div(took, 250) + 1)
      assert %{analysis: %{ref: ref}} = marks

      send(view.pid, {:changed_mark_over, :analysis, make_ref()})
      assert has_element?(view, "#request-changed-analysis [data-changed-pill]")
      send(view.pid, {:changed_mark_over, :analysis, ref})
      refute has_element?(view, "#request-changed-analysis [data-changed-pill]")
      assert ChangedMarks.shown_ms() == 15_000
    end
  end

  describe "what the reader has open stays" do
    test "the section, a dialog and the task", ctx do
      {:ok, task} = Tasks.add(ctx.tenant.id, ctx.admin, %{title: "Look", intake_id: ctx.id})
      {:ok, view, _html} = live(ctx.conn, "/requests/#{ctx.id}?tab=work&task=#{task.id}")
      call!(ctx, WorkTools, :update_task, %{task: task.id, comment: "Found it in the log"})
      shows(view, "#request-tasks", "Found it in the log")

      view = open(ctx, "systems")
      view |> element("#add-flow") |> render_click()
      assert has_element?(view, "#request-add-flow form")
      plan!(ctx, %{analysis: "Sent once."})
      shows(view, "#request-tabs-plan-changed")
      Process.sleep(300)
      assert has_element?(view, "#request-add-flow form")
    end

    test "a request deleted elsewhere says so", ctx do
      view = open(ctx, "plan")
      Ash.destroy!(fetch(ctx), authorize?: false, tenant: ctx.tenant.id)
      {_path, flash} = assert_redirect(view, 2_000)
      assert flash["error"] =~ "not there any more"
    end
  end
end
