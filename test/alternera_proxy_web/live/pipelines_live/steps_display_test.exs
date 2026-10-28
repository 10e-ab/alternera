defmodule AlterneraProxyWeb.PipelinesLive.StepsDisplayTest do
  @moduledoc """
  The pipeline list shows each pipeline's steps by step id and plugin name,
  in order, with the plugin's one-line description (and the step's own
  description) as the title; a stored step whose plugin is not licensed
  says it is not applied. The expanded details list each step's settings,
  under its description.
  """

  use AlterneraProxyWeb.ConnCase, async: true
  import Phoenix.LiveViewTest
  import AlterneraProxy.TestHelpers
  import AlterneraProxy.PipelineFactory
  import Ecto.Query

  alias AlterneraProxy.Licensing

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
            "description" => "Slow upstream",
            "settings" => %{"retry_policy" => "safe", "timeout_ms" => 3000}
          }
        ]
      })

    {:ok, conn: log_in_user(conn, user), pipeline: pipeline, tenant: tenant}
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

    # The row names Implementation's Upstream pivot as a step too.
    assert names == [
             "rewrite-1 · Rewrite",
             "configuration-1 · Configuration",
             "upstream · Upstream"
           ]

    assert has_element?(
             view,
             "[data-pipeline-steps] [title='Rewrite (request): 1 rewrite']"
           )

    titles =
      view
      |> render()
      |> LazyHTML.from_fragment()
      |> LazyHTML.query("[data-pipeline-steps] > *")
      |> LazyHTML.attribute("title")

    assert "retry_policy safe, timeout_ms 3000\nSlow upstream" in titles
  end

  test "the expanded details list each step's settings", %{conn: conn, pipeline: pipeline} do
    {:ok, view, _html} = live(conn, "/pipelines?pipelines_view=table")
    render_click(view, "toggle_expand", %{"id" => pipeline.id})
    html = render(view)

    assert html =~ "Before · rewrite-1 · Rewrite"
    assert html =~ "/v2"
    assert html =~ "Before · configuration-1 · Configuration"
    assert html =~ "3000"

    assert view |> element("#pipeline-#{pipeline.id}-step-before-1-description") |> render() =~
             "Slow upstream"

    refute has_element?(view, "#pipeline-#{pipeline.id}-step-before-0-description")
  end

  # A list override reads as its entries; a stored pattern that no longer
  # compiles is named, not a crash. Written past the resource, which would
  # refuse it.
  test "the expanded details list a Configuration step's lists and unreadable patterns",
       %{conn: conn, tenant: tenant} do
    pipeline =
      insert_pipeline(%{
        tenant_id: tenant.id,
        name: "Redacting pipeline",
        host_pattern: "redact.example.com",
        priority: 20,
        steps: [%{"plugin" => "configuration", "settings" => %{"timeout_ms" => 3000}}]
      })

    {1, _} =
      from(p in "pipelines", where: p.id == type(^pipeline.id, :binary_id))
      |> AlterneraProxy.Repo.update_all(
        set: [
          before: [
            %{
              "id" => "configuration-1",
              "plugin" => "configuration",
              "settings" => %{
                "redact_headers" => ["x-api-key", "x-token"],
                "redact_response_body" => ["(unclosed"]
              }
            }
          ],
          implementation: [%{"id" => "upstream", "plugin" => "upstream"}]
        ]
      )

    {:ok, view, _html} = live(conn, "/pipelines?pipelines_view=table")
    render_click(view, "toggle_expand", %{"id" => pipeline.id})
    html = render(view)

    assert html =~ "x-api-key, x-token"
    assert html =~ "redact_response_body"
    assert html =~ "missing closing parenthesis"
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

  test "a disabled step is grey and says so, in the row and the details",
       %{conn: conn, pipeline: pipeline} do
    disabled =
      insert_pipeline(%{
        tenant_id: pipeline.tenant_id,
        name: "Half off",
        host_pattern: "off.example.com",
        priority: 20,
        steps: [
          %{
            "id" => "off",
            "plugin" => "rewrite",
            "enabled" => false,
            "settings" => %{
              "direction" => "request",
              "rewrites" => [%{"type" => "rewrite", "new_path" => "/v3"}]
            }
          }
        ]
      })

    {:ok, view, _html} = live(conn, "/pipelines?pipelines_view=table")

    assert has_element?(view, "[data-pipeline-steps]", "off · Rewrite (disabled)")
    refute has_element?(view, "[data-pipeline-steps]", "rewrite-1 · Rewrite (disabled)")

    render_click(view, "toggle_expand", %{"id" => disabled.id})

    assert view
           |> element("#pipeline-#{disabled.id}-step-before-0[data-disabled='true']")
           |> render() =~
             "Before · off · Rewrite (disabled)"
  end

  test "the expanded details list a Map step's fields", %{conn: conn, tenant: tenant} do
    mapped =
      insert_pipeline(%{
        tenant_id: tenant.id,
        name: "Mapped pipeline",
        host_pattern: "map.example.com",
        priority: 20,
        steps: [
          %{
            "plugin" => "map",
            "settings" => %{
              "direction" => "response",
              "each" => "resultSet1",
              "fields" => [
                %{"to" => "company_code", "from" => "CompanyCode"},
                %{"to" => "source", "value" => ~s("erp")},
                %{"to" => "api_password", "value" => ~s("hunter2")}
              ]
            }
          }
        ]
      })

    {:ok, view, _html} = live(conn, "/pipelines?pipelines_view=table")
    render_click(view, "toggle_expand", %{"id" => mapped.id})
    html = render(view)

    assert html =~ "After · map-1 · Map"
    assert html =~ "Response: each of resultSet1 → 3 fields"
    assert html =~ "company_code ← CompanyCode"
    assert html =~ "source = &quot;erp&quot;"
    refute html =~ "hunter2"
  end
end
