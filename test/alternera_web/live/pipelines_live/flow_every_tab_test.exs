defmodule AlterneraWeb.PipelinesLive.FlowEveryTabTest do
  @moduledoc """
  Every tab of the flow's menu opens, from every other one, whatever is
  drawn around the flow: the pipelines that call it, that it calls and that
  wrap it (each a link that knows the tab it is on), and on a request's
  draft. The tabs are read from the menu, so a new one is walked too.
  """

  use AlterneraWeb.ConnCase, async: true

  import Phoenix.LiveViewTest
  import Alternera.TestHelpers

  alias Alternera.Editing.Sessions
  alias Alternera.Intakes.Drafts
  alias Alternera.Intakes.Submissions
  alias Alternera.Intakes.Types
  alias Alternera.MaskingFixtures
  alias Alternera.Pipelines.Pipeline

  @respond %{"id" => "answer", "plugin" => "respond", "settings" => %{"status" => 200}}

  setup %{conn: conn} do
    tenant = create_tenant(%{name: "T#{System.unique_integer([:positive])}"})
    admin = MaskingFixtures.member(tenant, "tenant_admin")
    host = "tabs-#{tenant.id}.example.com"
    part = insert!(tenant, host, "part", %{private: true})

    insert!(tenant, host, "platform", %{
      priority: 50,
      implementation: [%{"id" => "next", "type" => "continue"}]
    })

    orders = insert!(tenant, host, "orders", %{implementation: [call(part)]})

    {:ok,
     conn: log_in_user(conn, admin), tenant: tenant, admin: admin, part: part, orders: orders}
  end

  defp insert!(tenant, host, name, attrs) do
    attrs =
      Map.merge(
        %{
          tenant_id: tenant.id,
          name: "#{name} #{System.unique_integer([:positive])}",
          host_pattern: host,
          priority: 100,
          implementation: [@respond]
        },
        attrs
      )

    Pipeline
    |> Ash.Changeset.for_create(:create, attrs, authorize?: false, tenant: tenant.id)
    |> Ash.create!()
  end

  defp call(callee),
    do: %{"id" => "get-part", "plugin" => "call", "settings" => %{"pipeline_id" => callee.id}}

  defp stop_session(tenant, kind, id) do
    on_exit(fn ->
      if pid = Sessions.lookup(Sessions.key(tenant.id, kind, id)),
        do: DynamicSupervisor.terminate_child(Alternera.Editing.SessionSupervisor, pid)
    end)
  end

  @tab "#pipeline-flow-mode button[phx-click=details_tab]"

  # Each enabled tab from each other one. Answers the tabs walked.
  defp walk(view) do
    tabs =
      view
      |> render()
      |> LazyHTML.from_fragment()
      |> LazyHTML.query("#{@tab}:not([disabled])")
      |> LazyHTML.attribute("phx-value-tab")

    for from <- tabs, to <- tabs, tab <- [from, to] do
      view |> element("#{@tab}[phx-value-tab=#{tab}]") |> render_click()
      assert has_element?(view, "#{@tab}[phx-value-tab=#{tab}][aria-current=page]")
    end

    tabs
  end

  test "of a pipeline that is wrapped and calls another", ctx do
    stop_session(ctx.tenant, :pipeline, ctx.orders.id)
    {:ok, view, _html} = live(ctx.conn, ~p"/pipelines/#{ctx.orders}/flow")
    assert has_element?(view, "[id$=wrapped-by] a")

    assert walk(view) == ~w(configuration tests alerts executions history)
  end

  test "of a private pipeline with a caller", ctx do
    stop_session(ctx.tenant, :pipeline, ctx.part.id)
    {:ok, view, _html} = live(ctx.conn, ~p"/pipelines/#{ctx.part}/flow")
    assert has_element?(view, "[id$=called-by] a")

    assert walk(view) == ~w(configuration tests alerts executions history)
  end

  test "of a request's draft", ctx do
    {:ok, type} =
      Types.create(ctx.tenant.id, ctx.admin, %{key: "request", name: "Request"}, [
        %{"key" => "purpose", "label" => "Purpose", "type" => "long_text"}
      ])

    {:ok, request} = Submissions.start(ctx.tenant.id, ctx.admin, type.id, "Retry", %{}, [])
    {:ok, _link} = Submissions.link(request, ctx.admin, :pipeline, ctx.orders.id)
    {:ok, request} = Submissions.get(ctx.tenant.id, ctx.admin, request.id)
    {:ok, draft} = Drafts.take(request, ctx.orders.id, ctx.admin)
    stop_session(ctx.tenant, :request_draft, draft.id)

    {:ok, view, _html} =
      live(ctx.conn, ~p"/pipelines/#{ctx.orders}/flow?request_draft=#{request.id}")

    assert has_element?(view, "[id$=wrapped-by] a")
    assert walk(view) == ~w(configuration tests alerts executions history)
  end
end
