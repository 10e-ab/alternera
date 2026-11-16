defmodule AlterneraProxyWeb.PipelinesLive.EditorScriptTargetTest do
  @moduledoc """
  A Script step's To (`Script.Editor`'s `to_section/1`) and its Reads
  line: a step without a target shows its Returned value going to the
  side's whole body and is saved without one; a legacy `target` loads as
  that place; a copied named value's name is suggested from the names the
  source assigns in `outputs`, and a list with one is saved as `targets`,
  the returned value's row explicit; Don't write it on the returned value
  alone stores an empty list (the step writes nothing and keeps what it
  returns), and Write it brings back the default. Two rows writing one
  place are flagged as they are picked. Reads says what the script reads
  of the exchange.
  """

  # async: false — the editor reads the body transformations setting from
  # the application-wide settings cache.
  use AlterneraProxyWeb.ConnCase, async: false
  alias AlterneraProxy.PipelineFactory
  import Phoenix.LiveViewTest
  import AlterneraProxy.TestHelpers

  alias AlterneraProxy.Pipelines.Flow
  alias AlterneraProxy.Pipelines.Pipeline

  # The Script step in After, on the response side.
  @card "pipeline-step-after-0"

  setup %{conn: conn} do
    tenant = create_tenant(%{name: "Script Target #{System.unique_integer([:positive])}"})

    user =
      create_user(%{
        email: "script_target_#{System.unique_integer([:positive])}@example.com",
        password: "Password123!",
        password_confirmation: "Password123!",
        current_tenant_id: tenant.id
      })

    {:ok, conn: log_in_user(conn, user), tenant: tenant}
  end

  defp pipeline(ctx, settings) do
    Pipeline
    |> Ash.Changeset.for_create(
      :create,
      PipelineFactory.to_flow(%{
        tenant_id: ctx.tenant.id,
        name: "Script Target #{System.unique_integer([:positive])}",
        host_pattern: "api.example.com",
        priority: 50,
        on_send: [
          %{
            "plugin" => "script",
            "settings" =>
              Map.merge(
                %{"language" => "lua", "source" => "return req.headers['x-id'] .. res.body"},
                settings
              )
          }
        ]
      }),
      authorize?: false,
      tenant: ctx.tenant.id
    )
    |> Ash.create!(tenant: ctx.tenant.id)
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

  defp stored(ctx, pipeline) do
    %{response: [%{"settings" => settings}]} =
      Pipeline
      |> Ash.get!(pipeline.id, authorize?: false, tenant: ctx.tenant.id)
      |> Flow.split()

    settings
  end

  defp type_source(view, source) do
    name = "#{@card}-source"
    view |> element("##{name}") |> render_change(%{"_target" => [name], name => source})
  end

  test "To shows one Result row to the body, saved without a target", ctx do
    pipeline = pipeline(ctx, %{})
    {:ok, view, _html} = live(ctx.conn, "/pipelines/#{pipeline.id}/flow?pipeline_layout=parallel")

    assert has_element?(view, "##{@card}-to-0[data-output='body']")
    refute has_element?(view, "##{@card}-to-1")
    refute has_element?(view, "##{@card}-returned-none")

    assert has_element?(
             view,
             "##{@card}-to-0-loc-target-in option[selected][value='response_body']"
           )

    # A Result's body is the whole body: no JSON path field.
    refute has_element?(view, "##{@card}-to-0-loc-target-address")

    assert view |> element("##{@card}-reads") |> render() =~ "req.headers, res.body"
    refute has_element?(view, "##{@card}-loc-source-in")

    # Another field of the step changes; the default To stays unstored.
    type_source(view, "return res.body .. '!'")
    save(view, pipeline)

    settings = stored(ctx, pipeline)
    refute Map.has_key?(settings, "target")
    refute Map.has_key?(settings, "targets")
    assert settings["source"] == "return res.body .. '!'"
  end

  test "a picked To for the Result row is stored as the target", ctx do
    pipeline = pipeline(ctx, %{})
    {:ok, view, _html} = live(ctx.conn, "/pipelines/#{pipeline.id}/flow?pipeline_layout=parallel")
    kind = "#{@card}-to-0-loc-target-in"
    address = "#{@card}-to-0-loc-target-address"

    view
    |> element("##{kind}")
    |> render_change(%{"_target" => [kind], kind => "vars", address => ""})

    # A field's change carries the field alone, as the browser sends it.
    view
    |> element("##{address}")
    |> render_change(%{"_target" => [address], address => "joined"})

    save(view, pipeline)
    settings = stored(ctx, pipeline)

    assert settings["target"] == %{"in" => "vars", "name" => "joined"}
    refute Map.has_key?(settings, "targets")
    assert settings["source"] == "return req.headers['x-id'] .. res.body"
  end

  test "a legacy target loads as one Result row and saves back as it was", ctx do
    pipeline = pipeline(ctx, %{"target" => %{"in" => "vars", "name" => "joined"}})
    {:ok, view, _html} = live(ctx.conn, "/pipelines/#{pipeline.id}/flow?pipeline_layout=parallel")

    assert has_element?(view, "##{@card}-to-0[data-output='body']")
    refute has_element?(view, "##{@card}-to-1")
    assert has_element?(view, "##{@card}-to-0-loc-target-in option[selected][value='vars']")
    assert has_element?(view, "##{@card}-to-0-loc-target-address[value='joined']")

    type_source(view, "return res.body")
    save(view, pipeline)

    settings = stored(ctx, pipeline)
    assert settings["target"] == %{"in" => "vars", "name" => "joined"}
    refute Map.has_key?(settings, "targets")
  end

  test "Copy a value to a variable is always offered; its name field suggests the named values",
       ctx do
    pipeline = pipeline(ctx, %{})
    {:ok, view, _html} = live(ctx.conn, "/pipelines/#{pipeline.id}/flow?pipeline_layout=parallel")

    # A name the editor cannot read from the text still needs a row.
    type_source(view, ~s(outputs["x-y"] = 1\nreturn res.body))
    assert has_element?(view, "##{@card}-to-add-named")

    type_source(view, "outputs.order_id = 1\nreturn res.body")
    view |> element("##{@card}-to-add-named") |> render_click()

    suggestions =
      view
      |> element("##{@card}-to-1-key")
      |> render()
      |> LazyHTML.from_fragment()
      |> LazyHTML.attribute("data-suggestions")
      |> hd()

    assert suggestions =~ "order_id"

    # A name the script neither declares nor assigns is flagged at the row.
    key = "#{@card}-to-1-key"
    view |> element("##{key}") |> render_change(%{"_target" => [key], key => "order_idd"})
    assert view |> element("##{@card}-to-1-unknown") |> render() =~ "order_idd"

    view |> element("##{key}") |> render_change(%{"_target" => [key], key => "order_id"})
    refute has_element?(view, "##{@card}-to-1-unknown")
  end

  test "a copied named value's name is suggested from the source; the returned value stays",
       ctx do
    pipeline = pipeline(ctx, %{})
    {:ok, view, _html} = live(ctx.conn, "/pipelines/#{pipeline.id}/flow?pipeline_layout=parallel")

    type_source(view, "outputs.order_id = 1\noutputs.total = 2\nreturn res.body")

    # The names the source sets, listed with what later steps read.
    assert view |> element("##{@card}-named-order_id") |> render() =~ ".outputs.order_id"
    assert has_element?(view, "##{@card}-named-total")
    view |> element("##{@card}-to-add-named") |> render_click()

    assert has_element?(view, "##{@card}-to-0[data-output='body']")
    assert has_element?(view, "##{@card}-to-1[data-output='outputs']")

    # Nothing is filled in: the name and the variable are picked from
    # their suggestions.
    refute has_element?(view, "##{@card}-to-1-key[value]:not([value=''])")
    refute has_element?(view, "##{@card}-to-1-loc-target-address[value]:not([value=''])")
    assert has_element?(view, ~s(##{@card}-to-1-key[data-suggestions*='"order_id"']))
    assert has_element?(view, ~s(##{@card}-to-1-key[data-suggestions*='"total"']))

    key = "#{@card}-to-1-key"
    view |> element("##{key}") |> render_change(%{"_target" => [key], key => "order_id"})
    address = "#{@card}-to-1-loc-target-address"

    view
    |> element("##{address}")
    |> render_change(%{"_target" => [address], address => "order_id"})

    save(view, pipeline)
    settings = stored(ctx, pipeline)

    assert settings["targets"] == [
             %{"output" => "body", "to" => %{"in" => "response_body"}},
             %{
               "output" => "outputs",
               "key" => "order_id",
               "to" => %{"in" => "vars", "name" => "order_id"}
             }
           ]

    refute Map.has_key?(settings, "target")

    # Reloaded, the list is as saved. Not writing the returned value leaves
    # the copy alone: the returned value is then discarded, not put back.
    {:ok, view, _html} = live(ctx.conn, "/pipelines/#{pipeline.id}/flow?pipeline_layout=parallel")
    assert has_element?(view, "##{@card}-to-1-key[value='order_id']")
    view |> element("##{@card}-returned-off") |> render_click()

    assert has_element?(view, "##{@card}-to-0[data-output='outputs']")
    refute has_element?(view, "##{@card}-to-1")
    assert has_element?(view, "##{@card}-returned-none")
  end

  # An empty To list is explicit: the step writes nothing and only keeps
  # what it returns and sets in `outputs` for the steps after it; Add
  # target on it brings back the default Result row, stored as no key.
  test "Don't write it stores an empty list; Write it writes the body again", ctx do
    pipeline = pipeline(ctx, %{})
    {:ok, view, _html} = live(ctx.conn, "/pipelines/#{pipeline.id}/flow?pipeline_layout=parallel")

    view |> element("##{@card}-returned-off") |> render_click()

    refute has_element?(view, "##{@card}-to-0")
    assert view |> element("##{@card}-returned-none") |> render() =~ "Not written"

    save(view, pipeline)
    settings = stored(ctx, pipeline)
    assert settings["targets"] == []
    refute Map.has_key?(settings, "target")

    # Reloaded, the list is still empty, not the default Result row.
    {:ok, view, _html} = live(ctx.conn, "/pipelines/#{pipeline.id}/flow?pipeline_layout=parallel")
    refute has_element?(view, "##{@card}-to-0")
    assert has_element?(view, "##{@card}-returned-none")

    view |> element("##{@card}-returned-on") |> render_click()

    assert has_element?(view, "##{@card}-to-0[data-output='body']")
    refute has_element?(view, "##{@card}-to-1")
    refute has_element?(view, "##{@card}-returned-none")

    assert has_element?(
             view,
             "##{@card}-to-0-loc-target-in option[selected][value='response_body']"
           )

    save(view, pipeline)
    settings = stored(ctx, pipeline)
    refute Map.has_key?(settings, "targets")
    refute Map.has_key?(settings, "target")
  end

  # The proxy lets a script's named value set the response status (a
  # script that reads no body runs before the status line goes out); the
  # picker offered it to a Request step's status alone, so a stored one
  # showed as "(does not fit here)" and a key change reset it to a variable.
  test "a named value may set the response status, and a name change keeps it", ctx do
    pipeline =
      pipeline(ctx, %{
        "source" => "outputs.status = 503\nreturn nil",
        "targets" => [
          %{"output" => "outputs", "key" => "status", "to" => %{"in" => "response_status"}}
        ]
      })

    {:ok, view, _html} = live(ctx.conn, "/pipelines/#{pipeline.id}/flow?pipeline_layout=parallel")
    kind = "#{@card}-to-0-loc-target-in"

    assert has_element?(view, "##{@card}-to-0[data-output='outputs']")
    assert has_element?(view, "##{kind} option[selected][value='response_status']")
    refute view |> element("##{kind}") |> render() =~ "does not fit here"

    key = "#{@card}-to-0-key"
    view |> element("##{key}") |> render_change(%{"_target" => [key], key => "code"})

    assert has_element?(view, "##{kind} option[selected][value='response_status']")

    save(view, pipeline)

    assert stored(ctx, pipeline)["targets"] == [
             %{"output" => "outputs", "key" => "code", "to" => %{"in" => "response_status"}}
           ]
  end

  test "a step a save refuses is marked as a whole", ctx do
    pipeline = pipeline(ctx, %{})
    {:ok, view, _html} = live(ctx.conn, "/pipelines/#{pipeline.id}/flow?pipeline_layout=parallel")
    refute has_element?(view, "##{@card}[data-error]")
    kind = "#{@card}-to-0-loc-target-in"

    # A variable without a name: refused on save.
    view
    |> element("##{kind}")
    |> render_change(%{"_target" => [kind], kind => "vars"})

    save(view, pipeline)

    assert has_element?(view, "##{@card}[data-error='true']")

    # The message is at the To it is about, not in the step's box.
    assert view |> element("##{@card}-to-errors") |> render() =~ "variable needs a name"
    refute has_element?(view, "##{@card}-errors")
  end

  test "two rows writing one place are flagged as they are picked, in the section's words",
       ctx do
    pipeline =
      pipeline(ctx, %{
        "source" => "outputs.id = 1\nreturn res.body",
        "targets" => [
          %{"output" => "body", "to" => %{"in" => "vars", "name" => "x"}},
          %{"output" => "outputs", "key" => "id", "to" => %{"in" => "vars", "name" => "y"}}
        ]
      })

    {:ok, view, _html} = live(ctx.conn, "/pipelines/#{pipeline.id}/flow?pipeline_layout=parallel")
    refute has_element?(view, "##{@card}-to-errors")

    address = "#{@card}-to-1-loc-target-address"

    view
    |> element("##{address}")
    |> render_change(%{"_target" => [address], address => "x"})

    # At the row it is about, its fields marked, in the section's words.
    error = view |> element("##{@card}-to-1-loc-target-error") |> render()
    assert error =~ "the returned value"
    refute error =~ "row 1"
    assert has_element?(view, "##{address}[aria-invalid='true']")
    assert has_element?(view, "##{@card}-to-1-loc-target-in.alternera-input-error")
    refute has_element?(view, "##{@card}-to-errors")
  end

  test "a named value is copied to a variable-like place; a body it writes is marked", ctx do
    pipeline =
      pipeline(ctx, %{
        "source" => "outputs.id = 1\nreturn nil",
        "targets" => [%{"output" => "outputs", "to" => %{"in" => "response_body"}}]
      })

    {:ok, view, _html} = live(ctx.conn, "/pipelines/#{pipeline.id}/flow?pipeline_layout=parallel")
    kind = "#{@card}-to-0-loc-target-in"

    # The stored body stays offered and selected, marked as writing into
    # the message; the other bodies and the headers are not offered.
    assert has_element?(view, "##{kind} option[selected][value='response_body']")
    refute has_element?(view, "##{kind} option[value='response_headers']")
    assert has_element?(view, "##{kind} option[value='vars']")
    assert has_element?(view, "##{@card}-to-0-into-message")
    assert has_element?(view, "##{@card}-returned-none")
  end
end
