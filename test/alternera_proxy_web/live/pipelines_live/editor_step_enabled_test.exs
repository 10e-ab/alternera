defmodule AlterneraProxyWeb.PipelinesLive.EditorStepEnabledTest do
  @moduledoc """
  The editor's Enabled switch on each step (`toggle_step_enabled`): a
  disabled step's card is muted and badged "Disabled", its fields stay
  editable, and save stores `"enabled" => false` (an enabled step without
  the key). A stored gated step can be switched while its licence is off.
  """

  use AlterneraProxyWeb.ConnCase, async: true
  import Phoenix.LiveViewTest
  import AlterneraProxy.TestHelpers

  alias AlterneraProxy.Licensing
  alias AlterneraProxy.PipelineFactory
  alias AlterneraProxy.Pipelines.Flow
  alias AlterneraProxy.Pipelines.Pipeline

  @header %{
    "plugin" => "rewrite",
    "settings" => %{
      "direction" => "request",
      "rewrites" => [%{"type" => "headers", "add" => %{"X-A" => "1"}}]
    }
  }

  setup %{conn: conn} do
    tenant = create_tenant(%{name: "Step Enabled Tenant #{System.unique_integer([:positive])}"})

    user =
      create_user(%{
        email: "step_enabled_#{System.unique_integer([:positive])}@example.com",
        password: "Password123!",
        password_confirmation: "Password123!",
        current_tenant_id: tenant.id
      })

    {:ok, conn: log_in_user(conn, user), tenant: tenant}
  end

  # The steps split by direction: request steps in Before, the Upstream
  # step in Implementation, response steps in After.
  defp create_pipeline(tenant, steps) do
    Pipeline
    |> Ash.Changeset.for_create(
      :create,
      %{
        tenant_id: tenant.id,
        name: "Step Enabled #{System.unique_integer([:positive])}",
        host_pattern: "enabled.example.com",
        priority: 50
      }
      |> Map.merge(PipelineFactory.sections_from(steps))
      |> PipelineFactory.to_flow(),
      authorize?: false,
      tenant: tenant.id
    )
    |> Ash.create!(tenant: tenant.id)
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

  defp stored_steps(tenant, pipeline) do
    Pipeline
    |> Ash.get!(pipeline.id, authorize?: false, tenant: tenant.id)
    |> Flow.split()
    |> Map.fetch!(:request)
  end

  defp toggle(view, index),
    do: view |> element("#pipeline-step-before-#{index}-enabled") |> render_click()

  defp checked(view, index) do
    [value] =
      view
      |> element("#pipeline-step-before-#{index}-enabled")
      |> render()
      |> LazyHTML.from_fragment()
      |> LazyHTML.attribute("aria-checked")

    value
  end

  test "a switch named Enabled turns a step off and on; save stores it",
       %{conn: conn, tenant: tenant} do
    pipeline = create_pipeline(tenant, [@header, Map.put(@header, "id", "second")])
    {:ok, view, _html} = live(conn, "/pipelines/#{pipeline.id}/flow?pipeline_layout=parallel")

    assert has_element?(view, "#pipeline-step-before-0-enabled[role='switch']")

    assert has_element?(
             view,
             "#pipeline-step-before-0-enabled[aria-label='rewrite-1 enabled']"
           )

    assert checked(view, 0) == "true"
    refute has_element?(view, "#pipeline-step-before-0-disabled")
    refute has_element?(view, "#pipeline-step-before-0[data-disabled]")

    toggle(view, 0)

    assert checked(view, 0) == "false"
    assert view |> element("#pipeline-step-before-0-disabled") |> render() =~ "Disabled"
    assert has_element?(view, "#pipeline-step-before-0[data-disabled='true']")
    # Its fields stay editable.
    assert has_element?(view, "#pipeline-step-before-0-id:not([disabled])")
    refute has_element?(view, "#pipeline-step-before-1[data-disabled]")

    save(view, pipeline)

    assert [%{"id" => "rewrite-1", "enabled" => false}, second] = stored_steps(tenant, pipeline)
    refute Map.has_key?(second, "enabled")

    # Reloaded, it is still off; moving it keeps it off.
    {:ok, view, _html} = live(conn, "/pipelines/#{pipeline.id}/flow?pipeline_layout=parallel")
    assert checked(view, 0) == "false"
    view |> element("#pipeline-step-before-0-move-down") |> render_click()
    assert checked(view, 1) == "false"
    assert checked(view, 0) == "true"

    toggle(view, 1)
    save(view, pipeline)
    refute Enum.any?(stored_steps(tenant, pipeline), &Map.has_key?(&1, "enabled"))
  end

  test "a step collapses to its header and description; the flag moves with it and is not saved",
       %{conn: conn, tenant: tenant} do
    pipeline =
      create_pipeline(tenant, [
        Map.put(@header, "description", "Adds X-A"),
        Map.put(@header, "id", "second")
      ])

    {:ok, view, _html} = live(conn, "/pipelines/#{pipeline.id}/flow?pipeline_layout=parallel")

    assert has_element?(view, "#pipeline-step-before-0-collapse[aria-expanded='true']")
    refute has_element?(view, "#pipeline-step-before-0-card-body.hidden")
    refute has_element?(view, "#pipeline-step-before-0-summary")

    view |> element("#pipeline-step-before-0-collapse") |> render_click()

    assert has_element?(view, "#pipeline-step-before-0[data-collapsed='true']")
    assert has_element?(view, "#pipeline-step-before-0-collapse[aria-expanded='false']")
    assert has_element?(view, "#pipeline-step-before-0-card-body.hidden")
    assert view |> element("#pipeline-step-before-0-summary") |> render() =~ "Adds X-A"
    refute has_element?(view, "#pipeline-step-before-1[data-collapsed]")

    # The title toggles it too.
    view |> element("#pipeline-step-before-0-title") |> render_click()
    refute has_element?(view, "#pipeline-step-before-0[data-collapsed]")
    view |> element("#pipeline-step-before-0-title") |> render_click()
    assert has_element?(view, "#pipeline-step-before-0[data-collapsed='true']")

    view |> element("#pipeline-step-before-0-move-down") |> render_click()
    assert has_element?(view, "#pipeline-step-before-1[data-collapsed='true']")
    refute has_element?(view, "#pipeline-step-before-0[data-collapsed]")

    view |> element("#pipeline-step-before-1-collapse") |> render_click()
    refute has_element?(view, "#pipeline-step-before-1-card-body.hidden")
    view |> element("#pipeline-step-before-1-collapse") |> render_click()

    save(view, pipeline)
    refute Enum.any?(stored_steps(tenant, pipeline), &Map.has_key?(&1, "collapsed"))
  end

  test "a step's list and a Script's code sit in a section with its own toggle, open at first",
       %{conn: conn, tenant: tenant} do
    script = %{
      "plugin" => "script",
      "settings" => %{"direction" => "response", "language" => "lua", "source" => "return body"}
    }

    pipeline = create_pipeline(tenant, [@header, script])
    {:ok, view, _html} = live(conn, "/pipelines/#{pipeline.id}/flow?pipeline_layout=parallel")

    # The Rewrite step first in Before, the Script first in After.
    for section <- ["pipeline-step-before-0-list", "pipeline-step-after-0-code"] do
      assert has_element?(view, "##{section}.group\\/code")

      assert has_element?(
               view,
               "##{section}-toggle[aria-expanded='true'][aria-controls='#{section}-content']"
             )

      assert has_element?(view, "##{section}-content")
    end

    assert view |> element("#pipeline-step-before-0-list-toggle") |> render() =~
             "Configuration"

    assert has_element?(
             view,
             "#pipeline-step-before-0-list-content #pipeline-step-before-0-request-0"
           )

    # The section is the step's side: no direction field.
    refute has_element?(view, "#pipeline-step-before-0-direction")

    assert has_element?(
             view,
             "#pipeline-step-before-0-list-content #pipeline-step-before-0-add-request"
           )

    assert view |> element("#pipeline-step-after-0-code-toggle") |> render() =~ "Configuration"
    refute has_element?(view, "#pipeline-step-after-0-direction")

    assert has_element?(
             view,
             "#pipeline-step-after-0-code-content #pipeline-step-after-0-source"
           )
  end

  test "a new step can be added disabled", %{conn: conn, tenant: tenant} do
    pipeline = create_pipeline(tenant, [])
    {:ok, view, _html} = live(conn, "/pipelines/#{pipeline.id}/flow?pipeline_layout=parallel")

    view
    |> element("#pipeline-add-step-before")
    |> render_change(%{
      "_target" => ["add_step", "before"],
      "add_step" => %{"before" => "rewrite"}
    })

    toggle(view, 0)
    save(view, pipeline)

    assert [%{"plugin" => "rewrite", "enabled" => false}] = stored_steps(tenant, pipeline)
  end

  test "a stored gated step can be switched off while its licence is off",
       %{conn: conn, tenant: tenant} do
    Licensing.put_test_override(:features, %{configuration_plugin: true})
    on_exit(fn -> Licensing.delete_test_override(:features) end)

    timeout = %{"plugin" => "configuration", "settings" => %{"timeout_ms" => 30_000}}
    pipeline = create_pipeline(tenant, [timeout])
    Licensing.put_test_override(:features, %{configuration_plugin: false})

    {:ok, view, _html} = live(conn, "/pipelines/#{pipeline.id}/flow?pipeline_layout=parallel")
    assert has_element?(view, "#pipeline-step-before-0-unlicensed")

    toggle(view, 0)
    save(view, pipeline)

    assert [%{"plugin" => "configuration", "enabled" => false}] = stored_steps(tenant, pipeline)
  end
end
