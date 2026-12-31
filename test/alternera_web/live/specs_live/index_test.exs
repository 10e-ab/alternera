defmodule AlterneraWeb.SpecsLive.IndexTest do
  @moduledoc """
  The Specs list, `/specs`: a row per spec with its systems, scenario and
  proof counts, the find box, the empty state, who is offered New spec,
  and the section's tab bar on Specs, Requests and Tasks.
  """

  use AlterneraWeb.ConnCase, async: true

  import Phoenix.LiveViewTest
  import Alternera.SpecsFixtures
  import Alternera.TestHelpers

  alias Alternera.Landscape.Systems
  alias Alternera.Specs.Library

  setup %{conn: conn} do
    tenant = create_tenant()
    admin = signed_in(tenant, "tenant_admin")
    %{conn: log_in_user(conn, admin), tenant: tenant, admin: admin}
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

  defp spec!(ctx, name, attrs \\ %{}) do
    {:ok, spec} =
      Library.create(
        ctx.tenant.id,
        ctx.admin,
        Map.merge(%{name: name, features: ["Accepting"]}, attrs)
      )

    spec
  end

  defp scenario!(ctx, spec, text, attrs \\ %{}) do
    {:ok, scenario} =
      Library.add_scenario(
        ctx.tenant.id,
        ctx.admin,
        spec.id,
        Map.merge(%{feature: "Accepting", text: text}, attrs)
      )

    scenario
  end

  describe "the list" do
    test "shows each spec with its systems, scenarios, proof and pipelines", ctx do
      tenant = ctx.tenant.id
      spec = spec!(ctx, "Sales quotations", %{summary: "A quotation becomes an order."})
      {:ok, crm} = Systems.create(tenant, ctx.admin, %{key: "crm", name: "CRM"})
      {:ok, _} = Library.link(tenant, ctx.admin, spec.id, :system, crm.id, role: "sends")
      pipeline = pipeline!(ctx.tenant, "quotations-to-erp")
      {:ok, _} = Library.link(tenant, ctx.admin, spec.id, :pipeline, pipeline.id)

      proven = scenario!(ctx, spec, "A quotation is accepted")
      scenario!(ctx, spec, "A quotation is refused")
      scenario!(ctx, spec, "A quotation is changed", %{question: "By whom?"})
      test = pipeline_test!(pipeline, "accepts a quotation")
      {:ok, _} = Library.link_test(tenant, ctx.admin, proven.id, test.id)
      result!(test, :passed)

      spec!(ctx, "Customer master data")

      {:ok, view, _html} = live(ctx.conn, "/specs")

      row = "#spec-row-#{spec.id}"
      assert has_element?(view, "#{row} a[href='/specs/#{spec.id}']", "Sales quotations")
      assert has_element?(view, row, "A quotation becomes an order.")
      assert has_element?(view, "#{row} .alternera-pill-gray", "CRM · Sends")
      assert has_element?(view, row, "3 scenarios")
      assert has_element?(view, "#{row} .alternera-pill-sky", "1 proven")
      assert has_element?(view, "#{row} .alternera-pill-orange", "2 not proven")
      assert has_element?(view, row, "1 pipeline")

      # By name: Customer master data comes first.
      assert render(view) =~ ~r/Customer master data.*Sales quotations/s
      assert has_element?(view, "#work-tabs button[aria-current=page]", "Specs")
      assert has_element?(view, "#page-bar a[href='/docs/specs']")
    end

    test "the find box narrows by name, summary, system and scenario text", ctx do
      tenant = ctx.tenant.id
      quotations = spec!(ctx, "Sales quotations", %{summary: "A quotation becomes an order."})
      customers = spec!(ctx, "Customer master data", %{summary: "Customers are kept the same."})
      {:ok, crm} = Systems.create(tenant, ctx.admin, %{key: "crm", name: "CRM"})
      {:ok, _} = Library.link(tenant, ctx.admin, customers.id, :system, crm.id, role: "sends")
      scenario!(ctx, quotations, "A quotation without rows answers 400")

      {:ok, view, _html} = live(ctx.conn, "/specs?q=master")
      assert has_element?(view, "#spec-row-#{customers.id}")
      refute has_element?(view, "#spec-row-#{quotations.id}")

      find = fn q ->
        view |> element("#specs-filters") |> render_change(%{"filters" => %{"q" => q}})
      end

      find.("becomes an order")
      assert_patch(view, "/specs?q=becomes+an+order")
      assert has_element?(view, "#spec-row-#{quotations.id}")
      refute has_element?(view, "#spec-row-#{customers.id}")

      find.("crm")
      assert has_element?(view, "#spec-row-#{customers.id}")
      refute has_element?(view, "#spec-row-#{quotations.id}")

      find.("ROWS 400")
      assert has_element?(view, "#spec-row-#{quotations.id}")
      refute has_element?(view, "#spec-row-#{customers.id}")

      find.("nothing like it")
      assert has_element?(view, "#specs-no-match", "No spec matches.")

      view |> element("#specs-no-match button") |> render_click()
      assert_patch(view, "/specs")
      assert has_element?(view, "#spec-row-#{quotations.id}")
      assert has_element?(view, "#spec-row-#{customers.id}")
    end

    test "another tenant's specs are not listed", ctx do
      other = create_tenant()
      {:ok, theirs} = Library.create(other.id, member(other, "tenant_admin"), %{name: "Theirs"})

      {:ok, view, _html} = live(ctx.conn, "/specs")
      refute has_element?(view, "#spec-row-#{theirs.id}")
      assert has_element?(view, "#specs-empty")
    end
  end

  describe "the empty state and New spec" do
    test "explains what a spec is and offers New spec to an admin", ctx do
      {:ok, view, _html} = live(ctx.conn, "/specs")

      assert has_element?(view, "#specs-empty", "A spec says what something does today")
      assert has_element?(view, "#specs-empty", "named for what flows")
      assert has_element?(view, "#new-spec-empty")
      assert has_element?(view, "#new-spec")
    end

    test "a developer is offered New spec; a log viewer is not", ctx do
      {:ok, view, _html} = live(as(ctx.tenant, "developer"), "/specs")
      assert has_element?(view, "#new-spec")
      assert has_element?(view, "#new-spec-empty")

      {:ok, view, _html} = live(as(ctx.tenant, "log_viewer"), "/specs")
      refute has_element?(view, "#new-spec")
      refute has_element?(view, "#new-spec-empty")
      assert has_element?(view, "#specs-empty", "A tenant admin or a developer writes them.")

      # The event is refused too, not only hidden.
      render_hook(view, "save_spec", %{"spec" => %{"name" => "Mine"}})
      assert {:ok, []} = Library.list(ctx.tenant.id, ctx.admin)
    end

    test "New spec creates the spec with its features and opens it", ctx do
      {:ok, view, _html} = live(ctx.conn, "/specs")

      view |> element("#new-spec") |> render_click()
      assert has_element?(view, "#spec-form")

      view
      |> form("#spec-form", %{
        "spec" => %{
          "name" => "Sales quotations",
          "summary" => "A quotation becomes an order.",
          "features" => "Create a quotation\n\n Update a quotation "
        }
      })
      |> render_submit()

      {:ok, [%{spec: spec}]} = Library.list(ctx.tenant.id, ctx.admin)
      assert spec.summary == "A quotation becomes an order."
      assert spec.features == ["Create a quotation", "Update a quotation"]
      assert_redirect(view, "/specs/#{spec.id}?edit=1&section=features")
    end

    test "a refused name is shown in the dialog, which stays open", ctx do
      spec!(ctx, "Sales quotations")
      {:ok, view, _html} = live(ctx.conn, "/specs")

      view |> element("#new-spec") |> render_click()
      view |> form("#spec-form", %{"spec" => %{"name" => " "}}) |> render_submit()
      assert has_element?(view, "#spec-form-error", "Give the spec a name.")

      view |> form("#spec-form", %{"spec" => %{"name" => "sales quotations"}}) |> render_submit()

      assert has_element?(
               view,
               "#spec-form-error",
               "Another spec is already named sales quotations"
             )

      assert has_element?(view, "#spec-form input[value='sales quotations']")

      view |> element("#spec-modal button", "Cancel") |> render_click()
      refute has_element?(view, "#spec-form-error")
    end
  end

  describe "navigation" do
    test "the sidebar has Specs, pointing at /specs", ctx do
      {:ok, view, _html} = live(ctx.conn, "/specs")

      assert has_element?(
               view,
               ~s(#main-nav-links a[data-shortcut="G W"][href^="/specs"]),
               "Specs"
             )

      refute has_element?(view, "#main-nav-links a", "Work")
    end

    test "Specs, Requests and Tasks carry one tab bar that leads to each other", ctx do
      spec!(ctx, "Sales quotations")

      {:ok, view, _html} = live(ctx.conn, "/specs")
      assert has_element?(view, "#work-tabs button[aria-current=page]", "Specs")
      assert has_element?(view, "#work-tabs button[phx-value-tab=specs]", "1")
      assert has_element?(view, "#work-tabs button[phx-value-tab=requests]", "Requests")
      assert has_element?(view, "#work-tabs button[phx-value-tab=tasks]", "Tasks")

      view |> element("#work-tabs button[phx-value-tab=requests]") |> render_click()
      assert_redirect(view, "/work")

      {:ok, view, _html} = live(ctx.conn, "/specs")
      view |> element("#work-tabs button[phx-value-tab=tasks]") |> render_click()
      assert_redirect(view, "/work?list=tasks")

      {:ok, view, _html} = live(ctx.conn, "/work")
      assert has_element?(view, "#work-tabs button[aria-current=page]", "Requests")
      assert has_element?(view, "#work-tabs button[phx-value-tab=specs]", "1")
      assert has_element?(view, "#work-tabs button[phx-value-tab=tasks]")

      {:ok, tasks, _html} = live(ctx.conn, "/work?list=tasks")
      assert has_element?(tasks, "#work-tabs button[aria-current=page]", "Tasks")
      assert has_element?(tasks, "#work-tabs button[phx-value-tab=specs]")

      view |> element("#work-tabs button[phx-value-tab=specs]") |> render_click()
      assert_redirect(view, "/specs")
    end
  end

  test "the sidebar's quick filters: failing and not proven", ctx do
    pipeline = pipeline!(ctx.tenant, "quotations-to-erp")

    for {name, outcome} <- [{"Proven", :passed}, {"Broken", :failed}, {"Untested", nil}] do
      spec = spec!(ctx, name)
      scenario = scenario!(ctx, spec, "#{name} works")

      if outcome do
        {:ok, _} = Library.link(ctx.tenant.id, ctx.admin, spec.id, :pipeline, pipeline.id)
        test = pipeline_test!(pipeline, "#{name} works")
        {:ok, _} = Library.link_test(ctx.tenant.id, ctx.admin, scenario.id, test.id)
        result!(test, outcome)
      end
    end

    {:ok, view, _html} = live(ctx.conn, "/specs")

    for {kind, count} <- [all: 3, failing: 1, not_proven: 2],
        do: assert(has_element?(view, "#specs-quick-#{kind} .tabular-nums", "#{count}"))

    view |> element("#specs-quick-failing") |> render_click()
    assert_patch(view, "/specs?show=failing")
    assert has_element?(view, "#specs-quick-failing[aria-pressed=true]")
    assert has_element?(view, "#specs-list", "Broken")
    refute has_element?(view, "#specs-list", "Untested")

    # The search narrows the counts and keeps the pick, which then says it
    # leaves nothing.
    view |> form("#specs-filters", %{"filters" => %{"q" => "untested"}}) |> render_change()
    assert_patch(view, "/specs?q=untested&show=failing")
    assert has_element?(view, "#specs-quick-not_proven .tabular-nums", "1")
    assert has_element?(view, "#specs-none-left", "No spec has a failing scenario.")

    view |> element("#specs-none-left button") |> render_click()
    assert_patch(view, "/specs?q=untested")
    assert has_element?(view, "#specs-list", "Untested")
  end
end
