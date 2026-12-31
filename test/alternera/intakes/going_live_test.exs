defmodule Alternera.Intakes.GoingLiveTest do
  @moduledoc """
  Whether what was built for a request is live (`Intakes.GoingLive`) in a
  tenant with release control, what a request's way looks like by it
  (`Intakes.Steps`), and sending a built request back
  (`Conversations.Threads.send_back/3`).
  """

  use Alternera.DataCase, async: true

  import Alternera.SpecsFixtures, only: [member: 2, pipeline!: 2]
  import Alternera.TestHelpers

  alias Alternera.Conversations.Threads
  alias Alternera.Intakes.GoingLive
  alias Alternera.Intakes.Markdown
  alias Alternera.Intakes.Submissions
  alias Alternera.Intakes.TestAgreements
  alias Alternera.Intakes.Types
  alias Alternera.Pipelines.Releases
  alias Alternera.Work.RequestFlow

  setup do
    tenant = create_tenant()
    admin = member(tenant, "tenant_admin")
    asker = member(tenant, "log_viewer")

    {:ok, type} =
      Types.create(tenant.id, admin, %{key: "request", name: "Request"}, [
        %{"key" => "purpose", "label" => "Purpose", "type" => "long_text"}
      ])

    pipeline = pipeline!(tenant, "orders-to-erp")
    {:ok, request} = Submissions.start(tenant.id, asker, type.id, "Orders to the ERP", %{})
    {:ok, request} = Submissions.submit(request, asker, %{})
    {:ok, _link} = Submissions.link(request, admin, :pipeline, pipeline.id)

    %{tenant: tenant, admin: admin, asker: asker, request: request, pipeline: pipeline}
  end

  defp control!(ctx) do
    {:ok, tenant} = Releases.turn_on(ctx.tenant, ctx.admin)
    %{ctx | tenant: tenant}
  end

  defp fetch(ctx) do
    {:ok, request} = Submissions.get(ctx.tenant.id, ctx.admin, ctx.request.id)
    request
  end

  defp move!(ctx, statuses) do
    for to <- statuses, do: {:ok, _} = Submissions.transition(fetch(ctx), ctx.admin, to)
    fetch(ctx)
  end

  defp save!(ctx) do
    Alternera.Pipelines.Pipeline
    |> Ash.get!(ctx.pipeline.id, authorize?: false, tenant: ctx.tenant.id)
    |> Ash.Changeset.for_update(:update, %{description: "Saved #{System.unique_integer()}"},
      actor: ctx.admin,
      tenant: ctx.tenant.id
    )
    |> Ash.update!()
  end

  # Built by the admin for the asker, with a revision saved while building.
  defp built!(ctx) do
    move!(ctx, [:approved, :in_progress])
    save!(ctx)
    move!(ctx, [:built])
  end

  defp read(ctx) do
    request = fetch(ctx)
    GoingLive.read(request, Submissions.resolve_links(request))
  end

  defp told(ctx, user), do: RequestFlow.told(fetch(ctx), user)

  test "nothing to read while it is not built, or without release control", ctx do
    move!(ctx, [:approved, :in_progress])
    assert read(ctx) == nil
    save!(ctx)
    move!(ctx, [:built])
    assert read(ctx) == nil
    assert %{stages: stages, stage: "Confirm"} = told(ctx, ctx.asker)
    assert List.last(stages) == "Confirm"
  end

  test "it waits for a release that holds what was built, and is live with it", ctx do
    ctx = control!(ctx)
    built!(ctx)

    # What was live when release control was turned on is from before the build.
    assert %{state: :unreleased, of: 1} = read(ctx)

    {:ok, release} = Releases.create(ctx.tenant.id, ctx.admin)
    assert %{state: :ready, holds: 1, of: 1, release: %{id: id}} = read(ctx)
    assert id == release.id
    assert GoingLive.waiting(ctx.tenant.id, [fetch(ctx)]) == %{ctx.request.id => :waiting}

    assert GoingLive.unconfirmed(ctx.tenant.id, [release], %{}) ==
             %{release.id => ["Orders to the ERP"]}

    # Confirm comes before Go live.
    assert %{stages: stages, stage: "Confirm"} = told(ctx, ctx.asker)
    assert Enum.take(stages, -2) == ["Confirm", "Go live"]

    {:ok, _} = Submissions.confirm(fetch(ctx), ctx.asker)
    assert %{stage: "Go live"} = told(ctx, ctx.admin)
    assert %{} = none = GoingLive.unconfirmed(ctx.tenant.id, [release], %{})
    assert none[release.id] == []

    {:ok, _} = Releases.activate(ctx.tenant, release.id, ctx.admin)
    assert %{state: :live, release: %{id: ^id}} = read(ctx)
    assert GoingLive.waiting(ctx.tenant.id, [fetch(ctx)]) == %{}
    refute told(ctx, ctx.admin)[:stage] in ["Go live", "Confirm"]
  end

  test "a request that only names its pipeline in an answer is unconfirmed too", ctx do
    ctx = control!(ctx)

    {:ok, type} =
      Types.create(ctx.tenant.id, ctx.admin, %{key: "change", name: "Change"}, [
        %{"key" => "flow", "label" => "Flow to change", "type" => "pipeline"}
      ])

    answers = %{"flow" => %{"id" => ctx.pipeline.id, "name" => ctx.pipeline.name}}
    {:ok, request} = Submissions.start(ctx.tenant.id, ctx.asker, type.id, "By answer", answers)
    {:ok, request} = Submissions.submit(request, ctx.asker, %{})
    built!(%{ctx | request: request})

    {:ok, release} = Releases.create(ctx.tenant.id, ctx.admin)

    assert GoingLive.unconfirmed(ctx.tenant.id, [release], %{}) ==
             %{release.id => ["By answer"]}
  end

  describe "send_back/3" do
    test "takes it back to Build, with the words in the history and the conversation", ctx do
      ctx = control!(ctx)
      request = built!(ctx)
      body = "The **discount** is gone."

      assert {:ok, %{status: :in_progress}, %{kind: :not_working, body: ^body}} =
               Threads.send_back(request, ctx.asker, body)

      request = fetch(ctx)
      event = Submissions.sent_back(request)
      assert %{note: ^body, details: %{"sent_back" => 1}, actor_id: actor} = event
      assert actor == ctx.asker.id
      assert Markdown.describe(event, %{}, %{}) =~ "said that version 1 doesn't work"

      told = told(ctx, ctx.admin)
      assert told.stage == "Build"
      assert told.sent_back =~ body
      refute Enum.any?(told.steps, &(&1[:id] == "live"))

      # Built again: nothing is sent back any more, and it is confirmed anew.
      save!(ctx)
      request = move!(ctx, [:built])
      assert Submissions.sent_back(request) == nil
      assert Submissions.may_confirm?(request, ctx.asker)
    end

    test "is the requester's or an admin's, of what is built and not confirmed", ctx do
      other = member(ctx.tenant, "log_viewer")
      request = move!(ctx, [:approved, :in_progress])
      assert {:error, _} = Threads.send_back(request, ctx.asker, "Too early")

      request = move!(ctx, [:built])
      assert {:error, _} = Threads.send_back(request, other, "Not mine")
      assert {:error, _} = Threads.send_back(request, ctx.asker, "  ")

      {:ok, confirmed} = Submissions.confirm(request, ctx.asker)
      assert {:error, _} = Threads.send_back(confirmed, ctx.asker, "Too late")

      {:ok, messages} = Threads.messages(ctx.tenant.id, ctx.admin, {:intake, request.id})
      assert messages == []
      assert fetch(ctx).status == :built
    end

    test "of two answers given at once the second is refused", ctx do
      request = move!(ctx, [:approved, :in_progress, :built])
      assert {:ok, _, _} = Threads.send_back(request, ctx.asker, "The first")
      assert {:error, _} = Threads.send_back(request, ctx.admin, "The second")
      {:ok, messages} = Threads.messages(ctx.tenant.id, ctx.admin, {:intake, request.id})
      assert [%{body: "The first"}] = messages
    end

    test "makes nobody one of its builders", ctx do
      request = move!(ctx, [:approved, :in_progress, :built])
      assert {:requester, asker} = TestAgreements.who(request)
      {:ok, _, _} = Threads.send_back(request, ctx.asker, "Not right")
      assert {:requester, ^asker} = TestAgreements.who(fetch(ctx))
    end

    test "a text longer than a note is whole in the conversation", ctx do
      request = move!(ctx, [:approved, :in_progress, :built])
      body = String.duplicate("a", 5000)
      assert {:ok, _, %{body: ^body}} = Threads.send_back(request, ctx.asker, body)
      assert String.length(Submissions.sent_back(fetch(ctx)).note) == 4000
    end
  end
end
