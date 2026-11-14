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

    {:ok, view, _html} = live(conn, "/pipelines/#{pipeline.id}/edit")

    assert has_element?(view, "[data-configured-by]", "Set by Configuration steps")

    assert has_element?(
             view,
             "[data-configured-key='status'] a[href='/pipelines/#{other.id}/edit']",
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
  end

  test "a step no Configuration step sets anything for shows no list", %{
    conn: conn,
    tenant: tenant
  } do
    pipeline =
      create_pipeline(tenant, "Plain", "plain.example.com", [
        %{"id" => "fails", "plugin" => "fail", "settings" => %{"status" => 500}}
      ])

    {:ok, view, _html} = live(conn, "/pipelines/#{pipeline.id}/edit")
    refute has_element?(view, "[data-configured-by]")
  end
end
