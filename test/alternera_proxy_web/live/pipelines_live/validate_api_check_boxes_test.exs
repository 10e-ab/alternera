defmodule AlterneraProxyWeb.PipelinesLive.ValidateApiCheckBoxesTest do
  # The Validate API step's Check boxes in the flow, ticked off and on again.
  #
  # async: false — the flow's edits run an editing session registered by key.
  use AlterneraProxyWeb.ConnCase, async: false
  import Phoenix.LiveViewTest
  import AlterneraProxy.TestHelpers

  alias AlterneraProxy.Editing.{Session, Sessions}
  alias AlterneraProxy.Pipelines.ApiDefinition
  alias AlterneraProxy.Pipelines.Pipeline

  setup %{conn: conn} do
    tenant = create_tenant()

    user =
      create_user(%{
        email: "va-check-#{System.unique_integer([:positive])}@example.com",
        current_tenant_id: tenant.id,
        role: :tenant_admin
      })

    {:ok, _definition} =
      ApiDefinition.create(
        %{
          tenant_id: tenant.id,
          name: "Shop",
          namespace: "shop",
          hosts: ["va-check.example.com"],
          base_path: "/v1",
          document: %{
            "openapi" => "3.1.0",
            "info" => %{"title" => "Shop", "version" => "1"},
            "paths" => %{}
          }
        },
        actor: user,
        tenant: tenant.id
      )

    pipeline =
      Pipeline
      |> Ash.Changeset.for_create(
        :create,
        %{
          tenant_id: tenant.id,
          name: "Check boxes",
          host_pattern: "va-check.example.com",
          priority: 50,
          before: [
            %{
              "id" => "check",
              "plugin" => "validate_api",
              "settings" => %{"api_definition" => "Shop", "cookies" => false}
            }
          ],
          implementation: [%{"id" => "upstream", "type" => "upstream"}]
        },
        authorize?: false,
        tenant: tenant.id
      )
      |> Ash.create!(tenant: tenant.id)

    key = Sessions.key(tenant.id, :pipeline, pipeline.id)

    on_exit(fn ->
      if pid = Sessions.lookup(key),
        do: DynamicSupervisor.terminate_child(AlterneraProxy.Editing.SessionSupervisor, pid)
    end)

    {:ok, conn: log_in_user(conn, user), pipeline: pipeline, key: key}
  end

  # A browser's click on a checkbox sends the input's `value` too.
  @browser_value %{"value" => "on"}

  test "ticking Cookies back on takes cookies: false out of the draft", ctx do
    {:ok, view, _html} = live(ctx.conn, ~p"/pipelines/#{ctx.pipeline}/flow?edit=true")
    render_hook(view, "select_node", %{"path" => "before/0"})

    view
    |> element("#pipeline-flow-step-editor [id$='-check-cookies']")
    |> render_click(@browser_value)

    %{document: document} = ctx.key |> Sessions.lookup() |> Session.snapshot()
    refute Map.has_key?(hd(document["before"])["settings"], "cookies")
  end

  test "unticking Body puts body: false in the draft", ctx do
    {:ok, view, _html} = live(ctx.conn, ~p"/pipelines/#{ctx.pipeline}/flow?edit=true")
    render_hook(view, "select_node", %{"path" => "before/0"})

    view
    |> element("#pipeline-flow-step-editor [id$='-check-body']")
    |> render_click(@browser_value)

    %{document: document} = ctx.key |> Sessions.lookup() |> Session.snapshot()
    assert hd(document["before"])["settings"]["body"] == false
  end
end
