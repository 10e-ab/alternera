defmodule AlterneraWeb.RequestLive.NewSpecTest do
  @moduledoc """
  The start of a request, `/requests/new`: the "Changes the spec" picker,
  which starts the request from that spec's landscape.
  """

  use AlterneraWeb.ConnCase, async: true

  import Phoenix.LiveViewTest
  import Alternera.TestHelpers

  alias Alternera.Intakes.Submissions
  alias Alternera.Landscape.Systems
  alias Alternera.PipelineFactory
  alias Alternera.Specs.Library
  alias Alternera.SystemActor

  setup %{conn: conn} do
    tenant = create_tenant()
    admin = create_user(%{current_tenant_id: tenant.id})
    %{conn: log_in_user(conn, admin), tenant: tenant, admin: admin}
  end

  defp spec!(ctx) do
    system = SystemActor.new()
    {:ok, erp} = Systems.create(ctx.tenant.id, system, %{key: "erp", name: "ERP"})
    {:ok, spec} = Library.create(ctx.tenant.id, system, %{name: "Sales quotations"})
    {:ok, _} = Library.link(ctx.tenant.id, system, spec.id, :system, erp.id, role: "receives")

    {:ok, flow} =
      Library.put_flow(ctx.tenant.id, system, spec.id, %{name: "Create", to: [erp.id]})

    %{spec: spec, erp: erp, flow: flow}
  end

  defp started(ctx, to) do
    [_, id] = Regex.run(~r{/requests/([^?]+)}, to)
    {:ok, request} = Submissions.get(ctx.tenant.id, ctx.admin, id)
    request
  end

  test "a tenant without specs has no picker", ctx do
    {:ok, view, _html} = live(ctx.conn, "/requests/new")
    refute has_element?(view, "#request-spec")
  end

  test "a request that names a spec starts with the spec's systems and flows", ctx do
    %{spec: spec, erp: erp, flow: flow} = spec!(ctx)
    {:ok, view, _html} = live(ctx.conn, "/requests/new")
    assert has_element?(view, "#request-spec label", "Changes the spec")
    assert has_element?(view, "#request-spec-name[data-suggestions*='Sales quotations']")

    assert {:error, {:live_redirect, %{to: to}}} =
             view
             |> form("#request-start-form", %{
               text: "Quotations also from the web shop",
               spec: "sales quotations"
             })
             |> render_submit()

    request = started(ctx, to)
    assert request.spec_id == spec.id
    assert request.spec.name == "Sales quotations"
    assert request.systems == [%{"id" => erp.id, "role" => "receives"}]
    assert request.flows == [flow]
    assert request.source_text == "Quotations also from the web shop"
  end

  test "the picker left empty starts a request that changes no spec, as before", ctx do
    spec!(ctx)
    {:ok, view, _html} = live(ctx.conn, "/requests/new")

    assert {:error, {:live_redirect, %{to: to}}} =
             view |> element("#request-empty") |> render_click()

    request = started(ctx, to)
    assert request.spec_id == nil
    assert request.flows == []
  end

  test "an empty page keeps the spec picked, and ?spec= fills the picker in", ctx do
    %{spec: spec} = spec!(ctx)
    {:ok, view, _html} = live(ctx.conn, "/requests/new?spec=#{spec.id}")
    assert has_element?(view, "#request-spec-name[value='Sales quotations']")

    assert {:error, {:live_redirect, %{to: to}}} =
             view |> element("#request-empty") |> render_click()

    assert started(ctx, to).spec_id == spec.id
  end

  test "an empty page keeps what was typed, and does not ask the assistant", ctx do
    {:ok, view, _html} = live(ctx.conn, "/requests/new")
    view |> form("#request-start-form", %{text: "Stock levels\nPlease"}) |> render_change()

    assert {:error, {:live_redirect, %{to: to}}} =
             view |> element("#request-empty") |> render_click()

    refute to =~ "draft=1"
    request = started(ctx, to)
    assert request.title == "Stock levels"
    assert request.source_text == "Stock levels\nPlease"
  end

  test "from a spec with a pipeline the type starts as a change to a flow", ctx do
    %{spec: spec} = spec!(ctx)
    picked = &"#request-type-#{&1}[aria-checked=true]"

    {:ok, view, _html} = live(ctx.conn, "/requests/new?spec=#{spec.id}")
    assert has_element?(view, picked.("new-integration"))

    pipeline = PipelineFactory.insert_pipeline(%{tenant_id: ctx.tenant.id, name: "Quotes"})
    {:ok, _} = Library.link(ctx.tenant.id, SystemActor.new(), spec.id, :pipeline, pipeline.id)

    {:ok, view, _html} = live(ctx.conn, "/requests/new?spec=#{spec.id}")
    assert has_element?(view, picked.("flow-change"))
  end

  test "a name that is no spec's is refused with a sentence, and nothing starts", ctx do
    spec!(ctx)
    {:ok, view, _html} = live(ctx.conn, "/requests/new")

    view
    |> form("#request-start-form", %{text: "Something", spec: "Purchase orders"})
    |> render_submit()

    assert has_element?(view, "#request-start-error", "There is no spec named Purchase orders")
    assert {:ok, []} = Submissions.list(ctx.tenant.id, ctx.admin)
  end

  test "a system named in the link is added to the spec's systems", ctx do
    %{spec: spec, erp: erp} = spec!(ctx)
    {:ok, shop} = Systems.create(ctx.tenant.id, SystemActor.new(), %{key: "shop", name: "Shop"})
    {:ok, view, _html} = live(ctx.conn, "/requests/new?spec=#{spec.id}&system=#{shop.id}")

    assert {:error, {:live_redirect, %{to: to}}} =
             view |> element("#request-empty") |> render_click()

    assert started(ctx, to).systems == [
             %{"id" => erp.id, "role" => "receives"},
             %{"id" => shop.id, "role" => "other"}
           ]
  end
end
