defmodule Alternera.Mcp.RequestDraftsTest do
  @moduledoc """
  A request's drafts over the tools: starting, reading, saving with tests,
  running and discarding, who is refused, and the rule that a conversation
  on a request changes its request drafts and nothing else. The last tests
  replay the two sessions in which the assistant worked in the open editor's
  unsaved edits and wrote no request draft.
  """
  use Alternera.DataCase, async: true

  alias Alternera.Assistant.Conversations
  alias Alternera.Assistant.ConversationServer
  alias Alternera.Assistant.Permissions
  alias Alternera.Assistant.PipelineSaveCard
  alias Alternera.Assistant.RequestWork
  alias Alternera.Editing.Session
  alias Alternera.Editing.Sessions
  alias Alternera.Intakes.Drafts
  alias Alternera.Intakes.Plan
  alias Alternera.Intakes.ScenarioChanges
  alias Alternera.Intakes.Submissions
  alias Alternera.Intakes.TestAgreements
  alias Alternera.Intakes.Types
  alias Alternera.Mcp.EditingTools
  alias Alternera.Mcp.IntakeTools
  alias Alternera.Mcp.PipelinesTools
  alias Alternera.Mcp.WorkTools
  alias Alternera.Pipelines.Pipeline
  alias Alternera.Pipelines.RequestDraft
  alias Alternera.SpecsFixtures
  alias Alternera.TestHelpers
  alias Alternera.Testing.PipelineTest
  alias Alternera.Work.Tasks

  setup do
    tenant = TestHelpers.create_tenant()
    admin = TestHelpers.create_user(%{is_super_admin: true})
    TestHelpers.create_membership(admin, tenant, "tenant_admin")
    admin = %{admin | current_tenant_id: tenant.id}

    {:ok, type} =
      Types.create(tenant.id, admin, %{key: "request", name: "Request"}, [
        %{"key" => "purpose", "label" => "Purpose", "type" => "long_text"}
      ])

    ctx = %{tenant: tenant, admin: admin, type: type}
    line = pipeline!(ctx, "quotation line", "line.example")
    package = pipeline!(ctx, "quotation package line", "package.example")
    ctx = Map.merge(ctx, %{sales: line, package: package})
    Map.put(ctx, :request, request!(ctx, [line, package], :in_progress))
  end

  defp pipeline!(ctx, name, host) do
    Pipeline
    |> Ash.Changeset.for_create(:create, %{
      tenant_id: ctx.tenant.id,
      name: name,
      host_pattern: host,
      implementation: [%{"id" => "up", "type" => "upstream"}]
    })
    |> Ash.create!(authorize?: false, tenant: ctx.tenant.id)
  end

  defp request!(ctx, pipelines, status, scenarios \\ []) do
    {:ok, request} =
      Submissions.start(ctx.tenant.id, ctx.admin, ctx.type.id, "Retry a locked line", %{}, [])

    for pipeline <- pipelines,
        do: {:ok, _} = Submissions.link(request, ctx.admin, :pipeline, pipeline.id)

    if scenarios != [] do
      rows = for text <- scenarios, do: %{"kind" => "added", "text" => text, "feature" => "Retry"}
      {:ok, _} = Submissions.plan(request, ctx.admin, %{scenario_changes: rows})
    end

    request
    |> Ecto.Changeset.change(status: status, tests_first: status != :draft)
    |> Alternera.Repo.update!()

    fetch(ctx, request)
  end

  defp fetch(ctx, request),
    do: elem(Submissions.get(ctx.tenant.id, ctx.admin, request.id), 1)

  # The key of a conversation started on the request's page.
  defp on_request(ctx, request) do
    {:ok, conversation} =
      Conversations.start(ctx.admin, ctx.tenant.id, intake_id: request.id)

    key = %{role: :tenant_admin, tenant_id: ctx.tenant.id, conversation_id: conversation.id}
    metadata = Map.put(ctx.admin.__metadata__ || %{}, :api_key, key)
    %{ctx.admin | __metadata__: metadata}
  end

  defp run(module, tool, args, ctx, actor) do
    module
    |> Ash.ActionInput.for_action(tool, args, actor: actor, tenant: ctx.tenant.id)
    |> Ash.run_action()
  end

  defp said({:error, error}), do: Exception.message(error)

  defp ids(request, pipeline), do: %{request: request.id, pipeline_id: pipeline.id}

  defp drafts(ctx, request \\ nil) do
    {:ok, drafts} = Drafts.for_request(request || ctx.request, ctx.admin)
    drafts
  end

  defp live(ctx, pipeline),
    do: Ash.get!(Pipeline, pipeline.id, authorize?: false, tenant: ctx.tenant.id)

  defp retried(text), do: String.replace(text, ~r/^name: .*$/m, "\\0\ndescription: Retries")

  defp test_yaml(name, host) do
    """
    - name: #{name}
      request: {method: GET, url: http://#{host}/}
      answers: [{kind: upstream, status_code: 200, response_body: '{"id":1}'}]
      expectations:
        assertions:
          - {type: status_code, operator: equals, value: 200}
    """
  end

  describe "the tools" do
    test "start every draft, read, save text and tests, run, list and discard", ctx do
      actor = TestHelpers.member_with_key(ctx.tenant, :developer)
      call = &run(&1, &2, &3, ctx, actor)

      assert {:ok, _} = call.(IntakeTools, :create_pipeline_draft, %{request: ctx.request.id})
      assert length(drafts(ctx)) == 2

      ids = ids(ctx.request, ctx.sales)
      assert {:ok, read} = call.(PipelinesTools, :get_pipeline_text, ids)

      assert {:ok, saved} =
               call.(
                 PipelinesTools,
                 :save_pipeline_text,
                 Map.merge(ids, %{
                   text: retried(read.text),
                   tests: test_yaml("answers", "line.example"),
                   expected_updated_at: to_string(read.updated_at)
                 })
               )

      assert saved.saved_in == "request draft"
      assert [%{draft: %{definition: %{"description" => "Retries"}}}] = changed(ctx)
      assert live(ctx, ctx.sales).description != "Retries"

      # The test is the request's, not one of the pipeline's own.
      assert [%{request_draft_id: id}] = all_tests(ctx)
      assert is_binary(id)

      assert {:ok, %{count: 1}} = call.(PipelinesTools, :list_pipeline_tests, ids)

      assert {:ok, %{results: [%{outcome: :passed}]}} =
               call.(PipelinesTools, :run_pipeline_tests, %{
                 scope: Map.new(ids, fn {key, value} -> {to_string(key), value} end)
               })

      assert {:ok, _} = call.(IntakeTools, :discard_pipeline_draft, ids)
      assert [%{pipeline: %{id: left}}] = drafts(ctx)
      assert left == ctx.package.id
      assert all_tests(ctx) == []
    end

    test "a text over a draft says what it read, and a changed one is not overwritten", ctx do
      actor = TestHelpers.member_with_key(ctx.tenant, :tenant_admin)
      {:ok, _} = Drafts.take(ctx.request, ctx.sales.id, ctx.admin)
      ids = ids(ctx.request, ctx.sales)
      {:ok, read} = run(PipelinesTools, :get_pipeline_text, ids, ctx, actor)
      args = Map.put(ids, :text, retried(read.text))

      unread = said(run(PipelinesTools, :save_pipeline_text, args, ctx, actor))
      assert unread =~ "expected_updated_at"

      args = Map.put(args, :expected_updated_at, to_string(read.updated_at))
      assert {:ok, _} = run(PipelinesTools, :save_pipeline_text, args, ctx, actor)
      assert said(run(PipelinesTools, :save_pipeline_text, args, ctx, actor)) =~ "stale"
    end

    test "are refused for a reader, another tenant, a closed request, and both targets", ctx do
      {:ok, _} = Drafts.take(ctx.request, ctx.sales.id, ctx.admin)
      [%{draft: before}] = drafts(ctx)
      ids = ids(ctx.request, ctx.sales)
      tests = Map.put(ids, :tests, test_yaml("answers", "line.example"))

      writes = [
        {IntakeTools, :create_pipeline_draft, ids(ctx.request, ctx.package)},
        {PipelinesTools, :save_pipeline_text, tests},
        {IntakeTools, :discard_pipeline_draft, ids}
      ]

      viewer = TestHelpers.member_with_key(ctx.tenant, :log_viewer)

      # An administrator whose key is only a reader's.
      narrowed =
        put_in(ctx.admin.__metadata__[:api_key], %{role: :log_viewer, tenant_id: ctx.tenant.id})

      for {module, tool, args} <- writes,
          actor <- [viewer, narrowed],
          do: assert({:error, _} = run(module, tool, args, ctx, actor))

      other = %{tenant: TestHelpers.create_tenant()}
      stranger = TestHelpers.member_with_key(other.tenant, :tenant_admin)

      for {module, tool, args} <- writes do
        assert {:error, _} = run(module, tool, args, other, stranger)
        assert {:error, _} = run(module, tool, args, ctx, stranger)
      end

      builder = TestHelpers.member_with_key(ctx.tenant, :developer)
      both = Map.put(tests, :pipeline_itself, true)
      assert said(run(PipelinesTools, :save_pipeline_text, both, ctx, builder)) =~ "not both"

      ctx.request |> Ecto.Changeset.change(status: :declined) |> Alternera.Repo.update!()

      for {module, tool, args} <- writes,
          do: assert({:error, _} = run(module, tool, args, ctx, builder))

      assert Ash.get!(RequestDraft, before.id, authorize?: false, tenant: ctx.tenant.id).updated_at ==
               before.updated_at

      assert all_tests(ctx) == []
    end

    test "a client on no request saves the pipeline as before", ctx do
      actor = TestHelpers.member_with_key(ctx.tenant, :developer)
      id = %{pipeline_id: ctx.sales.id}
      {:ok, read} = run(PipelinesTools, :get_pipeline_text, id, ctx, actor)
      args = Map.put(id, :text, retried(read.text))
      assert {:ok, _} = run(PipelinesTools, :save_pipeline_text, args, ctx, actor)
      assert live(ctx, ctx.sales).description == "Retries"
      assert drafts(ctx) == []
    end
  end

  describe "the steps" do
    test "a plan changed after its review is read again, and drafts stay", ctx do
      actor = on_request(ctx, ctx.request)
      {:ok, _} = Submissions.plan(ctx.request, ctx.admin, %{decisions: "Retry the line"})
      review!(ctx, ctx.request)
      {:ok, _} = Drafts.take(fetch(ctx, ctx.request), ctx.sales.id, ctx.admin)
      assert %{"review" => %{state: "done"}, "Analyze" => %{state: "skipped"}} = steps(ctx, actor)

      {:ok, _} = Submissions.plan(fetch(ctx, ctx.request), ctx.admin, %{decisions: "And more"})
      assert %{"review" => %{state: "next"}} = steps(ctx, actor)
      assert [_kept] = drafts(ctx)
      assert :changed = Plan.reviewed_attrs(fetch(ctx, ctx.request), [], "older", %{})
    end

    test "the review covers what the tasks say, not where they stand", ctx do
      actor = on_request(ctx, ctx.request)
      {:ok, _} = Submissions.plan(ctx.request, ctx.admin, %{decisions: "Retry the line"})
      add = %{request: ctx.request.id, title: "Retry the patch", assignee: "assistant"}
      {:ok, %{id: task}} = run(WorkTools, :add_task, add, ctx, actor)
      review!(ctx, ctx.request)

      change = &run(WorkTools, :update_task, Map.put(&1, :task, task), ctx, actor)
      {:ok, _} = change.(%{state: :done})
      {:ok, _} = change.(%{due_on: ~D[2027-01-15]})
      assert %{"review" => %{state: "done"}} = steps(ctx, actor)

      # One a new version of the request made is not of the plan either.
      {:ok, all} = Tasks.list(ctx.tenant.id, ctx.admin, %{intake_id: ctx.request.id})

      made = %{
        hd(all)
        | id: Ecto.UUID.generate(),
          title: "Bring it up to date",
          request_version: 2
      }

      planned = fetch(ctx, ctx.request)
      assert Plan.reviewed?(planned, [made | all])
      refute Plan.reviewed?(planned, [%{made | request_version: nil} | all])

      {:ok, _} = change.(%{title: "Retry the post"})
      assert %{"review" => %{state: "next"}} = steps(ctx, actor)
      start = %{request: ctx.request.id}
      assert said(run(IntakeTools, :create_pipeline_draft, start, ctx, actor)) =~ "not reviewed"
    end

    test "a review counts for the build it was made for", ctx do
      {:ok, _} = Submissions.plan(ctx.request, ctx.admin, %{decisions: "Retry both"})
      review!(ctx, ctx.request)
      request = fetch(ctx, ctx.request)
      assert Plan.reviewed?(request, [])
      refute Plan.reviewed?(%{request | build_number: request.build_number + 1}, [])
    end

    test "the assistant starts none for a request that is not approved; others may",
         ctx do
      submitted =
        ctx.request |> Ecto.Changeset.change(status: :submitted) |> Alternera.Repo.update!()

      actor = on_request(ctx, submitted)
      start = %{request: submitted.id}
      assert said(run(IntakeTools, :create_pipeline_draft, start, ctx, actor)) =~ "approved, then"
      assert drafts(ctx) == []

      # A person may, and a client of its own.
      assert {:ok, _} =
               run(
                 IntakeTools,
                 :create_pipeline_draft,
                 start,
                 ctx,
                 TestHelpers.member_with_key(ctx.tenant, :developer)
               )
    end

    test "the plan is not given to who does not build the request", ctx do
      {:ok, _} = Submissions.plan(ctx.request, ctx.admin, %{decisions: "Retry both"})
      viewer = TestHelpers.member_with_key(ctx.tenant, :log_viewer)

      case run(WorkTools, :plan_request, %{request: ctx.request.id}, ctx, viewer) do
        {:ok, answer} -> assert {answer.analysis, answer.decisions} == {nil, nil}
        {:error, _refused} -> :ok
      end
    end

    test "the card of a save by name says that the pipeline itself is saved", ctx do
      args = %{"pipeline" => ctx.sales.name, "text" => "name: X", "pipeline_itself" => true}
      {title, _target, change} = PipelineSaveCard.details(ctx.tenant.id, args)
      assert title =~ "Changes the pipeline itself"
      assert title =~ "Save pipeline " <> ctx.sales.name
      assert %{edits: [_ | _]} = change

      args = Map.merge(args, %{"request" => ctx.request.id, "tests" => "- name: Retries"})
      {title, target, change} = PipelineSaveCard.details(ctx.tenant.id, args)
      assert title =~ "request draft"
      assert target =~ "writes the tests: Retries"
      assert %{edits: [_ | _]} = change
    end

    test "a draft is started and discarded by the pipeline's name too", ctx do
      builder = TestHelpers.member_with_key(ctx.tenant, :developer)
      args = %{request: ctx.request.id, pipeline_id: ctx.sales.name}
      assert {:ok, _} = run(IntakeTools, :create_pipeline_draft, args, ctx, builder)
      assert [_one] = drafts(ctx)
      assert {:ok, _} = run(IntakeTools, :discard_pipeline_draft, args, ctx, builder)
      assert drafts(ctx) == []
    end

    test "one pipeline saved since the start leaves the others to draft", ctx do
      # One of them is linked already.
      for pipeline <- [ctx.sales, ctx.package],
          do: Submissions.link(ctx.request, ctx.admin, :pipeline, pipeline.id)

      approved =
        ctx.request |> Ecto.Changeset.change(status: :approved) |> Alternera.Repo.update!()

      {:ok, _} = Submissions.transition(approved, ctx.admin, :in_progress)
      request = fetch(ctx, ctx.request)
      links = Submissions.resolve_links(request)
      assert {:start, [_, _]} = Drafts.start(request, links)

      SpecsFixtures.save_pipeline!(ctx.sales, "Sales, saved")
      assert {:more, [{left, _name}]} = Drafts.start(request, links)
      assert left == to_string(ctx.package.id)

      SpecsFixtures.save_pipeline!(ctx.package, "Package, saved")
      assert Drafts.start(request, links) == :changed
    end

    test "work that began without a plan goes on, its steps skipped", ctx do
      actor = on_request(ctx, ctx.request)
      {:ok, _} = Drafts.take(ctx.request, ctx.sales.id, ctx.admin)

      assert %{"Analyze" => analyze, "review" => review, "draft" => %{state: "next"}} =
               steps(ctx, actor)

      assert {analyze.state, review.state} == {"skipped", "skipped"}
    end

    test "the assistant starts drafts without a reviewed plan when told to", ctx do
      actor = on_request(ctx, ctx.request)
      args = %{request: ctx.request.id, without_plan: true}
      assert {:ok, _} = run(IntakeTools, :create_pipeline_draft, args, ctx, actor)
      assert length(drafts(ctx)) == 2
    end

    test "name every pipeline without a draft, and get_request has them", ctx do
      {:ok, _} = Submissions.plan(ctx.request, ctx.admin, %{decisions: "Retry both"})
      review!(ctx, ctx.request)
      actor = on_request(ctx, ctx.request)

      assert %{"draft" => create} = steps(ctx, actor)
      assert create.step == "Create a draft of quotation line and quotation package line"
      assert create.state == "next"
      assert create.how =~ "create_pipeline_draft"

      {:ok, _} = Drafts.take(ctx.request, ctx.sales.id, ctx.admin)
      assert %{"draft" => create} = steps(ctx, actor)
      assert create.step == "Create a draft of quotation package line"

      {:ok, _} = Drafts.take(ctx.request, ctx.package.id, ctx.admin)
      assert %{"draft" => %{state: "done"}, "change" => %{state: "next"}} = steps(ctx, actor)
    end

    test "stop at a person's step, in every stage", ctx do
      approve = request!(ctx, [ctx.sales], :submitted)
      briefing = briefing(ctx, approve)
      assert briefing =~ "Approve"
      assert briefing =~ "(a person's)"
      assert briefing =~ "Stop here"

      approved = request!(ctx, [ctx.sales], :approved)
      briefing = briefing(ctx, approved)
      assert briefing =~ "[next] Start building"
      assert briefing =~ ~s("to": "in_progress")

      draft = request!(ctx, [ctx.sales], :draft)
      assert briefing(ctx, draft) =~ "submit_request"
    end
  end

  # The first session: an unsubmitted request, a retry and four tests.
  test "an unsubmitted request: the open editor is refused, the request draft holds it all",
       ctx do
    request = request!(ctx, [ctx.sales], :draft)
    actor = on_request(ctx, request)
    ids = ids(request, ctx.sales)
    shared = shared_edit!(ctx, ctx.sales)
    call = &run(&1, &2, &3, ctx, actor)

    refused =
      said(
        call.(PipelinesTools, :save_pipeline_text, %{
          pipeline_id: ctx.sales.id,
          text: "name: quotation line"
        })
      )

    assert refused =~ "save_pipeline_text"
    assert refused =~ request.id
    assert refused =~ ctx.sales.id

    assert {:ok, %{"note" => note}} = call.(EditingTools, :list_editing_sessions, %{})
    assert note =~ request.id

    refused =
      said(
        call.(EditingTools, :join_editing_session, %{kind: "pipeline", document_id: ctx.sales.id})
      )

    assert refused =~ "get_pipeline_text"
    assert refused =~ request.id

    # Not approved: only when the user says to go on (they are asked each time).
    assert said(call.(PipelinesTools, :save_pipeline_text, Map.put(ids, :text, "name: x"))) =~
             "without_plan: true"

    {:ok, _} = call.(IntakeTools, :create_pipeline_draft, Map.put(ids, :without_plan, true))
    {:ok, read} = call.(PipelinesTools, :get_pipeline_text, ids)

    tests =
      Enum.map_join(~w(retries gives-up passes other), &test_yaml(&1, "line.example"))

    assert {:ok, saved} =
             call.(
               PipelinesTools,
               :save_pipeline_text,
               Map.merge(ids, %{
                 text: retried(read.text),
                 tests: tests,
                 expected_updated_at: to_string(read.updated_at)
               })
             )

    assert saved.request == request.id
    assert [%{draft: %{definition: %{"description" => "Retries"}} = draft}] = drafts(ctx, request)
    assert length(all_tests(ctx)) == 4
    assert Enum.all?(all_tests(ctx), &(&1.request_draft_id == draft.id))

    # Neither the pipeline nor what people have open changed.
    assert live(ctx, ctx.sales).updated_at == ctx.sales.updated_at
    assert Session.snapshot(shared).document["description"] == "Mine"
  end

  # The second: "Start building", two pipelines, both joined.
  test "an approved request: start, drafts of both, no editor joined, stop at a person", ctx do
    scenarios = ["Line retried", "Package retried"]
    request = request!(ctx, [ctx.sales, ctx.package], :approved, scenarios)
    actor = on_request(ctx, request)
    call = &run(&1, &2, &3, ctx, actor)

    for pipeline <- [ctx.sales, ctx.package] do
      shared_edit!(ctx, pipeline)

      refused =
        said(
          call.(EditingTools, :join_editing_session, %{
            kind: "pipeline",
            document_id: pipeline.id
          })
        )

      assert refused =~ pipeline.id
      assert refused =~ "request"
    end

    # Without the user's word on it, the action itself refuses.
    move = %{request: request.id, to: :in_progress}
    assert said(call.(IntakeTools, :change_request_status, move)) =~ "has not allowed"

    assert {:ok, moved} =
             IntakeTools
             |> Ash.ActionInput.for_action(:change_request_status, move,
               actor: actor,
               tenant: ctx.tenant.id,
               context: %{person_allowed: true}
             )
             |> Ash.run_action()

    # The plan comes first, and a person reviews it.
    assert moved.next =~ "analysis"
    start = %{request: request.id}
    assert said(call.(IntakeTools, :create_pipeline_draft, start)) =~ "plan comes first"

    for pipeline <- [ctx.sales, ctx.package] do
      tests = test_yaml("early", pipeline.host_pattern)
      args = Map.put(ids(request, pipeline), :tests, tests)
      assert said(call.(PipelinesTools, :save_pipeline_text, args)) =~ "plan comes first"
    end

    analysis = %{request: request.id, analysis: "Neither patch is retried today"}
    assert {:ok, %{next: "Make a plan" <> _}} = call.(WorkTools, :plan_request, analysis)

    plan = %{request: request.id, decisions: "Retry both on EXIST2"}
    assert {:ok, %{next: "Create the tasks" <> _}} = call.(WorkTools, :plan_request, plan)

    none = %{request: request.id, no_tasks: true}
    assert {:ok, %{next: "Review the plan" <> _}} = call.(WorkTools, :plan_request, none)
    assert said(call.(IntakeTools, :create_pipeline_draft, start)) =~ "not reviewed"
    assert %{"review" => %{state: "next", who: "a person"}} = steps(ctx, actor, request)

    # A plan somebody wrote is not replaced unread, nor marked by the tool.
    replaced = said(call.(WorkTools, :plan_request, %{plan | decisions: "Other"}))
    assert replaced =~ "already has a text"

    assert said(call.(WorkTools, :plan_request, %{request: request.id, checked: ["plan"]})) =~
             "Unknown sections"

    {:ok, read} = call.(IntakeTools, :get_request, %{request: request.id})
    assert %{decisions: "Retry both on EXIST2", review: "not reviewed"} = read.plan
    kept = %{decisions: "Retry both on EXIST2. Twice.", request: request.id}
    kept = Map.put(kept, :expected_updated_at, DateTime.to_iso8601(read.updated_at))
    assert {:ok, _} = call.(WorkTools, :plan_request, kept)

    # The plan is the builder's to read, as on the page.
    {:ok, seen} =
      run(
        IntakeTools,
        :get_request,
        %{request: request.id},
        ctx,
        TestHelpers.member_with_key(ctx.tenant, :log_viewer)
      )

    assert seen.plan == nil

    review!(ctx, request)
    assert {:ok, started} = call.(IntakeTools, :create_pipeline_draft, start)

    # One thing comes next, and nothing says "linked: false" of a linked one.
    assert started.note =~ "Next come the tests, not the change"
    assert started.left.next =~ "Write one test for each"
    assert [%{started: true} = first, _second] = started.request_drafts
    refute Map.has_key?(first, :linked) or Map.has_key?(first, :newly_linked)

    rows = fetch(ctx, request).scenario_changes

    for {pipeline, row} <- Enum.zip([ctx.sales, ctx.package], rows) do
      ids = ids(request, pipeline)
      {:ok, read} = call.(PipelinesTools, :get_pipeline_text, ids)

      change =
        Map.merge(ids, %{
          text: retried(read.text),
          expected_updated_at: to_string(read.updated_at)
        })

      # The tests come before the change, alone or sent with it.
      tests = test_yaml(row["text"], pipeline.host_pattern)

      for early <- [change, Map.put(change, :tests, tests)] do
        refused = said(call.(PipelinesTools, :save_pipeline_text, early))
        assert refused =~ "the tests come before the change"
        assert refused =~ "without_agreed_tests: true"
      end

      assert {:ok, saved} =
               call.(PipelinesTools, :save_pipeline_text, Map.put(ids, :tests, tests))

      assert saved.left.said =~ "no test"
      assert saved.note =~ "not changed yet"
      test = Enum.find(all_tests(ctx), &(&1.name == row["text"]))

      {:ok, _} =
        call.(WorkTools, :plan_request, %{
          request: request.id,
          scenarios: [%{"id" => row["id"], "tests" => [test.id]}]
        })
    end

    steps = steps(ctx, actor, request)
    assert steps["start"].state == "done"
    assert steps["draft"].state == "done"
    assert steps["change"].state == "open"
    assert steps["write"].state == "done"
    assert %{state: "next", who: "a person", how: how} = steps["agree"]
    assert how =~ "Stop here"
    assert steps["agree"].number < steps["change"].number

    ids = ids(request, ctx.sales)
    {:ok, read} = call.(PipelinesTools, :get_pipeline_text, ids)
    read_at = %{text: retried(read.text), expected_updated_at: to_string(read.updated_at)}
    save = &call.(PipelinesTools, :save_pipeline_text, Map.merge(ids, &1))
    assert said(save.(read_at)) =~ "ask them to agree"

    # Agreed on by a person, the change is saved, and their word holds.
    agree!(ctx, request)

    assert %{"agree" => %{state: "done"}, "change" => %{state: "next"}} =
             steps(ctx, actor, request)

    assert {:ok, _} = save.(read_at)
    assert %{"agree" => %{state: "done"}} = steps(ctx, actor, request)

    for pipeline <- [ctx.sales, ctx.package],
        do: assert(live(ctx, pipeline).updated_at == pipeline.updated_at)
  end

  test "an agreed test that fails before the change is expected to, and fails after it", ctx do
    request = request!(ctx, [ctx.sales], :in_progress, ["Line retried"])
    {:ok, _} = Drafts.take(request, ctx.sales.id, ctx.admin)
    actor = on_request(ctx, request)
    call = &run(&1, &2, &3, ctx, actor)
    ids = ids(request, ctx.sales)

    tests = String.replace(test_yaml("retried", "line.example"), "value: 200", "value: 201")
    {:ok, _} = call.(PipelinesTools, :save_pipeline_text, Map.put(ids, :tests, tests))
    [test] = all_tests(ctx)
    [row] = fetch(ctx, request).scenario_changes
    link = %{request: request.id, scenarios: [%{"id" => row["id"], "tests" => [test.id]}]}
    {:ok, _} = call.(WorkTools, :plan_request, link)

    standing = fn ->
      {:ok, [entry], _tests} = ScenarioChanges.judged(fetch(ctx, request))
      {entry.standing, entry.before_change?}
    end

    assert standing.() == {:waiting, true}
    agree!(ctx, request)
    assert standing.() == {:before_change, true}

    {:ok, read} = call.(PipelinesTools, :get_pipeline_text, ids)
    change = %{text: retried(read.text), expected_updated_at: to_string(read.updated_at)}

    assert {:ok, saved} =
             call.(PipelinesTools, :save_pipeline_text, Map.merge(ids, change))

    assert standing.() == {:failing, false}
    assert saved.left.said =~ "a failing test"
  end

  test "a draft is changed before its tests only on the person's word, asked each time", ctx do
    request = request!(ctx, [ctx.sales], :in_progress, ["Line retried"])
    {:ok, _} = Drafts.take(request, ctx.sales.id, ctx.admin)
    actor = on_request(ctx, request)
    id = actor.__metadata__.api_key.conversation_id
    {:ok, server} = Conversations.open(id)
    on_exit(fn -> if Process.alive?(server), do: GenServer.stop(server) end)
    Phoenix.PubSub.subscribe(Alternera.PubSub, ConversationServer.topic(id))
    ids = ids(request, ctx.sales)
    {:ok, read} = run(PipelinesTools, :get_pipeline_text, ids, ctx, actor)

    args =
      Map.merge(ids, %{
        text: retried(read.text),
        expected_updated_at: to_string(read.updated_at)
      })

    ask = fn args ->
      Permissions.ask(id, %{
        tool_name: "mcp__alternera__save_pipeline_text",
        input: %{"input" => Map.new(args, fn {key, value} -> {to_string(key), value} end)},
        tool_use_id: nil,
        user_id: ctx.admin.id
      })
    end

    assert {:ok, {:refused, message}} = ask.(args)
    assert message =~ "the tests come before the change"
    refute_received {:assistant, _, {:permission_requested, _}}

    args = Map.put(args, :without_agreed_tests, true)

    for _time <- 1..2 do
      call = Task.async(fn -> ask.(args) end)
      assert_receive {:assistant, _, {:permission_requested, card}}, 5_000
      assert card.title =~ "Before the tests are agreed on"
      :ok = Permissions.answer(id, card.req_id, :allow_session, ctx.admin)
      assert {:ok, :allowed} = Task.await(call)
    end

    assert {:ok, _} = run(PipelinesTools, :save_pipeline_text, args, ctx, actor)

    # A client of the person's own is not held back.
    own = TestHelpers.member_with_key(ctx.tenant, :developer)
    {:ok, read} = run(PipelinesTools, :get_pipeline_text, ids, ctx, own)
    again = %{text: read.text, expected_updated_at: to_string(read.updated_at)}
    assert {:ok, _} = run(PipelinesTools, :save_pipeline_text, Map.merge(ids, again), ctx, own)
  end

  test "a plan links the pipelines it changes, so that the page names them all", ctx do
    request = request!(ctx, [ctx.sales], :in_progress)
    actor = on_request(ctx, request)
    plan = %{request: request.id, decisions: "Both", pipelines: ["quotation package line"]}
    assert {:ok, planned} = run(WorkTools, :plan_request, plan, ctx, actor)

    assert Enum.map(planned.pipelines, & &1.name) == [
             "quotation line",
             "quotation package line"
           ]

    assert %{"draft" => %{step: "Create a draft of quotation line and quotation package line"}} =
             steps(ctx, actor, request)

    again = %{request: request.id, pipelines: [ctx.package.id, ctx.sales.id]}
    assert {:ok, %{pipelines: [_, _]}} = run(WorkTools, :plan_request, again, ctx, actor)

    unknown = %{request: request.id, pipelines: ["nobody"]}
    assert said(run(WorkTools, :plan_request, unknown, ctx, actor)) =~ "No pipeline nobody"
  end

  test "nobody is asked to allow a save that the missing plan refuses", ctx do
    actor = on_request(ctx, ctx.request)
    id = actor.__metadata__.api_key.conversation_id
    {:ok, server} = Conversations.open(id)
    on_exit(fn -> if Process.alive?(server), do: GenServer.stop(server) end)
    Phoenix.PubSub.subscribe(Alternera.PubSub, ConversationServer.topic(id))

    save = fn ->
      Permissions.ask(id, %{
        tool_name: "mcp__alternera__save_pipeline_text",
        input: %{
          "input" => %{
            "request" => ctx.request.id,
            "pipeline" => ctx.sales.name,
            "tests" => "- name: Retries"
          }
        },
        tool_use_id: nil,
        user_id: ctx.admin.id
      })
    end

    assert {:ok, {:refused, message}} = save.()
    assert message =~ "plan comes first"
    refute_received {:assistant, _, {:permission_requested, _}}
    briefing = &RequestWork.briefing(elem(RequestWork.of_conversation(id), 1), &1)
    assert briefing.(ctx.admin) =~ "prepare nothing"

    # With a draft there, the user is asked as for any save.
    {:ok, _} = Drafts.take(ctx.request, ctx.sales.id, ctx.admin)
    call = Task.async(save)
    assert_receive {:assistant, _, {:permission_requested, card}}, 5_000
    assert card.title =~ "request draft"
    :ok = Permissions.answer(id, card.req_id, :deny, ctx.admin)
    assert {:ok, :denied} = Task.await(call)
    refute briefing.(ctx.admin) =~ "prepare nothing"
  end

  test "a call that says the pipeline itself is asked about every time, the others never", ctx do
    actor = on_request(ctx, ctx.request)
    id = actor.__metadata__.api_key.conversation_id
    {:ok, server} = Conversations.open(id)
    on_exit(fn -> if Process.alive?(server), do: GenServer.stop(server) end)
    Phoenix.PubSub.subscribe(Alternera.PubSub, ConversationServer.topic(id))

    ask = fn tool, args ->
      Permissions.ask(id, %{
        tool_name: "mcp__alternera__" <> tool,
        input: %{"input" => args},
        tool_use_id: nil,
        user_id: ctx.admin.id
      })
    end

    document = %{"kind" => "pipeline", "document_id" => ctx.sales.id}
    assert {:ok, :allowed} = ask.("join_editing_session", Map.put(document, "watch", true))
    assert {:ok, {:refused, _}} = ask.("join_editing_session", document)
    refute_received {:assistant, _, {:permission_requested, _}}

    for tool <- ~w(join_editing_session apply_editing_ops apply_editing_text), _time <- 1..2 do
      call = Task.async(fn -> ask.(tool, Map.put(document, "pipeline_itself", true)) end)
      assert_receive {:assistant, _, {:permission_requested, card}}, 5_000
      assert card.title =~ "Changes the pipeline itself"
      :ok = Permissions.answer(id, card.req_id, :allow_session, ctx.admin)
      assert {:ok, :allowed} = Task.await(call)
    end
  end

  test "on a request, what goes past its drafts is asked about whatever was allowed", ctx do
    actor = on_request(ctx, ctx.request)
    {:ok, work} = RequestWork.current(actor)
    asks? = &RequestWork.always_asks?(work, &1, &2)

    for tool <- ~w(create_pipeline_release activate_pipeline_release delete_pipeline
                   set_pipeline_release_control create_pipeline_from_exchange),
        do: assert(asks?.(tool, %{}) and not RequestWork.always_asks?(nil, tool, %{}))

    # A pipeline that is not there yet, and every spelling of true.
    assert asks?.("save_pipeline_text", %{"text" => "name: New"})
    refute asks?.("save_pipeline_text", %{"request" => ctx.request.id})

    for yes <- [true, "true", "1"] do
      assert asks?.("apply_editing_ops", %{"pipeline_itself" => yes})
      assert asks?.("create_pipeline_draft", %{"without_plan" => yes})
    end
  end

  test "nobody is asked about a status that is a person's to set", ctx do
    request = request!(ctx, [ctx.sales], :submitted)
    id = on_request(ctx, request).__metadata__.api_key.conversation_id
    {:ok, server} = Conversations.open(id)
    on_exit(fn -> if Process.alive?(server), do: GenServer.stop(server) end)

    for {to, why} <- [
          {"approved", "a person's"},
          {"built", "a person's"},
          {"in_progress", "only an approved one"}
        ] do
      assert {:ok, {:refused, message}} =
               Permissions.ask(id, %{
                 tool_name: "mcp__alternera__change_request_status",
                 input: %{"input" => %{"request" => request.id, "to" => to}},
                 tool_use_id: nil,
                 user_id: ctx.admin.id
               })

      assert message =~ why
    end
  end

  defp agree!(ctx, request) do
    request = fetch(ctx, request)
    {:ok, entries, _tests} = ScenarioChanges.judged(request)
    {:ok, _} = TestAgreements.agree(request, ctx.admin, Map.new(entries, &{&1.id, &1.seen}))
  end

  defp review!(ctx, request) do
    request = fetch(ctx, request)
    {:ok, tasks} = Tasks.list(ctx.tenant.id, ctx.admin, %{intake_id: request.id})
    seen = Plan.seen(request, tasks)
    {:ok, attrs} = Plan.reviewed_attrs(request, tasks, seen, %{"by" => "Ada"})
    {:ok, _} = Submissions.plan(request, ctx.admin, attrs)
  end

  defp briefing(ctx, request) do
    actor = on_request(ctx, request)
    {:ok, work} = RequestWork.current(actor)
    RequestWork.briefing(work, actor)
  end

  # The steps of get_request by what they are, told from their words.
  defp steps(ctx, actor, request \\ nil) do
    request = request || ctx.request
    {:ok, read} = run(IntakeTools, :get_request, %{request: request.id}, ctx, actor)

    for step <- read.flow.steps, into: %{} do
      id =
        cond do
          step.step =~ "Start building" -> "start"
          step.step =~ "Review the plan" -> "review"
          step.step =~ "Create a draft" -> "draft"
          step.step =~ "Change the draft" -> "change"
          step.step =~ "Write" -> "write"
          step.step =~ "Agree" -> "agree"
          true -> step.step
        end

      {id, step}
    end
  end

  defp changed(ctx), do: Enum.filter(drafts(ctx), &(&1.draft.save_number > 0))

  defp all_tests(ctx),
    do: Ash.read!(PipelineTest, action: :any, authorize?: false, tenant: ctx.tenant.id)

  # Somebody's unsaved edit in the pipeline's open editor.
  defp shared_edit!(ctx, pipeline) do
    {:ok, pid} = Sessions.open(Sessions.key(ctx.tenant.id, :pipeline, pipeline.id))
    {:ok, participant, _snap} = Session.join(pid, ctx.admin)

    {:ok, _rev} =
      Session.apply(pid, participant, %{
        "type" => "set_meta",
        "field" => "description",
        "value" => "Mine"
      })

    pid
  end
end
