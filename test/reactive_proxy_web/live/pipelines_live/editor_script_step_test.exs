defmodule ReactiveProxyWeb.PipelinesLive.EditorScriptStepTest do
  @moduledoc """
  The Script step editor (`PipelinesLive.Plugins.ScriptEditor`) in the
  pipeline editor: the source with its compile check, a refused save shown
  at the step with its line, a valid script saved, and the starter script
  built from the step's input (`Plugins.Script.Starter`): the linked
  exchange's body on the step's side as the earlier enabled steps leave
  it: the JSON rebuild for a JSON body, `return body` for a text one. A
  new step's source, "Generate from step input" (with its note when there
  is no input body), and the swap on a direction change while the
  starter is unedited. The starter after earlier body steps, which needs
  body transformations on, is in `EditorScriptStepInputTest`.
  """

  use ReactiveProxyWeb.ConnCase, async: true
  import Phoenix.LiveViewTest
  import ReactiveProxy.TestHelpers
  import ExUnit.CaptureLog

  alias ReactiveProxy.MaskingFixtures
  alias ReactiveProxy.Pipelines.Pipeline
  alias ReactiveProxy.Plugins.Script.Starter
  alias ReactiveProxy.Proxy.HttpExchange

  setup %{conn: conn} do
    tenant = create_tenant(%{name: "Script Step Tenant #{System.unique_integer([:positive])}"})

    user =
      create_user(%{
        email: "script_step_#{System.unique_integer([:positive])}@example.com",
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
          name: "Script Pipeline #{System.unique_integer([:positive])}",
          host_pattern: "script.example.com",
          priority: 50
        },
        authorize?: false,
        tenant: tenant.id
      )
      |> Ash.create!(tenant: tenant.id)

    {:ok, conn: log_in_user(conn, user), tenant: tenant, pipeline: pipeline}
  end

  defp stored_steps(pipeline, tenant),
    do: Ash.get!(Pipeline, pipeline.id, authorize?: false, tenant: tenant.id).steps

  defp open(conn, pipeline) do
    {:ok, view, _html} = live(conn, "/pipelines/#{pipeline.id}/edit")

    view
    |> element("#pipeline-add-step-picker")
    |> render_change(%{"step_plugin" => "script"})

    view
  end

  defp type_into(view, name, value) do
    view
    |> element("##{name}")
    |> render_change(%{"_target" => [name], name => value})
  end

  defp source(view, index \\ 0) do
    view
    |> element("#pipeline-step-#{index}-source")
    |> render()
    |> LazyHTML.from_fragment()
    |> LazyHTML.text()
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

  test "adding a Script step mounts its editor, Lua fixed", %{conn: conn, pipeline: pipeline} do
    view = open(conn, pipeline)

    assert has_element?(view, "#pipeline-step-0 [data-step-editor='script']")
    assert has_element?(view, "#pipeline-step-0-direction")
    assert has_element?(view, "#pipeline-step-0-language", "Lua")
    assert view |> element("#pipeline-step-0-source") |> render() =~ "return body"

    # The copy button reads the field's current value (CopyContent).
    assert has_element?(
             view,
             "#pipeline-step-0-source-copy[phx-hook='CopyContent'][data-copy-selector='#pipeline-step-0-source']"
           )
  end

  test "a syntax error is shown with its line, as typed and on save", %{
    conn: conn,
    tenant: tenant,
    pipeline: pipeline
  } do
    view = open(conn, pipeline)

    capture_log(fn ->
      type_into(view, "pipeline-step-0-source", "local x = 1\nreturn x +\nend\n")
    end)

    assert view |> element("#pipeline-step-0-check") |> render() =~
             ~r/Script does not compile: line \d+/

    capture_log(fn -> save(view, pipeline) end)

    assert view |> element("#pipeline-step-0-errors") |> render() =~
             ~r/Script does not compile: line \d+/

    assert stored_steps(pipeline, tenant) == []
  end

  test "a valid script is saved with its direction and language", %{
    conn: conn,
    tenant: tenant,
    pipeline: pipeline
  } do
    view = open(conn, pipeline)
    source = "return json.encode(obj(\"id\", json.decode(body).Id))\n"

    type_into(view, "pipeline-step-0-direction", "response")
    type_into(view, "pipeline-step-0-source", source)
    refute has_element?(view, "#pipeline-step-0-check")

    save(view, pipeline)

    assert stored_steps(pipeline, tenant) == [
             %{
               "id" => "script-1",
               "plugin" => "script",
               "settings" => %{
                 "direction" => "response",
                 "language" => "lua",
                 "source" => source
               }
             }
           ]
  end

  test "without an exchange a new step returns the body and offers no Generate", %{
    conn: conn,
    pipeline: pipeline
  } do
    view = open(conn, pipeline)

    assert source(view) == "return body\n"
    refute has_element?(view, "#pipeline-step-0-generate")
  end

  describe "with a linked exchange" do
    # The request body is JSON, the response body is plain text.
    @request_body ~s({"qty": 1, "customer": {"name": "x"}, "lines": [{"sku": "a", "n": 2}]})

    setup %{tenant: tenant, pipeline: pipeline} do
      exchange =
        HttpExchange
        |> Ash.Changeset.for_create(:create, %{
          tenant_id: tenant.id,
          method: "POST",
          url: "https://script.example.com/orders",
          status_code: 200,
          request_headers: %{"content-type" => "application/json"},
          response_headers: %{"content-type" => "text/plain"},
          request_text_body: @request_body,
          request_content_type: "application/json",
          response_text_body: "plain text",
          response_content_type: "text/plain",
          client_ip: "127.0.0.1",
          requested_at: DateTime.utc_now()
        })
        |> Ash.create!(authorize?: false, tenant: tenant.id)

      admin = MaskingFixtures.member(tenant, "tenant_admin")

      {:ok,
       conn: log_in_user(build_conn(), admin),
       pipeline: with_steps(pipeline, tenant, exchange, []),
       exchange: exchange,
       starter: elem(Starter.from_json(@request_body), 1)}
    end

    defp with_steps(pipeline, tenant, exchange, steps) do
      pipeline
      |> Ash.Changeset.for_update(
        :update,
        %{source_exchange_id: exchange.id, steps: steps},
        authorize?: false,
        tenant: tenant.id
      )
      |> Ash.update!(tenant: tenant.id)
    end

    # A Map step on `direction` that renames `qty` to `count`.
    defp rename_step(direction) do
      %{
        "plugin" => "map",
        "settings" => %{
          "direction" => direction,
          "fields" => [
            %{"to" => "count", "from" => "qty"},
            %{"to" => "buyer", "from" => "customer"}
          ]
        }
      }
    end

    test "a new step starts with the starter script of its input", ctx do
      view = open(ctx.conn, ctx.pipeline)

      assert source(view) == ctx.starter
      assert source(view) =~ ~s("customer", obj()
      assert source(view) =~ "map(input.lines or {}, function(item)"
      assert source(view) =~ ~r/\Alocal input = json.decode\(body\)\n/
      assert source(view) =~ "local output = obj(\n"
      assert source(view) =~ ~r/\nreturn json.encode\(output\), content_type\n\z/
      # Key names only: no value of the body is in the script.
      refute source(view) =~ "\"x\""
      assert has_element?(view, "#pipeline-step-0-generate", "Generate from step input")
      refute has_element?(view, "#pipeline-step-0-generate[data-confirm]")
    end

    test "an earlier body step with body transformations off gives no starter", ctx do
      pipeline = with_steps(ctx.pipeline, ctx.tenant, ctx.exchange, [rename_step("request")])

      view = open(ctx.conn, pipeline)
      assert source(view, 1) == "return body\n"

      view |> element("#pipeline-step-1-generate") |> render_click()

      assert view |> element("#pipeline-step-1-generate-note") |> render() =~
               "body transformations are off"
    end

    test "switching the direction swaps an unedited starter, keeps an edited source", ctx do
      view = open(ctx.conn, ctx.pipeline)

      # The response body is text: the pass-through.
      type_into(view, "pipeline-step-0-direction", "response")
      assert source(view) == "return body\n"

      # Still unedited: back on the request, the request starter.
      type_into(view, "pipeline-step-0-direction", "request")
      assert source(view) == ctx.starter
      refute has_element?(view, "#pipeline-step-0-generate-note")

      type_into(view, "pipeline-step-0-source", "return string.upper(body)\n")
      type_into(view, "pipeline-step-0-direction", "response")
      assert source(view) == "return string.upper(body)\n"
    end

    test "Generate on a text input gives return body, no note", ctx do
      view = open(ctx.conn, ctx.pipeline)
      type_into(view, "pipeline-step-0-direction", "response")
      type_into(view, "pipeline-step-0-source", "return string.upper(body)\n")

      assert has_element?(view, "#pipeline-step-0-generate[data-confirm]")
      view |> element("#pipeline-step-0-generate") |> render_click()

      assert source(view) == "return body\n"
      refute has_element?(view, "#pipeline-step-0-generate-note")
    end

    test "Generate replaces an edited source, asking first", ctx do
      view = open(ctx.conn, ctx.pipeline)
      type_into(view, "pipeline-step-0-source", "return string.upper(body)\n")

      assert has_element?(view, "#pipeline-step-0-generate[data-confirm]")

      view |> element("#pipeline-step-0-generate") |> render_click()
      assert source(view) == ctx.starter
      refute has_element?(view, "#pipeline-step-0-generate[data-confirm]")

      save(view, ctx.pipeline)

      assert [%{"settings" => %{"direction" => "request", "source" => source}}] =
               stored_steps(ctx.pipeline, ctx.tenant)

      assert source == ctx.starter
    end
  end
end
