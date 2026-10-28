defmodule AlterneraProxyWeb.PipelinesLive.PipelineDetailsMaskingTest do
  @moduledoc """
  Credential-looking condition values must be masked in the expanded
  pipeline-details panel — for query-param conditions just like header ones.
  """

  use AlterneraProxyWeb.ConnCase, async: true
  import Phoenix.LiveViewTest
  import AlterneraProxy.TestHelpers
  import AlterneraProxy.PipelineFactory

  setup %{conn: conn} do
    tenant = create_tenant(%{name: "T#{System.unique_integer([:positive])}"})

    user =
      create_user(%{
        email: "u#{System.unique_integer([:positive])}@example.com",
        password: "Password123!",
        password_confirmation: "Password123!",
        current_tenant_id: tenant.id,
        role: :tenant_admin
      })

    pipeline =
      insert_pipeline(%{
        tenant_id: tenant.id,
        name: "Masked pipeline",
        host_pattern: "mask.example.com",
        priority: 10,
        conditions: [
          %{
            "type" => "query_param",
            "name" => "api_key",
            "operator" => "=",
            "value" => "querysecret123"
          },
          %{
            "type" => "header",
            "field" => "authorization",
            "operator" => "=",
            "value" => "headersecret456"
          },
          %{"type" => "query_param", "name" => "page", "operator" => "=", "value" => "2"}
        ]
      })

    {:ok, conn: log_in_user(conn, user), pipeline: pipeline}
  end

  test "sensitive query-param and header condition values are masked", %{
    conn: conn,
    pipeline: pipeline
  } do
    {:ok, view, _html} = live(conn, "/pipelines?pipelines_view=table")

    render_click(view, "toggle_expand", %{"id" => pipeline.id})
    html = render(view)

    assert html =~ "api_key"
    assert html =~ "•••"
    refute html =~ "querysecret123"
    refute html =~ "headersecret456"

    # Non-sensitive query params stay readable
    assert html =~ "page = 2"
  end
end
