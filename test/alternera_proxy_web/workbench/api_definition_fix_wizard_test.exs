defmodule AlterneraProxyWeb.Workbench.ApiDefinitionFixWizardTest do
  @moduledoc """
  The Fix drifts wizard of an API definition's Drift sub-tab
  (`Workbench.ApiDefinitionFixWizard` in `Workbench.ApiDefinitionItem`):
  the button with the count of fixable facts, for writers only and
  disabled over unsaved edits; a fix chosen per fact, the changes checked
  and shown, and applied to the definition or to the pipeline; Cancel
  back to the report.
  """

  use AlterneraProxyWeb.ConnCase, async: true
  import Phoenix.LiveViewTest
  import AlterneraProxy.TestHelpers
  import AlterneraProxy.LogLevelHelpers, only: [raise_module_level: 2]

  alias AlterneraProxy.Pipelines.ApiDefinition
  alias AlterneraProxy.Pipelines.Pipeline
  alias AlterneraProxyWeb.Workbench.ApiDefinitionItem
  alias AlterneraProxyWeb.WorkbenchLive

  @host "shop.example.com"
  @wizard "#p0-api-definition-fix"

  setup %{conn: conn} do
    set_feature_flag(:workbench_enabled, true)
    raise_module_level(WorkbenchLive, :info)

    tenant = create_tenant()
    user = create_user(%{current_tenant_id: tenant.id})

    # The name drifts (Read order against getOrder), and the summary: the
    # pipeline has no description.
    pipeline =
      Pipeline
      |> Ash.Changeset.for_create(
        :create,
        %{
          tenant_id: tenant.id,
          name: "Read order",
          host_pattern: @host,
          priority: 100,
          conditions: [
            %{"type" => "method", "operator" => "equals", "value" => "GET"},
            %{"type" => "path", "operator" => "template", "pattern" => "/orders/{id}"}
          ],
          implementation: [%{"id" => "upstream", "type" => "upstream"}]
        },
        tenant: tenant.id,
        actor: user
      )
      |> Ash.create!(tenant: tenant.id)

    {:ok, definition} =
      ApiDefinition.create(
        %{
          tenant_id: tenant.id,
          name: "Shop",
          namespace: "shop",
          hosts: [@host],
          source: """
          openapi: 3.1.0
          info: {title: Shop, version: "1"}
          paths:
            /orders/{id}:
              get:
                operationId: getOrder
                summary: Reads one order
                parameters:
                  - {name: id, in: path, required: true}
                responses:
                  "200": {description: ok}
          """
        },
        actor: user,
        tenant: tenant.id
      )

    {:ok,
     conn: log_in_user(conn, user),
     tenant: tenant,
     user: user,
     pipeline: pipeline,
     definition: definition}
  end

  defp mount_workbench(conn, key) do
    {:ok, view, _html} = live_isolated(conn, WorkbenchLive, session: %{})
    render_hook(view, "init", %{"url" => "http://localhost/pipelines", "stored" => nil})
    render_hook(view, "open", %{"item" => key})
    view
  end

  defp open_tab(ctx),
    do: mount_workbench(ctx.conn, ApiDefinitionItem.key(ctx.tenant.id, ctx.definition.id))

  defp choose(view, fact, label) do
    view
    |> element("#{@wizard}-step [data-fact=#{fact}] button[role=radio]", label)
    |> render_click()
  end

  defp review(view) do
    view |> element("#{@wizard}-review") |> render_click()
    render_async(view)
  end

  defp apply_fixes(view) do
    view |> element("#{@wizard}-apply") |> render_click()
    render_async(view)
  end

  defp stored_definition(ctx),
    do: Ash.get!(ApiDefinition, ctx.definition.id, tenant: ctx.tenant.id, authorize?: false)

  defp stored_pipeline(ctx),
    do: Ash.get!(Pipeline, ctx.pipeline.id, tenant: ctx.tenant.id, authorize?: false)

  test "Fix drifts shows the fixable count, and is disabled over unsaved edits", ctx do
    view = open_tab(ctx)

    assert has_element?(view, "#p0-api-definition-fix-open", "Fix drifts (2)")
    refute has_element?(view, "#p0-api-definition-fix-open[disabled]")

    view |> element("#p0-api-definition-tabs button[phx-value-tab=document]") |> render_click()

    view
    |> form("#p0-api-definition-document-form", %{"document" => "openapi: 3.1.0\n"})
    |> render_change()

    view |> element("#p0-api-definition-tabs button[phx-value-tab=drift]") |> render_click()
    assert has_element?(view, "#p0-api-definition-fix-open[disabled]")
  end

  test "a reader gets no Fix drifts", ctx do
    reader = create_user()
    create_membership(reader, ctx.tenant, "log_viewer")

    view =
      mount_workbench(
        log_in_user(build_conn(), reader),
        ApiDefinitionItem.key(ctx.tenant.id, ctx.definition.id)
      )

    assert has_element?(view, "#p0-api-definition-drift-summary")
    refute has_element?(view, "#p0-api-definition-fix-open")
  end

  test "the name fixed in the definition: reviewed with its diff, then applied", ctx do
    view = open_tab(ctx)
    view |> element("#p0-api-definition-fix-open") |> render_click()

    # The wizard takes the report's place.
    assert has_element?(view, "#{@wizard}-position", "Operation 1 of 1")
    refute has_element?(view, "#p0-api-definition-filter")
    assert has_element?(view, ~s(#{@wizard}-step[data-operation="GET /orders/{id}"]))

    # The suggested sides start chosen: the name to the definition.
    assert has_element?(
             view,
             "#{@wizard}-step [data-fact=name] button[aria-checked=true]",
             "Change the definition"
           )

    choose(view, "name", "Change the definition")
    choose(view, "summary", "Leave it")
    assert has_element?(view, "#{@wizard}-review", "Review 1 change")

    review(view)
    assert has_element?(view, "#{@wizard}-summary")
    assert has_element?(view, "#{@wizard}-definition-diff", "operationId: Read order")
    # The unchanged lines around the change come with it, numbered.
    assert has_element?(
             view,
             "#{@wizard}-definition-diff [data-diff-line=equal]",
             "summary: Reads one order"
           )

    refute has_element?(view, "#{@wizard}-pipeline-diff-0")

    apply_fixes(view)
    assert has_element?(view, "#{@wizard}-applied", "1 fix applied")

    document = stored_definition(ctx).document
    assert document["paths"]["/orders/{id}"]["get"]["operationId"] == "Read order"
    assert stored_pipeline(ctx).description == nil

    # Close: the report read again, the name in step now.
    view |> element("#{@wizard}-close") |> render_click()
    refute has_element?(view, @wizard)
    assert has_element?(view, "#p0-api-definition-fix-open", "Fix drifts (1)")
  end

  test "the summary fixed in the pipeline: its description saved", ctx do
    view = open_tab(ctx)
    view |> element("#p0-api-definition-fix-open") |> render_click()

    choose(view, "name", "Leave it")
    choose(view, "summary", "Change the pipeline")

    review(view)
    assert has_element?(view, "#{@wizard}-pipeline-diff-0", "Reads one order")
    assert has_element?(view, "#{@wizard}-pipeline-diff-0 [data-diff-line=equal]")
    refute has_element?(view, "#{@wizard}-definition-diff")

    apply_fixes(view)
    assert has_element?(view, "#{@wizard}-applied", "1 fix applied")

    assert stored_pipeline(ctx).description == "Reads one order"

    assert stored_definition(ctx).document["paths"]["/orders/{id}"]["get"]["operationId"] ==
             "getOrder"
  end

  test "what a fix leaves to be done by hand is set apart, and again in the summary",
       ctx do
    # The endpoint answers 410 with a JSON body the definition lacks: the
    # fix writes the status and its content type, but no schema.
    ctx.pipeline
    |> Ash.Changeset.for_update(
      :update,
      %{
        before: [
          %{
            "id" => "gone",
            "plugin" => "respond",
            "settings" => %{"status" => 410, "body" => "{}", "content_type" => "application/json"}
          }
        ]
      },
      actor: ctx.user,
      tenant: ctx.tenant.id
    )
    |> Ash.update!(tenant: ctx.tenant.id)

    view = open_tab(ctx)
    view |> element("#p0-api-definition-fix-open") |> render_click()

    assert has_element?(
             view,
             "#{@wizard}-step [data-fact=answers] [id$=-definition-manual]",
             "Add a schema to the content"
           )

    review(view)
    assert has_element?(view, "#{@wizard}-summary", "Not done by this fix")

    # The assistant is asked to do it after Apply, the operation named.
    assert ask_text(view, "#{@wizard}-summary .alternera-ask-assistant") =~
             ~r/API definition Shop, GET \/orders\/\{id\}: .*Add a schema to the content/
  end

  test "a fact the wizard cannot fix says so and offers to ask the assistant", ctx do
    # The path parameter's name differs from the pipeline's: no fix.
    {:ok, _definition} =
      ApiDefinition.update(
        ctx.definition,
        %{
          source: """
          openapi: 3.1.0
          info: {title: Shop, version: "1"}
          paths:
            /orders/{order_id}:
              get:
                operationId: getOrder
                summary: Reads one order
                parameters:
                  - {name: order_id, in: path, required: true}
                responses:
                  "200": {description: ok}
          """
        },
        actor: ctx.user,
        tenant: ctx.tenant.id
      )

    view = open_tab(ctx)
    view |> element("#p0-api-definition-fix-open") |> render_click()

    assert has_element?(view, "#{@wizard}-step [data-fact=path_params]", "Not fixed here")

    assert ask_text(view, "#{@wizard}-step [data-fact=path_params] .alternera-ask-assistant") =~
             ~r/API definition Shop, GET \/orders\/\{order_id\}: the Path parameters fact drifts against pipeline Read order/
  end

  # The question an Ask the assistant button puts in the box: its
  # `alternera:ask-assistant` detail.
  defp ask_text(view, selector) do
    [click] =
      view
      |> render()
      |> LazyHTML.from_fragment()
      |> LazyHTML.query(selector)
      |> LazyHTML.attribute("phx-click")

    [["dispatch", %{"event" => "alternera:ask-assistant", "detail" => %{"text" => text}}]] =
      Jason.decode!(click)

    text
  end

  test "nothing chosen reviews to a summary without Apply", ctx do
    view = open_tab(ctx)
    view |> element("#p0-api-definition-fix-open") |> render_click()

    choose(view, "name", "Leave it")
    choose(view, "summary", "Leave it")
    refute has_element?(view, "#{@wizard}-next")
    view |> element("#{@wizard}-review") |> render_click()

    assert has_element?(view, "#{@wizard}-nothing")
    refute has_element?(view, "#{@wizard}-apply")

    view |> element("#{@wizard}-back") |> render_click()
    assert has_element?(view, "#{@wizard}-step")
  end

  test "Cancel returns to the report", ctx do
    view = open_tab(ctx)
    view |> element("#p0-api-definition-fix-open") |> render_click()
    assert has_element?(view, @wizard)

    view |> element("#{@wizard}-cancel") |> render_click()
    refute has_element?(view, @wizard)
    assert has_element?(view, "#p0-api-definition-filter")
    assert has_element?(view, "#p0-api-definition-fix-open", "Fix drifts (2)")
  end
end
