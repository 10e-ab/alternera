defmodule Alternera.Intakes.EstimateAndConfirmTest do
  @moduledoc """
  The builder's estimate kept in a request's history (`:estimated`,
  `:estimate_changed`, written by `:plan`) and the requester's
  confirmation of what was built (`:confirm`: who may, when, and that a
  later build is not confirmed), and an estimate the requester asked for
  (`estimate_wanted`) and accepts (`:accept_estimate`).
  """

  use Alternera.DataCase, async: true

  import Alternera.SpecsFixtures, only: [member: 2]
  import Alternera.TestHelpers

  alias Alternera.Intakes.Estimate
  alias Alternera.Intakes.Markdown
  alias Alternera.Intakes.Submissions
  alias Alternera.Intakes.Types
  alias Alternera.Intakes.Versions

  setup do
    tenant = create_tenant()
    admin = member(tenant, "tenant_admin")
    asker = member(tenant, "log_viewer")

    {:ok, type} =
      Types.create(tenant.id, admin, %{key: "request", name: "Request"}, [
        %{"key" => "purpose", "label" => "Purpose", "type" => "long_text"}
      ])

    {:ok, request} = Submissions.start(tenant.id, asker, type.id, "Orders to the ERP", %{})
    {:ok, request} = Submissions.submit(request, asker, %{})

    %{tenant: tenant, admin: admin, asker: asker, request: request}
  end

  defp events(ctx, kinds) do
    {:ok, request} = Submissions.get(ctx.tenant.id, ctx.admin, ctx.request.id)

    request.events
    |> Enum.filter(&(&1.kind in kinds))
    |> Enum.sort_by(& &1.inserted_at, DateTime)
  end

  defp built!(ctx) do
    {:ok, approved} = Submissions.transition(ctx.request, ctx.admin, :approved)
    {:ok, started} = Submissions.transition(approved, ctx.admin, :in_progress)
    {:ok, built} = Submissions.transition(started, ctx.admin, :built)
    built
  end

  describe "the estimate in the history" do
    test "the first is :estimated, a change :estimate_changed with both, the same again nothing",
         ctx do
      first = %{"until" => "5 working days", "agent" => 240, "agent_text" => "4 hours"}
      {:ok, request} = Submissions.plan(ctx.request, ctx.admin, %{estimate: first})

      assert [%{kind: :estimated, details: ^first, actor_id: actor}] =
               events(ctx, [:estimated, :estimate_changed])

      assert actor == ctx.admin.id

      # Another write of the plan, and the same estimate again: no entry.
      {:ok, request} = Submissions.plan(request, ctx.admin, %{decisions: "Nightly."})
      {:ok, request} = Submissions.plan(request, ctx.admin, %{estimate: first})
      assert [_one] = events(ctx, [:estimated, :estimate_changed])

      second = Map.put(first, "until", "8 working days")
      {:ok, request} = Submissions.plan(request, ctx.admin, %{estimate: second})

      assert [
               estimated,
               %{kind: :estimate_changed, details: %{"from" => ^first, "to" => ^second}} = changed
             ] =
               events(ctx, [:estimated, :estimate_changed])

      assert Markdown.describe(estimated, %{}, %{}) ==
               "estimated: in production in 5 working days, 4 hours of agent time"

      assert Markdown.describe(changed, %{}, %{}) ==
               "changed the estimate: in production in 8 working days (was 5 working days)"

      # It is no version of the request and asks nobody again.
      assert request.version == 1
      assert request.decision_version == 1
    end

    test "what differs is said field by field" do
      assert Estimate.changed(%{"agent" => 240}, %{"agent" => 480, "people" => 60}) ==
               "agent time 8 h (was 4 h), people's time set to 1 h"

      assert Estimate.changed(%{"until" => "1 week", "agent" => 60}, %{"until" => "1 week"}) ==
               "agent time no longer 1 h"

      refute Estimate.given?(%{"agent_text" => "soon"})
      assert Estimate.given?(%{"until" => "1 week"})
    end
  end

  describe "an estimate the requester asked for" do
    @estimate %{"until" => "5 working days", "agent" => 240, "agent_text" => "4 hours"}

    test "is asked for in the draft, at the submit and after it, as a change of the request",
         ctx do
      refute ctx.request.estimate_wanted

      {:ok, type} = Types.get(ctx.tenant.id, ctx.admin, ctx.request.intake_type_id)
      {:ok, draft} = Submissions.start(ctx.tenant.id, ctx.asker, type.id, "Invoices", %{})
      {:ok, draft} = Submissions.save(draft, ctx.asker, %{estimate_wanted: true})
      assert draft.estimate_wanted
      {:ok, submitted} = Submissions.submit(draft, ctx.asker, %{})
      assert submitted.estimate_wanted

      # After the submit it is a change like any other, kept as a revision,
      # and asks no decider for a new yes.
      assert {:ok, %{intake: changed, version: version}} =
               Versions.write(ctx.request, ctx.asker, %{"_estimate_wanted" => true})

      assert changed.estimate_wanted
      assert %{"_estimate_wanted" => %{"from" => false, "to" => true}} = version.changes
      assert changed.decision_version == ctx.request.decision_version
    end

    test "is accepted only once given, by its requester, and the history says so", ctx do
      assert {:error, _} = Submissions.accept_estimate(ctx.request, ctx.asker)
      refute Submissions.may_accept_estimate?(ctx.request, ctx.asker)

      {:ok, request} = Submissions.plan(ctx.request, ctx.admin, %{estimate: @estimate})
      assert Submissions.may_accept_estimate?(request, ctx.asker)
      assert Submissions.estimate_accepted(request) == nil

      {:ok, accepted} = Submissions.accept_estimate(request, ctx.asker)

      assert %{"by" => by, "name" => _, "at" => _, "estimate" => values} =
               accepted.estimate_accepted

      assert by == ctx.asker.id
      assert values == Estimate.values(@estimate)
      assert Submissions.estimate_accepted(accepted) == accepted.estimate_accepted

      assert [%{kind: :estimate_accepted, actor_id: ^by} = event] =
               events(ctx, [:estimate_accepted])

      assert Markdown.describe(event, %{}, %{}) ==
               "accepted the estimate: in production in 5 working days, 4 hours of agent time"
    end

    test "a tenant admin may accept; a developer who did not ask and a log viewer may not",
         ctx do
      {:ok, request} = Submissions.plan(ctx.request, ctx.admin, %{estimate: @estimate})

      for role <- ~w(developer log_viewer) do
        other = member(ctx.tenant, role)
        refute Submissions.may_accept_estimate?(request, other)
        assert {:error, _} = Submissions.accept_estimate(request, other)
      end

      assert {:ok, %{estimate_accepted: %{"by" => by}}} =
               Submissions.accept_estimate(request, ctx.admin)

      assert by == ctx.admin.id
    end

    test "a changed estimate is not accepted any more, and the word given stays stored", ctx do
      {:ok, request} = Submissions.plan(ctx.request, ctx.admin, %{estimate: @estimate})
      {:ok, accepted} = Submissions.accept_estimate(request, ctx.asker)

      changed = Map.put(@estimate, "until", "8 working days")
      {:ok, request} = Submissions.plan(accepted, ctx.admin, %{estimate: changed})

      assert request.estimate_accepted == accepted.estimate_accepted
      assert Submissions.estimate_accepted(request) == nil

      {:ok, again} = Submissions.accept_estimate(request, ctx.asker)
      assert Submissions.estimate_accepted(again)["estimate"] == Estimate.values(changed)
      assert [_first, _second] = events(ctx, [:estimate_accepted])
    end

    test "is not accepted once the request is built", ctx do
      {:ok, request} = Submissions.plan(ctx.request, ctx.admin, %{estimate: @estimate})
      built = built!(%{ctx | request: request})
      refute Submissions.may_accept_estimate?(built, ctx.asker)
      assert {:error, _} = Submissions.accept_estimate(built, ctx.asker)
    end
  end

  describe "confirm" do
    test "only a built request is confirmed", ctx do
      assert {:error, _} = Submissions.confirm(ctx.request, ctx.asker)
      refute Submissions.may_confirm?(ctx.request, ctx.asker)
    end

    test "its requester confirms it, for the revision it was built as of", ctx do
      built = built!(ctx)
      assert Submissions.may_confirm?(built, ctx.asker)
      assert {:ok, confirmed} = Submissions.confirm(built, ctx.asker)

      assert %{"by" => by, "version" => 1, "at" => at, "name" => name} = confirmed.confirmed
      assert by == ctx.asker.id
      assert is_binary(at) and is_binary(name)
      assert confirmed.status == :built
      assert Submissions.confirmed(confirmed) == confirmed.confirmed

      assert [%{kind: :confirmed, details: %{"version" => 1}} = event] = events(ctx, [:confirmed])
      assert event.actor_id == ctx.asker.id
      assert Markdown.describe(event, %{}, %{}) == "confirmed that it works as asked"
    end

    test "a tenant admin may confirm; a developer who did not ask and a log viewer may not",
         ctx do
      built = built!(ctx)
      developer = member(ctx.tenant, "developer")
      viewer = member(ctx.tenant, "log_viewer")

      for other <- [developer, viewer] do
        refute Submissions.may_confirm?(built, other)
        assert {:error, %Ash.Error.Forbidden{}} = Submissions.confirm(built, other)
      end

      assert {:ok, %{confirmed: %{"by" => by}}} = Submissions.confirm(built, ctx.admin)
      assert by == ctx.admin.id
    end

    test "a later build is not confirmed, and the word given before stays stored", ctx do
      {:ok, confirmed} = Submissions.confirm(built!(ctx), ctx.asker)

      {:ok, rebuilt} =
        confirmed
        |> Ash.Changeset.for_update(:plan, %{}, authorize?: false)
        |> Ash.Changeset.force_change_attribute(:built_version, 2)
        |> Ash.update(authorize?: false)

      assert %{"version" => 1} = rebuilt.confirmed
      assert Submissions.confirmed(rebuilt) == nil
    end
  end
end
