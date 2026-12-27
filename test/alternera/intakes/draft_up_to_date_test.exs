defmodule Alternera.Intakes.DraftUpToDateTest do
  @moduledoc """
  A request's draft brought up to date with its pipeline: what comes in and
  what stays, the choices where both changed the same thing, what refuses
  it, and what follows (the draft's tests, an open editor). The merge itself
  is `Alternera.Editing.DraftMergeTest`'s.
  """

  use Alternera.DataCase, async: true

  import Alternera.ListFixtures, only: [create_http_exchange: 2]
  import Alternera.SpecsFixtures
  import ExUnit.CaptureLog

  alias Alternera.Editing.Session
  alias Alternera.Editing.Sessions
  alias Alternera.Intakes.Drafts
  alias Alternera.Intakes.Submissions
  alias Alternera.Intakes.Types
  alias Alternera.Pipelines.Pipeline
  alias Alternera.Pipelines.RequestDraft
  alias Alternera.TestHelpers
  alias Alternera.Testing.PipelineTest
  alias Alternera.Testing.PipelineTestFingerprint
  alias Alternera.Testing.PipelineTests
  alias Alternera.Testing.PipelineTestStub

  setup do
    tenant = TestHelpers.create_tenant()
    admin = member(tenant, "tenant_admin")

    {:ok, type} =
      Types.create(tenant.id, admin, %{key: "request", name: "Request"}, [
        %{"key" => "purpose", "label" => "Purpose", "type" => "long_text"}
      ])

    pipeline =
      Pipeline
      |> Ash.Changeset.for_create(:create, %{
        tenant_id: tenant.id,
        name: "Orders #{System.unique_integer([:positive])}",
        host_pattern: "orders.example",
        implementation: [%{"id" => "up", "type" => "upstream"}],
        after: [tag("one", "1"), tag("two", "1")]
      })
      |> Ash.create!(authorize?: false, tenant: tenant.id)

    {:ok, request} = Submissions.start(tenant.id, admin, type.id, "Retry", %{}, [])
    {:ok, _link} = Submissions.link(request, admin, :pipeline, pipeline.id)
    {:ok, draft} = Drafts.take(request, pipeline.id, admin)
    %{tenant: tenant, admin: admin, pipeline: pipeline, request: request, draft: draft}
  end

  defp tag(id, value) do
    %{
      "id" => id,
      "plugin" => "rewrite",
      "settings" => %{"rewrites" => [%{"type" => "headers", "set" => %{"x-part" => value}}]}
    }
  end

  defp opts(ctx), do: [actor: ctx.admin, tenant: ctx.tenant.id]

  defp write_draft(ctx, changes) do
    draft = stored(ctx, RequestDraft, ctx.draft.id)

    draft
    |> Ash.Changeset.for_update(
      :update,
      %{definition: Map.merge(draft.definition, changes)},
      opts(ctx)
    )
    |> Ash.update!()
  end

  defp save_pipeline(ctx, changes) do
    ctx
    |> stored(Pipeline, ctx.pipeline.id)
    |> Ash.Changeset.for_update(:update, changes, opts(ctx))
    |> Ash.update!()
  end

  defp stored(ctx, resource, id),
    do: Ash.get!(resource, id, authorize?: false, tenant: ctx.tenant.id)

  defp asked_now(ctx) do
    Ash.get!(PipelineTest, ctx.asked.id,
      action: :any,
      load: :stubs,
      authorize?: false,
      tenant: ctx.tenant.id
    )
  end

  defp values(steps) do
    for %{"id" => id, "settings" => %{"rewrites" => [%{"set" => set}]}} <- steps,
        do: {id, set["x-part"]}
  end

  defp preview!(draft, picks \\ %{}) do
    {:ok, preview} = Drafts.up_to_date(draft, picks)
    preview
  end

  # Refused with `reason`, said in words, with nothing written or announced.
  defp assert_refused(ctx, preview, reason, actor \\ nil) do
    kept = stored(ctx, RequestDraft, ctx.draft.id)
    flush_messages()

    capture_log(fn ->
      assert {:error, refused} = Drafts.bring_up_to_date(preview, actor || ctx.admin)
      if reason, do: assert(refused == reason)
      if reason, do: assert(Drafts.refusal(refused))
    end)

    now = stored(ctx, RequestDraft, ctx.draft.id)
    assert {now.updated_at, now.base_revision} == {kept.updated_at, kept.base_revision}
    refute_received {:request_draft_changed, _tenant, _id, _meta}
  end

  defp flush_messages do
    receive do
      _message -> flush_messages()
    after
      0 -> :ok
    end
  end

  # The draft changed "two", the pipeline "one": nothing in both places.
  defp apart(ctx) do
    draft = write_draft(ctx, %{"after" => [tag("one", "1"), tag("two", "draft")]})
    save_pipeline(ctx, %{after: [tag("one", "pipeline"), tag("two", "1")]})
    draft
  end

  # Both changed "one" and "two", differently.
  defp both(ctx) do
    draft = write_draft(ctx, %{"after" => [tag("one", "draft"), tag("two", "draft")]})
    save_pipeline(ctx, %{after: [tag("one", "pipeline"), tag("two", "pipeline")]})
    draft
  end

  describe "nothing changed in both places" do
    test "takes the pipeline's changes, keeps the draft's and moves the start", ctx do
      Phoenix.PubSub.subscribe(Alternera.PubSub, RequestDraft.topic(ctx.tenant.id))
      draft = apart(ctx)
      flush_messages()

      preview = preview!(draft)
      assert %{ready?: true, conflicts: [], notes: []} = preview
      assert Enum.map(preview.incoming, & &1.node) == ["one"]
      assert Enum.map(preview.kept, & &1.node) == ["two"]

      assert {:ok, %{id: id}} = Drafts.bring_up_to_date(preview, ctx.admin)
      now = stored(ctx, RequestDraft, id)
      pipeline = stored(ctx, Pipeline, ctx.pipeline.id)

      assert values(now.definition["after"]) == [{"one", "pipeline"}, {"two", "draft"}]
      assert now.base_revision == pipeline.revision
      assert now.save_number == draft.save_number + 1
      assert values(pipeline.after) == [{"one", "pipeline"}, {"two", "1"}]

      id = to_string(id)
      assert_received {:request_draft_changed, _tenant, ^id, _meta}
      refute_received {:request_draft_changed, _tenant, ^id, _meta}
    end

    test "the draft can go into its pipeline then, and be behind again later", ctx do
      {:ok, draft} = ctx |> apart() |> preview!() |> Drafts.bring_up_to_date(ctx.admin)
      save_pipeline(ctx, %{description: "later"})
      {:ok, draft} = draft |> preview!() |> Drafts.bring_up_to_date(ctx.admin)

      assert {:ok, %{pipeline: saved}} = Drafts.put_into_pipeline(draft, ctx.admin)
      assert values(saved.after) == [{"one", "pipeline"}, {"two", "draft"}]
      assert saved.description == "later"
    end

    test "the connected exchange stays the pipeline's", ctx do
      draft = apart(ctx)
      exchange = create_http_exchange(ctx.tenant, url: "https://orders.example/a")

      ctx
      |> stored(Pipeline, ctx.pipeline.id)
      |> Ecto.Changeset.change(source_exchange_id: exchange.id)
      |> Alternera.Repo.update!()

      assert %{ready?: true, kept: [%{node: "two"}]} = preview = preview!(draft)
      {:ok, draft} = Drafts.bring_up_to_date(preview, ctx.admin)
      {:ok, _result} = Drafts.put_into_pipeline(draft, ctx.admin)
      assert stored(ctx, Pipeline, ctx.pipeline.id).source_exchange_id == exchange.id
    end
  end

  describe "changed in both places" do
    test "each choice gives its side", ctx do
      preview = ctx |> both() |> preview!()
      assert %{ready?: false, picks: picks} = preview
      assert picks == %{}
      assert Enum.map(preview.conflicts, & &1.key) == ["step:one", "step:two"]
      # What is still to be chosen is in neither list.
      assert {preview.incoming, preview.kept} == {[], []}

      half = preview!(preview.draft, %{"step:one" => :theirs})
      refute half.ready?
      assert Enum.map(half.incoming, & &1.node) == ["one"]
      assert_refused(ctx, half, :choices_open)

      preview = preview!(preview.draft, %{"step:one" => :theirs, "step:two" => :mine})
      assert preview.ready?
      {:ok, draft} = Drafts.bring_up_to_date(preview, ctx.admin)
      assert values(draft.definition["after"]) == [{"one", "pipeline"}, {"two", "draft"}]
    end

    test "both sets of changes to one step, where they touch different fields", ctx do
      mine = Map.put(tag("one", "1"), "description", "By the draft")
      write_draft(ctx, %{"after" => [mine, tag("two", "1")]})
      save_pipeline(ctx, %{after: [tag("one", "pipeline"), tag("two", "1")]})

      preview = preview!(stored(ctx, RequestDraft, ctx.draft.id))
      assert [%{key: "step:one", choices: [:mine, :theirs, :both]}] = preview.conflicts

      {:ok, draft} =
        preview.draft |> preview!(%{"step:one" => :both}) |> Drafts.bring_up_to_date(ctx.admin)

      assert [%{"description" => "By the draft"} = one, _two] = draft.definition["after"]
      assert values([one]) == [{"one", "pipeline"}]
    end

    test "a choice that decides nothing any more is dropped", ctx do
      draft = both(ctx)
      assert preview!(draft, %{"step:gone" => :mine}).picks == %{}
    end
  end

  describe "the draft's tests" do
    setup ctx do
      exchange =
        create_http_exchange(ctx.tenant, url: "https://orders.example/a")

      {:ok, test} =
        PipelineTests.save_from_exchange(
          exchange.id,
          ctx.pipeline.id,
          ctx.admin,
          ctx.tenant.id,
          request_draft: ctx.draft
        )

      %{asked: test}
    end

    defp check(ctx, step) do
      {:ok, _test} =
        PipelineTest.update(
          ctx.asked,
          %{
            expectations: %{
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
          },
          opts(ctx)
        )
    end

    defp checked(ctx) do
      test =
        Ash.get!(PipelineTest, ctx.asked.id,
          authorize?: false,
          tenant: ctx.tenant.id,
          action: :any
        )

      assert test.request_draft_id == ctx.draft.id
      hd(test.expectations["assertions"])["step_id"]
    end

    test "follow a step the pipeline renamed", ctx do
      check(ctx, "one")
      agreed = ctx |> asked_now() |> PipelineTestFingerprint.of()
      draft = write_draft(ctx, %{"after" => [tag("one", "1"), tag("two", "draft")]})
      save_pipeline(ctx, %{after: [tag("first", "1"), tag("two", "1")]})

      {:ok, draft} = draft |> preview!() |> Drafts.bring_up_to_date(ctx.admin)
      assert values(draft.definition["after"]) == [{"first", "1"}, {"two", "draft"}]
      assert checked(ctx) == "first"

      # It is still the test a person agreed on (`Intakes.TestAgreements`).
      refute ctx |> asked_now() |> PipelineTestFingerprint.of() == agreed
      assert ctx |> asked_now() |> PipelineTestFingerprint.same?(agreed)
    end

    test "stay as they are when a left-over stub is in the way, and nothing else fails", ctx do
      stubs =
        for step <- ["one", "gone"] do
          PipelineTestStub
          |> Ash.Changeset.for_create(:create, %{
            pipeline_test_id: ctx.asked.id,
            kind: :call,
            pipeline_id: ctx.pipeline.id,
            step_id: step,
            ordinal: 0,
            method: "GET",
            url: "http://token.example/",
            status_code: 200
          })
          |> Ash.create!(authorize?: false, tenant: ctx.tenant.id)
        end

      check(ctx, "one")
      agreed = ctx |> asked_now() |> PipelineTestFingerprint.of()
      draft = write_draft(ctx, %{"after" => [tag("one", "1"), tag("two", "draft")]})
      save_pipeline(ctx, %{after: [tag("gone", "1"), tag("two", "1")]})

      assert {:ok, %{base_revision: 2}} =
               draft |> preview!() |> Drafts.bring_up_to_date(ctx.admin)

      assert Enum.map(stubs, &stored(ctx, PipelineTestStub, &1.id).step_id) == ["one", "gone"]
      assert checked(ctx) == "gone"

      # It runs on another answer now, so it is not the test agreed on.
      refute ctx |> asked_now() |> PipelineTestFingerprint.same?(agreed)
    end

    test "follow a step of the draft that made way for one of the pipeline's", ctx do
      check(ctx, "rewrite-1")
      steps = [tag("one", "1"), tag("two", "1")]
      draft = write_draft(ctx, %{"after" => steps ++ [tag("rewrite-1", "draft")]})
      save_pipeline(ctx, %{after: steps ++ [tag("rewrite-1", "pipeline")]})

      preview = preview!(draft)
      assert %{ready?: true, renumbered: %{"rewrite-1" => new}} = preview
      {:ok, draft} = Drafts.bring_up_to_date(preview, ctx.admin)

      assert {"rewrite-1", "pipeline"} in values(draft.definition["after"])
      assert {new, "draft"} in values(draft.definition["after"])
      assert checked(ctx) == new
    end
  end

  describe "refused" do
    test "when the pipeline was saved since it was shown", ctx do
      preview = ctx |> apart() |> preview!()
      save_pipeline(ctx, %{description: "again"})
      assert_refused(ctx, preview, :pipeline_changed)
    end

    test "when the draft was saved since it was shown", ctx do
      preview = ctx |> apart() |> preview!()
      write_draft(ctx, %{"description" => "again"})
      assert_refused(ctx, preview, :draft_changed)
    end

    test "when it was brought up to date already, or never was behind", ctx do
      capture_log(fn -> assert {:error, :up_to_date} = Drafts.up_to_date(ctx.draft) end)
      preview = ctx |> apart() |> preview!()
      {:ok, _draft} = Drafts.bring_up_to_date(preview, ctx.admin)
      assert_refused(ctx, preview, :draft_changed)
    end

    test "while someone has unsaved changes in the draft", ctx do
      preview = ctx |> apart() |> preview!()
      {session, me, _snapshot} = open!(ctx)

      {:ok, _rev} =
        Session.apply(session, me, %{
          "type" => "set_meta",
          "field" => "description",
          "value" => "x"
        })

      assert_refused(ctx, preview, :unsaved_changes)
    end

    test "not for edits that were undone by hand, which a later session does not bring back",
         ctx do
      preview = ctx |> apart() |> preview!()
      {session, me, _snapshot} = open!(ctx)

      for value <- ["x", nil] do
        {:ok, _rev} =
          Session.apply(session, me, %{
            "type" => "set_meta",
            "field" => "description",
            "value" => value
          })
      end

      assert %{dirty: true, changes: []} = Session.snapshot(session)
      ref = Process.monitor(session)
      DynamicSupervisor.terminate_child(Alternera.Editing.SessionSupervisor, session)
      assert_receive {:DOWN, ^ref, _kind, _pid, _reason}

      assert {:ok, _draft} = Drafts.bring_up_to_date(preview, ctx.admin)
      {_session, _me, snapshot} = open!(ctx)
      assert values(snapshot.document["after"]) == [{"one", "pipeline"}, {"two", "draft"}]
      refute snapshot.dirty
      refute snapshot.diverged
    end

    test "once the request is built or declined", ctx do
      preview = ctx |> apart() |> preview!()

      for status <- [:built, :declined] do
        ctx.request |> Ecto.Changeset.change(status: status) |> Alternera.Repo.update!()
        assert_refused(ctx, preview, :request_closed)
      end
    end

    test "to someone who may not write the draft", ctx do
      preview = ctx |> apart() |> preview!()
      assert_refused(ctx, preview, nil, member(ctx.tenant, "log_viewer"))
      other = TestHelpers.create_tenant()
      assert_refused(ctx, preview, nil, member(other, "tenant_admin"))
    end

    test "when the version it was taken from cannot be read", ctx do
      draft = apart(ctx)

      draft =
        draft |> Ecto.Changeset.change(base_revision: -1) |> Alternera.Repo.update!()

      capture_log(fn -> assert {:error, :start_unreadable} = Drafts.up_to_date(draft) end)
      assert Drafts.refusal(:start_unreadable) =~ "can no longer be read"
    end

    test "when what comes out is no pipeline that can be saved", ctx do
      draft = write_draft(ctx, %{"context" => [%{"name" => "part"}]})
      save_pipeline(ctx, %{parameters: [%{"name" => "part"}]})
      preview = preview!(draft)
      assert preview.ready?
      assert_refused(ctx, preview, nil)
    end

    test "once the draft is gone", ctx do
      preview = ctx |> apart() |> preview!()
      :ok = Drafts.discard(preview.draft, ctx.admin)

      capture_log(fn ->
        assert {:error, :draft_gone} = Drafts.bring_up_to_date(preview, ctx.admin)
      end)
    end
  end

  defp open!(ctx) do
    key = Sessions.key(ctx.tenant.id, :request_draft, to_string(ctx.draft.id))
    {:ok, session, me, snapshot} = Sessions.open_and_join(key, ctx.admin, [], [])
    on_exit(fn -> if Process.alive?(session), do: Session.leave(session, me) end)
    {session, me, snapshot}
  end

  test "an editor open on the draft shows the new content", ctx do
    preview = ctx |> apart() |> preview!()
    {session, _me, _snapshot} = open!(ctx)
    {:ok, _draft} = Drafts.bring_up_to_date(preview, ctx.admin)

    snapshot = Session.snapshot(session)
    assert values(snapshot.document["after"]) == [{"one", "pipeline"}, {"two", "draft"}]
    refute snapshot.dirty
    refute snapshot.diverged
  end
end
