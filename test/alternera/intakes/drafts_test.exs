defmodule Alternera.Intakes.DraftsTest do
  @moduledoc """
  A request's draft of a pipeline: taken from the pipeline as saved, worked
  on in an editing session and saved while the pipeline stays as it was, how
  far behind it is, and who may do what. Then its tests: they belong to
  the draft, run on it, and count for nothing of the pipeline's, until the
  draft is put into its pipeline.
  """

  use Alternera.DataCase, async: true

  import Alternera.ListFixtures, only: [create_http_exchange: 2]
  import Alternera.SpecsFixtures

  alias Alternera.Editing.Session
  alias Alternera.Editing.Sessions
  alias Alternera.Intakes.Built
  alias Alternera.Intakes.Drafts
  alias Alternera.Intakes.Submissions
  alias Alternera.Intakes.Types
  alias Alternera.Pipelines.Pipeline
  alias Alternera.Pipelines.RequestDraft
  alias Alternera.Pipelines.Schema
  alias Alternera.Pipelines.SchemaRegistry.UsedBy
  alias Alternera.TestHelpers
  alias Alternera.Testing.PipelineTest
  alias Alternera.Testing.PipelineTests

  setup do
    tenant = TestHelpers.create_tenant()
    admin = member(tenant, "tenant_admin")

    {:ok, type} =
      Types.create(tenant.id, admin, %{key: "request", name: "Request"}, [
        %{"key" => "purpose", "label" => "Purpose", "type" => "long_text"}
      ])

    pipeline = add_pipeline(tenant, "orders.example")
    ctx = %{tenant: tenant, admin: admin, type: type, pipeline: pipeline}
    Map.put(ctx, :request, request!(ctx, "Retry of a failed line", [pipeline]))
  end

  defp tag(value) do
    %{
      "id" => "tag",
      "plugin" => "rewrite",
      "settings" => %{"rewrites" => [%{"type" => "headers", "set" => %{"x-part" => value}}]}
    }
  end

  defp add_pipeline(tenant, host) do
    Pipeline
    |> Ash.Changeset.for_create(:create, %{
      tenant_id: tenant.id,
      name: "Orders #{System.unique_integer([:positive])}",
      host_pattern: host,
      implementation: [%{"id" => "up", "type" => "upstream"}],
      after: [tag("1")]
    })
    |> Ash.create!(authorize?: false, tenant: tenant.id)
  end

  defp request!(ctx, title, pipelines) do
    {:ok, request} = Submissions.start(ctx.tenant.id, ctx.admin, ctx.type.id, title, %{}, [])
    {:ok, request} = Submissions.get(ctx.tenant.id, ctx.admin, request.id)

    for pipeline <- pipelines,
        do: {:ok, _link} = Submissions.link(request, ctx.admin, :pipeline, pipeline.id)

    {:ok, request} = Submissions.get(ctx.tenant.id, ctx.admin, request.id)
    request
  end

  defp save_pipeline(pipeline, value) do
    pipeline
    |> Ash.Changeset.for_update(:update, %{after: [tag(value)]})
    |> Ash.update!(authorize?: false, tenant: pipeline.tenant_id)
  end

  defp stored(%{tenant: tenant}, resource, id),
    do: Ash.get!(resource, id, authorize?: false, tenant: tenant.id)

  defp take!(ctx, request \\ nil) do
    {:ok, draft} = Drafts.take(request || ctx.request, ctx.pipeline.id, ctx.admin)
    draft
  end

  defp open!(ctx, draft) do
    key = Sessions.key(ctx.tenant.id, :request_draft, draft.id)
    {:ok, session, me, snapshot} = Sessions.open_and_join(key, ctx.admin, [], idle_ms: 60_000)

    on_exit(fn ->
      if pid = Sessions.lookup(key),
        do: DynamicSupervisor.terminate_child(Alternera.Editing.SessionSupervisor, pid)
    end)

    {session, me, snapshot}
  end

  defp set_tag(id \\ "tag", value),
    do: %{"type" => "set_settings", "id" => id, "settings" => tag(value)["settings"]}

  defp value(%{after: [%{"settings" => %{"rewrites" => [%{"set" => set}]}}]}), do: set["x-part"]
  defp value(%RequestDraft{definition: definition}), do: value(RequestDraft.attrs(definition))

  # A test of the pipeline as saved now, or of the draft given.
  defp saved_test(ctx, opts \\ []) do
    exchange =
      create_http_exchange(ctx.tenant, %{
        url: "http://#{ctx.pipeline.host_pattern}/orders/1",
        status_code: 200,
        upstream: "called",
        applied_pipeline_ids: [ctx.pipeline.id],
        response_headers: %{"content-type" => "application/json"},
        response_storage_type: :inline_text,
        response_text_body: ~s({"a":1}),
        response_body_size: 7
      })

    {:ok, test} =
      PipelineTests.save_from_exchange(
        exchange.id,
        ctx.pipeline.id,
        ctx.admin,
        ctx.tenant.id,
        opts
      )

    test
  end

  describe "taking a draft" do
    test "copies the pipeline as saved and names its revision", ctx do
      pipeline = save_pipeline(ctx.pipeline, "2")
      draft = take!(ctx)

      assert draft.base_revision == pipeline.revision
      assert draft.save_number == 0
      assert value(draft) == "2"
      assert draft.definition["name"] == pipeline.name
      assert Drafts.changes(draft) == %{steps: 0, settings: 0}
    end

    test "needs a link, an open request, a pipeline and no draft before it", ctx do
      other = add_pipeline(ctx.tenant, "other.example")
      assert {:error, :not_linked} = Drafts.take(ctx.request, other.id, ctx.admin)

      take!(ctx)
      assert {:error, :already_taken} = Drafts.take(ctx.request, ctx.pipeline.id, ctx.admin)

      assert {:error, :closed} =
               Drafts.take(%{ctx.request | status: :built}, ctx.pipeline.id, ctx.admin)

      gone = request!(ctx, "Another", [other])
      Ash.destroy!(other, authorize?: false, tenant: ctx.tenant.id)
      assert {:error, :gone} = Drafts.take(gone, other.id, ctx.admin)
    end

    test "a pipeline named on one of the request's flows will do for a link", ctx do
      other = add_pipeline(ctx.tenant, "other.example")
      flow = %{"id" => "f1", "name" => "Orders", "pipeline_id" => other.id}
      request = %{request!(ctx, "By its flow", []) | flows: [flow]}

      assert Drafts.candidates(request, []) == [{other.id, other.name}]
      assert {:ok, draft} = Drafts.take(request, other.id, ctx.admin)
      assert draft.pipeline_id == other.id
    end

    test "is a pipeline writer's; every member reads, another tenant's none", ctx do
      viewer = member(ctx.tenant, "log_viewer")
      assert {:error, %Ash.Error.Forbidden{}} = Drafts.take(ctx.request, ctx.pipeline.id, viewer)

      draft = take!(ctx)
      assert {:ok, [%{draft: %{id: id}}]} = Drafts.for_request(ctx.request, viewer)
      assert id == draft.id
      assert {:error, _forbidden} = Drafts.discard(draft, viewer)

      stranger = member(TestHelpers.create_tenant(), "tenant_admin")
      assert {:ok, []} = Drafts.for_request(ctx.request, stranger)
    end

    test "the switcher's list is of the open requests, with how far behind each is", ctx do
      take!(ctx)
      save_pipeline(ctx.pipeline, "2")
      take!(ctx, request!(ctx, "Another request", [ctx.pipeline]))

      assert {:ok, [another, retry]} =
               Drafts.for_pipeline(ctx.pipeline.id, ctx.admin, ctx.tenant.id)

      assert {another.request.title, another.behind} == {"Another request", 0}
      assert {retry.request.title, retry.behind} == {"Retry of a failed line", 1}

      ctx.request
      |> Ecto.Changeset.change(status: :declined)
      |> Alternera.Repo.update!()

      assert {:ok, [%{request: %{title: "Another request"}}]} =
               Drafts.for_pipeline(ctx.pipeline.id, ctx.admin, ctx.tenant.id)
    end
  end

  describe "editing a draft" do
    test "a save writes the draft and leaves the pipeline as it was", ctx do
      draft = take!(ctx)
      {session, me, _snapshot} = open!(ctx, draft)

      assert {:ok, _rev} = Session.apply(session, me, set_tag("draft"))
      assert {:ok, %{request_draft_id: id, created: false}} = Session.commit(session, me)
      assert id == draft.id

      saved = stored(ctx, RequestDraft, draft.id)
      assert value(saved) == "draft"
      assert saved.save_number == 1
      assert saved.saved_by_id == ctx.admin.id
      assert saved.saved_at
      assert Drafts.changes(saved) == %{steps: 1, settings: 0}

      pipeline = stored(ctx, Pipeline, ctx.pipeline.id)
      assert value(pipeline) == "1"
      assert pipeline.revision == ctx.pipeline.revision
      assert pipeline.updated_at == ctx.pipeline.updated_at

      laid = RequestDraft.pipeline(saved, pipeline)
      assert {laid.id, value(laid)} == {pipeline.id, "draft"}

      assert {:ok, _rev} = Session.apply(session, me, set_tag("again"))
      assert {:ok, _info} = Session.commit(session, me)
      assert stored(ctx, RequestDraft, draft.id).save_number == 2
    end

    test "a save of the pipeline does not disturb an open draft", ctx do
      draft = take!(ctx)
      {session, me, _snapshot} = open!(ctx, draft)
      {:ok, _rev} = Session.apply(session, me, set_tag("draft"))

      save_pipeline(ctx.pipeline, "2")

      assert Session.snapshot(session).diverged == nil
      assert {:ok, _info} = Session.commit(session, me)
      assert value(stored(ctx, RequestDraft, draft.id)) == "draft"
      assert value(stored(ctx, Pipeline, ctx.pipeline.id)) == "2"
    end

    test "a save the pipeline would refuse is refused", ctx do
      draft = take!(ctx)
      {session, me, _snapshot} = open!(ctx, draft)

      {:ok, _rev} =
        Session.apply(session, me, %{
          "type" => "set_settings",
          "id" => "tag",
          "settings" => %{"rewrites" => [%{"type" => "nonsense"}]}
        })

      assert %{"tag" => [_ | _]} = Session.snapshot(session).errors
      assert {:error, %Ash.Error.Invalid{}} = Session.commit(session, me)
      assert value(stored(ctx, RequestDraft, draft.id)) == "1"
    end

    test "a write from elsewhere is a divergence that names who saved", ctx do
      draft = take!(ctx)
      {session, me, _snapshot} = open!(ctx, draft)
      {:ok, _rev} = Session.apply(session, me, set_tag("mine"))

      other = member(ctx.tenant, "developer")

      draft
      |> Ash.Changeset.for_update(
        :update,
        %{definition: Map.put(draft.definition, "after", [tag("theirs")])},
        actor: other,
        tenant: ctx.tenant.id
      )
      |> Ash.update!()

      assert {:error, {:base_moved, %{by_user_id: by}}} = Session.commit(session, me)
      assert by == other.id
      assert {:ok, _info} = Session.resolve_divergence(session, me, :overwrite)
      assert value(stored(ctx, RequestDraft, draft.id)) == "mine"
    end

    test "discarding the draft ends its session and takes its working copy", ctx do
      draft = take!(ctx)
      {session, me, _snapshot} = open!(ctx, draft)
      ref = Process.monitor(session)
      {:ok, _rev} = Session.apply(session, me, set_tag("draft"))

      assert :ok = Drafts.discard(draft, ctx.admin)
      assert_receive {:DOWN, ^ref, :process, _pid, :normal}, 2_000

      assert {:ok, nil} = Sessions.draft(Sessions.key(ctx.tenant.id, :request_draft, draft.id))
      assert {:ok, []} = Drafts.for_request(ctx.request, ctx.admin)
    end
  end

  test "a request closed since is not given a draft, nor its draft saved", ctx do
    draft = take!(ctx)
    other = add_pipeline(ctx.tenant, "other.example")
    {:ok, _link} = Submissions.link(ctx.request, ctx.admin, :pipeline, other.id)
    Phoenix.PubSub.subscribe(Alternera.PubSub, RequestDraft.topic(ctx.tenant.id))

    {:ok, request} = Submissions.submit(ctx.request, ctx.admin, %{})
    {:ok, declined} = Submissions.transition(request, ctx.admin, :declined)
    id = draft.id
    assert_receive {:request_draft_changed, _tenant_id, ^id, _meta}
    refute Drafts.open?(draft)

    # `ctx.request` was read while it was open.
    assert {:error, error} = Drafts.take(ctx.request, other.id, ctx.admin)
    assert Exception.message(error) =~ "drafts cannot be changed"

    save = fn ->
      draft
      |> Ash.Changeset.for_update(:update, %{definition: draft.definition},
        actor: ctx.admin,
        tenant: ctx.tenant.id
      )
      |> Ash.update()
    end

    assert {:error, error} = save.()
    assert Exception.message(error) =~ "drafts cannot be changed"

    {:ok, _request} = Submissions.transition(declined, ctx.admin, :submitted)
    assert_receive {:request_draft_changed, _tenant_id, ^id, _meta}
    assert {:ok, _saved} = save.()
  end

  test "a registry schema only a draft or its tests name is in use", ctx do
    names = fn -> UsedBy.of(ctx.tenant.id, "shop/Order") |> elem(1) end

    {:ok, schema} =
      Schema.create(
        %{tenant_id: ctx.tenant.id, name: "shop/Order", body: %{"type" => "object"}},
        actor: ctx.admin,
        tenant: ctx.tenant.id
      )

    draft = take!(ctx)
    assert names.() == []

    check = %{
      "id" => "check",
      "plugin" => "validate",
      "settings" => %{"schema" => %{"$ref" => "registry:shop/Order"}}
    }

    draft
    |> Ash.Changeset.for_update(
      :update,
      %{definition: Map.put(draft.definition, "before", [check])},
      actor: ctx.admin,
      tenant: ctx.tenant.id
    )
    |> Ash.update!()

    assert [%{kind: :step, pipeline_name: name}] = names.()
    assert name == ctx.pipeline.name <> " (a request's draft)"
    assert {:error, error} = Schema.destroy(schema, actor: ctx.admin, tenant: ctx.tenant.id)
    assert Exception.message(error) =~ "in use by"
  end

  test "a request that holds a draft is not marked as built", ctx do
    draft = take!(ctx)

    request =
      ctx.request |> Ecto.Changeset.change(status: :in_progress) |> Alternera.Repo.update!()

    build = fn ->
      request
      |> Ash.Changeset.for_update(:transition, %{to: :built},
        actor: ctx.admin,
        tenant: ctx.tenant.id
      )
      |> Ash.update()
    end

    assert {:error, error} = build.()
    assert Exception.message(error) =~ "still has a draft of #{ctx.pipeline.name}"

    :ok = Drafts.discard(draft, ctx.admin)
    assert {:ok, %{status: :built}} = build.()
  end

  describe "tests" do
    setup ctx do
      own = saved_test(ctx)
      draft = take!(ctx)

      draft =
        draft
        |> Ash.Changeset.for_update(
          :update,
          %{definition: Map.put(draft.definition, "after", [tag("draft")])},
          actor: ctx.admin,
          tenant: ctx.tenant.id
        )
        |> Ash.update!()

      %{own: own, draft: draft, asked: saved_test(ctx, request_draft: draft, name: "As asked")}
    end

    test "one written for a draft is not among the pipeline's", ctx do
      opts = [actor: ctx.admin, tenant: ctx.tenant.id]
      assert ctx.asked.request_draft_id == ctx.draft.id

      assert [own] = PipelineTest.list_for_pipeline!(ctx.pipeline.id, opts)
      assert own.id == ctx.own.id
      assert [%{id: id}] = Ash.read!(PipelineTest, opts)
      assert id == ctx.own.id

      assert [asked] = PipelineTest.list_for_requests!(ctx.pipeline.id, opts)
      assert asked.id == ctx.asked.id
      assert [_stub] = asked.stubs
    end

    test "a run on the pipeline leaves the draft's out; a run on the draft takes both", ctx do
      scope = {:pipeline, ctx.pipeline.id}
      assert {:ok, _run, [result]} = PipelineTests.run_scope(scope, ctx.tenant.id)

      assert {result.pipeline_test_id, result.outcome, result.request_draft_id} ==
               {ctx.own.id, :passed, nil}

      assert {:ok, run, results} =
               PipelineTests.run_scope({:request_draft, ctx.draft}, ctx.tenant.id)

      assert run.scope["request_draft_id"] == ctx.draft.id

      # The pipeline's test expects the header the pipeline sets, not the
      # draft's; the draft's own expects the draft's.
      assert Map.new(results, &{&1.pipeline_test_id, &1.outcome}) ==
               %{ctx.own.id => :failed, ctx.asked.id => :passed}

      assert Enum.all?(
               results,
               &(&1.request_draft_id == ctx.draft.id and &1.pipeline_version_id == nil)
             )

      # What failed on the draft says nothing of the pipeline.
      ids = [ctx.pipeline.id]
      own = ctx.own.id
      latest = PipelineTests.latest_results(ids, ctx.tenant.id)
      assert %{^own => %{outcome: :passed}} = latest
      assert map_size(latest) == 1
      assert PipelineTests.failing_tests(scope, ctx.tenant.id) == []
      assert [%{outcome: :passed}] = PipelineTests.history(ctx.own, ctx.tenant.id)

      assert [%{id: ^own}] =
               PipelineTests.failing_tests({:request_draft, ctx.draft}, ctx.tenant.id)

      assert %{^own => %{outcome: :failed}} =
               PipelineTests.latest_results(ids, ctx.tenant.id, ctx.draft.id)

      assert [%{outcome: :passed}] = PipelineTests.history(ctx.asked, ctx.tenant.id)
    end

    test "one run on its own runs on its draft", ctx do
      assert PipelineTests.run(ctx.asked, ctx.tenant.id).outcome == :passed

      assert {:ok, _run, [%{outcome: :passed, request_draft_id: id}]} =
               PipelineTests.run_scope({:test, ctx.asked}, ctx.tenant.id)

      assert id == ctx.draft.id
    end

    test "is changed with the stale-write check a pipeline's has", ctx do
      opts = [actor: ctx.admin, tenant: ctx.tenant.id]
      seen = ctx.asked.updated_at
      changes = fn name -> %{name: name, expected_updated_at: seen} end

      assert {:ok, updated} = PipelineTest.update(ctx.asked, changes.("Reworded"), opts)
      assert updated.name == "Reworded"
      # As read before the write, so only the locked re-read can refuse it.
      assert {:error, _stale} = PipelineTest.update(ctx.asked, changes.("Again"), opts)
      assert :ok = PipelineTest.destroy(updated, opts)
    end

    test "names a draft of its own pipeline only", ctx do
      other = add_pipeline(ctx.tenant, "other.example")

      assert {:error, error} =
               PipelineTest.create(
                 %{
                   pipeline_id: other.id,
                   request_draft_id: ctx.draft.id,
                   name: "x",
                   input: %{"method" => "GET", "url" => "http://other.example/"}
                 },
                 actor: ctx.admin,
                 tenant: ctx.tenant.id
               )

      assert Exception.message(error) =~ "is not a draft of the test's pipeline"
    end

    test "prove the request's scenarios, by their outcome on the draft", ctx do
      {:ok, _run, _results} = PipelineTests.run_scope({:request_draft, ctx.draft}, ctx.tenant.id)
      links = Submissions.resolve_links(ctx.request)

      assert Enum.sort(Built.choice_ids(ctx.request, links)) ==
               Enum.sort([ctx.own.id, ctx.asked.id])

      asked = ctx.asked.id
      own = ctx.own.id

      assert %{^asked => %{outcome: :passed}, ^own => %{outcome: nil}} =
               Built.tests_by_id(ctx.tenant.id, [asked, own])

      assert %{tests: %{count: 1}} = Built.built(ctx.request, links)

      # Another request with the same pipeline is not offered them.
      other = request!(ctx, "Another", [ctx.pipeline])
      assert Built.choice_ids(other, Submissions.resolve_links(other)) == [ctx.own.id]
    end

    test "follow a step the draft renames, and the pipeline's do not", ctx do
      {:ok, _} =
        PipelineTest.update(ctx.asked, %{expectations: check_on("tag", ctx)},
          actor: ctx.admin,
          tenant: ctx.tenant.id
        )

      {:ok, _} =
        PipelineTest.update(ctx.own, %{expectations: check_on("tag", ctx)},
          actor: ctx.admin,
          tenant: ctx.tenant.id
        )

      {session, me, _snapshot} = open!(ctx, ctx.draft)

      {:ok, _rev} =
        Session.apply(session, me, %{
          "type" => "set_node",
          "id" => "tag",
          "field" => "step_id",
          "value" => "part"
        })

      assert {:ok, _info} = Session.commit(session, me)

      assert step_checked(ctx, ctx.asked) == "part"
      assert step_checked(ctx, ctx.own) == "tag"
    end

    test "of the request's other drafts follow a step they call", ctx do
      # The request also changes the caller, whose test checks a step of ctx.pipeline.
      caller = add_pipeline(ctx.tenant, "caller.example")
      {:ok, _link} = Submissions.link(ctx.request, ctx.admin, :pipeline, caller.id)
      {:ok, sibling} = Drafts.take(ctx.request, caller.id, ctx.admin)
      test = moved_test(ctx, caller, sibling)

      # Another request has a draft of the caller alone: it runs the saved pipeline.
      other = request!(ctx, "Another", [caller])
      {:ok, elsewhere} = Drafts.take(other, caller.id, ctx.admin)
      outside = moved_test(ctx, caller, elsewhere)

      :ok =
        PipelineTests.rename_steps(ctx.tenant.id, ctx.pipeline.id, %{"tag" => "a"}, ctx.draft.id)

      assert step_checked(ctx, test) == "a"
      assert step_checked(ctx, outside) == "tag"

      :ok =
        PipelineTests.rename_steps(ctx.tenant.id, ctx.pipeline.id, %{"tag" => "b", "a" => "c"})

      assert step_checked(ctx, test) == "a"
      assert step_checked(ctx, outside) == "b"

      # The answer of each is that of a step of the caller itself.
      :ok = PipelineTests.rename_steps(ctx.tenant.id, caller.id, %{"up" => "u"}, sibling.id)
      assert {stubbed(ctx, test), stubbed(ctx, outside)} == {["u"], ["up"]}
      :ok = PipelineTests.rename_steps(ctx.tenant.id, caller.id, %{"up" => "v", "u" => "v"})
      assert {stubbed(ctx, test), stubbed(ctx, outside)} == {["u"], ["up"]}
    end

    test "go with the draft; the pipeline's stay", ctx do
      :ok = Drafts.discard(ctx.draft, ctx.admin)
      opts = [authorize?: false, tenant: ctx.tenant.id, action: :any]
      assert {:error, _gone} = Ash.get(PipelineTest, ctx.asked.id, opts)
      assert {:ok, _own} = Ash.get(PipelineTest, ctx.own.id, opts)
    end
  end

  test "the request's other drafts are in place when one is tested", ctx do
    other = add_pipeline(ctx.tenant, "other.example")
    request = request!(ctx, "Both", [ctx.pipeline, other])
    {:ok, first} = Drafts.take(request, ctx.pipeline.id, ctx.admin)
    {:ok, second} = Drafts.take(request, other.id, ctx.admin)

    second
    |> Ash.Changeset.for_update(
      :update,
      %{definition: Map.put(second.definition, "after", [tag("second")])},
      actor: ctx.admin,
      tenant: ctx.tenant.id
    )
    |> Ash.update!()

    by_id = ctx.tenant.id |> PipelineTests.tenant_pipelines(first) |> Map.new(&{&1.id, &1})
    assert value(by_id[other.id]) == "second"
    assert value(by_id[ctx.pipeline.id]) == "1"

    # The draft as first read stands for the one stored now, and for none once discarded.
    by_id = ctx.tenant.id |> PipelineTests.tenant_pipelines(second) |> Map.new(&{&1.id, &1})
    assert value(by_id[other.id]) == "second"
    :ok = Drafts.discard(second, ctx.admin)
    assert PipelineTests.tenant_pipelines(ctx.tenant.id, second) == []
  end

  defp check_on(step, ctx) do
    %{
      "logic" => "and",
      "assertions" => [
        %{
          "id" => "a1",
          "type" => "step_request_method",
          "operator" => "equals",
          "value" => "GET",
          "pipeline_id" => ctx.pipeline.id,
          "step_id" => step
        }
      ]
    }
  end

  defp write_draft(ctx, draft, changes) do
    draft
    |> Ash.Changeset.for_update(:update, %{definition: Map.merge(draft.definition, changes)},
      actor: ctx.admin,
      tenant: ctx.tenant.id
    )
    |> Ash.update!()
  end

  # Refused with `reason`, said in words, with nothing written or announced.
  defp assert_kept(ctx, draft, reason, actor \\ nil) do
    before = stored(ctx, Pipeline, ctx.pipeline.id)
    kept = stored(ctx, RequestDraft, draft.id)
    flush_messages()

    ExUnit.CaptureLog.capture_log(fn ->
      assert {:error, refused} = Drafts.put_into_pipeline(draft, actor || ctx.admin)
      if reason, do: assert(refused == reason)
      assert Drafts.refusal(refused)
    end)

    assert stored(ctx, Pipeline, ctx.pipeline.id).revision == before.revision
    assert stored(ctx, RequestDraft, draft.id).updated_at == kept.updated_at
    refute_received {:request_draft_deleted, _tenant, _id, _meta}
  end

  defp flush_messages do
    receive do
      _message -> flush_messages()
    after
      0 -> :ok
    end
  end

  describe "putting a draft into its pipeline" do
    setup ctx do
      Phoenix.PubSub.subscribe(Alternera.PubSub, RequestDraft.topic(ctx.tenant.id))
      draft = write_draft(ctx, take!(ctx), %{"after" => [tag("draft")]})
      Map.put(ctx, :draft, draft)
    end

    test "saves the pipeline as the actor, moves the tests and ends the draft", ctx do
      own = saved_test(ctx)
      asked = saved_test(ctx, request_draft: ctx.draft, name: "As asked")
      {:ok, _run, _} = PipelineTests.run_scope({:request_draft, ctx.draft}, ctx.tenant.id)

      assert {:ok, %{changed?: true, tests: 1, pipeline: saved}} =
               Drafts.put_into_pipeline(ctx.draft, ctx.admin)

      pipeline = stored(ctx, Pipeline, ctx.pipeline.id)
      assert {value(pipeline), pipeline.revision} == {"draft", ctx.pipeline.revision + 1}
      assert saved.revision == pipeline.revision
      assert {:ok, []} = Drafts.for_request(ctx.request, ctx.admin)

      opts = [actor: ctx.admin, tenant: ctx.tenant.id]
      tests = PipelineTest.list_for_pipeline!(ctx.pipeline.id, opts)
      assert Enum.sort(Enum.map(tests, & &1.id)) == Enum.sort([own.id, asked.id])

      # What it came to on the draft says nothing of the pipeline.
      links = Submissions.resolve_links(ctx.request)
      assert asked.id in Built.choice_ids(ctx.request, links)
      assert PipelineTests.latest_results([ctx.pipeline.id], ctx.tenant.id) == %{}
      {:ok, _run, results} = PipelineTests.run_scope({:pipeline, ctx.pipeline.id}, ctx.tenant.id)
      assert %{outcome: :passed} = Enum.find(results, &(&1.pipeline_test_id == asked.id))

      id = to_string(ctx.draft.id)
      assert_received {:request_draft_deleted, _tenant, ^id, %{into_pipeline?: true}}
      refute_received {:request_draft_deleted, _tenant, ^id, _meta}
    end

    test "a draft that says what the pipeline says takes no revision", ctx do
      draft = write_draft(ctx, ctx.draft, %{"after" => [tag("1")]})
      asked = saved_test(ctx, request_draft: draft)

      assert {:ok, %{changed?: false, tests: 1}} = Drafts.put_into_pipeline(draft, ctx.admin)
      assert stored(ctx, Pipeline, ctx.pipeline.id).revision == ctx.pipeline.revision
      assert stored(ctx, PipelineTest, asked.id).request_draft_id == nil
      assert {:ok, []} = Drafts.for_request(ctx.request, ctx.admin)
    end

    test "a request is built once its last draft is in", ctx do
      request =
        ctx.request |> Ecto.Changeset.change(status: :in_progress) |> Alternera.Repo.update!()

      {:ok, _result} = Drafts.put_into_pipeline(ctx.draft, ctx.admin)

      assert {:ok, %{status: :built}} =
               request
               |> Ash.Changeset.for_update(:transition, %{to: :built},
                 actor: ctx.admin,
                 tenant: ctx.tenant.id
               )
               |> Ash.update()
    end

    test "the pipeline's own tests follow a step the draft renamed", ctx do
      own = saved_test(ctx)
      opts = [actor: ctx.admin, tenant: ctx.tenant.id]
      {:ok, _test} = PipelineTest.update(own, %{expectations: check_on("tag", ctx)}, opts)
      renamed = Map.put(tag("1"), "id", "mark")
      draft = write_draft(ctx, ctx.draft, %{"after" => [renamed]})

      assert {:ok, _result} = Drafts.put_into_pipeline(draft, ctx.admin)
      assert step_checked(ctx, own) == "mark"
    end

    test "a step renamed and changed at once is not recognised", ctx do
      own = saved_test(ctx)
      opts = [actor: ctx.admin, tenant: ctx.tenant.id]
      {:ok, _test} = PipelineTest.update(own, %{expectations: check_on("tag", ctx)}, opts)
      draft = write_draft(ctx, ctx.draft, %{"after" => [Map.put(tag("9"), "id", "mark")]})

      assert {:ok, _result} = Drafts.put_into_pipeline(draft, ctx.admin)
      assert step_checked(ctx, own) == "tag"
    end

    test "is refused while the draft is behind the pipeline", ctx do
      save_pipeline(ctx.pipeline, "2")
      save_pipeline(stored(ctx, Pipeline, ctx.pipeline.id), "3")
      assert_kept(ctx, ctx.draft, {:behind, 2})
      assert Drafts.refusal({:behind, 1}) =~ "saved once since"
      assert Drafts.refusal({:behind, 2}) =~ "saved 2 times since"
    end

    test "is refused when the draft was saved since it was read", ctx do
      write_draft(ctx, ctx.draft, %{"after" => [tag("later")]})
      assert_kept(ctx, ctx.draft, :draft_changed)
    end

    test "is refused while someone has unsaved changes in it, and not once saved", ctx do
      {session, me, _snapshot} = open!(ctx, ctx.draft)
      {:ok, _rev} = Session.apply(session, me, set_tag("unsaved"))
      assert_kept(ctx, ctx.draft, :unsaved_changes)

      {:ok, _info} = Session.commit(session, me)
      saved = stored(ctx, RequestDraft, ctx.draft.id)
      assert {:ok, _result} = Drafts.put_into_pipeline(saved, ctx.admin)
      assert value(stored(ctx, Pipeline, ctx.pipeline.id)) == "unsaved"
    end

    test "is refused on a request that is built or declined", ctx do
      for status <- [:built, :declined] do
        ctx.request |> Ecto.Changeset.change(status: status) |> Alternera.Repo.update!()
        assert_kept(ctx, ctx.draft, :request_closed)
      end
    end

    test "is refused to someone who may not save the pipeline", ctx do
      assert_kept(ctx, ctx.draft, nil, member(ctx.tenant, "log_viewer"))
    end

    test "is refused once the draft is gone, whichever way it went", ctx do
      :ok = Drafts.discard(ctx.draft, ctx.admin)

      ExUnit.CaptureLog.capture_log(fn ->
        assert {:error, :draft_gone} = Drafts.put_into_pipeline(ctx.draft, ctx.admin)
      end)
    end

    test "names the pipelines that use what it renamed, once, then goes on", ctx do
      input = &%{"name" => &1, "type" => "text", "kind" => "input", "required" => false}

      ctx.pipeline
      |> Ash.Changeset.for_update(:update, %{parameters: [input.("part_no")]})
      |> Ash.update!(authorize?: false, tenant: ctx.tenant.id)

      caller =
        ctx.tenant
        |> add_pipeline("caller.example")
        |> Ash.Changeset.for_update(:update, %{
          before: [
            %{
              "id" => "lookup",
              "plugin" => "call",
              "settings" => %{
                "pipeline_id" => to_string(ctx.pipeline.id),
                "inputs" => [%{"name" => "part_no", "value" => "42"}]
              }
            }
          ]
        })
        |> Ash.update!(authorize?: false, tenant: ctx.tenant.id)

      {:ok, draft} = Drafts.up_to_date(ctx.draft) |> elem(1) |> Drafts.bring_up_to_date(ctx.admin)
      draft = write_draft(ctx, draft, %{"parameters" => [input.("part")]})

      assert_kept(ctx, draft, {:others_use, [caller.name]})
      assert Drafts.refusal({:others_use, ["A"]}) =~ "that A still uses."
      assert Drafts.refusal({:others_use, ["A", "B", "C"]}) =~ "that A, B and C still use."

      # Told of another pipeline than the one that uses it: said again.
      ExUnit.CaptureLog.capture_log(fn ->
        assert {:error, {:others_use, _names}} =
                 Drafts.put_into_pipeline(draft, ctx.admin, told: ["another"])
      end)

      assert {:ok, _result} = Drafts.put_into_pipeline(draft, ctx.admin, told: [caller.name])
      assert [%{"name" => "part"}] = stored(ctx, Pipeline, ctx.pipeline.id).parameters
    end

    test "the exchange connected meanwhile stays connected", ctx do
      exchange = create_http_exchange(ctx.tenant, url: "https://orders.example/a")

      ctx.pipeline
      |> Ecto.Changeset.change(source_exchange_id: exchange.id)
      |> Alternera.Repo.update!()

      assert {:ok, _result} = Drafts.put_into_pipeline(ctx.draft, ctx.admin)
      assert stored(ctx, Pipeline, ctx.pipeline.id).source_exchange_id == exchange.id
    end

    test "its tests still count for a request that only names the pipeline on a flow", ctx do
      other = add_pipeline(ctx.tenant, "other.example")
      flow = %{"id" => "f1", "name" => "Orders", "pipeline_id" => other.id}
      request = %{request!(ctx, "By its flow", []) | flows: [flow]}
      {:ok, draft} = Drafts.take(request, other.id, ctx.admin)
      asked = saved_test(%{ctx | pipeline: other}, request_draft: draft)

      assert {:ok, %{tests: 1}} = Drafts.put_into_pipeline(draft, ctx.admin)
      assert Built.choice_ids(request, []) == [asked.id]
      assert [%{id: id}] = Built.choices(request, [])
      assert id == asked.id
    end

    test "what the pipeline refuses leaves both as they were", ctx do
      other = add_pipeline(ctx.tenant, "other.example")
      draft = write_draft(ctx, ctx.draft, %{"name" => other.name})
      asked = saved_test(ctx, request_draft: draft)

      ExUnit.CaptureLog.capture_log(fn ->
        assert {:error, error} = Drafts.put_into_pipeline(draft, ctx.admin)
        assert Drafts.refusal(error) == nil
        assert Exception.message(error) =~ "name"
      end)

      assert stored(ctx, Pipeline, ctx.pipeline.id).name == ctx.pipeline.name
      assert stored(ctx, RequestDraft, draft.id)
      opts = [authorize?: false, tenant: ctx.tenant.id, action: :any]
      assert Ash.get!(PipelineTest, asked.id, opts).request_draft_id == draft.id
    end
  end

  # A test of `caller` that `draft` holds, checking a step of `ctx.pipeline`.
  defp moved_test(ctx, caller, draft) do
    test = saved_test(%{ctx | pipeline: caller}, request_draft: draft)

    {:ok, _test} =
      PipelineTest.update(test, %{expectations: check_on("tag", ctx)},
        actor: ctx.admin,
        tenant: ctx.tenant.id
      )

    opts = [authorize?: false, tenant: ctx.tenant.id, action: :any, load: [:stubs]]

    for stub <- Ash.get!(PipelineTest, test.id, opts).stubs do
      stub
      |> Ecto.Changeset.change(pipeline_id: caller.id, step_id: "up")
      |> Alternera.Repo.update!()
    end

    test
  end

  defp stubbed(ctx, test) do
    opts = [authorize?: false, tenant: ctx.tenant.id, action: :any, load: [:stubs]]
    Enum.map(Ash.get!(PipelineTest, test.id, opts).stubs, & &1.step_id)
  end

  defp step_checked(ctx, test) do
    test =
      Ash.get!(PipelineTest, test.id, authorize?: false, tenant: ctx.tenant.id, action: :any)

    test.expectations["assertions"] |> hd() |> Map.fetch!("step_id")
  end
end
