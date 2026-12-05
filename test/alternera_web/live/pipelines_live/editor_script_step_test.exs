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
  from a linked exchange is in `EditorScriptStepStarterTest` (the two share
  `AlterneraWeb.EditorScriptStepHelpers` and run side by side); the starter
  after earlier body steps, which needs body transformations on, is in
  `EditorScriptStepInputTest`.
  """

  use AlterneraWeb.ConnCase, async: true
  import Phoenix.LiveViewTest
  import Alternera.TestHelpers
  import ExUnit.CaptureLog
  import AlterneraWeb.EditorScriptStepHelpers

  alias Alternera.MaskingFixtures

  @card "pipeline-step-before-0"
  # The first step of After.
  @response_card "pipeline-step-after-0"

  setup :setup_editor_script_step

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
