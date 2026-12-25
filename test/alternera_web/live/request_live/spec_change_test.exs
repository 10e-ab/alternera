defmodule AlterneraWeb.RequestLive.SpecChangeTest do
  @moduledoc """
  A request that names a spec, on its page: the spec in the rail, its
  changes marked on Landscape on top of the spec, what landed in the spec
  after it is built, and the spec's history saying which request it was.
  """

  use AlterneraWeb.ConnCase, async: true

  import Alternera.SpecsFixtures
  import Alternera.TestHelpers
  import Phoenix.LiveViewTest

  alias Alternera.Intakes.Submissions
  alias Alternera.Intakes.Types
  alias Alternera.Intakes.Versions
  alias Alternera.Landscape.Systems
  alias Alternera.Specs.Library

  setup %{conn: conn} do
    tenant = create_tenant()
    admin = member(tenant, "tenant_admin")
    {:ok, crm} = Systems.create(tenant.id, admin, %{key: "crm", name: "CRM"})
    {:ok, erp} = Systems.create(tenant.id, admin, %{key: "erp", name: "ERP"})
    {:ok, shop} = Systems.create(tenant.id, admin, %{key: "shop", name: "Web shop"})

    {:ok, spec} = Library.create(tenant.id, admin, %{name: "Sales quotations"})
    {:ok, _} = Library.link(tenant.id, admin, spec.id, :system, crm.id, role: "sends")
    {:ok, _} = Library.link(tenant.id, admin, spec.id, :system, erp.id, role: "receives")

    {:ok, _create} =
      Library.put_flow(tenant.id, admin, spec.id, %{name: "Create", from: [crm.id], to: [erp.id]})

    {:ok, _cancel} =
      Library.put_flow(tenant.id, admin, spec.id, %{name: "Cancel", from: [crm.id], to: [erp.id]})

    {:ok, _} =
      Library.put_data_row(tenant.id, admin, spec.id, %{what: "Quotation", from: "CRM", to: "ERP"})

    {:ok, type} =
      Types.create(tenant.id, admin, %{key: "request", name: "Request"}, [
        %{"key" => "purpose", "label" => "Purpose", "type" => "long_text"}
      ])

    {:ok, request} =
      Submissions.start(tenant.id, admin, type.id, "Quotations from the web shop", %{},
        spec_id: spec.id
      )

    %{
      conn: log_in_user(conn, admin),
      tenant: tenant,
      admin: admin,
      shop: shop,
      spec: spec,
      request: request
    }
  end

  defp request(ctx) do
    {:ok, request} = Submissions.get(ctx.tenant.id, ctx.admin, ctx.request.id)
    request
  end

  defp open(ctx) do
    {:ok, view, _html} = live(ctx.conn, "/requests/#{ctx.request.id}")
    view
  end

  test "the section is called Landscape; the spec is named in the rail and on it", ctx do
    view = open(ctx)

    assert has_element?(view, "#request-tabs button[aria-current=page]", "Landscape")
    refute render(view) =~ "Systems and data"

    assert has_element?(
             view,
             "#request-rail #request-rail-spec a[href='/specs/#{ctx.spec.id}']",
             "Sales quotations"
           )

    # It starts from the spec's landscape: nothing is its change yet.
    assert has_element?(view, "#request-spec-summary", "In step with the spec Sales quotations.")
    assert has_element?(view, "#request-spec-summary a[href='/specs/#{ctx.spec.id}']")
    refute has_element?(view, "#request-flow-0-spec-change")
    refute has_element?(view, "#request-data-0-spec-change")
    refute has_element?(view, "#request-system-cards [id$=-spec-change]")
    refute has_element?(view, "#request-spec-removed")
  end

  test "Check request asks about Landscape only once the request changes the spec's", ctx do
    {:ok, submitted} = Submissions.submit(request(ctx), ctx.admin, %{})
    # Built by someone else than its requester, so it is checked.
    {:ok, _} = Submissions.assign(submitted, ctx.admin, member(ctx.tenant, "developer").id)

    {:ok, view, _html} = live(ctx.conn, "/requests/#{ctx.request.id}?tab=check")
    assert has_element?(view, "#check-request")
    refute has_element?(view, "#check-systems")
    assert has_element?(view, "#request-tabs button[phx-value-tab=check]", "0 of 1")

    assert has_element?(
             view,
             "#request-check-left-out",
             "Landscape, which it leaves as the spec has it"
           )

    # A flow of its own is a change on top of the spec: Landscape is asked about.
    request = request(ctx)

    {:ok, _} =
      Versions.write(request, ctx.admin, %{
        "_flows" => request.flows ++ [%{"name" => "Web orders"}]
      })

    {:ok, view, _html} = live(ctx.conn, "/requests/#{ctx.request.id}?tab=check")
    assert has_element?(view, "#check-systems")
    assert has_element?(view, "#request-tabs button[phx-value-tab=check]", "0 of 2")
    refute has_element?(view, "#request-check-left-out", "Landscape")
  end

  test "a request without a spec says nothing of one", ctx do
    {:ok, plain} =
      Submissions.start(ctx.tenant.id, ctx.admin, ctx.request.intake_type_id, "Plain", %{})

    {:ok, view, _html} = live(ctx.conn, "/requests/#{plain.id}")
    refute has_element?(view, "#request-spec-change")
    refute has_element?(view, "#request-rail-spec")
  end

  test "its changes are marked in words on the rows; a renamed flow keeps its id", ctx do
    view = open(ctx)
    [%{"id" => create_id, "name" => "Create"}, %{"id" => cancel_id}] = request(ctx).flows

    # Rename the first flow in the page's own dialog.
    view |> element("#request-flow-0-edit") |> render_click()

    view
    |> form("#request-add-flow-form", %{"flow" => %{"name" => "Create a quotation"}})
    |> render_submit()

    assert [%{"id" => ^create_id, "name" => "Create a quotation"}, %{"id" => ^cancel_id}] =
             request(ctx).flows

    assert has_element?(view, "#request-flow-0-spec-change", "Changed in the spec")
    refute has_element?(view, "#request-flow-1-spec-change")

    # Add one, and remove the other of the spec's.
    view |> element("#add-flow") |> render_click()

    view
    |> form("#request-add-flow-form", %{"flow" => %{"name" => "Reject"}})
    |> render_submit()

    assert [_, _, %{"id" => new_id, "name" => "Reject"}] = request(ctx).flows
    assert is_binary(new_id)
    assert has_element?(view, "#request-flow-2-spec-change", "New in the spec")
    # Beside the pill of a flow no pipeline runs yet, which reads otherwise.
    assert has_element?(view, "#request-flow-2 .alternera-pill-blue", "New")

    render_hook(view, "remove_flow", %{"index" => "1"})

    # A data row edited keeps its id as well.
    [%{"id" => data_id}] = request(ctx).data_rows
    view |> element("#request-data-0-edit") |> render_click()

    view
    |> form("#request-add-data-form", %{"data" => %{"what" => "Quotation", "to" => "Warehouse"}})
    |> render_submit()

    assert [%{"id" => ^data_id, "to" => "Warehouse"}] = request(ctx).data_rows
    assert has_element?(view, "#request-data-0-spec-change", "Changed in the spec")

    assert has_element?(
             view,
             "#request-spec-summary",
             "This request changes the spec Sales quotations: 1 flow added, 1 flow changed, 1 flow removed, 1 data row changed."
           )

    assert has_element?(view, "#request-spec-removed", "Removed from the spec by this request")
    assert has_element?(view, "#request-spec-removed li", "The flow Cancel")
  end

  test "marking it built says what landed in the spec; the spec's history names the request",
       ctx do
    {:ok, saved} =
      Submissions.save(request(ctx), ctx.admin, %{
        flows: request(ctx).flows ++ [%{"name" => "Reject"}]
      })

    {:ok, submitted} = Submissions.submit(saved, ctx.admin, %{})
    {:ok, _approved} = Submissions.transition(submitted, ctx.admin, :approved)

    view = open(ctx)
    render_hook(view, "move", %{"to" => "built"})

    assert render(view) =~ "Built. In the spec Sales quotations: 1 added."
    {:ok, spec} = Library.get(ctx.tenant.id, ctx.admin, ctx.spec.id)
    assert "Reject" in Enum.map(spec.flows, & &1["name"])
    assert has_element?(view, "#request-spec-summary", "In step with the spec Sales quotations.")

    {:ok, history, _html} = live(ctx.conn, "/specs/#{ctx.spec.id}?section=history")

    assert has_element?(
             history,
             "#spec-history-list [id$=-reason] a[href='/requests/#{ctx.request.id}']",
             "from the request Quotations from the web shop"
           )
  end
end
