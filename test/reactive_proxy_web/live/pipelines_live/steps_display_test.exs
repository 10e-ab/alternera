defmodule ReactiveProxyWeb.PipelinesLive.StepsDisplayTest do
  @moduledoc """
  The pipeline list shows each pipeline's steps by plugin name, in order,
  with the plugin's one-line description as the title; a stored step whose
  plugin is not licensed says it is not applied. The expanded details list
  each step's settings.
  """

  use ReactiveProxyWeb.ConnCase, async: true
  import Phoenix.LiveViewTest
  import ReactiveProxy.TestHelpers
  import ReactiveProxy.PipelineFactory

  alias ReactiveProxy.Licensing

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
        name: "Stepped pipeline",
        host_pattern: "steps.example.com",
        priority: 10,
        steps: [
          %{
            "plugin" => "rewrite",
            "settings" => %{
              "direction" => "request",
              "rewrites" => [%{"type" => "rewrite", "new_path" => "/v2"}]
            }
          },
          %{
            "plugin" => "configuration",
            "settings" => %{"retry_policy" => "safe", "timeout_ms" => 3000}
          }
        ]
      })

    {:ok, conn: log_in_user(conn, user), pipeline: pipeline}
  end

  test "each row names its steps in order with their descriptions", %{conn: conn} do
    {:ok, view, _html} = live(conn, "/pipelines?pipelines_view=table")

    names =
      view
      |> render()
      |> LazyHTML.from_fragment()
      |> LazyHTML.query("[data-pipeline-steps] > *")
      |> Enum.map(&LazyHTML.text/1)
      |> Enum.map(&String.trim/1)

    assert names == ["Rewrite", "Configuration"]

    assert has_element?(
             view,
             "[data-pipeline-steps] [title='Rewrite (request): 1 rewrite']"
           )

    assert has_element?(
             view,
             "[data-pipeline-steps] [title='retry_policy safe, timeout_ms 3000']"
           )
  end

  test "the expanded details list each step's settings", %{conn: conn, pipeline: pipeline} do
    {:ok, view, _html} = live(conn, "/pipelines?pipelines_view=table")
    render_click(view, "toggle_expand", %{"id" => pipeline.id})
    html = render(view)

    assert html =~ "Step 1: Rewrite"
    assert html =~ "/v2"
    assert html =~ "Step 2: Configuration"
    assert html =~ "3000"
  end

  test "unlicensed: a Configuration step is named as not applied", %{conn: conn} do
    Licensing.put_test_override(:features, %{configuration_plugin: false})

    try do
      {:ok, view, _html} = live(conn, "/pipelines?pipelines_view=table")

      assert has_element?(view, "[data-pipeline-steps]", "Configuration (not licensed)")
      assert has_element?(view, "[data-pipeline-steps]", "Rewrite")
    after
      Licensing.delete_test_override(:features)
    end
  end
end
