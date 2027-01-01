defmodule AlterneraWeb.PipelinesLive.EditorScriptStepStarterTest do
  @moduledoc """
  The Script step editor with a linked exchange: the starter script built
  from the step's input (`Plugins.Script.Starter`), the linked exchange's
  body on the step's side as the earlier enabled steps leave it (the JSON
  rebuild for a JSON body, `return body` for a text one), a new step's
  source, the stream line warned about, and "Generate from step input",
  asking before it replaces an edited source.

  Split from `AlterneraWeb.PipelinesLive.EditorScriptStepTest` so that
  ExUnit runs the two side by side; the setup and helpers are
  `AlterneraWeb.EditorScriptStepHelpers`. The starter after earlier body
  steps, which needs body transformations on, is in
  `EditorScriptStepInputTest`.
  """

  use AlterneraWeb.ConnCase, async: true
  import Phoenix.LiveViewTest
  import Alternera.TestHelpers
  import AlterneraWeb.EditorScriptStepHelpers

  alias Alternera.MaskingFixtures
  alias Alternera.PipelineFactory
  alias Alternera.Plugins.Script.Starter
  alias Alternera.Proxy.HttpExchange

  # The first step of After.
  @response_card "pipeline-step-after-0"

  setup :setup_editor_script_step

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
       starter: elem(Starter.starter(@request_body, :request, :full_body), 1).source}
    end

    defp with_steps(pipeline, tenant, exchange, steps) do
      pipeline
      |> Ash.Changeset.for_update(
        :update,
        PipelineFactory.to_flow(
          Map.merge(
            %{source_exchange_id: exchange.id},
            PipelineFactory.sections_from(steps)
          )
        ),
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

    test "a stream line whose from the exchange does not have is warned about", ctx do
      view = open(ctx.conn, ctx.pipeline)
      view |> element("#pipeline-step-before-0-mode-stream") |> render_click()
      refute has_element?(view, "#pipeline-step-before-0-missing-array")

      type_into(
        view,
        "pipeline-step-before-0-source",
        ~s|stream { from = "$.line" }\nfunction each(r) return r end\n|
      )

      assert view |> element("#pipeline-step-before-0-missing-array") |> render() =~ "$.line"
    end

    test "after an earlier body step, the recorded paths are not the step's input: no warning",
         ctx do
      rename = %{
        "plugin" => "map",
        "settings" => %{
          "direction" => "request",
          "fields" => [%{"to" => "rows", "from" => "lines"}]
        }
      }

      pipeline = with_steps(ctx.pipeline, ctx.tenant, ctx.exchange, [rename])

      {:ok, view, _html} =
        live(ctx.conn, "/pipelines/#{pipeline.id}/flow?pipeline_layout=parallel")

      add_script(view, :request)
      view |> element("#pipeline-step-before-1-mode-stream") |> render_click()

      type_into(
        view,
        "pipeline-step-before-1-source",
        ~s|stream { from = "$.rows" }\nfunction each(r) return r end\n|
      )

      refute has_element?(view, "#pipeline-step-before-1-missing-array")
    end

    test "Generate from the recorded response body: its shape, on the step's own side", ctx do
      view = open(ctx.conn, ctx.pipeline)
      assert source(view) =~ "json.decode(req.body, { lazy = false })"

      view
      |> element("#pipeline-step-before-0-generate-source")
      |> render_change(%{"generate_source" => "response"})

      view |> element("#pipeline-step-before-0-generate") |> render_click()

      # The recorded response is plain text: a script that returns the
      # body, read on the request side the step is on.
      assert source(view) =~ "return req.body"
      refute source(view) =~ "json.decode"
    end

    test "a new step starts with the starter script of its input", ctx do
      view = open(ctx.conn, ctx.pipeline)

      # A new step starts in Full body, whatever the input holds.
      assert source(view) == ctx.starter
      assert source(view) =~ ~s("customer", obj()
      assert source(view) =~ "map(input.lines or {}, function(item)"

      assert source(view) =~
               ~r/\Alocal obj, map = obj, map[^\n]*\nlocal input = json.decode\(req.body, { lazy = false }\)\n/

      assert has_element?(view, "#pipeline-step-before-0-mode-full_body[aria-checked=true]")
      # Key names only: no value of the body is in the script.
      refute source(view) =~ "\"x\""

      assert has_element?(
               view,
               "#pipeline-step-before-0-generate",
               "Generate from"
             )

      refute has_element?(view, "#pipeline-step-before-0-generate[data-confirm]")
    end

    test "the editor gets the input's JSON key paths, never its values", ctx do
      view = open(ctx.conn, ctx.pipeline)

      fields = view |> textarea() |> attr("data-fields")

      assert Jason.decode!(fields) == [
               "$.qty",
               "$.customer",
               "$.customer.name",
               "$.lines",
               "$.lines.0",
               "$.lines.0.sku",
               "$.lines.0.n"
             ]

      # The body's values ("x", "a", 1, 2) are not in the attribute.
      refute fields =~ ~s("x")
      refute fields =~ ~s("a")

      # The response body is text: no fields for a step in After.
      add_script(view, :response)
      assert view |> textarea(@response_card) |> attr("data-fields") == nil
    end

    test "an earlier body step with body transformations off gives no starter", ctx do
      # The editor reads the setting from this test's settings cache.
      tenant =
        ctx.tenant
        |> Ash.Changeset.for_update(:update, %{body_transformations_enabled: false},
          authorize?: false
        )
        |> Ash.update!(authorize?: false)

      Alternera.SettingsCache.update_tenant_settings_sync(tenant.id, tenant)

      pipeline = with_steps(ctx.pipeline, ctx.tenant, ctx.exchange, [rename_step("request")])

      view = open(ctx.conn, pipeline)
      assert source(view, "pipeline-step-before-1") == "return req.body\n"

      view |> element("#pipeline-step-before-1-generate") |> render_click()

      # The note comes back through the editor (two `send_update`s after
      # the click), so it can land after the next render.
      assert eventually(fn ->
               has_element?(
                 view,
                 "#pipeline-step-before-1-generate-note",
                 "body transformations are off"
               )
             end)
    end

    test "a new step in After starts from the response body: text passes through",
         ctx do
      view = open(ctx.conn, ctx.pipeline, :response)
      assert source(view, @response_card) == "return res.body\n"
      refute has_element?(view, "##{@response_card}-generate-note")
    end

    test "Generate on a text input gives return body, no note", ctx do
      view = open(ctx.conn, ctx.pipeline, :response)
      type_into(view, "#{@response_card}-source", "return string.upper(res.body)\n")

      assert has_element?(view, "##{@response_card}-generate[data-confirm]")
      view |> element("##{@response_card}-generate") |> render_click()

      assert source(view, @response_card) == "return res.body\n"
      refute has_element?(view, "##{@response_card}-generate-note")
    end

    test "Generate replaces an edited source, asking first", ctx do
      view = open(ctx.conn, ctx.pipeline)
      type_into(view, "pipeline-step-before-0-source", "return string.upper(body)\n")

      assert has_element?(view, "#pipeline-step-before-0-generate[data-confirm]")

      view |> element("#pipeline-step-before-0-generate") |> render_click()
      assert source(view) == ctx.starter
      refute has_element?(view, "#pipeline-step-before-0-generate[data-confirm]")

      # The replaced source reaches the code editor, whatever it holds.
      assert_push_event(view, "lua_editor:set", %{
        id: "pipeline-step-before-0-source",
        source: starter
      })

      assert starter == ctx.starter

      save(view, ctx.pipeline)

      assert [%{"settings" => %{"source" => source} = settings}] =
               stored_steps(ctx.pipeline, ctx.tenant)

      refute Map.has_key?(settings, "direction")

      assert source == ctx.starter
      assert settings["mode"] == "full_body"
    end
  end
end
