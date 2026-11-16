defmodule AlterneraProxyWeb.PipelinesLive.EditorRateLimitTest do
  @moduledoc """
  The Rate limit step editor in the pipeline editor
  (`PipelinesLive.Plugins.RateLimitEditor`): its fields are saved as the
  plugin reads them, a blank Burst or Key is left out, and a value the
  plugin's `init/1` refuses shows its message on the step card.
  """

  use AlterneraProxyWeb.ConnCase, async: true
  import Phoenix.LiveViewTest
  import AlterneraProxy.TestHelpers

  alias AlterneraProxy.PipelineFactory
  alias AlterneraProxy.Pipelines.Flow
  alias AlterneraProxy.Pipelines.Pipeline

  setup %{conn: conn} do
    tenant = create_tenant(%{name: "Rate Limit Tenant #{System.unique_integer([:positive])}"})

    user =
      create_user(%{
        email: "rate_limit_#{System.unique_integer([:positive])}@example.com",
        password: "Password123!",
        password_confirmation: "Password123!",
        current_tenant_id: tenant.id
      })

    {:ok, conn: log_in_user(conn, user), tenant: tenant, pipeline: create_pipeline(tenant)}
  end

  defp create_pipeline(tenant) do
    Pipeline
    |> Ash.Changeset.for_create(
      :create,
      PipelineFactory.to_flow(%{
        tenant_id: tenant.id,
        name: "Limited #{System.unique_integer([:positive])}",
        host_pattern: "limited.example.com",
        priority: 50,
        on_receive: []
      }),
      authorize?: false,
      tenant: tenant.id
    )
    |> Ash.create!(tenant: tenant.id)
  end

  defp request_steps(pipeline, tenant) do
    Pipeline
    |> Ash.get!(pipeline.id, authorize?: false, tenant: tenant.id)
    |> Flow.split()
    |> Map.fetch!(:request)
  end

  defp add_step(view) do
    view
    |> element("#pipeline-add-step-before")
    |> render_change(%{
      "_target" => ["add_step", "before"],
      "add_step" => %{"before" => "rate_limit"}
    })
  end

  defp type_into(view, name, value) do
    view
    |> element("##{name}")
    |> render_change(%{"_target" => [name], name => value})
  end

  defp save(view, pipeline) do
    view
    |> form("#pipeline-editor-form", %{
      "pipeline" => %{
        "name" => pipeline.name,
        "host_pattern" => pipeline.host_pattern,
        "priority" => "50"
      }
    })
    |> render_submit()
  end

  @card "pipeline-step-before-0"

  test "renders its four fields", %{conn: conn, pipeline: pipeline} do
    {:ok, view, _html} = live(conn, "/pipelines/#{pipeline.id}/flow?pipeline_layout=parallel")
    add_step(view)

    assert has_element?(view, "##{@card} [data-step-editor='rate_limit']")

    for {suffix, label} <- [
          {"requests", "Requests"},
          {"per-seconds", "Per seconds"},
          {"burst", "Burst"},
          {"key", "Key"}
        ] do
      assert has_element?(view, "label[for='#{@card}-#{suffix}']", label)
    end

    assert has_element?(view, "##{@card}-requests[placeholder='From Configuration, e.g. 10']")
    assert has_element?(view, "##{@card}-burst[placeholder='From Configuration, else Requests']")

    assert has_element?(
             view,
             "##{@card}-key[placeholder='From Configuration, else ${caller.key}']"
           )
  end

  test "every field is saved as the plugin reads it", %{
    conn: conn,
    tenant: tenant,
    pipeline: pipeline
  } do
    {:ok, view, _html} = live(conn, "/pipelines/#{pipeline.id}/flow?pipeline_layout=parallel")
    add_step(view)

    type_into(view, "#{@card}-requests", "10")
    type_into(view, "#{@card}-per-seconds", "60")
    type_into(view, "#{@card}-burst", "20")
    type_into(view, "#{@card}-key", "${caller.key}")

    save(view, pipeline)

    assert [
             %{
               "plugin" => "rate_limit",
               "settings" => %{
                 "requests" => 10,
                 "per_seconds" => 60,
                 "burst" => 20,
                 "key" => "${caller.key}"
               }
             }
           ] = request_steps(pipeline, tenant)
  end

  test "a blank Burst or Key is left out", %{conn: conn, tenant: tenant, pipeline: pipeline} do
    {:ok, view, _html} = live(conn, "/pipelines/#{pipeline.id}/flow?pipeline_layout=parallel")
    add_step(view)

    type_into(view, "#{@card}-requests", "5")
    type_into(view, "#{@card}-per-seconds", "1")
    type_into(view, "#{@card}-burst", "8")
    type_into(view, "#{@card}-burst", "")
    type_into(view, "#{@card}-key", "${var.tier}")
    type_into(view, "#{@card}-key", "  ")

    save(view, pipeline)

    assert [%{"plugin" => "rate_limit", "settings" => settings}] =
             request_steps(pipeline, tenant)

    assert settings == %{"requests" => 5, "per_seconds" => 1}
  end

  test "a value the plugin refuses shows its message and is not saved", %{
    conn: conn,
    tenant: tenant,
    pipeline: pipeline
  } do
    {:ok, view, _html} = live(conn, "/pipelines/#{pipeline.id}/flow?pipeline_layout=parallel")
    add_step(view)

    type_into(view, "#{@card}-requests", "10")
    type_into(view, "#{@card}-per-seconds", "7200")

    save(view, pipeline)

    assert has_element?(
             view,
             "##{@card}-errors",
             "per_seconds must be a whole number from 1 to 3600"
           )

    assert [] = request_steps(pipeline, tenant)
  end
end
