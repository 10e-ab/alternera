defmodule Alternera.Alerts.DraftRulesTest do
  @moduledoc """
  A pipeline's alert rules changed in a request's draft (`Alerts.DraftRules`):
  which rules a draft may change, what it holds while the live rules stay as
  they are, what a rule changed in both places does, and who makes the
  changes live and when: with the pipeline where it follows saves, else with
  the release that holds it, in the environment the rule watches.

  async: false — the licence for environments is overridden for the whole
  node.
  """
  use Alternera.DataCase, async: false

  import Alternera.DraftTokenFixtures, only: [release_control!: 2]
  import Alternera.SpecsFixtures

  alias Alternera.Accounts.ApiKey
  alias Alternera.Accounts.MemberName
  alias Alternera.Alerts.DraftRule
  alias Alternera.Alerts.DraftRules
  alias Alternera.Alerts.Live
  alias Alternera.Alerts.Settings
  alias Alternera.Intakes.Drafts
  alias Alternera.Intakes.Submissions
  alias Alternera.Intakes.Types
  alias Alternera.Licensing
  alias Alternera.Pipelines.EnvironmentReleases
  alias Alternera.Pipelines.EnvironmentSettings
  alias Alternera.Pipelines.Pipeline
  alias Alternera.Pipelines.ReleaseApi
  alias Alternera.Pipelines.Releases
  alias Alternera.Pipelines.RequestDraft
  alias Alternera.SystemActor
  alias Alternera.TestHelpers
  alias Alternera.Testing.Environment

  setup do
    Licensing.put_test_override(
      :features,
      Map.merge(Map.new(Licensing.configured_features()), %{environments: true})
    )

    on_exit(fn ->
      Licensing.delete_test_override(:features)
      EnvironmentSettings.clear()
    end)

    tenant = TestHelpers.create_tenant()
    admin = member(tenant, "tenant_admin")
    developer = member(tenant, "developer")

    {:ok, type} =
      Types.create(tenant.id, admin, %{key: "request", name: "Request"}, [
        %{"key" => "purpose", "label" => "Purpose", "type" => "long_text"}
      ])

    pipeline = pipeline!(tenant, "orders")
    ctx = %{tenant: tenant, admin: admin, developer: developer, type: type, pipeline: pipeline}
    {:ok, rule} = Settings.create_own_rule(tenant.id, admin, attrs(pipeline))
    Map.merge(ctx, %{rule: rule, draft: draft!(ctx)})
  end

  defp attrs(pipeline, changes \\ %{}) do
    Map.merge(
      %{
        name: "Orders fail",
        scope: :pipeline,
        ref: to_string(pipeline.id),
        ref_name: pipeline.name,
        amount: 3,
        answer: :"5xx",
        window: 10
      },
      changes
    )
  end

  defp draft!(ctx, pipeline \\ nil) do
    pipeline = pipeline || ctx.pipeline
    {:ok, request} = Submissions.start(ctx.tenant.id, ctx.admin, ctx.type.id, "Retry", %{}, [])
    {:ok, _link} = Submissions.link(request, ctx.admin, :pipeline, pipeline.id)
    {:ok, request} = Submissions.get(ctx.tenant.id, ctx.admin, request.id)
    {:ok, draft} = Drafts.take(request, pipeline.id, ctx.admin)
    draft
  end

  defp describe!(draft, ctx) do
    draft
    |> Ash.Changeset.for_update(
      :update,
      %{definition: Map.put(draft.definition, "description", "From the draft")},
      actor: ctx.admin,
      tenant: ctx.tenant.id
    )
    |> Ash.update!()
  end

  # The draft as brought up to date with its pipeline.
  defp brought_up!(ctx) do
    ctx.draft
    |> Ecto.Changeset.change(base_revision: revision(ctx))
    |> Alternera.Repo.update!()
  end

  defp rules(ctx) do
    {:ok, rules} = Settings.own_rules(ctx.tenant.id, ctx.admin)
    rules
  end

  defp live(ctx, id \\ nil), do: Enum.find(rules(ctx), &(&1.id == (id || ctx.rule.id)))
  defp rows(ctx), do: Ash.read!(DraftRule, tenant: ctx.tenant.id, authorize?: false)

  defp revision(ctx),
    do: Ash.get!(Pipeline, ctx.pipeline.id, authorize?: false, tenant: ctx.tenant.id).revision

  defp environment!(ctx, name, source) do
    Environment
    |> Ash.Changeset.for_create(:create, %{name: name, source: source}, tenant: ctx.tenant.id)
    |> Ash.create!(authorize?: false)
  end

  defp release!(ctx) do
    {:ok, release} = Releases.create(ctx.tenant.id, ctx.admin, %{name: "Release"})
    release
  end

  # The user with the key of an assistant conversation of theirs.
  defp as_assistant(ctx) do
    key =
      struct(ApiKey,
        conversation_id: Ecto.UUID.generate(),
        role: :tenant_admin,
        tenant_id: ctx.tenant.id
      )

    Ash.Resource.put_metadata(ctx.admin, :api_key, key)
  end

  describe "in the draft" do
    test "a changed, a new and a removed rule, while the live ones stay", ctx do
      {:ok, other} =
        Settings.create_own_rule(ctx.tenant.id, ctx.admin, attrs(ctx.pipeline, %{name: "Slow"}))

      assert {:ok, %{was: was, rule: rule}} =
               DraftRules.save(ctx.draft, ctx.rule.id, %{amount: 9}, ctx.developer)

      assert {was.amount, rule.amount, rule.name} == {3, 9, "Orders fail"}

      assert {:ok, %{was: nil, rule: %{id: new_id}}} =
               DraftRules.save(ctx.draft, nil, attrs(ctx.pipeline, %{name: "New"}), ctx.developer)

      assert :ok = DraftRules.remove(ctx.draft, other.id, ctx.developer)

      assert {:ok, entries} = DraftRules.of_draft(ctx.draft, ctx.developer)

      assert Enum.map(entries, &{&1.rule.name, &1.row && &1.row.kind}) ==
               [{"New", :add}, {"Orders fail", :change}, {"Slow", :remove}]

      assert Enum.sort(Enum.map(rules(ctx), &{&1.name, &1.amount})) ==
               [{"Orders fail", 3}, {"Slow", 3}]

      # The new one again: the same row.
      assert {:ok, %{rule: %{id: ^new_id, amount: 1}}} =
               DraftRules.save(ctx.draft, new_id, %{amount: 1}, ctx.developer)

      assert :ok = DraftRules.remove(ctx.draft, new_id, ctx.developer)
      assert length(rows(ctx)) == 2
    end

    test "a change taken back by hand is none", ctx do
      {:ok, %{row: %{}}} = DraftRules.save(ctx.draft, ctx.rule.id, %{amount: 9}, ctx.developer)
      {:ok, %{row: nil}} = DraftRules.save(ctx.draft, ctx.rule.id, %{amount: 3}, ctx.developer)
      assert rows(ctx) == []
    end

    test "is checked as a rule is", ctx do
      assert {:error, error} =
               DraftRules.save(ctx.draft, ctx.rule.id, %{window: 900}, ctx.developer)

      assert inspect(error) =~ "window"
      assert rows(ctx) == []
    end

    test "only the pipeline's own rules, before and after", ctx do
      {:ok, everywhere} =
        Settings.create_own_rule(
          ctx.tenant.id,
          ctx.admin,
          %{name: "All", scope: :all, amount: 3, answer: :"5xx", window: 10}
        )

      assert {:error, "This pipeline has no alert rule" <> _} =
               DraftRules.save(ctx.draft, everywhere.id, %{amount: 1}, ctx.admin)

      assert {:error, "A draft changes only" <> _} =
               DraftRules.save(
                 ctx.draft,
                 ctx.rule.id,
                 %{scope: :all, ref: nil, ref_name: nil},
                 ctx.admin
               )

      assert {:ok, %{rule: %{made_by: by}}} =
               DraftRules.save(
                 ctx.draft,
                 nil,
                 attrs(ctx.pipeline, %{
                   scope: :all,
                   ref: nil,
                   ref_name: nil,
                   made_by: ctx.pipeline.id
                 }),
                 ctx.admin
               )

      assert by == ctx.pipeline.id
    end

    test "is told on the draft's topic, and goes with the draft", ctx do
      Phoenix.PubSub.subscribe(Alternera.PubSub, RequestDraft.topic(ctx.tenant.id))
      {:ok, _entry} = DraftRules.save(ctx.draft, ctx.rule.id, %{amount: 9}, ctx.developer)
      assert_receive {:request_draft_changed, _tenant, _id, _meta}

      assert :ok = Drafts.discard(ctx.draft, ctx.admin)
      assert rows(ctx) == []
      assert live(ctx).amount == 3
    end

    test "not by a member who only reads, nor of another tenant", ctx do
      reader = member(ctx.tenant, "log_viewer")
      stranger = member(TestHelpers.create_tenant(), "tenant_admin")

      for user <- [reader, stranger] do
        assert {:error, _error} = DraftRules.save(ctx.draft, ctx.rule.id, %{amount: 9}, user)
      end

      assert rows(ctx) == []
    end
  end

  describe "a rule changed in both places" do
    setup ctx do
      {:ok, _entry} =
        DraftRules.save(ctx.draft, ctx.rule.id, %{amount: 9, window: 20}, ctx.developer)

      :ok
    end

    test "other fields go together", ctx do
      {:ok, _rule} = Settings.update_own_rule(ctx.rule, ctx.admin, %{name: "Renamed"})
      {:ok, [entry]} = DraftRules.changed(ctx.draft, ctx.admin)
      assert {entry.rule.name, entry.rule.amount, entry.conflicts} == {"Renamed", 9, []}

      assert {:ok, _result} = Drafts.put_into_pipeline(ctx.draft, ctx.admin)
      assert %{name: "Renamed", amount: 9, window: 20} = live(ctx)
    end

    test "the same field stops it until a person chooses", ctx do
      {:ok, _rule} = Settings.update_own_rule(ctx.rule, ctx.admin, %{amount: 5})
      {:ok, [%{conflicts: ["amount"], row: row}]} = DraftRules.changed(ctx.draft, ctx.admin)

      assert {:error, {:goes_live, text}} = Drafts.put_into_pipeline(ctx.draft, ctx.admin)
      assert text =~ "Choose which holds"
      assert live(ctx).amount == 5
      # Another edit in the draft does not settle it unseen.
      {:ok, %{conflicts: ["amount"]}} =
        DraftRules.save(ctx.draft, ctx.rule.id, %{text: "Look"}, ctx.admin)

      assert :ok = DraftRules.resolve(Ash.reload!(row, authorize?: false), :theirs, ctx.admin)
      assert {:ok, _result} = Drafts.put_into_pipeline(ctx.draft, ctx.admin)
      assert %{amount: 5, window: 20, text: "Look"} = live(ctx)
    end

    test "the draft's, when that is chosen", ctx do
      {:ok, _rule} = Settings.update_own_rule(ctx.rule, ctx.admin, %{amount: 5})
      {:ok, [%{row: row}]} = DraftRules.changed(ctx.draft, ctx.admin)
      assert :ok = DraftRules.resolve(row, :mine, ctx.admin)
      assert {:ok, _result} = Drafts.put_into_pipeline(ctx.draft, ctx.admin)
      assert live(ctx).amount == 9
    end

    test "a rule removed meanwhile stops it, and stays removed", ctx do
      :ok = Settings.delete_own_rule(ctx.rule, ctx.admin)
      {:ok, [%{conflicts: :gone, row: row}]} = DraftRules.changed(ctx.draft, ctx.admin)
      assert {:error, {:goes_live, _text}} = Drafts.put_into_pipeline(ctx.draft, ctx.admin)
      assert :ok = DraftRules.resolve(row, :theirs, ctx.admin)
      assert {:ok, _result} = Drafts.put_into_pipeline(ctx.draft, ctx.admin)
      assert rules(ctx) == []
    end
  end

  describe "a rule changed in a way that belongs together" do
    test "one moved to other calls is not about the pipeline: the change is dropped", ctx do
      {:ok, _entry} = DraftRules.save(ctx.draft, ctx.rule.id, %{amount: 9}, ctx.developer)
      all = %{scope: :all, ref: nil, ref_name: nil}
      {:ok, _rule} = Settings.update_own_rule(ctx.rule, ctx.admin, all)

      assert {:ok, [%{conflicts: :moved, row: row}]} = DraftRules.changed(ctx.draft, ctx.admin)
      assert {:error, {:goes_live, _text}} = Drafts.put_into_pipeline(ctx.draft, ctx.admin)
      assert :ok = DraftRules.resolve(row, :theirs, ctx.admin)
      assert {:ok, []} = DraftRules.of_draft(ctx.draft, ctx.admin)
      assert {:ok, _result} = Drafts.put_into_pipeline(ctx.draft, ctx.admin)
      assert %{scope: :all, amount: 3} = live(ctx)
    end

    test "how many and its unit are chosen as one", ctx do
      {:ok, _entry} = DraftRules.save(ctx.draft, ctx.rule.id, %{amount: 200}, ctx.developer)
      {:ok, _rule} = Settings.update_own_rule(ctx.rule, ctx.admin, %{unit: :percent, amount: 5})

      {:ok, [%{conflicts: ["amount", "unit"], row: row}]} =
        DraftRules.changed(ctx.draft, ctx.admin)

      assert :ok = DraftRules.resolve(row, :mine, ctx.admin)
      assert {:ok, _result} = Drafts.put_into_pipeline(ctx.draft, ctx.admin)
      assert %{unit: :calls, amount: 200} = live(ctx)
    end

    test "the live rule's answer is taken whole", ctx do
      slow = %{answer: :slower, slower_ms: 2000, window: 20}
      {:ok, _entry} = DraftRules.save(ctx.draft, ctx.rule.id, slow, ctx.developer)
      status = %{answer: :status, status: 503}
      {:ok, _rule} = Settings.update_own_rule(ctx.rule, ctx.admin, status)
      {:ok, [%{row: row}]} = DraftRules.changed(ctx.draft, ctx.admin)
      assert :ok = DraftRules.resolve(row, :theirs, ctx.admin)
      assert {:ok, _result} = Drafts.put_into_pipeline(ctx.draft, ctx.admin)
      assert %{answer: :status, status: 503, slower_ms: nil, window: 20} = live(ctx)
    end
  end

  test "changes the person was not asked about stop it", ctx do
    asked = DraftRules.stamp([])
    {:ok, _entry} = DraftRules.save(ctx.draft, ctx.rule.id, %{amount: 9}, ctx.developer)

    assert {:error, {:goes_live, text}} =
             Drafts.put_into_pipeline(ctx.draft, ctx.admin, rules: asked)

    assert text =~ "after you opened"
    {:ok, %{} = changes} = DraftRules.by_draft([ctx.draft.id], ctx.tenant.id, ctx.admin)
    asked = DraftRules.stamp(changes[ctx.draft.id])
    assert {:ok, _result} = Drafts.put_into_pipeline(ctx.draft, ctx.admin, rules: asked)
    assert live(ctx).amount == 9
  end

  describe "into a pipeline that follows saves" do
    setup ctx do
      {:ok, _entry} = DraftRules.save(ctx.draft, ctx.rule.id, %{amount: 9}, ctx.developer)
      {:ok, new} = DraftRules.save(ctx.draft, nil, attrs(ctx.pipeline, %{name: "New"}), ctx.admin)
      %{new: new.rule.id}
    end

    test "an admin makes them live, whether or not a step changed", ctx do
      Phoenix.PubSub.subscribe(Alternera.PubSub, Live.topic())
      tenant_id = ctx.tenant.id
      assert {:ok, %{changed?: false}} = Drafts.put_into_pipeline(ctx.draft, ctx.admin)
      assert_receive {:rules_changed, ^tenant_id}
      assert live(ctx).amount == 9
      assert %{name: "New", created_by: by} = live(ctx, ctx.new)
      assert by == MemberName.shown(ctx.admin)
      assert rows(ctx) == []
    end

    test "a developer, the assistant of an admin and the system do not: all of it is undone",
         ctx do
      draft = describe!(ctx.draft, ctx)

      for {actor, why} <- [
            {ctx.developer, "only a tenant admin"},
            {as_assistant(ctx), "The assistant cannot"},
            {SystemActor.new(), "by hand"}
          ] do
        assert {:error, {:goes_live, text}} = Drafts.put_into_pipeline(draft, actor)
        assert text =~ why
        assert text =~ "Orders fail"
        assert Drafts.refusal({:goes_live, text}) =~ "cannot go live"
      end

      assert revision(ctx) == ctx.pipeline.revision
      assert live(ctx).amount == 3
      assert length(rows(ctx)) == 2
      assert Enum.all?(rows(ctx), &(&1.request_draft_id == draft.id))
    end

    test "a developer's draft without rule changes goes in as before", ctx do
      for row <- rows(ctx), do: :ok = DraftRules.undo(row, ctx.developer)
      draft = describe!(ctx.draft, ctx)
      assert {:ok, %{changed?: true}} = Drafts.put_into_pipeline(draft, ctx.developer)
    end
  end

  describe "with release control" do
    setup ctx do
      release_control!(ctx.tenant, true)
      first = release!(ctx)
      {:ok, _release} = Releases.activate(ctx.tenant, first.id, ctx.admin)
      {:ok, _entry} = DraftRules.save(ctx.draft, ctx.rule.id, %{amount: 9}, ctx.developer)
      %{first: first, draft: describe!(ctx.draft, ctx)}
    end

    test "a developer puts the draft in; the rule waits for the release and an admin", ctx do
      assert {:ok, %{changed?: true}} = Drafts.put_into_pipeline(ctx.draft, ctx.developer)
      assert live(ctx).amount == 3
      revision = revision(ctx)
      assert [%{request_draft_id: nil, revision: ^revision}] = rows(ctx)

      release = release!(ctx)

      assert {:error, {:goes_live, text}} =
               Releases.activate(ctx.tenant, release.id, ctx.developer)

      assert text =~ "only a tenant admin"

      # The API and the tools go the same way.
      context = %{tenant: ctx.tenant.id, actor: ctx.developer}
      assert {:error, error} = ReleaseApi.activate(%{id: release.id}, context)
      assert Exception.message(error) =~ "only a tenant admin"

      assert {:error, {:goes_live, "it would make live" <> _}} =
               Releases.activate(ctx.tenant, release.id, as_assistant(ctx))

      assert live(ctx).amount == 3

      assert {:ok, _release} = Releases.activate(ctx.tenant, release.id, ctx.admin)
      assert live(ctx).amount == 9
      assert rows(ctx) == []
    end

    test "the activation itself refuses, not only the question before it", ctx do
      {:ok, _result} = Drafts.put_into_pipeline(ctx.draft, ctx.developer)
      release = release!(ctx)

      assert {:error, error} =
               release
               |> Ash.Changeset.for_update(:activate, %{},
                 actor: ctx.developer,
                 tenant: ctx.tenant.id
               )
               |> Ash.update()

      assert Exception.message(error) =~ "only a tenant admin"
      assert live(ctx).amount == 3
      assert Ash.reload!(release, authorize?: false).activated_at == nil
    end

    test "a release made before the draft went in does not take it along", ctx do
      older = release!(ctx)
      {:ok, _result} = Drafts.put_into_pipeline(ctx.draft, ctx.developer)
      assert {:ok, _release} = Releases.activate(ctx.tenant, older.id, ctx.developer)
      assert live(ctx).amount == 3
      assert [_waiting] = rows(ctx)
    end

    test "two drafts of one rule go live in turn, or stop for a choice", ctx do
      second = draft!(ctx)
      {:ok, _entry} = DraftRules.save(second, ctx.rule.id, %{amount: 5}, ctx.developer)
      {:ok, _result} = Drafts.put_into_pipeline(describe!(second, ctx), ctx.developer)

      # The first draft now stands on the second's.
      first = brought_up!(ctx)

      assert {:ok, [%{conflicts: ["amount"], was: %{amount: 5}, row: row}]} =
               DraftRules.changed(ctx.draft, ctx.admin)

      assert {:error, {:goes_live, _text}} = Drafts.put_into_pipeline(first, ctx.developer)
      assert :ok = DraftRules.resolve(row, :mine, ctx.developer)
      assert {:ok, _result} = Drafts.put_into_pipeline(first, ctx.developer)
      assert live(ctx).amount == 3

      assert {:ok, _release} = Releases.activate(ctx.tenant, release!(ctx).id, ctx.admin)
      assert live(ctx).amount == 9
      assert rows(ctx) == []
    end

    test "a rule a waiting change removes is gone for the next draft, not a crash", ctx do
      second = draft!(ctx)
      :ok = DraftRules.remove(second, ctx.rule.id, ctx.developer)
      {:ok, _result} = Drafts.put_into_pipeline(describe!(second, ctx), ctx.developer)
      first = brought_up!(ctx)
      assert {:ok, [%{conflicts: :gone}]} = DraftRules.changed(ctx.draft, ctx.admin)
      assert {:error, {:goes_live, _text}} = Drafts.put_into_pipeline(first, ctx.developer)
    end

    test "a rule that waits can be changed in the next draft", ctx do
      {:ok, new} =
        DraftRules.save(ctx.draft, nil, attrs(ctx.pipeline, %{name: "New"}), ctx.developer)

      {:ok, _result} = Drafts.put_into_pipeline(ctx.draft, ctx.developer)
      next = draft!(ctx)

      assert {:ok, %{row: %{kind: :change}}} =
               DraftRules.save(next, new.rule.id, %{amount: 7}, ctx.developer)

      {:ok, _result} = Drafts.put_into_pipeline(next, ctx.developer)
      assert {:ok, _release} = Releases.activate(ctx.tenant, release!(ctx).id, ctx.admin)
      assert live(ctx, new.rule.id).amount == 7
    end

    test "going back to an earlier release leaves the rules", ctx do
      {:ok, _result} = Drafts.put_into_pipeline(ctx.draft, ctx.admin)
      release = release!(ctx)
      {:ok, _release} = Releases.activate(ctx.tenant, release.id, ctx.admin)
      assert {:ok, _release} = Releases.roll_back(ctx.tenant.id, ctx.first.id, ctx.developer)
      assert live(ctx).amount == 9
    end
  end

  describe "in the environment the rule watches" do
    setup ctx do
      release_control!(ctx.tenant, true)
      {:ok, _release} = Releases.activate(ctx.tenant, release!(ctx).id, ctx.admin)
      qa = environment!(ctx, "QA", :releases)

      {:ok, in_qa} =
        Settings.create_own_rule(
          ctx.tenant.id,
          ctx.admin,
          attrs(ctx.pipeline, %{name: "QA", environment_id: qa.id})
        )

      {:ok, _entry} = DraftRules.save(ctx.draft, ctx.rule.id, %{amount: 9}, ctx.developer)
      {:ok, _entry} = DraftRules.save(ctx.draft, in_qa.id, %{amount: 8}, ctx.developer)
      draft = describe!(ctx.draft, ctx)
      {:ok, _result} = Drafts.put_into_pipeline(draft, ctx.developer)
      %{qa: qa, in_qa: in_qa, release: release!(ctx)}
    end

    test "each rule goes live with the release there", ctx do
      %{tenant: %{id: tenant_id}, release: release, qa: qa} = ctx

      assert {:error, {:goes_live, text}} =
               EnvironmentReleases.activate(tenant_id, release.id, qa.id, ctx.developer)

      assert text =~ ~s("QA")
      refute text =~ "Orders fail"

      assert {:ok, _} = EnvironmentReleases.activate(tenant_id, release.id, qa.id, ctx.admin)
      assert {live(ctx, ctx.in_qa.id).amount, live(ctx).amount} == {8, 3}

      assert {:ok, _} = Releases.activate(ctx.tenant, release.id, ctx.admin)
      assert live(ctx).amount == 9
      assert rows(ctx) == []
    end

    test "one that has no release of its own follows Live's", ctx do
      assert {:ok, _} = Releases.activate(ctx.tenant, ctx.release.id, ctx.admin)
      assert {live(ctx, ctx.in_qa.id).amount, live(ctx).amount} == {8, 9}
    end

    test "one moved to another environment meanwhile goes live there", ctx do
      %{tenant: %{id: tenant_id}, release: release, qa: qa} = ctx
      {:ok, _} = Settings.update_own_rule(ctx.in_qa, ctx.admin, %{environment_id: nil})

      assert {:ok, _} = EnvironmentReleases.activate(tenant_id, release.id, qa.id, ctx.developer)
      assert live(ctx, ctx.in_qa.id).amount == 3
      assert {:ok, _} = Releases.activate(ctx.tenant, release.id, ctx.admin)
      assert live(ctx, ctx.in_qa.id).amount == 8
    end

    test "a change left over in one environment stops no release in another", ctx do
      %{tenant: %{id: tenant_id}, release: release, qa: qa} = ctx
      assert {:ok, _} = Releases.activate(ctx.tenant, release.id, ctx.admin)
      staging = environment!(ctx, "Staging", :releases)

      # As one left from a time its environment followed saves.
      {:ok, over} = Settings.update_own_rule(live(ctx, ctx.in_qa.id), ctx.admin, %{amount: 1})

      Ash.create!(
        DraftRule,
        %{
          pipeline_id: ctx.pipeline.id,
          rule_id: over.id,
          kind: :change,
          name: "QA",
          base: DraftRules.plain(over),
          fields: %{"amount" => 6}
        },
        tenant: tenant_id,
        authorize?: false
      )
      |> Ash.update!(%{revision: revision(ctx)},
        action: :wait,
        tenant: tenant_id,
        authorize?: false
      )

      for environment <- [staging, qa] do
        assert {:ok, _} =
                 EnvironmentReleases.activate(
                   tenant_id,
                   release.id,
                   environment.id,
                   ctx.developer
                 )
      end

      assert live(ctx, over.id).amount == 1

      assert {:error, "it would make live" <> _} =
               DraftRules.settle_now(tenant_id, ctx.pipeline.id, ctx.developer)

      assert :ok = DraftRules.settle_now(tenant_id, ctx.pipeline.id, ctx.admin)
      assert live(ctx, over.id).amount == 6
    end

    test "promoting asks the same of who promotes", ctx do
      assert {:error, {:goes_live, _text}} =
               EnvironmentReleases.promote(ctx.tenant, ctx.release.id, ctx.developer)

      assert {:ok, _} = EnvironmentReleases.promote(ctx.tenant, ctx.release.id, ctx.admin)
      assert live(ctx, ctx.in_qa.id).amount == 8
    end
  end
end
