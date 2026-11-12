defmodule AlterneraProxyWeb.PipelinesLive.EditorValidateTest do
  @moduledoc """
  The Validate step editor: a JSON Schema textarea whose text, when it is
  a JSON object, is saved as the step's schema; other text shows the
  parse problem under the field and is refused on save. On mismatch is
  stored only as Continue, and the To list (`valid`, `errors`) has no
  rows by default. A Validate step has no Timeout field (a timeout does
  not stop it).
  """

  use AlterneraProxyWeb.ConnCase, async: true
  import Phoenix.LiveViewTest
  import AlterneraProxy.TestHelpers

  alias AlterneraProxy.Pipelines.Flow
  alias AlterneraProxy.Pipelines.Pipeline

  setup %{conn: conn} do
    tenant = create_tenant(%{name: "Validate Tenant #{System.unique_integer([:positive])}"})

    user =
      create_user(%{
        email: "validate_#{System.unique_integer([:positive])}@example.com",
        password: "Password123!",
        password_confirmation: "Password123!",
        current_tenant_id: tenant.id
      })

    pipeline =
      Pipeline
      |> Ash.Changeset.for_create(
        :create,
        %{
          tenant_id: tenant.id,
          name: "Main #{System.unique_integer([:positive])}",
          host_pattern: "main.example.com",
          priority: 50,
          implementation: [%{"id" => "upstream", "type" => "upstream"}]
        },
        authorize?: false,
        tenant: tenant.id
      )
      |> Ash.create!(tenant: tenant.id)

    {:ok, conn: log_in_user(conn, user), tenant: tenant, pipeline: pipeline}
  end

  @card "pipeline-step-before-0"

  defp add_step(view) do
    view
    |> element("#pipeline-add-step-before")
    |> render_change(%{
      "_target" => ["add_step", "before"],
      "add_step" => %{"before" => "validate"}
    })
  end

  # The stored steps of Before.
  defp request_steps(ctx) do
    Pipeline
    |> Ash.get!(ctx.pipeline.id, authorize?: false, tenant: ctx.tenant.id)
    |> Flow.split()
    |> Map.fetch!(:request)
  end

  defp type_schema(view, text) do
    name = "#{@card}-schema"
    view |> element("##{name}") |> render_change(%{"_target" => [name], name => text})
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

  test "a schema typed as JSON is saved as the step's schema", ctx do
    {:ok, view, _html} = live(ctx.conn, "/pipelines/#{ctx.pipeline.id}/edit")
    add_step(view)

    assert has_element?(view, "label[for='#{@card}-schema']", "JSON Schema")
    # Every step has a Timeout since its timeout is enforced for every plugin.
    assert has_element?(view, "##{@card}-timeout")

    type_schema(view, ~s({"type": "object", "required": ["texts"]}))
    refute has_element?(view, "##{@card}-schema-error")
    save(view, ctx.pipeline)

    assert [%{"plugin" => "validate", "settings" => settings}] = request_steps(ctx)

    assert settings == %{"schema" => %{"type" => "object", "required" => ["texts"]}}
  end

  test "On mismatch: Continue and To rows for valid and errors are saved and reload", ctx do
    {:ok, view, _html} = live(ctx.conn, "/pipelines/#{ctx.pipeline.id}/edit")
    add_step(view)

    # From Configuration by default (else Fail), and nothing is written.
    assert has_element?(
             view,
             "##{@card}-on-invalid option[selected][value='']",
             "From Configuration (fail the step)"
           )

    assert has_element?(view, "##{@card}-to-empty")
    refute has_element?(view, "##{@card}-to-0")

    type_schema(view, ~s({"type": "object"}))
    on_invalid = "#{@card}-on-invalid"

    view
    |> element("##{on_invalid}")
    |> render_change(%{"_target" => [on_invalid], on_invalid => "continue"})

    view |> element("##{@card}-to-add") |> render_click()
    view |> element("##{@card}-to-add") |> render_click()

    assert has_element?(view, "##{@card}-to-0[data-output='valid']")
    assert has_element?(view, "##{@card}-to-1[data-output='errors']")
    refute has_element?(view, "##{@card}-to-0-key")

    save(view, ctx.pipeline)

    assert [%{"plugin" => "validate", "settings" => settings}] = request_steps(ctx)

    assert settings == %{
             "schema" => %{"type" => "object"},
             "on_invalid" => "continue",
             "targets" => [
               %{"output" => "valid", "to" => %{"in" => "vars", "name" => "valid"}},
               %{"output" => "errors", "to" => %{"in" => "vars", "name" => "errors"}}
             ]
           }

    {:ok, view, _html} = live(ctx.conn, "/pipelines/#{ctx.pipeline.id}/edit")

    assert has_element?(view, "##{@card}-on-invalid option[selected][value='continue']")
    assert has_element?(view, "##{@card}-to-0[data-output='valid']")
    assert has_element?(view, "##{@card}-to-1-loc-target-address[value='errors']")

    # Back to From Configuration drops the key.
    view
    |> element("##{on_invalid}")
    |> render_change(%{"_target" => [on_invalid], on_invalid => ""})

    save(view, ctx.pipeline)

    assert [%{"settings" => settings}] = request_steps(ctx)

    refute Map.has_key?(settings, "on_invalid")
    assert length(settings["targets"]) == 2
  end

  test "On mismatch: Fail picked is stored, so it beats a Configuration step", ctx do
    {:ok, view, _html} = live(ctx.conn, "/pipelines/#{ctx.pipeline.id}/edit")
    add_step(view)

    type_schema(view, ~s({"type": "object"}))
    on_invalid = "#{@card}-on-invalid"

    view
    |> element("##{on_invalid}")
    |> render_change(%{"_target" => [on_invalid], on_invalid => "fail"})

    save(view, ctx.pipeline)

    assert [%{"settings" => settings}] = request_steps(ctx)
    assert settings == %{"schema" => %{"type" => "object"}, "on_invalid" => "fail"}
  end

  test "text that is not a JSON object shows the problem and is not saved", ctx do
    {:ok, view, _html} = live(ctx.conn, "/pipelines/#{ctx.pipeline.id}/edit")
    add_step(view)

    type_schema(view, "{not json")
    assert has_element?(view, "##{@card}-schema-error", "not JSON")

    save(view, ctx.pipeline)

    assert request_steps(ctx) == []
  end
end
