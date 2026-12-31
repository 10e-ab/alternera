defmodule AlterneraWeb.SpecsLive.ShowTest do
  @moduledoc """
  One spec's page, `/specs/:id`: features and scenarios in order, the proof
  pills, a scenario opened in place, every edit (the spec, features,
  scenarios as a whole form, questions, links picked by name, tests), the
  question before anything is unlinked or removed, the history and its
  undo, who may edit, and the tenant boundary.
  """

  use AlterneraWeb.ConnCase, async: true

  import Phoenix.LiveViewTest
  import Alternera.SpecsFixtures
  import Alternera.TestHelpers

  alias Alternera.Intakes.ScenarioChanges
  alias Alternera.Intakes.Submissions
  alias Alternera.Intakes.Types
  alias Alternera.Landscape.Systems
  alias Alternera.Pipelines.ApiDefinition
  alias Alternera.Specs.Library

  setup %{conn: conn} do
    tenant = create_tenant()
    admin = signed_in(tenant, "tenant_admin")

    {:ok, spec} =
      Library.create(tenant.id, admin, %{
        name: "Sales quotations",
        summary: "A quotation becomes an order.",
        features: ["Accepting", "Changing"]
      })

    %{conn: log_in_user(conn, admin), tenant: tenant, admin: admin, spec: spec}
  end

  defp signed_in(tenant, role) do
    user = create_user()
    create_membership(user, tenant, role)

    Ash.update!(user, %{current_tenant_id: tenant.id},
      action: :set_current_tenant,
      authorize?: false
    )
  end

  defp as(tenant, role), do: log_in_user(build_conn(), signed_in(tenant, role))

  defp scenario!(ctx, feature, text, attrs \\ %{}) do
    {:ok, scenario} =
      Library.add_scenario(
        ctx.tenant.id,
        ctx.admin,
        ctx.spec.id,
        Map.merge(%{feature: feature, text: text}, attrs)
      )

    scenario
  end

  # The page on "Features", where the scenarios are: most tests read
  # those. The page itself opens on the landscape (`landscape/1`).
  defp open(ctx), do: open(ctx.conn, ctx.spec)

  defp open(conn, spec, section \\ "features") do
    {:ok, view, _html} = live(conn, "/specs/#{spec.id}?section=#{section}")
    view
  end

  # The page in Edit mode, as the address keeps it.
  defp edit(ctx), do: edit(ctx.conn, ctx.spec)

  defp edit(conn, spec, section \\ "features") do
    {:ok, view, _html} = live(conn, "/specs/#{spec.id}?section=#{section}&edit=1")
    view
  end

  # The landing section, with no section in the address.
  defp landscape(ctx) do
    {:ok, view, _html} = live(ctx.conn, "/specs/#{ctx.spec.id}")
    view
  end

  defp landscape_edit(ctx) do
    {:ok, view, _html} = live(ctx.conn, "/specs/#{ctx.spec.id}?edit=1")
    view
  end

  defp history(ctx), do: open(ctx.conn, ctx.spec, "history")

  defp view!(ctx) do
    {:ok, %{} = view} = Library.get(ctx.tenant.id, ctx.admin, ctx.spec.id)
    view
  end

  defp texts(ctx, feature) do
    view!(ctx).features
    |> Enum.find(&(&1.name == feature))
    |> Map.fetch!(:scenarios)
    |> Enum.map(& &1.scenario.text)
  end

  # The one confirmation dialog: Unlink / Remove / Undo, or Cancel.
  defp confirm(view), do: view |> element("#confirm-spec") |> render_click()
  defp cancel(view), do: view |> element("#cancel-spec-confirm") |> render_click()

  # What a picker suggests, as the names it holds.
  defp suggested(view, input) do
    view
    |> element(input)
    |> render()
    |> LazyHTML.from_fragment()
    |> LazyHTML.attribute("data-suggestions")
    |> List.first()
    |> Kernel.||("[]")
    |> Jason.decode!()
  end

  defp scenario_of(ctx, id) do
    view!(ctx).features
    |> Enum.flat_map(& &1.scenarios)
    |> Enum.find(&(&1.scenario.id == id))
    |> Map.fetch!(:scenario)
  end

  defp proving_pipeline!(ctx, name \\ "quotations-to-erp") do
    pipeline = pipeline!(ctx.tenant, name)
    {:ok, _} = Library.link(ctx.tenant.id, ctx.admin, ctx.spec.id, :pipeline, pipeline.id)
    pipeline
  end

  defp prove!(ctx, scenario, pipeline, name, outcome) do
    test = pipeline_test!(pipeline, name)
    {:ok, _} = Library.link_test(ctx.tenant.id, ctx.admin, scenario.id, test.id)
    if outcome, do: result!(test, outcome)
    test
  end

  describe "reading" do
    test "shows the features and their scenarios in order, with the counts", ctx do
      scenario!(ctx, "Changing", "A quotation is changed")
      scenario!(ctx, "Accepting", "Second")
      scenario!(ctx, "Accepting", "First", %{position: 0})

      view = open(ctx)

      assert has_element?(view, "#spec-read-title", "Sales quotations")
      assert has_element?(view, "#spec-read-lede", "A quotation becomes an order.")
      assert has_element?(view, "#page-bar a[href='/docs/specs#a-specs-page']")
      assert has_element?(view, ".alternera-bar-crumbs a[href='/specs']", "Specs")

      # Built as a request's page: the side menu, the section, the rail.
      assert has_element?(
               view,
               "#spec-page[data-mode=read][data-section=features] .alternera-page-grid #spec-main #spec-today"
             )

      assert has_element?(view, "#spec-page .alternera-page-grid aside.alternera-rail#spec-rail")
      assert has_element?(view, "#spec-nav button[aria-current=page]", "Features")
      assert has_element?(view, "#spec-nav button[phx-value-tab=features]", "3")
      # The features under the open section jump to their place.
      assert has_element?(
               view,
               "#spec-nav a#spec-nav-feature-0[href='#spec-feature-0']",
               "Accepting"
             )

      assert has_element?(view, "#spec-nav-feature-0", "0 of 2")
      assert has_element?(view, "#spec-nav-feature-1[href='#spec-feature-1']", "0 of 1")
      assert has_element?(view, "#spec-feature-0-proven", "0 of 2 proven")

      assert has_element?(view, "#spec-counts", "0 of 3 scenarios proven")
      # Help for starting: not shown on a spec that has its scenarios.
      refute has_element?(view, "#spec-explained")
      assert has_element?(view, "#spec-feature-0 h2", "Accepting")
      assert has_element?(view, "#spec-feature-0 h2", "Accepting")
      assert has_element?(view, "#spec-feature-1 h2", "Changing")

      assert render(view) =~ ~r/Accepting.*First.*Second.*Changing.*A quotation is changed/s
    end

    test "says each scenario's proof in words", ctx do
      pipeline = proving_pipeline!(ctx)
      proven = scenario!(ctx, "Accepting", "Proven")
      prove!(ctx, proven, pipeline, "one", :passed)
      prove!(ctx, proven, pipeline, "two", :passed)
      failing = scenario!(ctx, "Accepting", "Failing")
      prove!(ctx, failing, pipeline, "three", :failed)
      not_run = scenario!(ctx, "Accepting", "Not run")
      prove!(ctx, not_run, pipeline, "four", nil)
      no_test = scenario!(ctx, "Accepting", "No test")
      asked = scenario!(ctx, "Accepting", "Asked", %{question: "Which price list?"})

      view = open(ctx)

      state = fn scenario, proof -> "#scenario-#{scenario.id}[data-proof=#{proof}]" end

      # Proven is a quiet check and nothing else; its words are the title.
      assert has_element?(view, "#{state.(proven, :proven)} .hero-check")
      refute has_element?(view, "#{state.(proven, :proven)} [data-state]")
      assert has_element?(view, "#scenario-toggle-#{proven.id}[title='Proven by 2 tests']")

      # Not proven: an icon of its own and the state in words.
      for {scenario, proof, icon, words} <- [
            {failing, :failing, "hero-x-circle", "Failing"},
            {not_run, :not_run, "hero-clock", "Test not run"},
            {no_test, :no_test, "hero-minus-circle", "No test yet"},
            {asked, :question, "hero-question-mark-circle", "Has a question"}
          ] do
        assert has_element?(view, "#{state.(scenario, proof)} .#{icon}")
        assert has_element?(view, "#{state.(scenario, proof)} [data-state]", words)
      end

      # A failure is orange, never red.
      assert has_element?(view, "#{state.(failing, :failing)} [data-state].text-orange-600")
      # An open question shows under its line.
      assert has_element?(
               view,
               "#scenario-asked-#{asked.id}.border-orange-500",
               "Which price list?"
             )

      # The rail counts them, by reason, in words.
      assert has_element?(view, "#spec-proof #spec-counts", "1 of 5 scenarios proven")
      assert has_element?(view, "#spec-proof-bar .bg-sky-500")
      assert has_element?(view, "#spec-proof-bar .bg-orange-500")
      assert has_element?(view, "#spec-not-proven.text-orange-600", "4 not proven")

      for {reason, words} <- [
            failing: "Failing",
            not_run: "Test not run",
            no_test: "No test yet",
            question: "Has a question"
          ] do
        assert view |> element("#spec-reasons [data-reason=#{reason}]") |> render() =~
                 ~r/#{words}.*1/s
      end
    end

    test "Show only those leaves the scenarios that are not proven", ctx do
      pipeline = proving_pipeline!(ctx)
      proven = scenario!(ctx, "Accepting", "Proven")
      prove!(ctx, proven, pipeline, "one", :passed)
      open_one = scenario!(ctx, "Changing", "No test")
      view = open(ctx)

      assert has_element?(view, "#spec-proof", "Show only those")
      assert has_element?(view, "#spec-filter-toggle[role=switch][aria-checked=false]")
      view |> element("#spec-filter-toggle") |> render_click()

      assert has_element?(view, "#spec-filter-toggle[aria-checked=true]")
      refute has_element?(view, "#scenario-#{proven.id}")
      refute has_element?(view, "#spec-feature-0")
      assert has_element?(view, "#spec-feature-1 #scenario-#{open_one.id}")

      view |> element("#spec-filter-toggle") |> render_click()
      assert has_element?(view, "#spec-feature-0 #scenario-#{proven.id}")
    end

    test "Show only those opens Features from another section", ctx do
      scenario!(ctx, "Changing", "No test")
      {:ok, view, _html} = live(ctx.conn, "/specs/#{ctx.spec.id}")
      refute has_element?(view, "#spec-feature-1")

      view |> element("#spec-filter-toggle") |> render_click()
      assert_patch(view, "/specs/#{ctx.spec.id}?section=features")
      assert has_element?(view, "#spec-filter-toggle[aria-checked=true]")
      assert has_element?(view, "#spec-feature-1")
      refute has_element?(view, "#spec-feature-0")
    end

    test "a test that could not run says so beside its outcome", ctx do
      pipeline = proving_pipeline!(ctx)
      scenario = scenario!(ctx, "Accepting", "Broken test")
      test = prove!(ctx, scenario, pipeline, "one", nil)
      result!(test, :error, %{"reason" => "no_stub_for_call", "step_id" => "read-stock"})
      view = open(ctx)

      # Its own state: neither a failure nor a test that was never run.
      row = "#scenario-#{scenario.id}[data-proof=cannot_run]"
      assert has_element?(view, "#{row} .hero-exclamation-triangle.text-fuchsia-600")
      assert has_element?(view, "#{row} [data-state]", "Test cannot run")
      assert has_element?(view, "#spec-reasons [data-reason=cannot_run]", "1")
      assert has_element?(view, "#spec-not-proven", "1 not proven")

      view |> element("#scenario-toggle-#{scenario.id}") |> render_click()
      why = "#scenario-tests-#{scenario.id} [data-could-not-run]"
      assert has_element?(view, why, "Step read-stock made a call")
      assert has_element?(view, "#{why} a[href*='pipeline_test=#{test.id}']", "Open the test")
    end

    test "the address can name a scenario to open", ctx do
      scenario = scenario!(ctx, "Accepting", "Named in a link")
      path = "/specs/#{ctx.spec.id}?section=features&scenario=#{scenario.id}"
      {:ok, view, _html} = live(ctx.conn, path)

      assert has_element?(view, "#scenario-detail-#{scenario.id}")
      assert_push_event(view, "request:scroll_to", %{id: _id})
    end

    test "with everything proven there is no breakdown and no filter", ctx do
      pipeline = proving_pipeline!(ctx)
      proven = scenario!(ctx, "Accepting", "Proven")
      prove!(ctx, proven, pipeline, "one", :passed)
      view = open(ctx)

      assert has_element?(view, "#spec-counts", "1 of 1 scenario proven")
      refute has_element?(view, "#spec-not-proven")
      refute has_element?(view, "#spec-reasons")
      refute has_element?(view, "#spec-filter-toggle")
      # Few scenarios: the line that says what a scenario is shows.
      assert has_element?(view, "#spec-explained", "Features group them.")
    end

    test "reading shows no editing controls until Edit; the address keeps the mode", ctx do
      scenario = scenario!(ctx, "Accepting", "A quotation is accepted")
      view = open(ctx)

      assert has_element?(view, "#spec-edit-toggle[aria-pressed=false]", "Edit")
      refute has_element?(view, "#spec-title")
      assert has_element?(view, "#spec-read-title")
      refute has_element?(view, "#spec-add-system")
      refute has_element?(view, "#spec-feature-0-buttons")
      refute has_element?(view, "#scenario-actions-#{scenario.id}")
      refute has_element?(view, "#spec-add-feature")
      refute has_element?(view, "#spec-open-delete")

      view |> element("#spec-edit-toggle") |> render_click()
      assert_patch(view, "/specs/#{ctx.spec.id}?edit=1&section=features")

      assert has_element?(view, "#spec-page[data-mode=edit]")
      assert has_element?(view, "#spec-edit-toggle[aria-pressed=true]", "Done")
      assert has_element?(view, "#spec-title[phx-hook]")
      # The rail stays read only in both modes.
      refute has_element?(view, "#spec-rail [phx-click=open_link]")
      refute has_element?(view, "#spec-rail [data-action=unlink]")
      assert has_element?(view, "#spec-feature-0-buttons")
      assert has_element?(view, "#scenario-actions-#{scenario.id} [data-action=remove]")
      assert has_element?(view, "#spec-edit-foot #spec-add-feature")
      assert has_element?(view, "#spec-edit-foot #spec-open-delete.alternera-btn-danger-outline")
      assert has_element?(view, "#spec-explained")

      # A reload of that address is still in Edit mode; a scenario still opens.
      view = edit(ctx)
      assert has_element?(view, "#spec-page[data-mode=edit]")
      view |> element("#scenario-toggle-#{scenario.id}") |> render_click()
      assert has_element?(view, "#scenario-detail-#{scenario.id}")

      view |> element("#spec-edit-toggle") |> render_click()
      assert_patch(view, "/specs/#{ctx.spec.id}?section=features")
      assert has_element?(view, "#spec-page[data-mode=read]")
    end

    test "Request a change starts a request that names the spec", ctx do
      view = landscape(ctx)

      assert has_element?(
               view,
               "#spec-request-change.alternera-btn-secondary[href='/requests/new?spec=#{ctx.spec.id}']",
               "Request a change"
             )

      # For anyone who reads the spec, and not while editing it.
      assert has_element?(
               open(as(ctx.tenant, "log_viewer"), ctx.spec, "landscape"),
               "#spec-request-change"
             )

      refute has_element?(landscape_edit(ctx), "#spec-request-change")
    end

    test "opens on the landscape; the side menu changes the section in the address", ctx do
      scenario!(ctx, "Accepting", "A quotation is accepted")
      view = landscape(ctx)

      assert has_element?(view, "#spec-page[data-section=landscape] #spec-landscape")
      assert has_element?(view, "#spec-nav button[aria-current=page]", "Landscape")
      refute has_element?(view, "#spec-today")
      refute has_element?(view, "#spec-history")
      # The features list only under the open "Features".
      refute has_element?(view, "#spec-nav-feature-0")
      # The rail is the same in every section.
      assert has_element?(view, "#spec-rail #spec-proof")
      assert has_element?(view, "#spec-last-changed", "Date")

      assert view |> element("#spec-nav") |> render() =~
               ~r/Landscape.*Features.*History/s

      view |> element("#spec-nav button[phx-value-tab=features]") |> render_click()
      assert_patch(view, "/specs/#{ctx.spec.id}?section=features")
      assert has_element?(view, "#spec-today")
      assert has_element?(view, "#spec-nav-feature-0", "Accepting")
      refute has_element?(view, "#spec-landscape")

      view |> element("#spec-nav button[phx-value-tab=landscape]") |> render_click()
      assert_patch(view, "/specs/#{ctx.spec.id}")
      assert has_element?(view, "#spec-landscape")

      # A section that is none is the landing one.
      assert has_element?(open(ctx.conn, ctx.spec, "nowhere"), "#spec-landscape")
    end

    test "a scenario opens in place: how it is understood, its question and its tests", ctx do
      pipeline = proving_pipeline!(ctx)

      scenario =
        scenario!(ctx, "Accepting", "An accepted quotation becomes an order", %{
          given: ["the customer exists", "the quotation is accepted"],
          when: "the CRM sends it",
          then: ["an order exists", "the CRM gets its number"],
          question: "Which price list?"
        })

      test = prove!(ctx, scenario, pipeline, "accepts a quotation", :passed)
      view = open(ctx)

      refute has_element?(view, "#scenario-detail-#{scenario.id}")
      assert has_element?(view, "#scenario-toggle-#{scenario.id}[aria-expanded=false]")

      view |> element("#scenario-toggle-#{scenario.id}") |> render_click()
      assert has_element?(view, "#scenario-toggle-#{scenario.id}[aria-expanded=true]")

      labels =
        view
        |> render()
        |> LazyHTML.from_fragment()
        |> LazyHTML.query("#scenario-understood-#{scenario.id} dt")
        |> Enum.map(&String.trim(LazyHTML.text(&1)))

      assert labels == ["Given", "And", "When", "Then", "And"]
      assert has_element?(view, "#scenario-understood-#{scenario.id}", "the CRM gets its number")
      assert has_element?(view, "#scenario-question-#{scenario.id}", "Which price list?")

      row = "#scenario-test-#{scenario.id}-#{test.id}"

      assert has_element?(
               view,
               "#{row} a[href='/pipelines/#{pipeline.id}/flow?pipeline_test=#{test.id}']",
               "accepts a quotation"
             )

      assert has_element?(view, row, "quotations-to-erp")
      assert has_element?(view, "#{row} .alternera-pill-sky", "Passed")
      assert has_element?(view, "#scenario-proof-#{scenario.id}", "Has a question")

      # For an editor: text actions, and nothing that removes or moves.
      actions = "#scenario-panel-actions-#{scenario.id}"
      assert has_element?(view, "#{actions} [data-action=link-test]", "Link a test")
      assert has_element?(view, "#{actions} [data-action=question]")
      assert has_element?(view, "#{actions} [data-action=edit]", "Edit")
      refute has_element?(view, "#scenario-detail-#{scenario.id} [data-action=remove]")
      refute has_element?(view, "#scenario-detail-#{scenario.id} [data-action=up]")

      view |> element("#scenario-toggle-#{scenario.id}") |> render_click()
      refute has_element?(view, "#scenario-detail-#{scenario.id}")
    end

    test "the landscape draws the systems and pipelines, and lists them; the rail links them",
         ctx do
      tenant = ctx.tenant.id
      {:ok, crm} = Systems.create(tenant, ctx.admin, %{key: "crm", name: "CRM"})
      {:ok, erp} = Systems.create(tenant, ctx.admin, %{key: "erp", name: "ERP"})
      {:ok, _} = Library.link(tenant, ctx.admin, ctx.spec.id, :system, crm.id, role: "sends")
      {:ok, _} = Library.link(tenant, ctx.admin, ctx.spec.id, :system, erp.id, role: "receives")
      pipeline = proving_pipeline!(ctx)
      gone = proving_pipeline!(ctx, "retired")
      :ok = Ash.destroy(gone, authorize?: false, tenant: tenant)
      :ok = Systems.delete(erp, ctx.admin)

      view = landscape(ctx)

      # The picture: the product's own, with what the spec holds and no lines.
      picture = view |> element("#spec-picture") |> render()
      assert picture =~ "ALTERNERA"
      assert picture =~ "CRM"
      assert picture =~ "quotations-to-erp"
      refute picture =~ "alternera-pic-edge"
      assert has_element?(view, "#spec-picture-note", "no lines are drawn")
      refute has_element?(view, "#spec-flows")
      refute has_element?(view, "#spec-data")
      assert has_element?(view, "#spec-nav button[phx-value-tab=landscape]", "2")

      # The systems as a request's cards, with no controls when reading;
      # then Built with, last.
      assert has_element?(view, "#spec-landscape h2", "Systems in this spec")

      assert has_element?(
               view,
               "#spec-system-cards.alternera-system-cards #spec-system-#{crm.id}.alternera-system-card a[href='/systems/#{crm.id}']",
               "CRM"
             )

      assert has_element?(view, "#spec-role-#{crm.id}", "Sends")
      assert has_element?(view, "#spec-system-#{crm.id}", "Owner not set")
      refute has_element?(view, "#spec-system-#{erp.id} a")
      assert has_element?(view, "#spec-system-#{erp.id}-removed", "(removed)")
      refute has_element?(view, "#spec-landscape [phx-click=open_edit]")
      refute has_element?(view, "#spec-landscape [phx-click=remove_system]")
      assert has_element?(view, "#spec-system-cards ~ #spec-built-with")

      assert has_element?(
               view,
               "#spec-built-with #spec-pipeline-#{pipeline.id} a[href='/pipelines/#{pipeline.id}/flow']",
               "quotations-to-erp"
             )

      assert has_element?(view, "#spec-pipeline-#{gone.id}", "(removed)")
      refute has_element?(view, "#spec-landscape button[phx-click=open_link]")
      refute has_element?(view, "#spec-landscape [data-action=unlink]")

      # The rail says the same, as links, in every section.
      for view <- [view, open(ctx), history(ctx)] do
        assert has_element?(
                 view,
                 "#spec-rail-takes-part #spec-rail-system-#{crm.id} a[href='/systems/#{crm.id}']",
                 "CRM"
               )

        assert has_element?(view, "#spec-rail-system-#{crm.id}", "Sends")
        assert has_element?(view, "#spec-rail-system-#{erp.id}", "(removed)")
        assert has_element?(view, "#spec-rail-built-with", "2 pipelines")

        assert has_element?(
                 view,
                 "#spec-rail-pipeline-#{pipeline.id} a[href='/pipelines/#{pipeline.id}/flow']"
               )

        refute has_element?(view, "#spec-rail button:not([role=switch])")
      end

      # Edit mode puts the controls on the cards and the tables, not in the
      # rail; Add a system is under the cards.
      view = landscape_edit(ctx)

      assert has_element?(
               view,
               "#spec-system-cards + .alternera-page-add #spec-add-system",
               "Add a system"
             )

      assert has_element?(view, "#spec-landscape #spec-add-pipeline", "Link a pipeline")
      assert has_element?(view, "#spec-add-api_definition", "Link an API definition")
      assert has_element?(view, "#spec-system-#{crm.id} #edit-system-#{crm.id}")
      # A system that is gone can only be taken off.
      refute has_element?(view, "#edit-system-#{erp.id}")
      assert has_element?(view, "#remove-system-#{erp.id}:not([data-confirm])")
      assert has_element?(view, "#spec-pipeline-#{pipeline.id} [data-action=unlink]")
      refute has_element?(view, "#spec-rail [data-action=unlink]")
    end

    test "with flows the picture has lines, and the flows and data are listed; unlinking a system says what goes",
         ctx do
      tenant = ctx.tenant.id
      {:ok, crm} = Systems.create(tenant, ctx.admin, %{key: "crm", name: "CRM"})
      {:ok, erp} = Systems.create(tenant, ctx.admin, %{key: "erp", name: "ERP"})
      {:ok, _} = Library.link(tenant, ctx.admin, ctx.spec.id, :system, crm.id, role: "sends")
      {:ok, _} = Library.link(tenant, ctx.admin, ctx.spec.id, :system, erp.id, role: "receives")

      {:ok, _} =
        Library.set_flows(tenant, ctx.admin, ctx.spec.id, [
          %{"name" => "Quotation to order", "from" => [crm.id], "to" => [erp.id]}
        ])

      {:ok, _} =
        Library.set_data_rows(tenant, ctx.admin, ctx.spec.id, [
          %{"what" => "Quotation lines", "from" => "CRM", "to" => "ERP"}
        ])

      view = landscape(ctx)

      picture = view |> element("#spec-picture") |> render()
      assert picture =~ "alternera-pic-edge"
      assert picture =~ "Quotation to order"
      refute has_element?(view, "#spec-picture-note")
      assert has_element?(view, "#spec-flows", "Quotation to order")
      assert has_element?(view, "#spec-data #spec-data-0", "Quotation lines")
      # A spec says what is there today: a flow without a pipeline is not
      # built, never planned.
      assert has_element?(view, "#spec-flow-0 .alternera-pill", "Not built")
      assert picture =~ "not built"
      refute picture =~ "· planned"
      assert has_element?(view, "#spec-picture", "Not built")
      assert has_element?(view, "#spec-landscape h2", "What happens, flow by flow")
      # Reading has no controls on them.
      refute has_element?(view, "#spec-flows [phx-click=open_edit]")
      refute has_element?(view, "#spec-data [phx-click=open_edit]")
      refute has_element?(view, "#spec-add-flow")
      refute has_element?(view, "#spec-flow-modal")
      view = landscape_edit(ctx)

      assert has_element?(
               view,
               "#spec-landscape .alternera-page-add #spec-add-flow",
               "Add a flow"
             )

      assert has_element?(view, "#spec-landscape .alternera-page-add #spec-add-data", "Add a row")
      view |> element("#remove-system-#{crm.id}") |> render_click()

      assert has_element?(
               view,
               "#spec-unlink-warning",
               "Unlinking CRM also removes 1 flow and 1 data row"
             )

      assert has_element?(view, "#spec-confirm-items", "The flow Quotation to order is removed.")
      assert has_element?(view, "#spec-confirm-items", "The data row Quotation lines is removed.")
      cancel(view)
      assert length(view!(ctx).flows) == 1
    end

    test "a flow is added, edited and, after a question, removed, in a request's dialog", ctx do
      tenant = ctx.tenant.id
      {:ok, crm} = Systems.create(tenant, ctx.admin, %{key: "crm", name: "CRM"})
      {:ok, erp} = Systems.create(tenant, ctx.admin, %{key: "erp", name: "ERP"})
      {:ok, _} = Library.link(tenant, ctx.admin, ctx.spec.id, :system, crm.id, role: "sends")
      {:ok, _} = Library.link(tenant, ctx.admin, ctx.spec.id, :system, erp.id, role: "receives")
      pipeline = pipeline!(ctx.tenant, "quotations-to-erp")

      # Reading a spec without flows shows no flow table.
      refute has_element?(landscape(ctx), "#spec-flows")

      view = landscape_edit(ctx)
      assert has_element?(view, "#spec-flows", "No flows yet.")
      view |> element("#spec-add-flow", "Add a flow") |> render_click()
      assert has_element?(view, "#spec-flow-modal", "Add a flow")
      refute view |> element("#spec-flow-modal") |> render() =~ ~r/request/i

      # A refusal stays in the dialog.
      view
      |> form("#spec-flow-modal-form", %{"flow" => %{"name" => " "}})
      |> render_submit()

      assert has_element?(view, "#spec-flow-modal-error", "Give the flow a name.")

      view
      |> form("#spec-flow-modal-form", %{
        "flow" => %{"name" => "Quotation to order", "pipeline_id" => "no-such-pipeline"}
      })
      |> render_submit()

      assert has_element?(
               view,
               "#spec-flow-modal-error",
               "No pipeline is named no-such-pipeline."
             )

      view
      |> form("#spec-flow-modal-form", %{
        "flow" => %{
          "name" => "Quotation to order",
          "starts_when" => "POST /quotations",
          "from" => crm.id,
          "to" => erp.id,
          "pipeline_id" => "quotations-to-erp"
        }
      })
      |> render_submit()

      assert [%{"id" => id, "name" => "Quotation to order"} = flow] = view!(ctx).flows
      assert flow["from"] == [crm.id]
      assert flow["to"] == [erp.id]
      assert flow["pipeline_id"] == pipeline.id
      refute has_element?(view, "#spec-flow-modal-form")
      assert has_element?(view, "#spec-flow-0", "Quotation to order")
      assert has_element?(view, "#spec-flow-0-state", "Pipeline named")
      assert view |> element("#spec-picture") |> render() =~ "alternera-pic-edge"

      # Edit opens the same dialog with the flow in it, and saves it in place.
      view |> element("#spec-flow-0-edit") |> render_click()
      assert has_element?(view, "#spec-flow-modal", "Edit flow")

      assert has_element?(
               view,
               "#spec-flow-modal-form input[name='flow[name]'][value='Quotation to order']"
             )

      view
      |> form("#spec-flow-modal-form", %{
        "flow" => %{"name" => "Quotation becomes an order", "pipeline_id" => ""}
      })
      |> render_submit()

      assert [%{"id" => ^id, "name" => "Quotation becomes an order"} = flow] = view!(ctx).flows
      assert flow["from"] == [crm.id]
      refute Map.has_key?(flow, "pipeline_id")
      assert has_element?(view, "#spec-flow-0 .alternera-pill", "Not built")

      # Removing asks first, in the page's own dialog.
      refute has_element?(view, "#spec-flow-0-remove[data-confirm]")
      view |> element("#spec-flow-0-remove") |> render_click()

      assert has_element?(
               view,
               "#spec-confirm-modal",
               "Remove the flow Quotation becomes an order?"
             )

      cancel(view)
      assert length(view!(ctx).flows) == 1
      view |> element("#spec-flow-0-remove") |> render_click()
      confirm(view)
      assert view!(ctx).flows == []
      assert has_element?(view, "#spec-flows", "No flows yet.")

      # The changes are in the history, read again when its section opens.
      view |> element("#spec-nav button[phx-value-tab=history]") |> render_click()
      assert has_element?(view, "#spec-history-list [data-kind=flow_added]")
      assert has_element?(view, "#spec-history-list [data-kind=flow_removed]")
    end

    test "a data row is added, edited and, after a question, removed", ctx do
      view = landscape_edit(ctx)
      assert has_element?(view, "#spec-data", "Nothing listed yet.")
      view |> element("#spec-add-data", "Add a row") |> render_click()
      assert has_element?(view, "#spec-data-modal", "Add data that moves")

      view |> form("#spec-data-modal-form", %{"data" => %{"what" => " "}}) |> render_submit()
      assert has_element?(view, "#spec-data-modal-error", "Say what the data is.")

      view
      |> form("#spec-data-modal-form", %{
        "data" => %{"what" => "Quotation lines", "from" => "CRM", "to" => "ERP"}
      })
      |> render_submit()

      assert [%{"id" => id, "what" => "Quotation lines", "from" => "CRM"}] = view!(ctx).data_rows
      assert has_element?(view, "#spec-data-0", "Quotation lines")

      view |> element("#spec-data-0-edit") |> render_click()
      assert has_element?(view, "#spec-data-modal", "Edit data that moves")

      view
      |> form("#spec-data-modal-form", %{
        "data" => %{"what" => "Quotation lines", "from" => "CRM", "to" => "Warehouse"}
      })
      |> render_submit()

      assert [%{"id" => ^id, "to" => "Warehouse"}] = view!(ctx).data_rows

      view |> element("#spec-data-0-remove") |> render_click()
      assert has_element?(view, "#spec-confirm-modal", "Remove the data row Quotation lines?")
      cancel(view)
      assert length(view!(ctx).data_rows) == 1
      view |> element("#spec-data-0-remove") |> render_click()
      confirm(view)
      assert view!(ctx).data_rows == []

      # A log viewer's events are refused.
      viewer = open(as(ctx.tenant, "log_viewer"), ctx.spec, "landscape")
      render_hook(viewer, "add_data", %{"data" => %{"what" => "Mine"}})
      assert view!(ctx).data_rows == []
    end

    test "a spec with no systems and nothing built says so", ctx do
      view = landscape(ctx)
      assert has_element?(view, "#spec-picture", "No systems yet")
      assert has_element?(view, "#spec-no-systems", "No systems yet.")
      assert has_element?(view, "#spec-built-none", "Not built yet.")
      assert has_element?(view, "#spec-rail-takes-part", "No system yet.")
      assert has_element?(view, "#spec-rail-built-with", "Not built yet.")
    end

    test "another tenant's spec, or an id that is none, is not found", ctx do
      other = create_tenant()
      {:ok, theirs} = Library.create(other.id, member(other, "tenant_admin"), %{name: "Theirs"})

      for id <- [theirs.id, Ecto.UUID.generate(), "not-an-id"] do
        assert {:error, {:live_redirect, %{to: "/specs", flash: flash}}} =
                 live(ctx.conn, "/specs/#{id}")

        assert flash["error"] =~ "no such spec"
      end
    end
  end

  describe "who may edit" do
    test "a developer edits as a tenant admin does", ctx do
      scenario = scenario!(ctx, "Accepting", "A quotation is accepted")
      view = open(as(ctx.tenant, "developer"), ctx.spec)

      assert has_element?(view, "#spec-edit-toggle")
      view |> element("#spec-edit-toggle") |> render_click()
      assert has_element?(view, "#spec-title[phx-hook]")
      assert has_element?(view, "#scenario-actions-#{scenario.id}")

      render_hook(view, "inline_save", %{"field" => "summary", "value" => "By a developer."})
      assert view!(ctx).spec.summary == "By a developer."
    end

    test "a log viewer reads and has no editing controls", ctx do
      scenario = scenario!(ctx, "Accepting", "A quotation is accepted")
      view = open(as(ctx.tenant, "log_viewer"), ctx.spec)

      assert has_element?(view, "#spec-read-title", "Sales quotations")
      refute has_element?(view, "#spec-title")
      refute has_element?(view, "#spec-edit-toggle")
      assert has_element?(view, "#spec-history-link")

      # The address does not get a log viewer into Edit mode either.
      view = edit(as(ctx.tenant, "log_viewer"), ctx.spec)
      assert has_element?(view, "#spec-page[data-mode=read]")
      refute has_element?(view, "#spec-add-system")
      refute has_element?(view, "#spec-feature-actions-0")
      refute has_element?(view, "#spec-feature-0-buttons")
      refute has_element?(view, "#spec-feature-0-new-scenario")
      refute has_element?(view, "#spec-add-system")
      refute has_element?(view, "#spec-add-pipeline")

      view |> element("#scenario-toggle-#{scenario.id}") |> render_click()
      assert has_element?(view, "#scenario-detail-#{scenario.id}")
      refute has_element?(view, "#scenario-actions-#{scenario.id}")
      refute has_element?(view, "#scenario-panel-actions-#{scenario.id}")

      # The events are refused too, not only hidden.
      render_hook(view, "inline_save", %{"field" => "name", "value" => "Mine"})
      render_hook(view, "remove_scenario", %{"id" => scenario.id})
      render_hook(view, "confirm", %{})
      render_hook(view, "toggle_edit", %{})
      render_hook(view, "delete_spec", %{})

      assert render(view) =~ "Only a tenant admin or a developer can change specs."
      assert view!(ctx).spec.name == "Sales quotations"
      assert texts(ctx, "Accepting") == ["A quotation is accepted"]
    end
  end

  describe "editing the spec" do
    test "the name and the summary are saved in place", ctx do
      view = edit(ctx)

      render_hook(view, "inline_save", %{"field" => "name", "value" => "Quotations"})
      render_hook(view, "inline_save", %{"field" => "summary", "value" => "  "})

      spec = view!(ctx).spec
      assert spec.name == "Quotations"
      assert spec.summary == nil
      assert page_title(view) =~ "Quotations"
    end

    test "a name another spec has is refused with its reason", ctx do
      {:ok, _} = Library.create(ctx.tenant.id, ctx.admin, %{name: "Orders"})
      view = edit(ctx)

      render_hook(view, "inline_save", %{"field" => "name", "value" => "orders"})

      assert render(view) =~ "another spec of the tenant has this name"
      assert_push_event(view, "record-refused", %{field: "name", value: "Sales quotations"})
      assert view!(ctx).spec.name == "Sales quotations"
    end

    test "is deleted after a confirmation, and cancelled without one", ctx do
      view = edit(ctx)

      view |> element("#spec-open-delete") |> render_click()
      assert has_element?(view, "#spec-delete-modal", "This cannot be undone.")
      view |> element("#spec-delete-modal button", "Cancel") |> render_click()
      refute has_element?(view, "#confirm-spec-delete")
      assert {:ok, %{}} = Library.get(ctx.tenant.id, ctx.admin, ctx.spec.id)

      view |> element("#spec-open-delete") |> render_click()
      view |> element("#confirm-spec-delete") |> render_click()

      assert_redirect(view, "/specs")
      assert {:ok, nil} = Library.get(ctx.tenant.id, ctx.admin, ctx.spec.id)
    end
  end

  describe "editing features" do
    test "the page's and a feature's actions are buttons, with a menu for a narrow page", ctx do
      view = edit(ctx)

      buttons = "#spec-feature-0-buttons.hidden.md\\:flex"
      assert has_element?(view, "#{buttons} #spec-feature-0-add-scenario", "Add a scenario")

      assert has_element?(
               view,
               "#{buttons} #spec-feature-0-rename[aria-label='Rename the feature: Accepting']"
             )

      assert has_element?(view, "#{buttons} #spec-feature-0-up[disabled]")
      assert has_element?(view, "#{buttons} #spec-feature-1-down[disabled]") == false
      assert has_element?(view, "#spec-feature-1-buttons #spec-feature-1-down[disabled]")
      assert has_element?(view, "#{buttons} #spec-feature-0-remove.alternera-btn-danger-outline")
      assert has_element?(view, "#spec-feature-actions-0.md\\:hidden", "Remove the feature")
    end

    test "a spec without features says what to do first; an empty feature offers a scenario",
         ctx do
      assert has_element?(open(ctx), "#spec-feature-0-empty", "No scenario yet in this feature.")
      refute has_element?(open(ctx), "#spec-feature-0-new-scenario")
      assert has_element?(edit(ctx), "#spec-feature-0-empty #spec-feature-0-new-scenario")

      {:ok, bare} = Library.create(ctx.tenant.id, ctx.admin, %{name: "Bare"})
      view = edit(ctx.conn, bare)
      assert has_element?(view, "#spec-no-features", "Start with a feature")
      assert has_element?(open(ctx.conn, bare), "#spec-no-features", "Press Edit to start")
      view |> element("#spec-add-feature") |> render_click()
      assert has_element?(view, "#spec-feature-modal", "Add a feature")
    end

    test "a feature is added, renamed, moved and, after a question, removed", ctx do
      scenario!(ctx, "Accepting", "A quotation is accepted")
      view = edit(ctx)

      view |> element("#spec-add-feature") |> render_click()
      view |> form("#spec-feature-form", %{"f" => %{"name" => "Cancelling"}}) |> render_submit()
      assert view!(ctx).spec.features == ["Accepting", "Changing", "Cancelling"]
      assert has_element?(view, "#spec-feature-2 h2", "Cancelling")
      refute has_element?(view, "#spec-feature-form")

      view |> element("#spec-feature-0-rename") |> render_click()
      assert has_element?(view, "#spec-feature-modal", "Rename the feature")
      assert has_element?(view, "#spec-feature-form input[value=Accepting]")
      view |> form("#spec-feature-form", %{"f" => %{"name" => "Accepted"}}) |> render_submit()
      assert view!(ctx).spec.features == ["Accepted", "Changing", "Cancelling"]
      assert texts(ctx, "Accepted") == ["A quotation is accepted"]

      view |> element("#spec-feature-2-up") |> render_click()
      assert view!(ctx).spec.features == ["Accepted", "Cancelling", "Changing"]
      view |> element("#spec-feature-0-down") |> render_click()
      assert view!(ctx).spec.features == ["Cancelling", "Accepted", "Changing"]

      # Removing asks first: Cancel changes nothing, Remove removes.
      view |> element("#spec-feature-0-remove") |> render_click()
      assert has_element?(view, "#spec-confirm-modal", "Remove the feature Cancelling?")
      assert has_element?(view, "#spec-confirm-lead", "It has no scenarios")
      assert view!(ctx).spec.features == ["Cancelling", "Accepted", "Changing"]
      cancel(view)
      refute has_element?(view, "#confirm-spec")
      assert view!(ctx).spec.features == ["Cancelling", "Accepted", "Changing"]

      view |> element("#spec-feature-0-remove") |> render_click()
      confirm(view)
      assert view!(ctx).spec.features == ["Accepted", "Changing"]
    end

    test "a refusal is shown: a feature twice in the dialog, one with scenarios is not removable",
         ctx do
      scenario!(ctx, "Accepting", "A quotation is accepted")
      view = edit(ctx)

      view |> element("#spec-add-feature") |> render_click()
      view |> form("#spec-feature-form", %{"f" => %{"name" => "changing"}}) |> render_submit()
      assert has_element?(view, "#spec-feature-error", "a feature is there twice")
      refute view |> element("#spec-feature-modal") |> render() =~ ~r/heading|topic is there/
      view |> element("#spec-feature-modal button", "Cancel") |> render_click()

      view |> element("#spec-feature-0-remove") |> render_click()

      assert has_element?(
               view,
               "#spec-confirm-modal",
               "The feature Accepting cannot be removed yet"
             )

      assert has_element?(view, "#spec-confirm-lead", "It has 1 scenario.")
      refute has_element?(view, "#confirm-spec")
      cancel(view)
      assert view!(ctx).spec.features == ["Accepting", "Changing"]
    end
  end

  describe "editing scenarios" do
    test "the form shows the whole scenario and says what a scenario is", ctx do
      view = edit(ctx)
      view |> element("#spec-feature-1-add-scenario") |> render_click()

      assert has_element?(view, "#spec-scenario-form option[value=Changing][selected]")
      assert has_element?(view, "#spec-scenario-hint", "The sentence is all it needs")

      assert has_element?(
               view,
               "#spec-scenario-form textarea[name='f[text]'][data-modal-autofocus]"
             )

      assert has_element?(view, "#spec-scenario-form textarea[name='f[text]']")
      assert has_element?(view, "#spec-scenario-form select[name='f[feature]']")
      assert has_element?(view, "#spec-scenario-given-0[name='f[given][]']")
      assert has_element?(view, "#spec-scenario-form input[name='f[when]']")
      assert has_element?(view, "#spec-scenario-then-0[name='f[then][]']")
      assert has_element?(view, "#spec-scenario-form textarea[name='f[question]']")
    end

    test "a scenario is added to a feature with its Given, When, Then and question", ctx do
      view = edit(ctx)

      view |> element("#spec-feature-1-add-scenario") |> render_click()
      view |> element("#spec-scenario-given-add") |> render_click()
      assert has_element?(view, "#spec-scenario-given-1")

      view
      |> form("#spec-scenario-form", %{
        "f" => %{
          "feature" => "Changing",
          "text" => "A quotation is changed",
          "given" => ["a quotation exists", "it is not released"],
          "when" => "the CRM sends it again",
          "then" => ["the order is updated"],
          "question" => "Also when it is released?"
        }
      })
      |> render_submit()

      assert [%{scenario: scenario}] = Enum.at(view!(ctx).features, 1).scenarios
      assert scenario.text == "A quotation is changed"
      assert scenario.given == ["a quotation exists", "it is not released"]
      assert scenario.when == "the CRM sends it again"
      assert scenario.then == ["the order is updated"]
      assert scenario.question == "Also when it is released?"
      assert has_element?(view, "#scenario-toggle-#{scenario.id}", "A quotation is changed")
    end

    test "a scenario without a sentence is refused under the field", ctx do
      view = edit(ctx)

      view |> element("#spec-feature-0-add-scenario") |> render_click()

      view
      |> form("#spec-scenario-form", %{"f" => %{"feature" => "Accepting", "text" => "  "}})
      |> render_submit()

      assert has_element?(view, "#spec-scenario-form", "Say what happens, in a sentence.")
      assert texts(ctx, "Accepting") == []
    end

    test "Edit changes each field, and each shows on the opened scenario", ctx do
      scenario =
        scenario!(ctx, "Accepting", "A quote is accepted", %{
          given: ["a quote", "a customer"],
          when: "it is sent",
          then: ["an order"]
        })

      view = edit(ctx)
      view |> element("#scenario-toggle-#{scenario.id}") |> render_click()
      edit = "#scenario-actions-#{scenario.id} [data-action=edit]"

      view |> element(edit) |> render_click()
      assert has_element?(view, "#spec-scenario-modal", "Edit the scenario")
      assert has_element?(view, "#spec-scenario-form textarea", "A quote is accepted")
      assert has_element?(view, "#spec-scenario-given-0[value='a quote']")
      assert has_element?(view, "#spec-scenario-given-1[value='a customer']")
      assert has_element?(view, "#spec-scenario-form input[name='f[when]'][value='it is sent']")
      assert has_element?(view, "#spec-scenario-then-0[value='an order']")

      view |> element("#spec-scenario-then-add") |> render_click()

      view
      |> form("#spec-scenario-form", %{
        "f" => %{
          "text" => "A quotation is accepted",
          "given" => ["a quotation", "a known customer"],
          "when" => "the CRM sends it",
          "then" => ["an order exists", "the CRM gets its number"],
          "question" => "Which price list?"
        }
      })
      |> render_submit()

      refute has_element?(view, "#spec-scenario-form")
      assert has_element?(view, "#scenario-toggle-#{scenario.id}", "A quotation is accepted")
      understood = "#scenario-understood-#{scenario.id}"
      assert has_element?(view, understood, "a known customer")
      assert has_element?(view, understood, "the CRM sends it")
      assert has_element?(view, understood, "the CRM gets its number")
      assert has_element?(view, "#scenario-question-#{scenario.id}", "Which price list?")
      assert has_element?(view, "#scenario-#{scenario.id}[data-proof=question]")

      # Emptying the question clears it; the rest stays.
      view |> element(edit) |> render_click()
      assert has_element?(view, "#spec-scenario-form textarea", "Which price list?")
      view |> form("#spec-scenario-form", %{"f" => %{"question" => ""}}) |> render_submit()

      refute has_element?(view, "#scenario-question-#{scenario.id}")
      edited = scenario_of(ctx, scenario.id)
      assert edited.question == nil
      assert edited.given == ["a quotation", "a known customer"]
    end

    test "Given lines are removed one at a time, and all of them", ctx do
      scenario = scenario!(ctx, "Accepting", "First", %{given: ["one", "two", "three"]})
      view = edit(ctx)
      view |> element("#scenario-toggle-#{scenario.id}") |> render_click()
      edit = "#scenario-actions-#{scenario.id} [data-action=edit]"

      view |> element(edit) |> render_click()

      view
      |> element("#spec-scenario-given [data-action=remove-line][phx-value-index='1']")
      |> render_click()

      assert has_element?(view, "#spec-scenario-given-1[value=three]")
      refute has_element?(view, "#spec-scenario-given-2")
      view |> form("#spec-scenario-form") |> render_submit()
      assert scenario_of(ctx, scenario.id).given == ["one", "three"]

      view |> element(edit) |> render_click()

      for _line <- 1..2 do
        view
        |> element("#spec-scenario-given [data-action=remove-line][phx-value-index='0']")
        |> render_click()
      end

      # One empty line is left to write in.
      assert has_element?(view, "#spec-scenario-given-0[value='']")
      view |> form("#spec-scenario-form") |> render_submit()
      assert scenario_of(ctx, scenario.id).given == []
      refute has_element?(view, "#scenario-understood-#{scenario.id}")
    end

    test "goes to another feature when one is picked", ctx do
      scenario = scenario!(ctx, "Accepting", "A quote is accepted")
      view = edit(ctx)
      view |> element("#scenario-toggle-#{scenario.id}") |> render_click()
      view |> element("#scenario-actions-#{scenario.id} [data-action=edit]") |> render_click()

      view
      |> form("#spec-scenario-form", %{"f" => %{"feature" => "Changing", "text" => "Moved"}})
      |> render_submit()

      assert texts(ctx, "Accepting") == []
      assert texts(ctx, "Changing") == ["Moved"]
      assert has_element?(view, "#spec-feature-1 #scenario-#{scenario.id}")
    end

    test "moves up and down within its feature, and is removed after a question", ctx do
      [a, b, c] = for text <- ["A", "B", "C"], do: scenario!(ctx, "Accepting", text)
      pipeline = proving_pipeline!(ctx)
      prove!(ctx, a, pipeline, "one", :passed)
      view = edit(ctx)

      for scenario <- [a, b, c],
          do: view |> element("#scenario-toggle-#{scenario.id}") |> render_click()

      up = "#scenario-actions-#{c.id} [data-action=up]"

      assert has_element?(
               view,
               "#{up}.alternera-btn-secondary[title='Move the scenario up']"
             )

      view |> element(up) |> render_click()
      assert texts(ctx, "Accepting") == ["A", "C", "B"]
      view |> element("#scenario-actions-#{a.id} [data-action=down]") |> render_click()
      assert texts(ctx, "Accepting") == ["C", "A", "B"]
      # The last cannot move down: nothing changes.
      view |> element("#scenario-actions-#{b.id} [data-action=down]") |> render_click()
      assert texts(ctx, "Accepting") == ["C", "A", "B"]
      assert render(view) =~ ~r/scenario-#{c.id}.*scenario-#{a.id}.*scenario-#{b.id}/s

      remove = "#scenario-actions-#{a.id} [data-action=remove]"
      view |> element(remove) |> render_click()
      assert has_element?(view, "#spec-confirm-modal", "Remove this scenario?")
      assert has_element?(view, "#spec-confirm-quote", "A")
      assert has_element?(view, "#spec-confirm-lead", "Its 1 test link go with it")
      assert texts(ctx, "Accepting") == ["C", "A", "B"]
      cancel(view)
      assert texts(ctx, "Accepting") == ["C", "A", "B"]

      view |> element(remove) |> render_click()
      confirm(view)
      assert texts(ctx, "Accepting") == ["C", "B"]
      refute has_element?(view, "#scenario-#{a.id}")
    end

    test "a question is asked, changed and marked answered", ctx do
      scenario = scenario!(ctx, "Accepting", "A quotation is accepted")
      view = edit(ctx)
      view |> element("#scenario-toggle-#{scenario.id}") |> render_click()
      actions = "#scenario-panel-actions-#{scenario.id}"

      refute has_element?(view, "#{actions} [data-action=clear-question]")
      view |> element("#{actions} [data-action=question]", "Ask a question") |> render_click()

      view
      |> form("#spec-question-form", %{"f" => %{"question" => "Which price list?"}})
      |> render_submit()

      assert has_element?(view, "#scenario-question-#{scenario.id}", "Which price list?")
      assert has_element?(view, "#scenario-#{scenario.id}[data-proof=question]")

      view
      |> element("#{actions} [data-action=question]", "Change the question")
      |> render_click()

      assert has_element?(view, "#spec-question-form textarea", "Which price list?")

      view
      |> form("#spec-question-form", %{"f" => %{"question" => "Which list?"}})
      |> render_submit()

      assert has_element?(view, "#scenario-question-#{scenario.id}", "Which list?")

      view |> element("#{actions} [data-action=clear-question]") |> render_click()
      refute has_element?(view, "#scenario-question-#{scenario.id}")
      assert has_element?(view, "#scenario-#{scenario.id}[data-proof=no_test]")
    end
  end

  describe "linking" do
    test "a system is added in a request's dialog with its part, its part changed, and unlinked",
         ctx do
      tenant = ctx.tenant.id
      {:ok, crm} = Systems.create(tenant, ctx.admin, %{key: "crm", name: "CRM"})
      {:ok, _erp} = Systems.create(tenant, ctx.admin, %{key: "erp", name: "ERP"})
      view = landscape_edit(ctx)

      view |> element("#spec-add-system") |> render_click()
      assert has_element?(view, "#spec-system-modal", "Add a system")
      # The system is typed by name, with suggestions: no select.
      assert has_element?(view, "input#spec-system-modal-system[name='system[name]']")
      refute has_element?(view, "#spec-system-modal-form select")
      assert has_element?(view, "#spec-system-modal-form input[type=radio][value=sends][checked]")
      # The parts are a request's, said for a spec.
      assert has_element?(view, "#spec-system-modal-form", "in the spec some other way")
      refute has_element?(view, "#spec-system-modal-form", "in the request")

      # Nothing picked: the dialog says so and stays.
      view
      |> form("#spec-system-modal-form", %{"system" => %{"name" => "", "role" => "sends"}})
      |> render_submit()

      assert has_element?(view, "#spec-system-modal-error", "Pick a system")

      # A name no system has: the dialog says so and stays.
      view
      |> form("#spec-system-modal-form", %{"system" => %{"name" => "Nowhere", "role" => "sends"}})
      |> render_submit()

      assert has_element?(
               view,
               "#spec-system-modal-error",
               "No system that can be added is named Nowhere."
             )

      assert view!(ctx).participants == []

      # The name is matched whole, in any case and trimmed.
      view
      |> form("#spec-system-modal-form", %{"system" => %{"name" => " crm ", "role" => "sends"}})
      |> render_submit()

      assert [%{id: id, role: "sends"}] = view!(ctx).participants
      assert id == crm.id
      assert has_element?(view, "#spec-role-#{crm.id}", "Sends")

      # What the spec has is not offered again.
      view |> element("#spec-add-system") |> render_click()

      view
      |> form("#spec-system-modal-form", %{"system" => %{"name" => "CRM", "role" => "sends"}})
      |> render_submit()

      assert has_element?(view, "#spec-system-modal-error", "No system that can be added")
      assert [%{id: ^id}] = view!(ctx).participants
      view |> element("#spec-system-modal button", "Cancel") |> render_click()

      view |> element("#edit-system-#{crm.id}") |> render_click()
      assert has_element?(view, "#spec-system-modal", "Edit CRM")
      refute has_element?(view, "#spec-system-modal-system")
      assert has_element?(view, "#spec-system-modal-form input[type=radio][value=sends][checked]")
      assert has_element?(view, "#spec-system-modal-form", "Looked up")

      view
      |> form("#spec-system-modal-form", %{"system" => %{"role" => "receives"}})
      |> render_submit()

      assert [%{role: "receives"}] = view!(ctx).participants
      assert has_element?(view, "#spec-role-#{crm.id}", "Receives")

      # The bin asks in the page's own dialog, not the browser's.
      unlink = "#remove-system-#{crm.id}"
      assert has_element?(view, unlink <> ":not([data-confirm])")
      view |> element(unlink) |> render_click()
      assert has_element?(view, "#spec-confirm-modal", "Unlink CRM from this spec?")
      assert has_element?(view, "#spec-confirm-lead", "The system itself is not changed.")
      refute has_element?(view, "#spec-unlink-warning")
      assert has_element?(view, "#confirm-spec", "Unlink")
      assert length(view!(ctx).participants) == 1
      cancel(view)
      refute has_element?(view, "#confirm-spec")
      assert length(view!(ctx).participants) == 1

      view |> element(unlink) |> render_click()
      confirm(view)
      assert view!(ctx).participants == []
      refute has_element?(view, "#spec-system-#{crm.id}")
    end

    test "an add_system event without a part keeps the dialog open and says so", ctx do
      {:ok, _crm} = Systems.create(ctx.tenant.id, ctx.admin, %{key: "crm", name: "CRM"})
      view = landscape_edit(ctx)
      view |> element("#spec-add-system") |> render_click()

      # The dialog always sends a part; a hand-made event may not.
      for params <- [%{"system" => %{"name" => "CRM"}}, %{}] do
        render_hook(view, "add_system", params)
        assert has_element?(view, "#spec-system-modal-error", "Pick the part it plays.")
        assert has_element?(view, "#spec-system-modal-form")
      end

      assert view!(ctx).participants == []
    end

    test "a system linked without a part says Takes part on its card and in the rail", ctx do
      tenant = ctx.tenant.id
      {:ok, crm} = Systems.create(tenant, ctx.admin, %{key: "crm", name: "CRM"})
      {:ok, _} = Library.link(tenant, ctx.admin, ctx.spec.id, :system, crm.id)

      view = landscape(ctx)
      assert has_element?(view, "#spec-role-#{crm.id}", "Takes part")
      assert has_element?(view, "#spec-rail-system-#{crm.id}-role", "Takes part")
    end

    test "a click on the picture selects a system or a flow, shown first in the rail", ctx do
      tenant = ctx.tenant.id
      {:ok, crm} = Systems.create(tenant, ctx.admin, %{key: "crm", name: "CRM"})
      {:ok, erp} = Systems.create(tenant, ctx.admin, %{key: "erp", name: "ERP"})
      {:ok, _} = Library.link(tenant, ctx.admin, ctx.spec.id, :system, crm.id, role: "sends")
      {:ok, _} = Library.link(tenant, ctx.admin, ctx.spec.id, :system, erp.id, role: "receives")

      {:ok, _} =
        Library.set_flows(tenant, ctx.admin, ctx.spec.id, [
          %{"name" => "Quotation to order", "from" => [crm.id], "to" => [erp.id]}
        ])

      view = landscape(ctx)
      box = "#spec-picture [phx-click=select_on_picture][phx-value-id='#{crm.id}']"

      # A box selects; it is no link to the system's page.
      assert has_element?(view, box <> "[role=button][aria-pressed=false]")
      refute has_element?(view, "#spec-picture a[href='/systems/#{crm.id}']")
      refute has_element?(view, "#spec-picture-selection")

      view |> element(box) |> render_click()
      assert has_element?(view, box <> "[aria-pressed=true]")
      assert has_element?(view, "#spec-rail > #spec-picture-selection:first-child", "CRM")
      assert has_element?(view, "#spec-picture-selection", "System · Sends")

      assert has_element?(
               view,
               "#spec-picture-selection-sends-flow-0",
               "Quotation to order"
             )

      assert has_element?(
               view,
               "#spec-picture-selection-open[href='/systems/#{crm.id}']",
               "Open CRM"
             )

      # A second click lets go; so do the close button and Escape.
      view |> element(box) |> render_click()
      refute has_element?(view, "#spec-picture-selection")

      view |> element(box) |> render_click()
      view |> element("#spec-picture-selection-close") |> render_click()
      refute has_element?(view, "#spec-picture-selection")

      view |> element(box) |> render_click()
      render_keydown(view, "clear_picture_selection", %{"key" => "Escape"})
      refute has_element?(view, "#spec-picture-selection")

      # A flow: not built here, never planned.
      chip = "#spec-picture [phx-click=select_on_picture][phx-value-id=flow-0]"
      view |> element(chip) |> render_click()
      assert has_element?(view, "#spec-picture-selection", "Flow · Not built")
      assert has_element?(view, "#spec-picture-selection", "Quotation to order")
      refute has_element?(view, "#spec-picture-selection", "Planned")

      # The selection is the landscape's: no other section shows it.
      refute has_element?(open(ctx), "#spec-picture-selection")
    end

    test "without flows a system and a linked pipeline are selected too", ctx do
      tenant = ctx.tenant.id
      {:ok, crm} = Systems.create(tenant, ctx.admin, %{key: "crm", name: "CRM"})
      {:ok, erp} = Systems.create(tenant, ctx.admin, %{key: "erp", name: "ERP"})
      {:ok, _} = Library.link(tenant, ctx.admin, ctx.spec.id, :system, crm.id, role: "sends")
      {:ok, _} = Library.link(tenant, ctx.admin, ctx.spec.id, :system, erp.id, role: "receives")
      pipeline = proving_pipeline!(ctx)
      :ok = Systems.delete(erp, ctx.admin)

      view = landscape(ctx)
      pick = fn id -> "#spec-picture [phx-click=select_on_picture][phx-value-id='#{id}']" end

      view |> element(pick.(crm.id)) |> render_click()
      assert has_element?(view, "#spec-picture-selection", "No flow of this spec names it yet.")
      assert has_element?(view, "#spec-picture-selection-open[href='/systems/#{crm.id}']")

      # A system that is gone has no page to open.
      view |> element(pick.(erp.id)) |> render_click()
      assert has_element?(view, "#spec-picture-selection", "ERP")
      refute has_element?(view, "#spec-picture-selection-open")
      assert has_element?(view, "#spec-picture-selection-removed")

      view |> element(pick.("pipeline-#{pipeline.id}")) |> render_click()
      assert has_element?(view, "#spec-picture-selection", "Pipeline")
      assert has_element?(view, "#spec-picture-selection", "quotations-to-erp")
      assert has_element?(view, "#spec-picture-selection-pipeline-note", "Linked to this spec.")

      assert has_element?(
               view,
               "#spec-picture-selection-open[href='/pipelines/#{pipeline.id}/flow']",
               "Open quotations-to-erp"
             )

      view |> element(pick.("pipeline-#{pipeline.id}")) |> render_click()
      refute has_element?(view, "#spec-picture-selection")
    end

    test "a pipeline and an API definition are picked by name, and unlinked after a question",
         ctx do
      tenant = ctx.tenant.id
      pipeline = pipeline!(ctx.tenant, "quotations-to-erp")
      pipeline!(ctx.tenant, "orders-to-erp")

      {:ok, api} =
        ApiDefinition.create(
          %{
            tenant_id: tenant,
            name: "Quotations API",
            namespace: "quotations",
            document: %{
              "openapi" => "3.1.0",
              "info" => %{"title" => "Quotations", "version" => "1"},
              "paths" => %{}
            }
          },
          actor: ctx.admin,
          tenant: tenant
        )

      view = landscape_edit(ctx)

      view |> element("#spec-add-pipeline") |> render_click()
      assert has_element?(view, "#spec-link-modal", "Link a pipeline")
      refute has_element?(view, "#spec-link-form select")
      refute has_element?(view, "#spec-link-form input[name='f[role]']")
      assert "quotations-to-erp" in suggested(view, "#spec-link-target")

      view
      |> form("#spec-link-form", %{"f" => %{"target" => "quotations-to-erp"}})
      |> render_submit()

      assert has_element?(view, "#spec-pipeline-#{pipeline.id}", "quotations-to-erp")

      view |> element("#spec-add-api_definition") |> render_click()
      assert has_element?(view, "#spec-link-modal", "Link an API definition")
      assert suggested(view, "#spec-link-target") == ["Quotations API"]

      view
      |> form("#spec-link-form", %{"f" => %{"target" => "Quotations API"}})
      |> render_submit()

      assert has_element?(view, "#spec-api_definition-#{api.id}", "Quotations API")

      # Reading: the names are links, in the table and in the rail.
      reading = landscape(ctx)
      assert has_element?(reading, "#spec-rail-built-with", "1 pipeline")
      assert has_element?(reading, "#spec-rail-built-with", "1 API definition")
      assert has_element?(reading, "#spec-rail-api_definition-#{api.id} a", "Quotations API")

      assert has_element?(
               reading,
               "#spec-api_definition-#{api.id} a[href='/pipelines?api_definition=#{api.id}&pipelines_tab=apis']",
               "Quotations API"
             )

      unlink_api = "#spec-api_definition-#{api.id} [data-action=unlink]"
      view |> element(unlink_api) |> render_click()
      assert has_element?(view, "#spec-confirm-modal", "Unlink Quotations API from this spec?")
      assert has_element?(view, "#spec-confirm-lead", "The API definition itself is not changed.")
      cancel(view)
      assert length(view!(ctx).api_definitions) == 1
      view |> element(unlink_api) |> render_click()
      confirm(view)
      assert view!(ctx).api_definitions == []

      # A pipeline that proves nothing asks too, without the warning.
      unlink_pipeline = "#spec-pipeline-#{pipeline.id} [data-action=unlink]"
      view |> element(unlink_pipeline) |> render_click()
      assert has_element?(view, "#spec-confirm-modal", "Unlink quotations-to-erp from this spec?")
      assert has_element?(view, "#spec-confirm-lead", "The pipeline itself is not changed.")
      refute has_element?(view, "#spec-unlink-warning")
      refute has_element?(view, "#spec-unlink-effect")
      cancel(view)
      assert length(view!(ctx).pipelines) == 1
      view |> element(unlink_pipeline) |> render_click()
      confirm(view)
      assert view!(ctx).pipelines == []
    end

    test "only tests of linked pipelines are suggested to a scenario, each once", ctx do
      scenario = scenario!(ctx, "Accepting", "A quotation is accepted")
      view = edit(ctx)
      view |> element("#scenario-toggle-#{scenario.id}") |> render_click()
      link_test = "#scenario-panel-actions-#{scenario.id} [data-action=link-test]"

      view |> element(link_test) |> render_click()
      assert has_element?(view, "#spec-test-none", "Link a pipeline to the spec first")
      view |> form("#spec-test-form", %{"f" => %{"test" => ""}}) |> render_submit()
      assert has_element?(view, "#spec-test-error", "Pick a test")
      view |> element("#spec-test-modal button", "Cancel") |> render_click()

      pipeline = proving_pipeline!(ctx)
      test = pipeline_test!(pipeline, "accepts a quotation")
      pipeline_test!(pipeline!(ctx.tenant, "elsewhere"), "something else")
      result!(test, :passed)

      # The page reads the spec when it loads: nothing tells it of the link.
      view = edit(ctx)
      view |> element("#scenario-toggle-#{scenario.id}") |> render_click()
      view |> element(link_test) |> render_click()

      refute has_element?(view, "#spec-test-form select")
      assert suggested(view, "#spec-test-target") == ["quotations-to-erp: accepts a quotation"]

      view
      |> form("#spec-test-form", %{"f" => %{"test" => "elsewhere: something else"}})
      |> render_submit()

      assert has_element?(view, "#spec-test-error", "No test that can be linked is named")

      view
      |> form("#spec-test-form", %{"f" => %{"test" => "quotations-to-erp: accepts a quotation"}})
      |> render_submit()

      row = "#scenario-test-#{scenario.id}-#{test.id}"
      assert has_element?(view, row, "accepts a quotation")
      assert has_element?(view, "#scenario-#{scenario.id}[data-proof=proven]")

      view |> element(link_test) |> render_click()
      assert suggested(view, "#spec-test-target") == []
      view |> element("#spec-test-modal button", "Cancel") |> render_click()

      # Taking a test off asks first.
      view |> element("#{row} button") |> render_click()

      assert has_element?(
               view,
               "#spec-confirm-modal",
               "Take accepts a quotation off this scenario?"
             )

      assert has_element?(view, "#spec-confirm-quote", "A quotation is accepted")
      assert has_element?(view, "#spec-confirm-lead", "The test itself is not changed")
      cancel(view)
      assert has_element?(view, row)
      assert has_element?(view, "#scenario-#{scenario.id}[data-proof=proven]")

      view |> element("#{row} button") |> render_click()
      confirm(view)
      refute has_element?(view, row)
      assert has_element?(view, "#scenario-#{scenario.id}[data-proof=no_test]")
    end
  end

  describe "unlinking a pipeline whose tests prove scenarios" do
    setup ctx do
      pipeline = proving_pipeline!(ctx)
      other = proving_pipeline!(ctx, "orders-to-erp")
      only = scenario!(ctx, "Accepting", "Proven by this pipeline alone")
      shared = scenario!(ctx, "Accepting", "Proven by two pipelines")
      untouched = scenario!(ctx, "Changing", "Proven elsewhere")
      prove!(ctx, only, pipeline, "one", :passed)
      prove!(ctx, only, pipeline, "two", :passed)
      prove!(ctx, shared, pipeline, "three", :passed)
      prove!(ctx, shared, other, "four", :passed)
      prove!(ctx, untouched, other, "five", :passed)

      %{pipeline: pipeline, other: other, only: only, shared: shared, untouched: untouched}
    end

    test "warns first with the scenarios it takes tests off, then unlinks", ctx do
      view = landscape_edit(ctx)

      view |> element("#spec-pipeline-#{ctx.pipeline.id} [data-action=unlink]") |> render_click()

      assert has_element?(view, "#spec-confirm-modal", "Unlink quotations-to-erp from this spec?")
      assert has_element?(view, "#spec-confirm-lead", "The pipeline itself is not changed.")

      assert has_element?(
               view,
               "#spec-unlink-warning",
               "Unlinking quotations-to-erp takes its tests off 2 scenarios"
             )

      only = "#spec-unlink-effect-#{ctx.only.id}"
      assert has_element?(view, only, "Proven by this pipeline alone")
      assert has_element?(view, only, "2 tests taken off")
      assert has_element?(view, "#{only} .alternera-pill-orange", "Loses its proof")

      shared = "#spec-unlink-effect-#{ctx.shared.id}"
      assert has_element?(view, shared, "1 test taken off")
      refute has_element?(view, "#{shared} .alternera-pill-orange")
      refute has_element?(view, "#spec-unlink-effect-#{ctx.untouched.id}")

      # Nothing has happened yet.
      assert length(view!(ctx).pipelines) == 2

      confirm(view)

      spec = view!(ctx)
      assert Enum.map(spec.pipelines, & &1.id) == [ctx.other.id]
      refute has_element?(view, "#spec-pipeline-#{ctx.pipeline.id}")
      refute has_element?(view, "#confirm-spec")
      # The rail counts again at once; the scenarios say it on their section.
      assert has_element?(view, "#spec-reasons [data-reason=no_test]")
      view |> element("#spec-nav button[phx-value-tab=features]") |> render_click()
      assert has_element?(view, "#scenario-#{ctx.only.id}[data-proof=no_test]")
      assert has_element?(view, "#scenario-#{ctx.shared.id}[data-proof=proven]")
    end

    test "Cancel changes nothing", ctx do
      view = landscape_edit(ctx)

      view |> element("#spec-pipeline-#{ctx.pipeline.id} [data-action=unlink]") |> render_click()
      cancel(view)

      refute has_element?(view, "#confirm-spec")
      assert length(view!(ctx).pipelines) == 2
      refute has_element?(view, "#spec-reasons [data-reason=no_test]")
      assert has_element?(open(ctx), "#scenario-#{ctx.only.id}[data-proof=proven]")
    end
  end

  describe "history" do
    # Entries are told apart by a second without a write.
    defp age(ctx) do
      for table <- ~w(specs_versions spec_scenarios_versions spec_links_versions) do
        Alternera.Repo.query!(
          "UPDATE #{table} SET version_inserted_at = version_inserted_at - interval '10 seconds' WHERE tenant_id = $1",
          [Ecto.UUID.dump!(ctx.tenant.id)]
        )
      end
    end

    defp latest(ctx) do
      {:ok, [entry | _]} = Library.history(ctx.tenant.id, ctx.admin, ctx.spec.id)
      entry
    end

    test "is read when opened: who, what, and the wording before and after", ctx do
      scenario = scenario!(ctx, "Accepting", "A quote is accepted")
      age(ctx)

      {:ok, _} =
        Library.update_scenario(ctx.tenant.id, ctx.admin, scenario.id, %{
          text: "A quotation is accepted"
        })

      view = open(ctx)
      # A section of its own: the title row's History goes there.
      refute has_element?(view, "#spec-history")
      view |> element("#spec-history-link", "History") |> render_click()
      assert_patch(view, "/specs/#{ctx.spec.id}?section=history")
      assert has_element?(view, "#spec-nav button[aria-current=page]", "History")
      refute has_element?(view, "#spec-today")
      entry = "#spec-history-#{latest(ctx).id}"
      assert has_element?(view, "#spec-history a[href='/docs/specs#history']")

      assert has_element?(
               view,
               "#spec-history-note",
               "Which tests are linked to a scenario is not kept"
             )

      assert has_element?(view, "#{entry} [data-kind=scenario_reworded]", "Reworded a scenario")
      assert has_element?(view, "#{entry} del", "A quote is accepted")
      assert has_element?(view, "#{entry} ins", "A quotation is accepted")
      assert has_element?(view, "#spec-history-list [data-kind=scenario_added]")
      assert has_element?(view, "#spec-history-list [data-kind=spec_created]")

      view |> element("#spec-nav button[phx-value-tab=features]") |> render_click()
      refute has_element?(view, "#spec-history-list")
    end

    test "Undo asks first, says what is put back, and shows as a change of its own", ctx do
      scenario = scenario!(ctx, "Accepting", "A quote is accepted")
      age(ctx)

      {:ok, _} =
        Library.update_scenario(ctx.tenant.id, ctx.admin, scenario.id, %{text: "Reworded"})

      entry = latest(ctx)
      age(ctx)

      view = history(ctx)
      view |> element("#spec-history-#{entry.id}-undo") |> render_click()

      assert has_element?(view, "#spec-confirm-modal", "Undo this change?")

      assert has_element?(
               view,
               "#spec-confirm-items",
               "The scenario reads \"A quote is accepted\" again."
             )

      assert texts(ctx, "Accepting") == ["Reworded"]
      cancel(view)
      assert texts(ctx, "Accepting") == ["Reworded"]

      view |> element("#spec-history-#{entry.id}-undo") |> render_click()
      confirm(view)

      assert texts(ctx, "Accepting") == ["A quote is accepted"]
      assert scenario_of(ctx, scenario.id).text == "A quote is accepted"
      undone = latest(ctx)
      assert undone.id != entry.id
      assert has_element?(view, "#spec-history-#{undone.id} ins", "A quote is accepted")
    end

    test "an undo that no longer fits is refused in the dialog; a note says what did not come back",
         ctx do
      scenario = scenario!(ctx, "Accepting", "First")
      age(ctx)
      {:ok, _} = Library.update_scenario(ctx.tenant.id, ctx.admin, scenario.id, %{text: "Second"})
      reworded = latest(ctx)
      age(ctx)
      {:ok, _} = Library.update_scenario(ctx.tenant.id, ctx.admin, scenario.id, %{text: "Third"})
      age(ctx)

      view = history(ctx)
      view |> element("#spec-history-#{reworded.id}-undo") |> render_click()
      confirm(view)

      assert has_element?(
               view,
               "#spec-confirm-error",
               "Not undone: The scenario was changed again since"
             )

      cancel(view)
      assert texts(ctx, "Accepting") == ["Third"]

      :ok = Library.remove_scenario(ctx.tenant.id, ctx.admin, scenario.id)
      removed = latest(ctx)
      age(ctx)
      view = history(ctx)
      view |> element("#spec-history-#{removed.id}-undo") |> render_click()
      assert has_element?(view, "#spec-confirm-items", "comes back, without its links to tests")
      confirm(view)

      assert texts(ctx, "Accepting") == ["Third"]
      assert render(view) =~ "Its links to tests are not kept in the history"
    end

    test "roles read as their labels; the undo of a flow or a data row names it", ctx do
      tenant = ctx.tenant.id
      {:ok, crm} = Systems.create(tenant, ctx.admin, %{key: "crm", name: "CRM"})
      {:ok, _} = Library.link(tenant, ctx.admin, ctx.spec.id, :system, crm.id, role: "receives")
      age(ctx)

      {:ok, _} =
        Library.link(tenant, ctx.admin, ctx.spec.id, :system, crm.id, role: "sends_receives")

      role = latest(ctx)
      age(ctx)
      {:ok, flow} = Library.put_flow(tenant, ctx.admin, ctx.spec.id, %{"name" => "Retry"})
      added = latest(ctx)
      age(ctx)
      {:ok, _} = Library.put_flow(tenant, ctx.admin, ctx.spec.id, Map.put(flow, "does", "Again"))
      changed = latest(ctx)
      age(ctx)
      {:ok, _} = Library.put_data_row(tenant, ctx.admin, ctx.spec.id, %{"what" => "Report"})
      age(ctx)
      [%{"id" => row_id}] = view!(ctx).data_rows
      {:ok, _} = Library.remove_data_row(tenant, ctx.admin, ctx.spec.id, row_id)
      removed = latest(ctx)
      age(ctx)

      view = history(ctx)
      assert has_element?(view, "#spec-history-#{role.id} del", "Receives")
      assert has_element?(view, "#spec-history-#{role.id} ins", "Sends and receives")
      refute has_element?(view, "#spec-history-#{role.id} ins", "sends_receives")

      for {entry, words} <- [
            {added, "Added the flow Retry: it is removed again."},
            {changed, "Changed the flow Retry: as it was before."},
            {removed, "Removed the data row Report: it is put back."},
            {role, "CRM is Receives again."}
          ] do
        view |> element("#spec-history-#{entry.id}-undo") |> render_click()
        assert has_element?(view, "#spec-confirm-items li", words)
        cancel(view)
      end
    end

    test "the bar's buttons keep their names when they are icons in a narrow bar", ctx do
      view = open(ctx)

      for {id, name} <- [
            {"spec-request-change", "Request a change"},
            {"spec-history-link", "History"},
            {"spec-edit-toggle", "Edit"}
          ] do
        assert has_element?(view, "##{id}[aria-label='#{name}'] span.alternera-bar-label", name)
      end
    end

    test "a log viewer sees the history and no Undo", ctx do
      scenario!(ctx, "Accepting", "First")
      entry = latest(ctx)
      view = open(as(ctx.tenant, "log_viewer"), ctx.spec, "history")

      assert has_element?(view, "#spec-history-#{entry.id}", "Added a scenario to Accepting")
      refute has_element?(view, "#spec-history-#{entry.id}-undo")

      render_hook(view, "open_undo", %{"id" => entry.id})
      assert render(view) =~ "Only a tenant admin or a developer can change specs."
      assert texts(ctx, "Accepting") == ["First"]
    end
  end

  describe "open requests" do
    setup ctx do
      {:ok, crm} = Systems.create(ctx.tenant.id, ctx.admin, %{key: "crm", name: "CRM"})
      {:ok, erp} = Systems.create(ctx.tenant.id, ctx.admin, %{key: "erp", name: "ERP"})

      {:ok, _} =
        Library.link(ctx.tenant.id, ctx.admin, ctx.spec.id, :system, crm.id, role: "sends")

      {:ok, _} =
        Library.link(ctx.tenant.id, ctx.admin, ctx.spec.id, :system, erp.id, role: "receives")

      {:ok, type} =
        Types.create(
          ctx.tenant.id,
          ctx.admin,
          %{key: "change", name: "Change to an existing flow"},
          [
            %{
              "key" => "change_description",
              "label" => "What should change",
              "type" => "long_text"
            },
            %{"key" => "reason", "label" => "Why", "type" => "long_text"},
            %{
              "key" => "what_should_happen",
              "label" => "What should happen",
              "type" => "long_text"
            },
            %{
              "key" => "priority",
              "label" => "Priority",
              "type" => "single_choice",
              "options" => ["Low", "Normal", "High"]
            }
          ]
        )

      %{crm: crm, erp: erp, type: type}
    end

    defp request!(ctx, title, answers \\ %{}) do
      {:ok, request} =
        Submissions.start(ctx.tenant.id, ctx.admin, ctx.type.id, title, answers,
          spec_id: ctx.spec.id
        )

      request
    end

    defp requests(ctx), do: open(ctx.conn, ctx.spec, "requests")

    test "without one: the menu counts none, the section says so, the rail has no card", ctx do
      view = requests(ctx)

      assert has_element?(view, "#spec-nav button[aria-current=page]", "Open requests")
      assert has_element?(view, "#spec-nav-requests span.tabular-nums", "0")
      assert has_element?(view, "#spec-requests-none", "No open requests. Request a change")
      assert has_element?(view, "#spec-requests-note", "not built yet, newest first")
      refute has_element?(view, "#spec-open-requests")

      assert has_element?(
               view,
               "#spec-requests-request-change[href='/requests/new?spec=#{ctx.spec.id}']",
               "Request a change"
             )

      refute has_element?(edit(ctx.conn, ctx.spec, "requests"), "#spec-requests-request-change")
    end

    test "a card for each: title, status, who and when, the first two long answers", ctx do
      draft =
        request!(ctx, "Retry a failed quotation", %{
          "change_description" => "Send it **again** after a failure.",
          "reason" => "Quotations are lost today.",
          "what_should_happen" => "Three tries, then an alert.",
          "priority" => "High"
        })

      {:ok, submitted} = Submissions.submit(request!(ctx, "Plain"), ctx.admin, %{})

      view = requests(ctx)
      card = "#spec-request-#{draft.id}"

      assert has_element?(view, "#spec-nav-requests span.tabular-nums", "2")

      assert has_element?(view, "#{card}-title[href='/requests/#{draft.id}']", "Retry a failed")
      assert has_element?(view, "#{card}-open[href='/requests/#{draft.id}']", "Open the request")
      assert has_element?(view, "#{card}-status.alternera-pill-gray", "Draft")
      assert has_element?(view, "#{card}-meta", "Change to an existing flow")
      assert has_element?(view, "#{card}-meta", "started")
      assert has_element?(view, "#{card}-priority", "Priority High")

      assert has_element?(view, "#{card} dt", "What should change")
      assert has_element?(view, "#{card}-answer-change_description strong", "again")
      assert has_element?(view, "#{card} dt", "Why")
      assert has_element?(view, "#{card}-answer-reason", "Quotations are lost today.")
      refute has_element?(view, "#{card} dt", "What should happen")

      other = "#spec-request-#{submitted.id}"
      assert has_element?(view, "#{other}-status.alternera-pill-blue", "Submitted")
      assert has_element?(view, "#{other}-meta", "submitted")
      refute has_element?(view, "#{other}-priority")
      refute has_element?(view, "#{other} dt", "Why")

      # Newest first.
      html = render(element(view, "#spec-requests-list"))
      {newest, _} = :binary.match(html, "spec-request-#{submitted.id}")
      {oldest, _} = :binary.match(html, "spec-request-#{draft.id}")
      assert newest < oldest
    end

    test "In the Landscape says what a request would change, or that it changes nothing", ctx do
      same = request!(ctx, "Nothing in the landscape")
      adds = request!(ctx, "A flow more")

      {:ok, _} =
        Submissions.save(adds, ctx.admin, %{
          flows:
            adds.flows ++ [%{"name" => "Retry", "from" => [ctx.crm.id], "to" => [ctx.erp.id]}]
        })

      view = requests(ctx)

      assert has_element?(
               view,
               "#spec-request-#{same.id}-landscape",
               "Changes nothing: the same systems, flows and data."
             )

      line = "#spec-request-#{adds.id}-landscape li[data-change=Added]"
      assert has_element?(view, line, "Added")
      assert has_element?(view, line, "Flow")
      assert has_element?(view, line, "Retry")
      refute has_element?(view, "#spec-request-#{adds.id}-landscape", "Changes nothing")
    end

    test "In the features says which scenarios a request would write, the first five by name",
         ctx do
      refused = scenario!(ctx, "Accepting", "A quotation without rows is refused")

      rows =
        [%{kind: "reworded", scenario: refused.id, text: "A quotation without rows gets 400"}] ++
          for(n <- 1..6, do: %{feature: "Accepting", text: "Line #{n} is saved"})

      none = request!(ctx, "No scenario")
      some = request!(ctx, "Scenarios")

      {:ok, _} = ScenarioChanges.put_all(some, ctx.admin, rows)

      view = requests(ctx)

      assert has_element?(view, "#spec-request-#{none.id}-features", "Changes no scenario.")

      card = "#spec-request-#{some.id}-features"
      assert has_element?(view, card, "Adds 6 scenarios, rewords 1")
      assert has_element?(view, "#{card} li[data-change=Added]", "Line 1 is saved")
      assert has_element?(view, "#{card} li[data-change=Added]", "Line 5 is saved")
      refute has_element?(view, card, "Line 6 is saved")
      assert has_element?(view, "#{card} li[data-more]", "and 2 more")

      # The rail says the count beside the request, in every section.
      assert has_element?(
               open(ctx),
               "#spec-rail-request-#{some.id}-features",
               "Adds 6 scenarios, rewords 1"
             )

      refute has_element?(view, "#spec-rail-request-#{none.id}-features")
    end

    test "a built or declined request is not listed", ctx do
      {:ok, declined} = Submissions.submit(request!(ctx, "Declined"), ctx.admin, %{})
      {:ok, _} = Submissions.transition(declined, ctx.admin, :declined)

      {:ok, built} = Submissions.submit(request!(ctx, "Built"), ctx.admin, %{})
      {:ok, built} = Submissions.transition(built, ctx.admin, :approved)
      {:ok, _} = Submissions.transition(built, ctx.admin, :built)

      view = requests(ctx)

      assert has_element?(view, "#spec-requests-none")
      refute has_element?(view, "#spec-request-#{declined.id}")
      refute has_element?(view, "#spec-request-#{built.id}")
      refute has_element?(view, "#spec-open-requests")
    end

    test "the rail says so in every section, and See them all opens the section", ctx do
      first = request!(ctx, "Retry a failed quotation")
      view = landscape(ctx)

      assert has_element?(view, "#spec-rail #spec-open-requests h4", "Changes on the way")
      assert has_element?(view, "#spec-open-requests-count", "1 open request")
      refute render(element(view, "#spec-open-requests-count")) =~ "open requests"

      assert has_element?(
               view,
               "#spec-rail-request-#{first.id} a[href='/requests/#{first.id}']",
               "Retry a failed quotation"
             )

      assert has_element?(view, "#spec-rail-request-#{first.id} .alternera-pill", "Draft")
      refute has_element?(view, "#spec-requests")

      view |> element("#spec-open-requests-all", "See them all") |> render_click()
      assert_patch(view, "/specs/#{ctx.spec.id}?section=requests")
      assert has_element?(view, "#spec-page[data-section=requests] #spec-request-#{first.id}")

      request!(ctx, "A second one")
      assert has_element?(history(ctx), "#spec-open-requests-count", "2 open requests")
      assert has_element?(open(ctx), "#spec-open-requests-count", "2 open requests")
    end

    test "a log viewer reads them too", ctx do
      request = request!(ctx, "Retry a failed quotation")
      view = open(as(ctx.tenant, "log_viewer"), ctx.spec, "requests")

      assert has_element?(view, "#spec-request-#{request.id}-title", "Retry a failed quotation")
    end
  end
end
