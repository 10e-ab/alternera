defmodule Alternera.Intakes.TestAgreementsTest do
  @moduledoc """
  A person's word that a scenario's tests are right: whose it is, what it
  counts for, where each scenario stands by it, and that a request is not
  built without it, whoever asks.
  """

  use Alternera.DataCase, async: true

  import Alternera.SpecsFixtures

  alias Alternera.Intakes.Drafts
  alias Alternera.Intakes.Intake
  alias Alternera.Intakes.Markdown
  alias Alternera.Intakes.ScenarioChanges
  alias Alternera.Intakes.Submissions
  alias Alternera.Intakes.TestAgreements
  alias Alternera.Intakes.Types
  alias Alternera.Pipelines.Pipeline
  alias Alternera.TestHelpers
  alias Alternera.Testing.PipelineTest
  alias Alternera.Testing.PipelineTests
  alias AlterneraWeb.RequestLive.TestWord

  setup do
    tenant = TestHelpers.create_tenant()
    admin = member(tenant, "tenant_admin")
    asker = member(tenant, "log_viewer")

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
        implementation: [
          %{"id" => "answer", "plugin" => "respond", "settings" => %{"status" => 202}}
        ]
      })
      |> Ash.create!(authorize?: false, tenant: tenant.id)

    {:ok, request} = Submissions.start(tenant.id, asker, type.id, "Orders", %{}, [])
    {:ok, request} = Submissions.submit(request, asker, %{})
    {:ok, _link} = Submissions.link(request, admin, :pipeline, pipeline.id)
    ctx = %{tenant: tenant, admin: admin, asker: asker, pipeline: pipeline, id: request.id}
    {:ok, _} = Submissions.transition(get(ctx), admin, :approved)
    {:ok, _} = Submissions.transition(get(ctx), admin, :in_progress)
    ctx
  end

  defp get(ctx) do
    {:ok, request} = Submissions.get(ctx.tenant.id, ctx.admin, ctx.id)
    request
  end

  defp test!(ctx, more \\ %{}) do
    check = %{
      "id" => "c",
      "type" => "step_called",
      "step_id" => "answer",
      "pipeline_id" => ctx.pipeline.id,
      "operator" => "exactly",
      "value" => 1,
      "enabled" => true
    }

    PipelineTest.create!(
      Map.merge(
        %{
          pipeline_id: ctx.pipeline.id,
          name: "takes the order",
          input: %{"method" => "POST", "url" => "http://orders.example/", "headers" => %{}},
          expectations: %{"combinator" => "and", "assertions" => [check]}
        },
        more
      ),
      tenant: ctx.tenant.id,
      authorize?: false
    )
  end

  defp scenario!(ctx, more) do
    row = Map.merge(%{feature: "Orders", text: "Taken", when: "sent", then: ["taken"]}, more)
    {:ok, _} = ScenarioChanges.put_all(get(ctx), ctx.admin, [row])
  end

  defp entry(ctx) do
    {:ok, [entry], _tests} = ScenarioChanges.judged(get(ctx))
    entry
  end

  defp set!(ctx, attrs) do
    row = Map.put(attrs, :id, entry(ctx).id)
    {:ok, _} = ScenarioChanges.put_all(get(ctx), ctx.admin, [row])
  end

  defp agree(ctx, actor, opts \\ []) do
    %{id: id, seen: seen} = entry(ctx)
    TestAgreements.agree(get(ctx), actor, %{id => seen}, opts)
  end

  defp opts(ctx), do: [tenant: ctx.tenant.id, authorize?: false]

  defp run!(ctx),
    do: {:ok, _, _} = PipelineTests.run_scope({:pipeline, ctx.pipeline.id}, ctx.tenant.id)

  defp disable!(ctx, user) do
    Alternera.Repo.query!(
      "UPDATE user_tenant_memberships SET disabled = true WHERE user_id = $1 AND tenant_id = $2",
      [Ecto.UUID.dump!(user.id), Ecto.UUID.dump!(ctx.tenant.id)]
    )
  end

  defp refusal({:error, error}), do: Exception.message(error)

  defp key(user, more),
    do: Map.put(user, :__metadata__, Map.put(user.__metadata__, :api_key, more))

  describe "whose word it is" do
    test "the requester's, as a person, when someone else builds", ctx do
      scenario!(ctx, %{tests: [test!(ctx).id]})
      other = member(ctx.tenant, "developer")

      assert refusal(agree(ctx, ctx.admin)) =~ "confirm that you agree in place"
      assert refusal(agree(ctx, other)) =~ "the one who asked for it"
      assert {:error, _} = agree(ctx, member(TestHelpers.create_tenant(), "tenant_admin"))
      assert entry(ctx).standing == :waiting

      assert {:ok, _} = agree(ctx, ctx.asker)
      assert %{standing: :not_run, agreement: %{"by" => by, "name" => name}} = entry(ctx)
      assert by == ctx.asker.id
      assert name == Submissions.user_name(ctx.asker)

      {:ok, request} = Submissions.get(ctx.tenant.id, ctx.asker, ctx.id)
      event = Enum.find(request.events, &(&1.kind == :tests_agreed))
      assert event.actor_id == ctx.asker.id
      assert Markdown.describe(event, %{}, %{}) == ~s(agreed on what proves "Taken")
    end

    test "never an API key's, the assistant's or the system's", ctx do
      scenario!(ctx, %{tests: [test!(ctx).id]})
      own = %{role: :log_viewer, tenant_id: ctx.tenant.id}
      admin = %{role: :tenant_admin, tenant_id: ctx.tenant.id}
      root = TestHelpers.create_user(%{is_super_admin: true})
      TestHelpers.create_membership(root, ctx.tenant, "tenant_admin")

      for actor <- [
            key(ctx.asker, own),
            key(ctx.asker, Map.put(admin, :conversation_id, Ecto.UUID.generate())),
            key(root, %{role: :super_admin, tenant_id: nil}),
            key(root, Map.put(admin, :conversation_id, Ecto.UUID.generate())),
            Alternera.SystemActor.new(),
            nil
          ],
          in_place <- [false, true] do
        assert {:error, _} = agree(ctx, actor, in_place: in_place)
      end

      assert entry(ctx).standing == :waiting
      # The same person without a key may, so it is the key that is refused.
      assert {:ok, _} = agree(ctx, root)
    end

    test "no tool, route or other action writes it", ctx do
      scenario!(ctx, %{tests: [test!(ctx).id]})

      for action <- Ash.Resource.Info.actions(Intake), action.type in [:create, :update] do
        refute :scenario_agreements in action.accept
        refute :tests_first in action.accept
      end

      routes = AshJsonApi.Resource.Info.routes(Intake)
      refute Enum.any?(routes, &(&1.action == :agree_tests))

      # What a caller puts on a row about it is not kept.
      {:ok, request} =
        ScenarioChanges.put_all(get(ctx), ctx.admin, [
          %{id: entry(ctx).id, note: "Trust me", agreement: %{"by" => ctx.asker.id}}
        ])

      refute inspect(request.scenario_changes) =~ ctx.asker.id
      assert entry(ctx).standing == :waiting
    end

    test "the builder's own when they asked for it, or when the requester has left", ctx do
      scenario!(ctx, %{tests: [test!(ctx).id]})
      {:ok, _} = Submissions.assign(get(ctx), ctx.admin, ctx.admin.id)
      disable!(ctx, ctx.asker)
      assert TestAgreements.who(get(ctx)) == {:builders, [ctx.admin.id]}
      assert TestAgreements.may_agree(get(ctx), member(ctx.tenant, "developer")) != :ok
      assert {:ok, request} = agree(ctx, ctx.admin)
      refute inspect(request.scenario_agreements) =~ "in_place_of"
    end

    test "another tenant admin says it for the requester", ctx do
      scenario!(ctx, %{tests: [test!(ctx).id]})
      other = member(ctx.tenant, "tenant_admin")
      assert {:ok, _} = agree(ctx, other)
      refute is_map_key(entry(ctx).agreement, "in_place_of")
    end
  end

  describe "when whose word it is cannot be read" do
    # An id the database cannot take fails the read as such: of the events
    # that say who builds it, and of the requester's membership.
    test "nobody may say it, and the page offers nobody the button", ctx do
      request = get(ctx)
      unread = %{request | id: "not an id", assignee_id: nil}
      no_requester = %{request | requester_id: "not an id", assignee_id: ctx.admin.id}

      for request <- [unread, no_requester],
          user <- [ctx.admin, ctx.asker, member(ctx.tenant, "tenant_admin")] do
        assert TestAgreements.who(request) == :unknown
        assert {:error, message} = TestAgreements.may_agree(request, user)
        assert message =~ "could not be checked"

        assert %{may: false, in_place: false, mine?: false, own?: false, whose: whose} =
                 TestWord.reader(%{request | tests_first: true, status: :in_progress}, user, true)

        assert whose == "the right person"
      end
    end
  end

  describe "in the requester's place" do
    test "a builder who is the only tenant admin, once they confirm it", ctx do
      scenario!(ctx, %{tests: [test!(ctx).id]})
      assert TestAgreements.may_agree(get(ctx), ctx.admin) == :in_place
      assert {:ok, _} = agree(ctx, ctx.admin, in_place: true)

      asker = Submissions.user_name(ctx.asker)
      assert entry(ctx).agreement["in_place_of"] == asker

      event = Enum.find(get(ctx).events, &(&1.kind == :tests_agreed))

      assert Markdown.describe(event, %{}, %{}) ==
               ~s(agreed, who builds it, in place of #{asker}, on what proves "Taken")
    end

    test "not where another tenant admin can say it; a disabled one cannot", ctx do
      scenario!(ctx, %{tests: [test!(ctx).id]})
      other = member(ctx.tenant, "tenant_admin")
      assert {:error, _} = TestAgreements.may_agree(get(ctx), ctx.admin)
      assert refusal(agree(ctx, ctx.admin, in_place: true)) =~ "the one who asked for it"

      disable!(ctx, other)
      assert TestAgreements.may_agree(get(ctx), ctx.admin) == :in_place

      Alternera.Repo.query!(
        "UPDATE user_tenant_memberships SET disabled = false WHERE user_id = $1",
        [Ecto.UUID.dump!(other.id)]
      )

      Alternera.Repo.query!("UPDATE users SET disabled = true WHERE id = $1", [
        Ecto.UUID.dump!(other.id)
      ])

      assert TestAgreements.may_agree(get(ctx), ctx.admin) == :in_place
    end

    test "not a builder who is no tenant admin", ctx do
      scenario!(ctx, %{tests: [test!(ctx).id]})
      builder = member(ctx.tenant, "developer")
      {:ok, _} = Submissions.assign(get(ctx), ctx.admin, builder.id)
      assert {:error, _} = agree(ctx, builder, in_place: true)
      # The admin does not build it now, so they say it as any admin does.
      assert TestAgreements.may_agree(get(ctx), ctx.admin) == :ok
    end
  end

  describe "where a scenario stands" do
    test "no test, a question, a note, and a note a person has seen", ctx do
      scenario!(ctx, %{})
      assert entry(ctx).standing == :no_test
      assert refusal(agree(ctx, ctx.asker)) =~ "no test or note"

      set!(ctx, %{note: "Printed at the warehouse"})
      assert entry(ctx).standing == :note_waiting
      {:ok, _} = agree(ctx, ctx.asker)
      assert entry(ctx).standing == :proven_by_note

      set!(ctx, %{note: "Printed somewhere else"})
      assert entry(ctx).standing == :note_waiting

      # A test named later is looked at for itself.
      set!(ctx, %{note: "Printed at the warehouse", tests: [test!(ctx).id]})
      assert entry(ctx).standing == :waiting

      set!(ctx, %{question: "Which printer?"})
      assert entry(ctx).standing == :question
      assert refusal(agree(ctx, ctx.asker)) =~ "no test or note"
    end

    test "agreed: not run, failing, proven; reworded or with another test: changed", ctx do
      test = test!(ctx)
      scenario!(ctx, %{tests: [test.id]})
      {:ok, _} = agree(ctx, ctx.asker)
      assert entry(ctx).standing == :not_run
      result!(test, :failed)
      assert entry(ctx).standing == :failing
      result!(test, :error, %{"reason" => "timeout", "limit_ms" => 500})
      assert %{standing: :cannot_run, tests: [%{why: why}]} = entry(ctx)
      assert why == "The run took longer than 500 ms."
      result!(test, :passed)
      assert entry(ctx).standing == :proven

      set!(ctx, %{then: ["taken twice"]})
      assert %{standing: :changed, reworded?: true, changed: []} = entry(ctx)
      set!(ctx, %{then: ["taken"]})
      assert entry(ctx).standing == :proven

      second = test!(ctx, %{name: "another"})
      set!(ctx, %{tests: [test.id, second.id]})
      assert %{standing: :changed, reworded?: false, changed: [added]} = entry(ctx)
      assert added == second.id
      set!(ctx, %{tests: [second.id]})
      assert entry(ctx).standing == :changed
    end

    test "a pass counts for the test that passed, not for what it is now", ctx do
      test = test!(ctx)
      scenario!(ctx, %{tests: [test.id]})
      {:ok, _} = agree(ctx, ctx.asker)
      agreed = test.expectations

      # Bent, run, and put back: the pass was the bent test's.
      bent = PipelineTest.update!(test, %{expectations: %{"assertions" => []}}, opts(ctx))
      result!(bent, :passed)
      PipelineTest.update!(bent, %{expectations: agreed}, opts(ctx))
      assert entry(ctx).standing == :not_run
      run!(ctx)
      assert entry(ctx).standing == :proven
    end

    test "a test that is off beside one that passes holds nothing up", ctx do
      test = test!(ctx)
      off = test!(ctx, %{name: "off", enabled: false})
      scenario!(ctx, %{tests: [test.id]})

      # Turned off after it was named.
      on = PipelineTest.update!(off, %{enabled: true}, opts(ctx))
      set!(ctx, %{tests: [test.id, off.id]})
      PipelineTest.update!(on, %{enabled: false}, opts(ctx))

      {:ok, _} = agree(ctx, ctx.asker)
      run!(ctx)
      assert entry(ctx).standing == :proven
    end

    test "what was changed while the person looked is refused", ctx do
      test = test!(ctx)
      scenario!(ctx, %{tests: [test.id]})
      %{id: id, seen: seen} = entry(ctx)
      PipelineTest.update!(test, %{expectations: %{"assertions" => []}}, opts(ctx))

      for looked <- [%{id => seen}, %{Ecto.UUID.generate() => seen}] do
        assert refusal(TestAgreements.agree(get(ctx), ctx.asker, looked)) =~ "changed while"
      end

      assert refusal(TestAgreements.agree(get(ctx), ctx.asker, %{})) =~ "name the scenario"
      assert entry(ctx).agreement == nil
    end

    test "two people's words at once both stay", ctx do
      stale = get(ctx)

      {:ok, _} =
        ScenarioChanges.put_all(stale, ctx.admin, [
          %{text: "One", feature: "Orders", note: "a"},
          %{text: "Two", feature: "Orders", note: "b"}
        ])

      held = get(ctx)
      {:ok, [one, two], _} = ScenarioChanges.judged(held)
      {:ok, _} = TestAgreements.agree(held, ctx.asker, %{one.id => one.seen})
      {:ok, _} = TestAgreements.agree(held, ctx.asker, %{two.id => two.seen})
      {:ok, entries, _} = ScenarioChanges.judged(get(ctx))
      assert Enum.map(entries, & &1.standing) == [:proven_by_note, :proven_by_note]
    end
  end

  test "a changed test is agreed on again, and the build waits for it", ctx do
    test = test!(ctx)
    scenario!(ctx, %{tests: [test.id]})
    {:ok, _} = agree(ctx, ctx.asker)
    run!(ctx)
    assert entry(ctx).standing == :proven

    named = PipelineTest.update!(test, %{name: "Another name"}, opts(ctx))
    assert entry(ctx).standing == :proven

    PipelineTest.update!(named, %{expectations: %{"assertions" => []}}, opts(ctx))
    assert entry(ctx).standing == :changed
    assert {:error, error} = Submissions.transition(get(ctx), ctx.admin, :built)
    assert Exception.message(error) =~ "is not proven yet"
  end

  test "the word outlives a step rename and the move from the draft", ctx do
    {:ok, draft} = Drafts.take(get(ctx), ctx.pipeline.id, ctx.admin)
    test = test!(ctx, %{request_draft_id: draft.id})
    scenario!(ctx, %{tests: [test.id]})
    {:ok, _} = agree(ctx, ctx.asker)
    {:ok, _, _} = PipelineTests.run_scope({:request_draft, draft}, ctx.tenant.id)
    assert entry(ctx).standing == :proven

    renamed = %{
      draft.definition
      | "implementation" => [
          %{"id" => "reply", "plugin" => "respond", "settings" => %{"status" => 202}}
        ]
    }

    renames = %{"answer" => "reply"}
    PipelineTests.rename_steps(ctx.tenant.id, ctx.pipeline.id, renames, draft.id)
    assert entry(ctx).standing == :proven

    draft = Ash.update!(draft, %{definition: renamed}, actor: ctx.admin, tenant: ctx.tenant.id)
    {:ok, _} = Drafts.put_into_pipeline(draft, ctx.admin)

    moved =
      Ash.get!(PipelineTest, test.id, action: :any, tenant: ctx.tenant.id, authorize?: false)

    assert moved.request_draft_id == nil
    assert inspect(moved.expectations) =~ "reply"
    run!(ctx)
    assert entry(ctx).standing == :proven
  end

  test "an imported entry without its scenarios still reads" do
    for details <- [%{}, %{"scenarios" => [1], "in_place_of" => %{}}] do
      event = %{kind: :tests_agreed, details: details}
      assert Markdown.describe(event, %{}, %{}) == "agreed on what proves a scenario"
    end
  end

  test "a request approved before the rule is built without it", ctx do
    scenario!(ctx, %{})
    assert {:error, _} = Submissions.transition(get(ctx), ctx.admin, :built)

    Alternera.Repo.query!("UPDATE intakes SET tests_first = false WHERE id = $1", [
      Ecto.UUID.dump!(ctx.id)
    ])

    assert {:ok, %{tests_first: true}} = Submissions.transition(get(ctx), ctx.admin, :built)
  end

  test "the rule starts as the request is approved, and goes on at the next build", ctx do
    {:ok, type} = Types.get(ctx.tenant.id, ctx.admin, get(ctx).intake_type_id)
    {:ok, other} = Submissions.start(ctx.tenant.id, ctx.asker, type.id, "Other", %{}, [])
    {:ok, other} = Submissions.submit(other, ctx.asker, %{})
    refute other.tests_first
    {:ok, other} = Submissions.transition(other, ctx.admin, :approved)
    assert other.tests_first

    # A removal needs no proof, and what is in the spec is proven there.
    scenario!(ctx, %{note: "Seen"})
    {:ok, _} = agree(ctx, ctx.asker)
    assert {:ok, built} = Submissions.transition(get(ctx), ctx.admin, :built)
    {:ok, _} = Submissions.transition(built, ctx.admin, :in_progress)
    {:ok, _} = ScenarioChanges.put_all(get(ctx), ctx.admin, [%{text: "More", feature: "Orders"}])

    assert refusal(Submissions.transition(get(ctx), ctx.admin, :built)) =~
             ~s("More" is not proven)
  end
end
