defmodule AlterneraWeb.PipelinesLive.EditorPassClientIdentityTest do
  @moduledoc """
  The Pass client identity step editor (`PipelinesLive.Plugins.PassClientIdentityEditor`)
  in the pipeline editor: Add step offers the step; its Audience, Lifetime,
  Header and Anonymous client fields are saved as the plugin reads them,
  blank fields and Fail (the default) left out.
  """

  use AlterneraWeb.ConnCase, async: true
  import Phoenix.LiveViewTest
  import Alternera.TestHelpers

  alias Alternera.PipelineFactory
  alias Alternera.Pipelines.Flow
  alias Alternera.Pipelines.Pipeline
  alias Alternera.Plugins.PassClientIdentity

  setup %{conn: conn} do
    tenant = create_tenant(%{name: "Assert Tenant #{System.unique_integer([:positive])}"})

    user =
      create_user(%{
        email: "assert_#{System.unique_integer([:positive])}@example.com",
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
        name: "Assert #{System.unique_integer([:positive])}",
        host_pattern: "assert-#{System.unique_integer([:positive])}.example.com",
        priority: 50,
        on_receive: []
      }),
      authorize?: false,
      tenant: tenant.id
    )
    |> Ash.create!(tenant: tenant.id)
  end

  defp stored(pipeline, tenant),
    do: Ash.get!(Pipeline, pipeline.id, authorize?: false, tenant: tenant.id)

  defp request_steps(pipeline, tenant),
    do: stored(pipeline, tenant) |> Flow.split() |> Map.fetch!(:request)

  defp add_step(view, plugin) do
    view
    |> element("#pipeline-add-step-before")
    |> render_change(%{"_target" => ["add_step", "before"], "add_step" => %{"before" => plugin}})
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

  test "Add step offers Pass client identity", %{conn: conn, pipeline: pipeline} do
    {:ok, view, _html} = live(conn, "/pipelines/#{pipeline.id}/flow?pipeline_layout=parallel")

    assert has_element?(view, "#pipeline-add-step-before option[value='pass_client_identity']")
  end

  test "the fields show with their labels, From Configuration picked", %{
    conn: conn,
    pipeline: pipeline
  } do
    {:ok, view, _html} = live(conn, "/pipelines/#{pipeline.id}/flow?pipeline_layout=parallel")
    add_step(view, "pass_client_identity")

    assert has_element?(view, "##{@card} [data-step-editor='pass_client_identity']")
    assert has_element?(view, "label[for='#{@card}-audience']", "Audience")
    assert has_element?(view, "label[for='#{@card}-lifetime']", "Lifetime (seconds)")
    assert has_element?(view, "label[for='#{@card}-header']", "Header")
    assert has_element?(view, "input##{@card}-header[placeholder='Alternera-Client']")

    assert has_element?(
             view,
             "input##{@card}-audience[placeholder='From Configuration, e.g. orders-service']"
           )

    assert has_element?(view, "##{@card}-audience-by-match", "a Configuration step must set it")

    assert has_element?(
             view,
             "input##{@card}-lifetime[placeholder='From Configuration (60)'][min='5'][max='3600']"
           )

    assert has_element?(view, "##{@card}-anonymous[role='radiogroup'].alternera-segmented")

    assert has_element?(
             view,
             "##{@card}-anonymous-configuration[aria-checked='true']",
             "From Configuration (fail)"
           )

    assert has_element?(view, "##{@card}-anonymous-fail[aria-checked='false']", "Fail")
    assert has_element?(view, "##{@card}-anonymous-skip[aria-checked='false']", "Skip")
    assert has_element?(view, "##{@card}-anonymous-help", "Configuration")
  end

  test "its fields are saved as the plugin reads them", %{
    conn: conn,
    tenant: tenant,
    pipeline: pipeline
  } do
    {:ok, view, _html} = live(conn, "/pipelines/#{pipeline.id}/flow?pipeline_layout=parallel")
    add_step(view, "pass_client_identity")

    type_into(view, "#{@card}-audience", "  orders-service ")
    type_into(view, "#{@card}-lifetime", "120")
    type_into(view, "#{@card}-header", "Alternera-Client")
    view |> element("##{@card}-anonymous-skip") |> render_click()

    assert has_element?(view, "##{@card}-anonymous-skip[aria-checked='true']")
    assert has_element?(view, "##{@card}-anonymous-help", "without the header")

    save(view, pipeline)

    assert [
             %{
               "plugin" => "pass_client_identity",
               "settings" =>
                 %{
                   "audience" => "orders-service",
                   "lifetime_seconds" => 120,
                   "header" => "Alternera-Client",
                   "anonymous" => "skip"
                 } = settings
             }
           ] = request_steps(pipeline, tenant)

    assert {:ok, %{audience: "orders-service", lifetime: 120, anonymous: :skip}} =
             PassClientIdentity.init(settings)
  end

  test "blank fields and From Configuration are left out of the settings, Fail is kept", %{
    conn: conn,
    tenant: tenant,
    pipeline: pipeline
  } do
    {:ok, view, _html} = live(conn, "/pipelines/#{pipeline.id}/flow?pipeline_layout=parallel")
    add_step(view, "pass_client_identity")

    type_into(view, "#{@card}-audience", "billing")
    type_into(view, "#{@card}-lifetime", "30")
    type_into(view, "#{@card}-lifetime", "")
    view |> element("##{@card}-anonymous-skip") |> render_click()
    view |> element("##{@card}-anonymous-configuration") |> render_click()
    refute has_element?(view, "##{@card}-audience-by-match")

    save(view, pipeline)

    assert [%{"plugin" => "pass_client_identity", "settings" => settings}] =
             request_steps(pipeline, tenant)

    assert settings == %{"audience" => "billing"}
  end

  test "Fail picked is stored, so it beats a Configuration step", %{
    conn: conn,
    tenant: tenant,
    pipeline: pipeline
  } do
    {:ok, view, _html} = live(conn, "/pipelines/#{pipeline.id}/flow?pipeline_layout=parallel")
    add_step(view, "pass_client_identity")

    type_into(view, "#{@card}-audience", "billing")
    view |> element("##{@card}-anonymous-fail") |> render_click()
    assert has_element?(view, "##{@card}-anonymous-help", "unauthenticated (401)")

    save(view, pipeline)

    assert [%{"plugin" => "pass_client_identity", "settings" => settings}] =
             request_steps(pipeline, tenant)

    assert settings == %{"audience" => "billing", "anonymous" => "fail"}
  end
end
