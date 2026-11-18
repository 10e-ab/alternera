defmodule AlterneraProxyWeb.PipelinesLive.EditorConfiguredByTest do
  @moduledoc """
  Under a step's editor, the Configuration steps of the tenant that set its
  plugin's settings (`Pipelines.ConfiguredBy`, `PipelinesLive.ConfiguredByList`).
  """

  use AlterneraProxyWeb.ConnCase, async: true
  alias AlterneraProxy.PipelineFactory
  import Phoenix.LiveViewTest
  import AlterneraProxy.TestHelpers

  alias AlterneraProxy.Pipelines.Pipeline

  setup %{conn: conn} do
    tenant = create_tenant(%{name: "Configured By Tenant #{System.unique_integer([:positive])}"})

    user =
      create_user(%{
        email: "configured_by_#{System.unique_integer([:positive])}@example.com",
        password: "Password123!",
        password_confirmation: "Password123!",
        current_tenant_id: tenant.id
      })

    {:ok, conn: log_in_user(conn, user), tenant: tenant}
  end

  defp create_pipeline(tenant, name, host, steps, attrs \\ %{}) do
    Pipeline
    |> Ash.Changeset.for_create(
      :create,
      PipelineFactory.to_flow(
        Map.merge(
          %{
            tenant_id: tenant.id,
            name: name,
            host_pattern: host,
            priority: 50,
            on_receive: steps
          },
          attrs
        )
      ),
      authorize?: false,
      tenant: tenant.id
    )
    |> Ash.create!(tenant: tenant.id)
  end

  defp config(id, plugins),
    do: %{"id" => id, "plugin" => "configuration", "settings" => %{"plugins" => plugins}}

  test "a step lists the Configuration steps that set its plugin's settings", %{
    conn: conn,
    tenant: tenant
  } do
    other =
      create_pipeline(
        tenant,
        "API defaults",
        "api.example.com",
        [config("api-config", %{"fail" => %{"status" => 503}})],
        %{conditions: [%{"type" => "path", "operator" => "starts_with", "value" => "/admin"}]}
      )

    create_pipeline(
      tenant,
      "Switched off",
      "off.example.com",
      [config("off-config", %{"fail" => %{"message" => "never"}})],
      %{enabled: false}
    )

    pipeline =
      create_pipeline(tenant, "Edited", "edited.example.com", [
        config("own-config", %{"fail" => %{"message" => "teapot"}}),
        %{"id" => "fails", "plugin" => "fail", "settings" => %{"status" => 500}},
        config("late-config", %{"fail" => %{"status" => 429}})
      ])

    {:ok, view, _html} = live(conn, "/pipelines/#{pipeline.id}/flow?pipeline_layout=parallel")

    assert has_element?(view, "[data-configured-by]", "Set by Configuration steps")

    assert has_element?(
             view,
             "[data-configured-key='status'] a[href='/pipelines/#{other.id}/flow']",
             "API defaults"
           )

    assert has_element?(view, "[data-configured-key='status']", "api.example.com")
    assert has_element?(view, "[data-configured-key='status']", "when path starts_with /admin")
    assert has_element?(view, "[data-configured-key='status']", "This step sets its own value")
    assert has_element?(view, "[data-configured-key='message']", "This pipeline")
    assert has_element?(view, "[data-configured-key='message']", "own-config")
    refute has_element?(view, "[data-configured-key='message']", "Switched off")
    # A Configuration step after the step never fills it.
    refute has_element?(view, "[data-configured-by]", "late-config")
    refute has_element?(view, "[data-configured-key='message']", "This step sets its own value")

    # The step sets its own status, which wins: no hover on that field; the
    # empty message keeps its own.
    assert has_element?(view, "input[id$='-status']:not([title])")
    assert has_element?(view, "[id$='-message'][title*='teapot: This pipeline']")
  end

  test "a field left to a Configuration step names its effective value, with where on hover", %{
    conn: conn,
    tenant: tenant
  } do
    create_pipeline(
      tenant,
      "API defaults",
      "api.example.com",
      [config("api-config", %{"fail" => %{"status" => 503}})]
    )

    pipeline =
      create_pipeline(tenant, "Edited", "edited.example.com", [
        config("own-config", %{"fail" => %{"message" => "teapot"}}),
        %{"id" => "fails", "plugin" => "fail", "settings" => %{}}
      ])

    {:ok, view, _html} = live(conn, "/pipelines/#{pipeline.id}/flow?pipeline_layout=parallel")

    # Another pipeline's step depends on the request: the value, else unset.
    assert has_element?(
             view,
             "[id$='-status'][placeholder='From Configuration (503, else not set)']" <>
               "[title*='503: API defaults · api.example.com · step api-config']"
           )

    # This pipeline's own step at the top of Before always runs first.
    assert has_element?(
             view,
             "[id$='-message'][placeholder='From Configuration (teapot)']" <>
               "[title*='teapot: This pipeline · step own-config']"
           )
  end

  test "a step in Before lists no Configuration step of a pipeline after it in the cascade", %{
    conn: conn,
    tenant: tenant
  } do
    create_pipeline(
      tenant,
      "Inner",
      "nest.example.com",
      [config("inner-config", %{"fail" => %{"message" => "inner says no"}})],
      %{priority: 60}
    )

    create_pipeline(
      tenant,
      "Outer",
      "nest.example.com",
      [config("outer-config", %{"fail" => %{"status" => 503}})],
      %{priority: 40}
    )

    pipeline =
      create_pipeline(
        tenant,
        "Middle",
        "nest.example.com",
        [%{"id" => "early", "plugin" => "fail", "settings" => %{}}],
        %{
          priority: 50,
          on_send: [%{"id" => "late", "plugin" => "fail", "settings" => %{}}]
        }
      )

    {:ok, view, _html} = live(conn, "/pipelines/#{pipeline.id}/flow?pipeline_layout=parallel")

    early = "#pipeline-step-before-0-configured-by"
    late = "#pipeline-step-after-0-configured-by"

    assert has_element?(view, early <> " [data-configured-key='status']", "outer-config")
    # Inner runs its Before only after Middle's Before is done.
    refute has_element?(view, early, "inner-config")
    # By After, both have run.
    assert has_element?(view, late <> " [data-configured-key='status']", "outer-config")
    assert has_element?(view, late <> " [data-configured-key='message']", "inner-config")
  end

  test "the cut follows the draft's priority and a body step before the step", %{
    conn: conn,
    tenant: tenant
  } do
    create_pipeline(
      tenant,
      "Inner",
      "nest.example.com",
      [config("inner-config", %{"fail" => %{"message" => "inner says no"}})],
      %{priority: 60}
    )

    pipeline =
      create_pipeline(
        tenant,
        "Middle",
        "nest.example.com",
        [
          %{"id" => "early", "plugin" => "fail", "settings" => %{}},
          %{
            "id" => "reads",
            "plugin" => "script",
            "settings" => %{"language" => "lua", "source" => "return body"}
          },
          %{"id" => "on-body", "plugin" => "fail", "settings" => %{}}
        ],
        %{priority: 50}
      )

    {:ok, view, _html} = live(conn, "/pipelines/#{pipeline.id}/flow?pipeline_layout=parallel")

    early = "#pipeline-step-before-0-configured-by"
    on_body = "#pipeline-step-before-2-configured-by"

    refute has_element?(view, early, "inner-config")
    # After a step on the request body, Before runs in the body phase,
    # once every request head is done.
    assert has_element?(view, on_body <> " [data-configured-key='message']", "inner-config")

    # Moved after Inner in the draft, the step on the head sees it too.
    view
    |> form("#pipeline-editor-form", %{"pipeline" => %{"priority" => "70"}})
    |> render_change()

    assert has_element?(view, early <> " [data-configured-key='message']", "inner-config")
  end

  test "a step no Configuration step sets anything for shows no list", %{
    conn: conn,
    tenant: tenant
  } do
    pipeline =
      create_pipeline(tenant, "Plain", "plain.example.com", [
        %{"id" => "fails", "plugin" => "fail", "settings" => %{"status" => 500}}
      ])

    {:ok, view, _html} = live(conn, "/pipelines/#{pipeline.id}/flow?pipeline_layout=parallel")
    refute has_element?(view, "[data-configured-by]")
  end
end
