defmodule AlterneraWeb.PipelinesLive.EditorScriptStepTest do
  @moduledoc """
  The Script step editor (`Plugins.Script.Editor`) in the
  pipeline editor: the source with its compile check, a refused save shown
  at the step with its line, a valid script saved, and the starter script
  built from the step's input (`Plugins.Script.Starter`): the linked
  exchange's body on the step's side as the earlier enabled steps leave
  it: the JSON rebuild for a JSON body, `return body` for a text one. A
  new step's source, and "Generate from step input" (with its note when
  there is no input body). The step's side is its section's (no
  direction field). The code editor's wiring on the textarea (the
  `LuaEditor` hook's data attributes and the `"lua_editor:set"` event) is
  asserted as rendered; the editor itself runs in the browser. The starter
  after earlier body steps, which needs body transformations on, is in
  `EditorScriptStepInputTest`.
  """

  use AlterneraWeb.ConnCase, async: true
  import Phoenix.LiveViewTest
  import Alternera.TestHelpers
  import ExUnit.CaptureLog

  alias Alternera.MaskingFixtures
  alias Alternera.PipelineFactory
  alias Alternera.Pipelines.Flow
  alias Alternera.Pipelines.Pipeline
  alias Alternera.Plugins.Script.Starter
  alias Alternera.Proxy.HttpExchange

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
          priority: 50,
          implementation: [%{"id" => "upstream", "type" => "upstream"}]
        },
        authorize?: false,
        tenant: tenant.id
      )
      |> Ash.create!(tenant: tenant.id)

    {:ok, conn: log_in_user(conn, user), tenant: tenant, pipeline: pipeline}
  end

  # The stored steps of one side: `:request` Before, `:response` After.
  defp stored_steps(pipeline, tenant, side \\ :request) do
    Pipeline
    |> Ash.get!(pipeline.id, authorize?: false, tenant: tenant.id)
    |> Flow.split()
    |> Map.fetch!(side)
  end

  defp eventually(check, tries \\ 100) do
    cond do
      check.() -> true
      tries == 0 -> false
      true -> Process.sleep(20) && eventually(check, tries - 1)
    end
  end

  defp open(conn, pipeline, side \\ :request) do
    {:ok, view, _html} = live(conn, "/pipelines/#{pipeline.id}/flow?pipeline_layout=parallel")
    add_script(view, side)
    view
  end

  # `:request` appends the step to Before, `:response` to After.
  defp add_script(view, side) do
    list =
      case side do
        :request -> "before"
        :response -> "after"
      end

    view
    |> element("#pipeline-add-step-#{list}")
    |> render_change(%{"_target" => ["add_step", list], "add_step" => %{list => "script"}})
  end

  defp type_into(view, name, value) do
    view
    |> element("##{name}")
    |> render_change(%{"_target" => [name], name => value})
  end

  @card "pipeline-step-before-0"
  # The first step of After.
  @response_card "pipeline-step-after-0"

  defp source(view, card \\ @card) do
    view
    |> element("##{card}-source")
    |> render()
    |> LazyHTML.from_fragment()
    |> LazyHTML.text()
  end

  defp textarea(view, card \\ @card) do
    view
    |> element("##{card}-source")
    |> render()
    |> LazyHTML.from_fragment()
  end

  defp attr(node, name) do
    case LazyHTML.attribute(node, name) do
      [value] -> value
      [] -> nil
    end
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

    assert has_element?(view, "#pipeline-step-before-0 [data-step-editor='script']")
    # The section is the step's side: no direction field.
    refute has_element?(view, "#pipeline-step-before-0-direction")
    assert has_element?(view, "#pipeline-step-before-0-language", "Lua")
    assert view |> element("#pipeline-step-before-0-source") |> render() =~ "return req.body"

    # The copy button reads the field's current value (CopyContent).
    assert has_element?(
             view,
             "#pipeline-step-before-0-source-copy[phx-hook='CopyContent'][data-copy-selector='#pipeline-step-before-0-source']"
           )

    # The code editor: the hook on the textarea, drawing into an ignored
    # sibling; no fields without an exchange, no error marker, editable.
    assert has_element?(view, "#pipeline-step-before-0-source-cm[phx-update='ignore']")
    node = textarea(view)
    assert attr(node, "phx-hook") == "LuaEditor"
    assert attr(node, "data-editor-parent") == "pipeline-step-before-0-source-cm"
    assert attr(node, "data-editor-src") =~ ~r{^/assets/js/lua_editor(-[0-9a-f]+)?\.js}
    assert attr(node, "data-labelled-by") == "pipeline-step-before-0-source-label"
    assert has_element?(view, "label#pipeline-step-before-0-source-label")
    assert attr(node, "data-read-only") == "false"
    assert attr(node, "data-fields") == nil
    assert attr(node, "data-error-line") == nil
    assert attr(node, "data-error-message") == nil

    # Format: dispatched to the textarea; StyLua runs in a worker, and a
    # source it cannot parse is named by the hidden note.
    assert has_element?(view, "#pipeline-step-before-0-source-format")

    assert attr(node, "data-format-worker-src") =~
             ~r{^/assets/js/lua_format_worker(-[0-9a-f]+)?\.js}

    assert attr(node, "data-format-error") == "pipeline-step-before-0-source-format-error"
    assert has_element?(view, "#pipeline-step-before-0-source-format-error[hidden]")
    assert attr(node, "data-format-failed") == "pipeline-step-before-0-source-format-failed"
    assert has_element?(view, "#pipeline-step-before-0-source-format-failed[hidden]")

    # Find: the box over the editor (EditorFind), which the editor answers
    # only with data-find set.
    assert attr(node, "data-find") == "true"

    assert has_element?(
             view,
             "#pipeline-step-before-0-source-find[phx-hook='EditorFind'][data-mode='editor'][data-target-id='pipeline-step-before-0-source']"
           )
  end

  test "the help is closed under a Help toggle, remembered per browser", %{
    conn: conn,
    pipeline: pipeline
  } do
    view = open(conn, pipeline)

    # The step card's disclosure, closed: the help is in the DOM, hidden.
    assert has_element?(
             view,
             "#pipeline-step-before-0-help-section-toggle[aria-expanded='false']" <>
               "[aria-controls='pipeline-step-before-0-help-section-fields']" <>
               "[phx-hook='RememberCollapse'][data-remember='pipelineEditor.help.script']",
             "Help"
           )

    assert has_element?(
             view,
             "#pipeline-step-before-0-help-section-fields.hidden #pipeline-step-before-0-help",
             "json.decode(req.body)"
           )
  end

  test "a syntax error is shown with its line, as typed and on save", %{
    conn: conn,
    tenant: tenant,
    pipeline: pipeline
  } do
    view = open(conn, pipeline)

    capture_log(fn ->
      type_into(view, "pipeline-step-before-0-source", "local x = 1\nreturn x +\nend\n")
    end)

    assert view |> element("#pipeline-step-before-0-check") |> render() =~
             ~r/Script does not compile: line \d+/

    # The editor marks the line the check names, as Luerl counts it.
    node = textarea(view)
    assert attr(node, "data-error-line") == "3"
    assert attr(node, "data-error-message") =~ "syntax error before"

    capture_log(fn -> save(view, pipeline) end)

    assert view |> element("#pipeline-step-before-0-errors") |> render() =~
             ~r/Script does not compile: line \d+/

    assert attr(textarea(view), "data-error-line") == "3"

    capture_log(fn -> type_into(view, "pipeline-step-before-0-source", "return body\n") end)
    assert attr(textarea(view), "data-error-line") == nil

    assert stored_steps(pipeline, tenant) == []
  end

  test "a valid script is saved in its section with its language, no direction", %{
    conn: conn,
    tenant: tenant,
    pipeline: pipeline
  } do
    view = open(conn, pipeline, :response)
    source = "return json.encode(obj(\"id\", json.decode(res.body).Id))\n"

    type_into(view, "#{@response_card}-source", source)
    refute has_element?(view, "##{@response_card}-check")

    save(view, pipeline)

    assert stored_steps(pipeline, tenant, :response) == [
             %{
               "id" => "script-1",
               "plugin" => "script",
               "settings" => %{"language" => "lua", "mode" => "full_body", "source" => source}
             }
           ]
  end

  test "Stream and Full body: the mode says whether it streams; the source must fit it", %{
    conn: conn,
    pipeline: pipeline
  } do
    view = open(conn, pipeline, :response)

    # A new step without an exchange: Full body, holding the body.
    assert view
           |> element("##{@response_card}-mode-full_body[aria-checked=true]")
           |> has_element?()

    assert view |> element("##{@response_card}-mode-note") |> render() =~ "Holds the body"

    refute has_element?(view, "##{@response_card}-targets[disabled]")

    # Switching replaces the default source with the Stream template.
    view |> element("##{@response_card}-mode-stream") |> render_click()
    assert source(view, @response_card) =~ "function each(item)"

    # A stream writes its own body: the To list is grayed out and fixed.
    assert has_element?(view, "##{@response_card}-targets[disabled]")
    assert has_element?(view, "##{@response_card}-targets-note", "writes the body it streams")
    assert view |> element("##{@response_card}-mode-note") |> render() =~ "Streams"

    assert view |> element("##{@response_card}-flow-each") |> render() =~
             "Each element of the body&#39;s JSON array"

    # A source that does not fit the mode is refused, saying so.
    type_into(view, "#{@response_card}-source", "return res.body\n")
    assert view |> element("##{@response_card}-check") |> render() =~ "Stream mode"

    # Back to Full body: the source fits, so it stays.
    assert has_element?(view, "##{@response_card}-mode-full_body:not([data-confirm])")
    view |> element("##{@response_card}-mode-full_body") |> render_click()
    assert source(view, @response_card) == "return res.body\n"
    refute has_element?(view, "##{@response_card}-check")
    refute has_element?(view, "##{@response_card}-records")

    # Switching an edited script that does not fit asks first.
    assert has_element?(view, "##{@response_card}-mode-stream[data-confirm]")
  end

  test "the stream line names the array; the flow follows it", %{
    conn: conn,
    tenant: tenant,
    pipeline: pipeline
  } do
    view = open(conn, pipeline, :response)
    view |> element("##{@response_card}-mode-stream") |> render_click()

    type_into(
      view,
      "#{@response_card}-source",
      ~s|stream { from = "items[0]" }\nfunction each(r) return r end\n|
    )

    assert view |> element("##{@response_card}-check") |> render() =~ "object keys only"

    source = ~s|stream { from = "$.customers", as = "people" }\nfunction each(r) return r end\n|
    type_into(view, "#{@response_card}-source", source)
    refute has_element?(view, "##{@response_card}-check")

    assert view |> element("##{@response_card}-flow-each") |> render() =~
             "Each element of $.customers, sent as people"

    # No head or tail: the keys around the array are left out.
    assert view |> element("##{@response_card}-flow-head") |> render() =~ "left out (no head)"

    type_into(
      view,
      "#{@response_card}-source",
      ~s|stream { from = "$.customers" }\nfunction head(b) return b end\nfunction each(r) return r end\n|
    )

    before = view |> element("##{@response_card}-flow-head") |> render()
    assert before =~ "The keys before $.customers"
    assert before =~ "head()"
    assert before =~ "decoded"
    assert before =~ "encoded"
    assert view |> element("##{@response_card}-flow-tail") |> render() =~ "left out (no tail)"

    type_into(
      view,
      "#{@response_card}-source",
      ~s|stream { from = "rows", as = "$" }\nfunction each(r) return r end\n|
    )

    assert view |> element("##{@response_card}-flow-each") |> render() =~ "sent alone"
    assert view |> element("##{@response_card}-flow-head") |> render() =~ "dropped"

    save(view, pipeline)

    assert [%{"settings" => %{"mode" => "stream", "source" => saved}}] =
             stored_steps(pipeline, tenant, :response)

    assert saved =~ ~s(stream { from = "rows", as = "$" })
  end

  test "a Script step shows Timeout (ms); its value is saved as the step's", %{
    conn: conn,
    tenant: tenant,
    pipeline: pipeline
  } do
    view = open(conn, pipeline)

    assert has_element?(view, "label[for='#{@card}-timeout']", "Timeout (ms)")

    [name] =
      view
      |> element("##{@card}-timeout")
      |> render()
      |> LazyHTML.from_fragment()
      |> LazyHTML.attribute("name")

    [_, key] = Regex.run(~r/^step_timeout\[(.+)\]$/, name)

    view
    |> element("##{@card}-timeout")
    |> render_change(%{"_target" => ["step_timeout", key], "step_timeout" => %{key => "2500"}})

    save(view, pipeline)
    assert [%{"plugin" => "script", "timeout_ms" => 2500}] = stored_steps(pipeline, tenant)
  end

  test "without an exchange a new step returns the body and offers no Generate", %{
    conn: conn,
    pipeline: pipeline
  } do
    view = open(conn, pipeline)

    assert source(view) == "return req.body\n"
    refute has_element?(view, "#pipeline-step-before-0-generate")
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
      assert source(view) =~ "json.decode(req.body)"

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
      assert source(view) =~ ~r/\Alocal input = json.decode\(req.body\)\n/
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

  test "a read-only viewer gets a read-only code editor", %{tenant: tenant, pipeline: pipeline} do
    pipeline
    |> Ash.Changeset.for_update(
      :update,
      %{
        before: [
          %{
            "id" => "script-1",
            "plugin" => "script",
            "settings" => %{"language" => "lua", "source" => "return body\n"}
          }
        ],
        implementation: [%{"id" => "upstream", "type" => "upstream"}]
      },
      authorize?: false,
      tenant: tenant.id
    )
    |> Ash.update!(tenant: tenant.id)

    viewer = MaskingFixtures.member(tenant, "log_viewer")

    {:ok, view, _html} =
      live(
        log_in_user(build_conn(), viewer),
        "/pipelines/#{pipeline.id}/flow?pipeline_layout=parallel"
      )

    assert view |> textarea() |> attr("data-read-only") == "true"
    refute has_element?(view, "#pipeline-step-before-0-source-format")
  end
end
