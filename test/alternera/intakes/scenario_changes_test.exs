defmodule Alternera.Intakes.ScenarioChangesTest do
  @moduledoc """
  The scenarios a request changes in its spec, against the database: the
  rows it keeps (added, reworded, removed), what is refused, how they read
  over the spec with their proof, and what a move to built writes into the
  spec: scenarios, features, tests and the pipeline link, once.
  """

  use Alternera.DataCase, async: true

  import Alternera.SpecsFixtures

  alias Alternera.Intakes.ScenarioChanges
  alias Alternera.Intakes.Submissions
  alias Alternera.Intakes.Types
  alias Alternera.Intakes.Versions
  alias Alternera.Specs.History
  alias Alternera.Specs.Library
  alias Alternera.TestHelpers

  setup do
    tenant = TestHelpers.create_tenant()
    admin = member(tenant, "tenant_admin")

    {:ok, spec} =
      Library.create(tenant.id, admin, %{name: "Sales quotations", features: ["Create", "Cancel"]})

    {:ok, sent} =
      Library.add_scenario(tenant.id, admin, spec.id, %{
        feature: "Create",
        text: "A quotation is sent to the ERP",
        then: ["The ERP has it"]
      })

    {:ok, cancelled} =
      Library.add_scenario(tenant.id, admin, spec.id, %{
        feature: "Cancel",
        text: "A cancelled quotation is withdrawn"
      })

    {:ok, type} =
      Types.create(tenant.id, admin, %{key: "request", name: "Request"}, [
        %{"key" => "purpose", "label" => "Purpose", "type" => "long_text"}
      ])

    pipeline = pipeline!(tenant, "quotations-to-erp")
    test = pipeline_test!(pipeline, "sends a quotation")

    %{
      tenant: tenant,
      admin: admin,
      spec: spec,
      sent: sent,
      cancelled: cancelled,
      type: type,
      pipeline: pipeline,
      proving: test
    }
  end

  defp request!(ctx, opts \\ [spec: true]) do
    start = if opts[:spec], do: [spec_id: ctx.spec.id], else: []

    {:ok, request} =
      Submissions.start(ctx.tenant.id, ctx.admin, ctx.type.id, "Quotations by mail", %{}, start)

    {:ok, request} = Submissions.get(ctx.tenant.id, ctx.admin, request.id)
    request
  end

  defp linked!(ctx, request) do
    {:ok, _link} = Submissions.link(request, ctx.admin, :pipeline, ctx.pipeline.id)
    {:ok, request} = Submissions.get(ctx.tenant.id, ctx.admin, request.id)
    request
  end

  # Draft to built, the shortest way the flow allows.
  defp try_build(ctx, request) do
    request =
      if request.status == :draft do
        {:ok, request} = Submissions.submit(request, ctx.admin, %{})
        {:ok, request} = Submissions.transition(request, ctx.admin, :approved)
        request
      else
        request
      end

    Submissions.transition(request, ctx.admin, :built)
  end

  # With every scenario proven first, which a build asks for.
  defp build!(ctx, request) do
    {:ok, request} = try_build(ctx, approved_and_proven!(ctx, request))
    request
  end

  defp approved_and_proven!(ctx, %{status: :draft} = request) do
    {:ok, request} = Submissions.submit(request, ctx.admin, %{})
    {:ok, request} = Submissions.transition(request, ctx.admin, :approved)
    approved_and_proven!(ctx, request)
  end

  defp approved_and_proven!(ctx, request), do: proven!(request, ctx.admin)

  defp reopen!(ctx, request) do
    {:ok, request} = Submissions.transition(request, ctx.admin, :in_progress)
    request
  end

  defp spec!(ctx) do
    {:ok, view} = Library.get(ctx.tenant.id, ctx.admin, ctx.spec.id)
    view
  end

  defp texts(view, feature) do
    view.features
    |> Enum.find(&(&1.name == feature))
    |> Map.fetch!(:scenarios)
    |> Enum.map(& &1.scenario.text)
  end

  defp scenario(view, text) do
    view.features
    |> Enum.flat_map(& &1.scenarios)
    |> Enum.find(&(&1.scenario.text == text))
  end

  defp row(request, text), do: Enum.find(request.scenario_changes, &(&1["text"] == text))

  describe "the rows a request keeps" do
    test "a scenario is added, changed, given its proof and dropped", ctx do
      request = ctx |> request!() |> then(&linked!(ctx, &1))

      assert {:ok, request} =
               ScenarioChanges.add(request, ctx.admin, %{
                 feature: "Create",
                 text: "  A quotation by mail is sent to the ERP ",
                 given: ["The mail has a PDF", " "],
                 why: "Sales asked for it"
               })

      assert [%{"id" => id, "kind" => "added"} = row] = request.scenario_changes

      assert Map.delete(row, "id") == %{
               "kind" => "added",
               "feature" => "Create",
               "text" => "A quotation by mail is sent to the ERP",
               "given" => ["The mail has a PDF"],
               "then" => [],
               "test_ids" => [],
               "why" => "Sales asked for it"
             }

      assert {:ok, request} =
               ScenarioChanges.update(request, ctx.admin, id, %{"then" => ["The ERP has it"]})

      assert [%{"id" => ^id, "then" => ["The ERP has it"], "given" => ["The mail has a PDF"]}] =
               request.scenario_changes

      assert {:ok, request} =
               ScenarioChanges.set_proof(request, ctx.admin, id, %{
                 test_ids: [ctx.proving.id],
                 note: "Tried with 40 mails"
               })

      assert [%{"test_ids" => [test_id], "note" => "Tried with 40 mails"}] =
               request.scenario_changes

      assert test_id == ctx.proving.id
      assert ScenarioChanges.test_ids(request) == [ctx.proving.id]

      assert {:ok, %{scenario_changes: []}} = ScenarioChanges.drop(request, ctx.admin, id)

      assert {:error, "The request has no such scenario change."} =
               ScenarioChanges.drop(request, ctx.admin, Ecto.UUID.generate())
    end

    test "a scenario of the spec is reworded and removed, with what it was", ctx do
      request = request!(ctx)

      assert {:ok, request} =
               ScenarioChanges.reword(request, ctx.admin, ctx.sent.id, %{
                 text: "A quotation is sent to the ERP within a minute"
               })

      assert [reworded] = request.scenario_changes
      assert reworded["kind"] == "reworded"
      assert reworded["scenario_id"] == ctx.sent.id
      assert reworded["feature"] == "Create"
      assert reworded["then"] == ["The ERP has it"]

      assert reworded["was"] == %{
               "text" => "A quotation is sent to the ERP",
               "given" => [],
               "then" => ["The ERP has it"],
               "feature" => "Create"
             }

      # Reworded again: the same row, and what it was stays.
      assert {:ok, request} =
               ScenarioChanges.reword(request, ctx.admin, ctx.sent.id, %{when: "Sales sends it"})

      assert [%{"id" => id, "when" => "Sales sends it", "was" => was}] = request.scenario_changes
      assert id == reworded["id"]
      assert was == reworded["was"]

      assert {:ok, request} =
               ScenarioChanges.remove(request, ctx.admin, ctx.cancelled.id, %{why: "Not offered"})

      assert %{"kind" => "removed", "why" => "Not offered", "feature" => "Cancel"} =
               removed = row(request, "A cancelled quotation is withdrawn")

      refute Map.has_key?(removed, "given")
      assert removed["was"]["text"] == "A cancelled quotation is withdrawn"

      assert ScenarioChanges.summary(request) == %{
               added: [],
               reworded: ["A quotation is sent to the ERP within a minute"],
               removed: ["A cancelled quotation is withdrawn"],
               pending: 2,
               total: 2
             }
    end

    test "what cannot be is refused", ctx do
      request = ctx |> request!() |> then(&linked!(ctx, &1))

      {:ok, other} = Library.create(ctx.tenant.id, ctx.admin, %{name: "Orders", features: ["A"]})

      {:ok, foreign} =
        Library.add_scenario(ctx.tenant.id, ctx.admin, other.id, %{feature: "A", text: "Other"})

      assert {:error, "This is not a scenario of the spec the request changes."} =
               ScenarioChanges.reword(request, ctx.admin, foreign.id, %{text: "Mine now"})

      assert {:error, "This is not a scenario of the spec the request changes."} =
               ScenarioChanges.remove(request, ctx.admin, Ecto.UUID.generate())

      assert {:error, "The scenario already says this: nothing is reworded."} =
               ScenarioChanges.reword(request, ctx.admin, ctx.sent.id, %{
                 text: "A quotation is sent to the ERP"
               })

      {:ok, request} = ScenarioChanges.remove(request, ctx.admin, ctx.sent.id)

      assert {:error, "The request already removes this scenario."} =
               ScenarioChanges.remove(request, ctx.admin, ctx.sent.id)

      assert {:error, "The request removes this scenario: drop that change first."} =
               ScenarioChanges.reword(request, ctx.admin, ctx.sent.id, %{text: "Other words"})

      # A test of a pipeline the request does not link.
      stray = pipeline_test!(pipeline!(ctx.tenant, "elsewhere"), "something else")

      assert {:error, message} =
               ScenarioChanges.add(request, ctx.admin, %{text: "New", test_ids: [stray.id]})

      assert message =~ "not a test of a pipeline linked to this request"

      assert {:error, message} =
               ScenarioChanges.add(request, ctx.admin, %{text: "New", test_ids: ["nope"]})

      assert message =~ "is not a test id"

      assert {:error, "a scenario needs its sentence"} =
               ScenarioChanges.add(request, ctx.admin, %{text: " ", feature: "Create"})

      # Two rows for one scenario of the spec, written around this module.
      twice = [
        %{"kind" => "removed", "scenario_id" => ctx.cancelled.id, "text" => "x"},
        %{"kind" => "reworded", "scenario_id" => ctx.cancelled.id, "text" => "y"}
      ]

      assert {:error, error} = Submissions.plan(request, ctx.admin, %{scenario_changes: twice})
      assert Exception.message(error) =~ "a scenario of the spec has one change in a request"

      assert {:error, error} =
               Submissions.plan(request, ctx.admin, %{
                 scenario_changes: [%{"kind" => "moved", "text" => "x"}]
               })

      assert Exception.message(error) =~ "added, reworded or removed"
    end

    test "a request without a spec only adds, and a member who is not its requester is refused",
         ctx do
      request = request!(ctx, spec: false)

      assert {:error, "The request names no spec: it can only add scenarios."} =
               ScenarioChanges.reword(request, ctx.admin, ctx.sent.id, %{text: "Mine"})

      assert {:ok, request} = ScenarioChanges.add(request, ctx.admin, %{text: "It answers 200"})

      viewer = member(ctx.tenant, "log_viewer")
      assert {:error, error} = ScenarioChanges.add(request, viewer, %{text: "Mine too"})
      assert ScenarioChanges.error_message(error) =~ "permission"

      assert {:ok, view} = ScenarioChanges.view(request, ctx.admin)
      assert view.spec == nil
      assert [%{name: nil, scenarios: [%{kind: :added, text: "It answers 200"}]}] = view.features
    end

    test "a change of what is asked is kept in the request's history; a change of proof is not",
         ctx do
      request = ctx |> request!() |> then(&linked!(ctx, &1))
      {:ok, request} = Submissions.submit(request, ctx.admin, %{})
      assert request.version == 1

      {:ok, request} =
        ScenarioChanges.add(request, ctx.admin, %{feature: "Create", text: "Sent by mail"})

      assert request.version == 2
      {:ok, version} = Versions.version(request, 2)

      assert %{"_scenario_changes" => %{"from" => [], "to" => [%{"text" => "Sent by mail"}]}} =
               version.changes

      [%{"id" => id}] = request.scenario_changes

      {:ok, request} =
        ScenarioChanges.set_proof(request, ctx.admin, id, %{test_ids: [ctx.proving.id]})

      assert request.version == 2
      assert [%{"test_ids" => [_]}] = request.scenario_changes
    end
  end

  describe "the view over the spec" do
    test "each scenario under its feature with the request's change and its proof", ctx do
      request = ctx |> request!() |> then(&linked!(ctx, &1))
      result!(ctx.proving, :passed)

      {:ok, request} =
        ScenarioChanges.add(request, ctx.admin, %{
          feature: "By mail",
          text: "A quotation by mail is sent",
          test_ids: [ctx.proving.id]
        })

      {:ok, request} = ScenarioChanges.add(request, ctx.admin, %{text: "Not placed yet"})

      {:ok, request} =
        ScenarioChanges.add(request, ctx.admin, %{
          feature: "create",
          text: "Which ERP company?",
          question: "Which company does it go to?"
        })

      {:ok, request} =
        ScenarioChanges.reword(request, ctx.admin, ctx.sent.id, %{text: "Sent within a minute"})

      {:ok, request} = ScenarioChanges.remove(request, ctx.admin, ctx.cancelled.id)

      assert {:ok, view} = ScenarioChanges.view(request, ctx.admin)
      assert view.spec == %{id: ctx.spec.id, name: "Sales quotations"}

      assert [
               %{name: "Create", new?: false, scenarios: [reworded, question]},
               %{name: "Cancel", new?: false, scenarios: [removed]},
               %{name: "By mail", new?: true, scenarios: [added]},
               %{name: nil, new?: false, scenarios: [unplaced]}
             ] = view.features

      assert %{kind: :reworded, text: "Sent within a minute", proof: :no_test, stale?: false} =
               reworded

      assert reworded.scenario.id == ctx.sent.id
      assert reworded.was["text"] == "A quotation is sent to the ERP"
      assert %{kind: :added, proof: :question} = question
      assert %{kind: :removed, proof: nil, tests: []} = removed
      assert removed.scenario.id == ctx.cancelled.id

      assert %{kind: :added, proof: :proven, scenario: nil, landed_build: nil} = added
      assert [%{name: "sends a quotation", outcome: :passed, enabled: true}] = added.tests
      assert %{kind: :added, proof: :no_test} = unplaced

      assert view.totals == %{
               changed: 5,
               added: 3,
               reworded: 1,
               removed: 1,
               pending: 5,
               landed: 0,
               unplaced: 1,
               proven: 1,
               states: %{
                 proven: 1,
                 failing: 0,
                 cannot_run: 0,
                 not_run: 0,
                 no_test: 2,
                 question: 1
               },
               standings: %{proven: 1, no_test: 2, question: 1}
             }

      # A scenario the spec changed since is said.
      {:ok, _} =
        Library.update_scenario(ctx.tenant.id, ctx.admin, ctx.sent.id, %{text: "Sent at once"})

      {:ok, view} = ScenarioChanges.view(request, ctx.admin)

      assert %{kind: :reworded, stale?: true} =
               view.features |> hd() |> Map.fetch!(:scenarios) |> hd()
    end

    test "an unchanged scenario keeps the spec's proof", ctx do
      {:ok, _} = Library.link(ctx.tenant.id, ctx.admin, ctx.spec.id, :pipeline, ctx.pipeline.id)
      {:ok, _} = Library.link_test(ctx.tenant.id, ctx.admin, ctx.sent.id, ctx.proving.id)
      result!(ctx.proving, :failed)

      {:ok, view} = ScenarioChanges.view(request!(ctx), ctx.admin)

      assert [%{scenarios: [%{kind: :unchanged, id: nil, proof: :failing, tests: [_]}]} | _] =
               view.features

      assert view.totals.changed == 0
    end
  end

  describe "landing in the spec" do
    test "added under a feature the spec has and under a new one, with tests and the pipeline",
         ctx do
      request = ctx |> request!() |> then(&linked!(ctx, &1))
      result!(ctx.proving, :passed)

      {:ok, request} =
        ScenarioChanges.add(request, ctx.admin, %{
          feature: "create",
          text: "A quotation by mail is sent",
          given: ["The mail has a PDF"],
          test_ids: [ctx.proving.id]
        })

      {:ok, request} =
        ScenarioChanges.add(request, ctx.admin, %{feature: "By phone", text: "Sales calls it in"})

      built = build!(ctx, request)

      assert %{
               scenarios: %{
                 added: [
                   %{text: "A quotation by mail is sent", feature: "Create"},
                   %{text: "Sales calls it in", feature: "By phone"}
                 ],
                 reworded: [],
                 removed: [],
                 kept: [],
                 features: ["By phone"]
               }
             } = built.__metadata__.spec_change

      view = spec!(ctx)
      assert view.spec.features == ["Create", "Cancel", "By phone"]

      assert texts(view, "Create") == [
               "A quotation is sent to the ERP",
               "A quotation by mail is sent"
             ]

      assert texts(view, "By phone") == ["Sales calls it in"]

      # The test proves the new scenario, and its pipeline is linked.
      assert [%{name: "quotations-to-erp"}] = view.pipelines
      added = scenario(view, "A quotation by mail is sent")
      assert added.scenario.given == ["The mail has a PDF"]
      assert [%{name: "sends a quotation"}] = added.tests

      # Each row knows the build that wrote it and the scenario it made.
      assert built.build_number == 1
      mail = row(built, "A quotation by mail is sent")
      assert mail["landed_build"] == 1
      assert mail["scenario_id"] == added.scenario.id
      assert mail["feature"] == "create"
      assert mail["was"]["feature"] == "Create"
      assert ScenarioChanges.summary(built).pending == 0

      # The spec's history says which request it was.
      {:ok, [entry | _]} = History.read(ctx.tenant.id, ctx.admin, ctx.spec.id)
      assert entry.reason == %{request_id: built.id, request_name: "Quotations by mail"}
      assert Enum.any?(entry.changes, &(&1.after == "A quotation by mail is sent"))

      # The view draws what landed where the scenario is.
      {:ok, changes} = ScenarioChanges.view(built, ctx.admin)
      create = Enum.find(changes.features, &(&1.name == "Create"))

      assert [%{kind: :unchanged}, %{kind: :added, landed_build: 1, scenario: %{}}] =
               create.scenarios

      assert changes.totals.landed == 2
    end

    test "reworded (and moved) and removed", ctx do
      request = request!(ctx)

      {:ok, request} =
        ScenarioChanges.reword(request, ctx.admin, ctx.sent.id, %{
          text: "A quotation is sent within a minute",
          feature: "Cancel"
        })

      {:ok, request} = ScenarioChanges.remove(request, ctx.admin, ctx.cancelled.id)
      built = build!(ctx, request)

      assert %{
               added: [],
               reworded: [%{text: "A quotation is sent within a minute", feature: "Cancel"}],
               removed: [%{text: "A cancelled quotation is withdrawn"}],
               kept: []
             } = built.__metadata__.spec_change.scenarios

      view = spec!(ctx)
      assert texts(view, "Create") == []
      assert texts(view, "Cancel") == ["A quotation is sent within a minute"]
      assert scenario(view, "A quotation is sent within a minute").scenario.id == ctx.sent.id
      assert Enum.all?(built.scenario_changes, &(&1["landed_build"] == 1))
    end

    test "a scenario the spec changed since: a reword wins, a removal does not", ctx do
      request = request!(ctx)

      {:ok, request} =
        ScenarioChanges.reword(request, ctx.admin, ctx.sent.id, %{text: "Sent within a minute"})

      {:ok, request} = ScenarioChanges.remove(request, ctx.admin, ctx.cancelled.id)

      tenant = ctx.tenant.id
      {:ok, _} = Library.update_scenario(tenant, ctx.admin, ctx.sent.id, %{text: "Sent at once"})

      {:ok, _} =
        Library.update_scenario(tenant, ctx.admin, ctx.cancelled.id, %{when: "Sales cancels"})

      built = build!(ctx, request)
      change = built.__metadata__.spec_change.scenarios

      assert [%{text: "Sent within a minute"}] = change.reworded
      assert change.removed == []

      assert change.kept == [
               ~s(The scenario "Sent at once" was changed in the spec since; the request ) <>
                 "reworded it, so it says what the request has.",
               ~s(The scenario "A cancelled quotation is withdrawn" was changed in the spec ) <>
                 "since, so it stays, though the request removed it."
             ]

      view = spec!(ctx)
      assert texts(view, "Create") == ["Sent within a minute"]
      assert texts(view, "Cancel") == ["A cancelled quotation is withdrawn"]

      # The removal that did not land is still a change of the request.
      removed = row(built, "A cancelled quotation is withdrawn")
      refute Map.has_key?(removed, "landed_build")
      assert ScenarioChanges.summary(built).removed == ["A cancelled quotation is withdrawn"]
    end

    test "a scenario that is gone from the spec: a reword brings it back, a removal has nothing to do",
         ctx do
      request = request!(ctx)

      {:ok, request} =
        ScenarioChanges.reword(request, ctx.admin, ctx.sent.id, %{text: "Sent within a minute"})

      {:ok, request} = ScenarioChanges.remove(request, ctx.admin, ctx.cancelled.id)
      :ok = Library.remove_scenario(ctx.tenant.id, ctx.admin, ctx.sent.id)
      :ok = Library.remove_scenario(ctx.tenant.id, ctx.admin, ctx.cancelled.id)

      built = build!(ctx, request)
      change = built.__metadata__.spec_change.scenarios

      assert [%{text: "Sent within a minute", feature: "Create"}] = change.added
      assert change.removed == []
      assert [sentence] = change.kept
      assert sentence =~ "was removed from the spec since"

      assert texts(spec!(ctx), "Create") == ["Sent within a minute"]
      assert Enum.all?(built.scenario_changes, &(&1["landed_build"] == 1))
      assert row(built, "Sent within a minute")["scenario_id"] != ctx.sent.id
    end

    test "a scenario without a feature stops the build, with how many", ctx do
      request = request!(ctx)
      {:ok, request} = ScenarioChanges.add(request, ctx.admin, %{text: "Somewhere"})
      {:ok, request} = ScenarioChanges.add(request, ctx.admin, %{text: "Somewhere else"})
      {:ok, request} = ScenarioChanges.add(request, ctx.admin, %{feature: "Create", text: "Here"})

      assert {:error, error} = try_build(ctx, approved_and_proven!(ctx, request))
      assert Exception.message(error) =~ "2 scenarios have no feature yet"
      assert texts(spec!(ctx), "Create") == ["A quotation is sent to the ERP"]

      # Placed, it is built.
      {:ok, request} = Submissions.get(ctx.tenant.id, ctx.admin, request.id)

      request =
        Enum.reduce(["Somewhere", "Somewhere else"], request, fn text, request ->
          {:ok, request} =
            ScenarioChanges.update(request, ctx.admin, row(request, text)["id"], %{
              feature: "Cancel"
            })

          request
        end)

      assert {:ok, %{status: :built}} = Submissions.transition(request, ctx.admin, :built)
    end

    test "built twice brings only what is new or changed since", ctx do
      request = request!(ctx)

      {:ok, request} =
        ScenarioChanges.add(request, ctx.admin, %{feature: "Create", text: "Sent by mail"})

      built = build!(ctx, request)
      [%{"id" => id, "scenario_id" => scenario_id, "landed_build" => 1}] = built.scenario_changes

      request = reopen!(ctx, built)

      {:ok, request} =
        ScenarioChanges.add(request, ctx.admin, %{feature: "Create", text: "Sent by fax"})

      {:ok, request} =
        ScenarioChanges.update(request, ctx.admin, id, %{text: "Sent by mail, with its PDF"})

      # Changed again, the row is a change again.
      refute Map.has_key?(row(request, "Sent by mail, with its PDF"), "landed_build")

      built = build!(ctx, request)
      change = built.__metadata__.spec_change.scenarios

      assert [%{text: "Sent by fax"}] = change.added
      assert [%{text: "Sent by mail, with its PDF", scenario_id: ^scenario_id}] = change.reworded
      assert change.kept == []

      assert texts(spec!(ctx), "Create") == [
               "A quotation is sent to the ERP",
               "Sent by mail, with its PDF",
               "Sent by fax"
             ]

      assert Enum.map(built.scenario_changes, & &1["landed_build"]) == [2, 2]

      # Nothing changed: nothing written.
      built = ctx |> reopen!(built) |> then(&build!(ctx, &1))

      assert %{added: [], reworded: [], removed: [], kept: []} =
               built.__metadata__.spec_change.scenarios

      assert Enum.map(built.scenario_changes, & &1["landed_build"]) == [2, 2]
    end

    test "a write cannot claim that a row landed", ctx do
      request = request!(ctx)

      rows = [
        %{
          "kind" => "added",
          "feature" => "Create",
          "text" => "Claimed",
          "landed_build" => 7,
          "scenario_id" => ctx.sent.id
        }
      ]

      {:ok, request} = Submissions.plan(request, ctx.admin, %{scenario_changes: rows})
      assert [row] = request.scenario_changes
      refute Map.has_key?(row, "landed_build")
    end

    test "a feature renamed in the spec since is not brought back", ctx do
      request = request!(ctx)

      # As the page rewords: the row names the feature the scenario is under.
      {:ok, request} =
        ScenarioChanges.reword(request, ctx.admin, ctx.sent.id, %{
          text: "A quotation is sent within a minute",
          feature: "Create"
        })

      {:ok, request} = ScenarioChanges.remove(request, ctx.admin, ctx.cancelled.id)

      {:ok, _spec} =
        Library.rename_feature(ctx.tenant.id, ctx.admin, ctx.spec.id, "Create", "Creating")

      {:ok, _spec} =
        Library.rename_feature(ctx.tenant.id, ctx.admin, ctx.spec.id, "Cancel", "Cancelling")

      {:ok, request} = Submissions.get(ctx.tenant.id, ctx.admin, request.id)

      # Drawn where the scenario is now, not under a new feature.
      {:ok, view} = ScenarioChanges.view(request, ctx.admin)

      assert Enum.map(view.features, &{&1.name, &1.new?}) == [
               {"Creating", false},
               {"Cancelling", false}
             ]

      built = build!(ctx, request)
      change = built.__metadata__.spec_change.scenarios

      assert change.features == []
      assert change.kept == []
      assert [%{feature: "Creating"}] = change.reworded
      assert [%{text: "A cancelled quotation is withdrawn"}] = change.removed

      view = spec!(ctx)
      assert Enum.map(view.features, & &1.name) == ["Creating", "Cancelling"]
      assert texts(view, "Creating") == ["A quotation is sent within a minute"]
    end

    test "a dropped row that comes back from the history is not written twice", ctx do
      request = request!(ctx)

      {:ok, request} =
        ScenarioChanges.add(request, ctx.admin, %{feature: "Create", text: "Sent by mail"})

      built = build!(ctx, request)
      [%{"id" => id, "scenario_id" => scenario_id}] = built.scenario_changes

      request = reopen!(ctx, built)
      {:ok, request} = ScenarioChanges.drop(request, ctx.admin, id)
      assert request.scenario_changes == []

      {:ok, _undone} = Versions.undo(request, ctx.admin, request.version)
      {:ok, request} = Submissions.get(ctx.tenant.id, ctx.admin, request.id)

      assert [%{"id" => ^id, "scenario_id" => ^scenario_id} = back] = request.scenario_changes
      refute Map.has_key?(back, "landed_build")

      build!(ctx, request)

      assert texts(spec!(ctx), "Create") == ["A quotation is sent to the ERP", "Sent by mail"]
    end

    test "a request without a spec writes nothing", ctx do
      request = request!(ctx, spec: false)

      {:ok, request} =
        ScenarioChanges.add(request, ctx.admin, %{feature: "Create", text: "Its own"})

      built = build!(ctx, request)
      assert built.__metadata__[:spec_change] == nil
      assert [row] = built.scenario_changes
      refute Map.has_key?(row, "landed_build")
      assert texts(spec!(ctx), "Create") == ["A quotation is sent to the ERP"]
    end
  end
end
