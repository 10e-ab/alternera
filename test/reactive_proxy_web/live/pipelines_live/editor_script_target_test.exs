defmodule ReactiveProxyWeb.PipelinesLive.EditorScriptTargetTest do
  @moduledoc """
  A Script step's To (`LocationPicker` in `ScriptEditor`) and its Reads
  line: To defaults to the side's whole body and stores a picked target;
  Reads says what the script reads of the exchange.
  """

  # async: false — the editor reads the body transformations setting from
  # the application-wide settings cache.
  use ReactiveProxyWeb.ConnCase, async: false
  import Phoenix.LiveViewTest
  import ReactiveProxy.TestHelpers

  alias ReactiveProxy.Pipelines.Pipeline

  setup %{conn: conn} do
    tenant = create_tenant(%{name: "Script Target #{System.unique_integer([:positive])}"})

    user =
      create_user(%{
        email: "script_target_#{System.unique_integer([:positive])}@example.com",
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
          name: "Script Target #{System.unique_integer([:positive])}",
          host_pattern: "api.example.com",
          priority: 50,
          on_send: [
            %{
              "plugin" => "script",
              "settings" => %{
                "language" => "lua",
                "source" => "return req.headers['x-id'] .. res.body"
              }
            }
          ]
        },
        authorize?: false,
        tenant: tenant.id
      )
      |> Ash.create!(tenant: tenant.id)

    {:ok, conn: log_in_user(conn, user), tenant: tenant, pipeline: pipeline}
  end

  test "To defaults to the body, Reads names what the script reads", ctx do
    {:ok, view, _html} = live(ctx.conn, "/pipelines/#{ctx.pipeline.id}/edit")

    assert has_element?(
             view,
             "#pipeline-step-on_send-0-loc-target-in option[selected][value='response_body']"
           )

    assert view |> element("#pipeline-step-on_send-0-reads") |> render() =~
             "req.headers, res.body"

    refute has_element?(view, "#pipeline-step-on_send-0-loc-source-in")
  end

  test "a picked To is stored as the target", ctx do
    {:ok, view, _html} = live(ctx.conn, "/pipelines/#{ctx.pipeline.id}/edit")
    kind = "pipeline-step-on_send-0-loc-target-in"
    address = "pipeline-step-on_send-0-loc-target-address"

    view
    |> element("##{kind}")
    |> render_change(%{"_target" => [kind], kind => "vars", address => ""})

    # A field's change carries the field alone, as the browser sends it.
    view
    |> element("##{address}")
    |> render_change(%{"_target" => [address], address => "joined"})

    view
    |> form("#pipeline-editor-form", %{
      "pipeline" => %{
        "name" => ctx.pipeline.name,
        "host_pattern" => ctx.pipeline.host_pattern,
        "priority" => "50"
      }
    })
    |> render_submit()

    [%{"settings" => settings}] =
      Ash.get!(Pipeline, ctx.pipeline.id, authorize?: false, tenant: ctx.tenant.id).on_send

    assert settings["target"] == %{"in" => "vars", "name" => "joined"}
    assert settings["source"] == "return req.headers['x-id'] .. res.body"
  end

  test "a step a save refuses is marked as a whole", ctx do
    {:ok, view, _html} = live(ctx.conn, "/pipelines/#{ctx.pipeline.id}/edit")
    refute has_element?(view, "#pipeline-step-on_send-0[data-error]")
    kind = "pipeline-step-on_send-0-loc-target-in"

    # A variable without a name: refused on save.
    view
    |> element("##{kind}")
    |> render_change(%{"_target" => [kind], kind => "vars"})

    view
    |> form("#pipeline-editor-form", %{
      "pipeline" => %{
        "name" => ctx.pipeline.name,
        "host_pattern" => ctx.pipeline.host_pattern,
        "priority" => "50"
      }
    })
    |> render_submit()

    assert has_element?(view, "#pipeline-step-on_send-0[data-error='true']")

    # The message is at the To it is about, not in the step's box.
    assert view |> element("#pipeline-step-on_send-0-loc-target-error") |> render() =~
             "A variable needs a name"

    assert has_element?(view, "#pipeline-step-on_send-0-loc-target-in[aria-invalid='true']")
    refute has_element?(view, "#pipeline-step-on_send-0-errors")
  end
end
