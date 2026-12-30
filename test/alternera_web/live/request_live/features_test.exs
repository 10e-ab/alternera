defmodule AlterneraWeb.RequestLive.FeaturesTest do
  @moduledoc """
  A request's Features section: the scenarios it adds to, rewords in and
  removes from its spec with their marks and proof, the dialog that
  writes one, the builder's tests and note, the rows not placed yet, the
  rail's proof card and build step, the build that writes them into the
  spec, and a member who only reads.
  """

  use AlterneraWeb.ConnCase, async: true

  import Alternera.SpecsFixtures
  import Alternera.TestHelpers
  import Phoenix.LiveViewTest

  alias Alternera.Conversations.Threads
  alias Alternera.Intakes.ScenarioChanges
  alias Alternera.Intakes.Submissions
  alias Alternera.Intakes.Types
  alias Alternera.Specs.Library

  setup %{conn: conn} do
    tenant = create_tenant()
    admin = member(tenant, "tenant_admin")

    {:ok, spec} =
      Library.create(tenant.id, admin, %{name: "Sales quotations", features: ["Create", "Cancel"]})

    {:ok, sent} =
      Library.add_scenario(tenant.id, admin, spec.id, %{
        feature: "Create",
        text: "A quotation is sent to the ERP",
        then: ["The ERP has it"]
      })

    {:ok, refused} =
      Library.add_scenario(tenant.id, admin, spec.id, %{
        feature: "Create",
        text: "A quotation without rows is refused"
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

    {:ok, request} =
      Submissions.start(tenant.id, admin, type.id, "Quotations by mail", %{}, spec_id: spec.id)

    %{
      conn: log_in_user(conn, admin),
      tenant: tenant,
      admin: admin,
      spec: spec,
      sent: sent,
      refused: refused,
      cancelled: cancelled,
      type: type,
      pipeline: pipeline,
      proving: test,
      request: request
    }
  end

  defp request(ctx) do
    {:ok, request} = Submissions.get(ctx.tenant.id, ctx.admin, ctx.request.id)
    request
  end

  defp row(ctx, text), do: Enum.find(request(ctx).scenario_changes, &(&1["text"] == text))

  defp features(ctx, conn \\ nil) do
    {:ok, view, _html} = live(conn || ctx.conn, "/requests/#{ctx.request.id}?tab=features")
    view
  end

  # Submitted, approved and in progress, with the pipeline linked: the
  # builder's page.
  defp in_progress!(ctx) do
    {:ok, _link} = Submissions.link(request(ctx), ctx.admin, :pipeline, ctx.pipeline.id)
    {:ok, submitted} = Submissions.submit(request(ctx), ctx.admin, %{})
    {:ok, approved} = Submissions.transition(submitted, ctx.admin, :approved)
    {:ok, started} = Submissions.transition(approved, ctx.admin, :in_progress)
    planned!(started, ctx.admin)
    save_pipeline!(ctx.pipeline, ctx.pipeline.name <> "-2")
    request(ctx)
  end

  defp save(view, values),
    do: view |> element("#request-scenario-form") |> render_submit(%{"f" => values})

  test "lists the changes feature by feature with their marks; a scenario opens in place", ctx do
    {:ok, _} =
      ScenarioChanges.add(ctx.request, ctx.admin, %{
        feature: "Create",
        text: "A failed quotation is tried once more",
        given: ["The ERP answered 503"],
        why: "The ERP is restarted every night"
      })

    {:ok, _} =
      ScenarioChanges.reword(request(ctx), ctx.admin, ctx.sent.id, %{
        text: "A quotation is sent to the ERP within a minute"
      })

    {:ok, _} =
      ScenarioChanges.add(request(ctx), ctx.admin, %{
        feature: "Reports",
        text: "A report says which quotations failed"
      })

    added = row(ctx, "A failed quotation is tried once more")
    reworded = row(ctx, "A quotation is sent to the ERP within a minute")

    view = features(ctx)

    assert has_element?(view, "#request-tabs button[aria-current=page]", "Features")
    assert has_element?(view, "#request-tabs-features [aria-hidden]", "3 changed")
    assert has_element?(view, ~s(#request-tabs-features [title="3 scenarios changed"]))

    assert has_element?(
             view,
             "#request-features-spec[href='/specs/#{ctx.spec.id}?section=features']",
             "Sales quotations"
           )

    # Create, a feature of the spec, with every scenario: the reworded
    # one in its place, the one left alone, the added one last.
    assert has_element?(view, "#request-feature-0[data-feature=Create]")
    assert has_element?(view, "#request-feature-0-where", "feature in Sales quotations")
    assert has_element?(view, "#request-feature-0-count", "1 added · 1 reworded")
    # Before the request is submitted, that nothing is proven is no news.
    refute has_element?(view, "#request-feature-0-count", "proven")

    assert has_element?(view, "#request-scenario-kind-#{reworded["id"]}", "Reworded")
    assert has_element?(view, "#request-scenario-was-#{reworded["id"]}", "sent to the ERP")
    assert has_element?(view, "#request-scenario-#{reworded["id"]}", "within a minute")

    assert has_element?(view, "#request-scenario-kind-#{added["id"]}", "Added")

    assert has_element?(
             view,
             "#request-scenario-#{added["id"]}[data-proof=no_test] [data-state]",
             "No test yet"
           )

    assert has_element?(view, "#request-scenario-#{ctx.refused.id}[data-kind=unchanged]")
    refute has_element?(view, "#request-scenario-kind-#{ctx.refused.id}")

    # A feature the spec does not have yet.
    assert has_element?(view, "[data-feature=Reports] [id$=-where]", "new feature")

    # Cancel is left alone: one line, opened on demand.
    assert has_element?(view, "#request-feature-1[data-unchanged]", "1 scenario, unchanged")
    refute has_element?(view, "#request-scenario-#{ctx.cancelled.id}")
    view |> element("#request-feature-1-show") |> render_click()
    assert has_element?(view, "#request-scenario-#{ctx.cancelled.id}", "is withdrawn")
    assert has_element?(view, "#request-scenario-remove-#{ctx.cancelled.id}")

    # Opened: how it is understood, why, and its tests.
    refute has_element?(view, "#request-scenario-detail-#{added["id"]}")
    view |> element("#request-scenario-toggle-#{added["id"]}") |> render_click()
    assert has_element?(view, "#request-scenario-understood-#{added["id"]}", "answered 503")
    assert has_element?(view, "#request-scenario-why-#{added["id"]}", "restarted every night")
    assert has_element?(view, "#request-scenario-detail-#{added["id"]}", "No test is named yet.")

    # Before the submit nothing is proven yet, and the rail does not say so.
    refute has_element?(view, "#request-proof")
  end

  test "a scenario is added, reworded, removed and dropped through the dialog", ctx do
    view = features(ctx)
    refute has_element?(view, "#request-scenario-modal")

    # Added under a feature of the spec; the sentence and the feature are
    # needed.
    view |> element("#request-add-scenario") |> render_click()
    assert has_element?(view, "#request-scenario-modal", "Add a scenario")
    # A draft has no builder: nobody names tests yet.
    refute has_element?(view, "#request-scenario-proof")

    save(view, %{"text" => " ", "feature" => "Create"})
    assert has_element?(view, "#request-scenario-error", "Say what happens")
    save(view, %{"text" => "A copy goes to the seller", "feature" => ""})
    assert has_element?(view, "#request-scenario-error", "Choose the feature")

    save(view, %{
      "text" => "A copy goes to the seller",
      "feature" => "Create",
      "given" => "The seller has an address\nThe quotation is sent",
      "why" => "Sellers asked for it"
    })

    refute has_element?(view, "#request-scenario-modal")
    added = row(ctx, "A copy goes to the seller")
    assert added["kind"] == "added"
    assert added["given"] == ["The seller has an address", "The quotation is sent"]
    assert added["why"] == "Sellers asked for it"
    assert has_element?(view, "#request-scenario-kind-#{added["id"]}", "Added")

    # Under a new feature, named in the dialog.
    view |> element("#request-feature-0-add") |> render_click()

    view
    |> element("#request-scenario-form")
    |> render_change(%{"f" => %{"text" => "A reminder is sent", "feature" => "__new__"}})

    assert has_element?(view, "#request-scenario-form input[name='f[new_feature]']")

    save(view, %{
      "text" => "A reminder is sent",
      "feature" => "__new__",
      "new_feature" => "Reminders"
    })

    assert row(ctx, "A reminder is sent")["feature"] == "Reminders"
    assert has_element?(view, "[data-feature=Reminders]", "new feature")

    # A scenario of the spec is reworded: the form starts from what it says.
    view |> element("#request-scenario-reword-#{ctx.refused.id}") |> render_click()
    assert has_element?(view, "#request-scenario-modal", "Reword the scenario")

    assert has_element?(
             view,
             "#request-scenario-form textarea[name='f[text]']",
             "A quotation without rows is refused"
           )

    # The same words again are refused, in the dialog.
    save(view, %{"text" => "A quotation without rows is refused", "feature" => "Create"})
    assert has_element?(view, "#request-scenario-error", "already says this")

    save(view, %{"text" => "A quotation without rows is refused with 400", "feature" => "Create"})
    reworded = row(ctx, "A quotation without rows is refused with 400")
    assert reworded["kind"] == "reworded"
    assert reworded["scenario_id"] == ctx.refused.id
    assert has_element?(view, "#request-scenario-was-#{reworded["id"]}", "is refused")

    # The change is edited: only what it says changes.
    view |> element("#request-scenario-edit-#{reworded["id"]}") |> render_click()
    assert has_element?(view, "#request-scenario-modal", "Edit the change")
    save(view, %{"text" => "A quotation without rows is answered 400", "feature" => "Create"})
    assert row(ctx, "A quotation without rows is answered 400")["id"] == reworded["id"]

    # Another one is removed, with why.
    view |> element("#request-scenario-remove-#{ctx.sent.id}") |> render_click()
    assert has_element?(view, "#request-scenario-quote", "A quotation is sent to the ERP")
    refute has_element?(view, "#request-scenario-form textarea[name='f[text]']")
    save(view, %{"why" => "Quotations go by mail now"})
    removed = row(ctx, "A quotation is sent to the ERP")
    assert %{"kind" => "removed", "why" => "Quotations go by mail now"} = removed
    assert has_element?(view, "#request-scenario-kind-#{removed["id"]}", "Removed")
    assert has_element?(view, "#request-scenario-#{removed["id"]} del", "sent to the ERP")

    # Dropped, the spec's scenario shows as the spec has it.
    view |> element("#request-scenario-drop-#{removed["id"]}") |> render_click()
    assert row(ctx, "A quotation is sent to the ERP") == nil
    assert has_element?(view, "#request-scenario-#{ctx.sent.id}[data-kind=unchanged]")

    # Cancel keeps nothing.
    view |> element("#request-add-scenario") |> render_click()
    view |> element("#request-scenario-cancel") |> render_click()
    refute has_element?(view, "#request-scenario-modal")
    assert length(request(ctx).scenario_changes) == 3
  end

  test "the builder names the tests that prove a scenario, and a note", ctx do
    {:ok, _} =
      ScenarioChanges.add(ctx.request, ctx.admin, %{
        feature: "Create",
        text: "A failed quotation is tried once more"
      })

    in_progress!(ctx)
    added = row(ctx, "A failed quotation is tried once more")
    view = features(ctx)

    view |> element("#request-scenario-edit-#{added["id"]}") |> render_click()
    assert has_element?(view, "#request-scenario-proof")

    assert has_element?(
             view,
             "#request-scenario-option-#{ctx.proving.id}",
             "quotations-to-erp-2 · not run yet"
           )

    values = %{
      "text" => "A failed quotation is tried once more",
      "feature" => "Create",
      "test_ids" => ["", ctx.proving.id],
      "note" => "Seen on live traffic"
    }

    # A run stored meanwhile takes nothing from the dialog.
    send(view.pid, {:pipeline_test_run, Ecto.UUID.generate(), %{}})
    assert has_element?(view, "#request-scenario-option-#{ctx.proving.id}")

    # A picked test is a chip, and no longer offered.
    view |> element("#request-scenario-form") |> render_change(%{"f" => values})
    assert has_element?(view, "#request-scenario-chip-#{ctx.proving.id}", "sends a quotation")
    refute has_element?(view, "#request-scenario-option-#{ctx.proving.id}")

    # A test of no linked pipeline is refused, in the dialog.
    save(view, %{values | "test_ids" => [Ecto.UUID.generate()]})
    assert has_element?(view, "#request-scenario-modal #request-scenario-error")

    save(view, values)
    refute has_element?(view, "#request-scenario-modal")
    saved = row(ctx, "A failed quotation is tried once more")
    assert saved["test_ids"] == [ctx.proving.id]
    assert saved["note"] == "Seen on live traffic"

    # Nobody has agreed on the test yet: the note shows under the sentence, the test when opened.
    assert has_element?(view, "#request-scenario-#{added["id"]} [data-state=waiting]")
    assert has_element?(view, "#request-scenario-note-#{added["id"]}", "Seen on live traffic")
    view |> element("#request-scenario-toggle-#{added["id"]}") |> render_click()

    assert has_element?(
             view,
             "#request-scenario-test-#{added["id"]}-#{ctx.proving.id} a[href*='/pipelines/#{ctx.pipeline.id}/flow']",
             "sends a quotation"
           )

    assert has_element?(view, "#request-scenario-tests-#{added["id"]}", "Not run")

    # Agreed on and passing, the scenario is proven, here and on the rail.
    result!(ctx.proving, :passed)
    proven!(request(ctx), ctx.admin)
    view = features(ctx)
    assert has_element?(view, "#request-scenario-#{added["id"]}[data-proof=proven]")
    assert has_element?(view, "#request-proof-counts", "1 of 1 proven")
    refute has_element?(view, "#request-not-proven")
    assert has_element?(view, "#request-step-mark #request-build-open")
    refute has_element?(view, "#request-ask-tests")
  end

  test "a scenario under no feature is listed first and keeps the button away", ctx do
    {:ok, _} = ScenarioChanges.add(ctx.request, ctx.admin, %{text: "A copy goes to the seller"})
    in_progress!(ctx)
    added = row(ctx, "A copy goes to the seller")
    view = features(ctx)

    assert has_element?(view, "#request-features-unplaced #request-scenario-#{added["id"]}")
    assert has_element?(view, "#request-features-unplaced-note", "before the request is built")

    place = "#request-step-place[aria-current=step]"
    assert has_element?(view, place, "1 scenario is not under a feature yet.")
    assert has_element?(view, "#request-step-write:not([data-done])")
    refute has_element?(view, "#request-build-open")

    # Placed and proven, it can be built.
    view |> element("#request-scenario-edit-#{added["id"]}") |> render_click()
    save(view, %{"text" => "A copy goes to the seller", "feature" => "Create"})
    refute has_element?(view, "#request-features-unplaced")
    refute has_element?(view, "#request-step-place")
    assert has_element?(view, "#request-step-write-text", "1 scenario has no test yet.")
    assert has_element?(view, "#request-agree-ask-tests", "Ask for the test first")
    refute has_element?(view, "#request-build-open")
    proven!(request(ctx), ctx.admin)
    view = features(ctx)
    assert has_element?(view, "#request-build-open:not([disabled])")
  end

  test "Mark version 1 as built sends the message, marks the request built and writes the spec",
       ctx do
    {:ok, _} =
      ScenarioChanges.add(ctx.request, ctx.admin, %{
        feature: "Reminders",
        text: "A reminder is sent after a week"
      })

    {:ok, _} =
      ScenarioChanges.reword(request(ctx), ctx.admin, ctx.sent.id, %{
        text: "A quotation is sent to the ERP within a minute"
      })

    in_progress!(ctx)
    proven!(request(ctx), ctx.admin)
    view = features(ctx)

    assert has_element?(
             view,
             "#request-build-writes",
             "Marking it as built writes 1 new scenario and 1 new wording into Sales quotations"
           )

    refute has_element?(view, "#request-build-modal")
    view |> element("#request-build-open") |> render_click()
    assert has_element?(view, "#request-build-modal", "Mark version 1 as built")
    assert has_element?(view, "#request-build-summary", "1 new scenario and 1 new wording")

    # Without a message nothing is built, and the dialog says so.
    view |> form("#handover-form", %{"message" => " "}) |> render_submit()
    assert has_element?(view, "#request-build-modal #request-build-error", "Write the message")
    assert request(ctx).status == :in_progress

    view |> form("#handover-form", %{"message" => "It runs, reminders too."}) |> render_submit()
    refute has_element?(view, "#request-build-modal")

    built = request(ctx)
    assert built.status == :built
    assert built.build_number == 1
    assert Enum.all?(built.scenario_changes, &(&1["landed_build"] == 1))
    assert render(view) =~ "Its scenarios: 1 added, 1 reworded."
    assert render(view) =~ "The feature Reminders is new."

    {:ok, messages} = Threads.messages(ctx.tenant.id, ctx.admin, {:intake, ctx.request.id})
    assert Enum.any?(messages, &(&1.body =~ "reminders too"))

    {:ok, spec} = Library.get(ctx.tenant.id, ctx.admin, ctx.spec.id)
    texts = for feature <- spec.features, row <- feature.scenarios, do: row.scenario.text
    assert "A reminder is sent after a week" in texts
    assert "A quotation is sent to the ERP within a minute" in texts
    refute "A quotation is sent to the ERP" in texts
    assert "Reminders" in Enum.map(spec.features, & &1.name)

    # Written, each says since which build, and nothing is left to write.
    reminder = row(ctx, "A reminder is sent after a week")
    assert has_element?(view, "#request-scenario-landed-#{reminder["id"]}", "since build 1")
    refute has_element?(view, "#request-tabs-features", "changed")
    refute has_element?(view, "#request-build")
  end

  test "a member who neither asked nor builds reads the section without its controls", ctx do
    {:ok, _} =
      ScenarioChanges.add(ctx.request, ctx.admin, %{
        feature: "Create",
        text: "A failed quotation is tried once more"
      })

    in_progress!(ctx)
    added = row(ctx, "A failed quotation is tried once more")
    viewer = member(ctx.tenant, "log_viewer")
    view = features(ctx, log_in_user(build_conn(), viewer))

    assert has_element?(view, "#request-scenario-kind-#{added["id"]}", "Added")
    assert has_element?(view, "#request-proof-counts", "0 of 1 proven")
    assert has_element?(view, "#request-proof-reasons li[data-reason=no_test]", "1")
    refute has_element?(view, "#request-add-scenario")
    refute has_element?(view, "#request-feature-0-add")
    refute has_element?(view, "#request-scenario-actions-#{added["id"]}")
    refute has_element?(view, "#request-build")

    # Opening and listing are reading.
    view |> element("#request-scenario-toggle-#{added["id"]}") |> render_click()
    assert has_element?(view, "#request-scenario-detail-#{added["id"]}")

    # A hand-made event changes nothing.
    render_hook(view, "open_scenario", %{"mode" => "add"})
    refute has_element?(view, "#request-scenario-modal")
    render_hook(view, "drop_scenario", %{"key" => added["id"]})
    render_hook(view, "open_build", %{})
    refute has_element?(view, "#request-build-modal")
    assert length(request(ctx).scenario_changes) == 1
  end

  test "a request that names no spec keeps its scenarios for itself", ctx do
    {:ok, alone} = Submissions.start(ctx.tenant.id, ctx.admin, ctx.type.id, "On its own", %{})
    {:ok, view, _html} = live(ctx.conn, "/requests/#{alone.id}?tab=features")

    assert has_element?(view, "#request-features-lead", "names no spec")
    assert has_element?(view, "#request-features-none")
    refute has_element?(view, "#request-proof")

    view |> element("#request-add-scenario") |> render_click()
    # The feature is typed, and may be left out.
    assert has_element?(view, "#request-scenario-form input[name='f[feature]']")
    save(view, %{"text" => "An order is acknowledged", "feature" => "Orders"})

    {:ok, alone} = Submissions.get(ctx.tenant.id, ctx.admin, alone.id)
    assert [%{"kind" => "added", "feature" => "Orders"}] = alone.scenario_changes
    assert has_element?(view, "[data-feature=Orders] [id$=-where]", "feature")
    refute has_element?(view, "#request-features-unplaced-note")
  end

  test "Changes says a change of the scenarios in words", ctx do
    {:ok, _} = Submissions.submit(request(ctx), ctx.admin, %{})

    {:ok, _} =
      ScenarioChanges.add(request(ctx), ctx.admin, %{
        feature: "Create",
        text: "A copy goes to the seller"
      })

    # Before and after, each scenario as its kind, sentence and feature.
    {:ok, view, _html} = live(ctx.conn, "/requests/#{ctx.request.id}?tab=changes")

    assert has_element?(
             view,
             "#request-changes [data-new]",
             "Added: A copy goes to the seller (under Create)"
           )

    # A second change by the same person folds into the entry, whose steps
    # say what each did.
    {:ok, _} =
      ScenarioChanges.reword(request(ctx), ctx.admin, ctx.sent.id, %{
        text: "A quotation is sent to the ERP within a minute"
      })

    {:ok, _} =
      ScenarioChanges.drop(request(ctx), ctx.admin, row(ctx, "A copy goes to the seller")["id"])

    {:ok, view, _html} = live(ctx.conn, "/requests/#{ctx.request.id}?tab=changes")

    assert has_element?(
             view,
             "#request-changes",
             "Added the scenario “A copy goes to the seller”"
           )

    assert has_element?(
             view,
             "#request-changes",
             "Reworded the scenario “A quotation is sent to the ERP within a minute”"
           )

    assert has_element?(
             view,
             "#request-changes",
             "Dropped the change of “A copy goes to the seller”"
           )
  end
end
