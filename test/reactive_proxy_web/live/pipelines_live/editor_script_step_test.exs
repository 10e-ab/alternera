defmodule ReactiveProxyWeb.PipelinesLive.EditorScriptStepTest do
  @moduledoc """
  The Script step editor (`PipelinesLive.Plugins.ScriptEditor`) in the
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

  defp stored_steps(pipeline, tenant, section \\ :on_receive),
    do:
      Ash.get!(Pipeline, pipeline.id, authorize?: false, tenant: tenant.id) |> Map.fetch!(section)

  defp open(conn, pipeline, list \\ "on_receive") do
    {:ok, view, _html} = live(conn, "/pipelines/#{pipeline.id}/edit")
    add_script(view, list)
    view
  end

  defp add_script(view, list) do
    view
    |> element("#pipeline-add-step-#{list}")
    |> render_change(%{"_target" => ["add_step", list], "add_step" => %{list => "script"}})
  end

  defp type_into(view, name, value) do
    view
    |> element("##{name}")
    |> render_change(%{"_target" => [name], name => value})
  end

  @card "pipeline-step-on_receive-0"
  @response_card "pipeline-step-on_send-0"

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

    assert has_element?(view, "#pipeline-step-on_receive-0 [data-step-editor='script']")
    # The section is the step's side: no direction field.
    refute has_element?(view, "#pipeline-step-on_receive-0-direction")
    assert has_element?(view, "#pipeline-step-on_receive-0-language", "Lua")
    assert view |> element("#pipeline-step-on_receive-0-source") |> render() =~ "return req.body"

    # The copy button reads the field's current value (CopyContent).
    assert has_element?(
             view,
             "#pipeline-step-on_receive-0-source-copy[phx-hook='CopyContent'][data-copy-selector='#pipeline-step-on_receive-0-source']"
           )

    # The code editor: the hook on the textarea, drawing into an ignored
    # sibling; no fields without an exchange, no error marker, editable.
    assert has_element?(view, "#pipeline-step-on_receive-0-source-cm[phx-update='ignore']")
    node = textarea(view)
    assert attr(node, "phx-hook") == "LuaEditor"
    assert attr(node, "data-editor-parent") == "pipeline-step-on_receive-0-source-cm"
    assert attr(node, "data-editor-src") =~ ~r{^/assets/js/lua_editor(-[0-9a-f]+)?\.js}
    assert attr(node, "data-labelled-by") == "pipeline-step-on_receive-0-source-label"
    assert has_element?(view, "label#pipeline-step-on_receive-0-source-label")
    assert attr(node, "data-read-only") == "false"
    assert attr(node, "data-fields") == nil
    assert attr(node, "data-error-line") == nil
    assert attr(node, "data-error-message") == nil
  end

  test "the help is closed under a Help toggle, remembered per browser", %{
    conn: conn,
    pipeline: pipeline
  } do
    view = open(conn, pipeline)

    # The step card's disclosure, closed: the help is in the DOM, hidden.
    assert has_element?(
             view,
             "#pipeline-step-on_receive-0-help-section-toggle[aria-expanded='false']" <>
               "[aria-controls='pipeline-step-on_receive-0-help-section-fields']" <>
               "[phx-hook='RememberCollapse'][data-remember='pipelineEditor.help.script']",
             "Help"
           )

    assert has_element?(
             view,
             "#pipeline-step-on_receive-0-help-section-fields.hidden #pipeline-step-on_receive-0-help",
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
      type_into(view, "pipeline-step-on_receive-0-source", "local x = 1\nreturn x +\nend\n")
    end)

    assert view |> element("#pipeline-step-on_receive-0-check") |> render() =~
             ~r/Script does not compile: line \d+/

    # The editor marks the line the check names, as Luerl counts it.
    node = textarea(view)
    assert attr(node, "data-error-line") == "3"
    assert attr(node, "data-error-message") =~ "syntax error before"

    capture_log(fn -> save(view, pipeline) end)

    assert view |> element("#pipeline-step-on_receive-0-errors") |> render() =~
             ~r/Script does not compile: line \d+/

    assert attr(textarea(view), "data-error-line") == "3"

    capture_log(fn -> type_into(view, "pipeline-step-on_receive-0-source", "return body\n") end)
    assert attr(textarea(view), "data-error-line") == nil

    assert stored_steps(pipeline, tenant) == []
  end

  test "a valid script is saved in its section with its language, no direction", %{
    conn: conn,
    tenant: tenant,
    pipeline: pipeline
  } do
    view = open(conn, pipeline, "on_send")
    source = "return json.encode(obj(\"id\", json.decode(res.body).Id))\n"

    type_into(view, "#{@response_card}-source", source)
    refute has_element?(view, "##{@response_card}-check")

    save(view, pipeline)

    assert stored_steps(pipeline, tenant, :on_send) == [
             %{
               "id" => "script-1",
               "plugin" => "script",
               "settings" => %{"language" => "lua", "source" => source}
             }
           ]
  end

  test "a script that defines each(record) is said to run per element; a plain one is not", %{
    conn: conn,
    pipeline: pipeline
  } do
    view = open(conn, pipeline, "on_send")

    type_into(view, "#{@response_card}-source", "function each(r) return r end\n")

    assert view |> element("##{@response_card}-records") |> render() =~
             "Runs once per element of a JSON array body"

    type_into(view, "#{@response_card}-source", "return res.body\n")
    refute has_element?(view, "##{@response_card}-records")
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
    refute has_element?(view, "#pipeline-step-on_receive-0-generate")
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
       starter: elem(Starter.from_json(@request_body, :request), 1)}
    end

    defp with_steps(pipeline, tenant, exchange, steps) do
      pipeline
      |> Ash.Changeset.for_update(
        :update,
        Map.merge(
          %{source_exchange_id: exchange.id},
          ReactiveProxy.PipelineFactory.sections_from(steps)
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

    test "a new step starts with the starter script of its input", ctx do
      view = open(ctx.conn, ctx.pipeline)

      assert source(view) == ctx.starter
      assert source(view) =~ ~s("customer", obj()
      assert source(view) =~ "map(input.lines or {}, function(item)"
      assert source(view) =~ ~r/\Alocal input = json.decode\(req.body\)\n/
      assert source(view) =~ "local output = obj(\n"
      assert source(view) =~ ~r/\nreturn json.encode\(output\)\n\z/
      # Key names only: no value of the body is in the script.
      refute source(view) =~ "\"x\""

      assert has_element?(
               view,
               "#pipeline-step-on_receive-0-generate",
               "Generate from step input"
             )

      refute has_element?(view, "#pipeline-step-on_receive-0-generate[data-confirm]")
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

      # The response body is text: no fields for a step in On send.
      add_script(view, "on_send")
      assert view |> textarea(@response_card) |> attr("data-fields") == nil
    end

    test "an earlier body step with body transformations off gives no starter", ctx do
      pipeline = with_steps(ctx.pipeline, ctx.tenant, ctx.exchange, [rename_step("request")])

      view = open(ctx.conn, pipeline)
      assert source(view, "pipeline-step-on_receive-1") == "return req.body\n"

      view |> element("#pipeline-step-on_receive-1-generate") |> render_click()

      assert view |> element("#pipeline-step-on_receive-1-generate-note") |> render() =~
               "body transformations are off"
    end

    test "a new step in On send starts from the response body: text passes through",
         ctx do
      view = open(ctx.conn, ctx.pipeline, "on_send")
      assert source(view, @response_card) == "return res.body\n"
      refute has_element?(view, "##{@response_card}-generate-note")
    end

    test "Generate on a text input gives return body, no note", ctx do
      view = open(ctx.conn, ctx.pipeline, "on_send")
      type_into(view, "#{@response_card}-source", "return string.upper(res.body)\n")

      assert has_element?(view, "##{@response_card}-generate[data-confirm]")
      view |> element("##{@response_card}-generate") |> render_click()

      assert source(view, @response_card) == "return res.body\n"
      refute has_element?(view, "##{@response_card}-generate-note")
    end

    test "Generate replaces an edited source, asking first", ctx do
      view = open(ctx.conn, ctx.pipeline)
      type_into(view, "pipeline-step-on_receive-0-source", "return string.upper(body)\n")

      assert has_element?(view, "#pipeline-step-on_receive-0-generate[data-confirm]")

      view |> element("#pipeline-step-on_receive-0-generate") |> render_click()
      assert source(view) == ctx.starter
      refute has_element?(view, "#pipeline-step-on_receive-0-generate[data-confirm]")

      # The replaced source reaches the code editor, whatever it holds.
      assert_push_event(view, "lua_editor:set", %{
        id: "pipeline-step-on_receive-0-source",
        source: starter
      })

      assert starter == ctx.starter

      save(view, ctx.pipeline)

      assert [%{"settings" => %{"source" => source} = settings}] =
               stored_steps(ctx.pipeline, ctx.tenant)

      refute Map.has_key?(settings, "direction")

      assert source == ctx.starter
    end
  end

  test "a read-only viewer gets a read-only code editor", %{tenant: tenant, pipeline: pipeline} do
    pipeline
    |> Ash.Changeset.for_update(
      :update,
      %{
        on_receive: [
          %{
            "id" => "script-1",
            "plugin" => "script",
            "settings" => %{"language" => "lua", "source" => "return body\n"}
          }
        ]
      },
      authorize?: false,
      tenant: tenant.id
    )
    |> Ash.update!(tenant: tenant.id)

    viewer = MaskingFixtures.member(tenant, "log_viewer")
    {:ok, view, _html} = live(log_in_user(build_conn(), viewer), "/pipelines/#{pipeline.id}/edit")

    assert view |> textarea() |> attr("data-read-only") == "true"
  end
end
