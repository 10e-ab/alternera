defmodule AlterneraProxyWeb.PipelinesLive.CallEditorInputsTest do
  @moduledoc """
  The Call step editor's inputs (spec 056 S4,
  `contracts/call-inputs-return.md` case 11, FR-067): once a callee is
  chosen, the editor lists the inputs the callee reads (its `input`
  locations, `${input.<name>}` templates, `input` conditions and Lua
  `input` reads), one field each, `<card>-input-<name>`; a value typed
  there is stored in `inputs`, and a change keeps every other setting.
  """

  use AlterneraProxyWeb.ConnCase, async: true
  import Phoenix.LiveViewTest
  import AlterneraProxy.TestHelpers
  import Ecto.Query

  alias AlterneraProxy.ListFixtures
  alias AlterneraProxy.Pipelines.Flow
  alias AlterneraProxy.Pipelines.Pipeline
  alias AlterneraProxy.Repo

  @card "pipeline-step-before-0"

  setup %{conn: conn} do
    tenant = create_tenant(%{name: "Call Inputs #{System.unique_integer([:positive])}"})

    user =
      create_user(%{
        email: "call_inputs_#{System.unique_integer([:positive])}@example.com",
        password: "Password123!",
        password_confirmation: "Password123!",
        current_tenant_id: tenant.id
      })

    {:ok, conn: log_in_user(conn, user), tenant: tenant}
  end

  defp create_pipeline(tenant, name, sections) do
    Pipeline
    |> Ash.Changeset.for_create(
      :create,
      Map.merge(
        %{
          tenant_id: tenant.id,
          name: "#{name} #{System.unique_integer([:positive])}",
          host_pattern: "#{String.downcase(name)}.example.com",
          priority: 50,
          before: [],
          implementation: [%{"id" => "next", "type" => "continue"}],
          after: []
        },
        sections
      ),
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

  # A callee that reads `item_number` in a template and
  # `skip_package_parts` in a condition.
  defp callee(tenant) do
    stamp = %{
      "id" => "stamp",
      "plugin" => "rewrite",
      "settings" => %{
        "rewrites" => [%{"type" => "headers", "set" => %{"X-Item" => "${input.item_number}"}}]
      }
    }

    choice = %{
      "id" => "skip-packages",
      "type" => "choice",
      "branches" => [
        %{
          "when" => [
            %{
              "type" => "input",
              "name" => "skip_package_parts",
              "operator" => "equals",
              "value" => "true"
            }
          ],
          "steps" => [stamp]
        }
      ],
      "otherwise" => []
    }

    create_pipeline(tenant, "Part", %{before: [choice]})
  end

  test "picking the callee lists the inputs it reads", %{conn: conn, tenant: tenant} do
    part = callee(tenant)
    main = create_pipeline(tenant, "Main", %{})

    {:ok, view, _html} = live(conn, "/pipelines/#{main.id}/edit")
    add_step(view, "call")
    refute has_element?(view, "##{@card}-input-item_number")

    view |> element("##{@card}-pipeline") |> render_change(%{"#{@card}-pipeline" => part.id})

    assert has_element?(view, "label[for='#{@card}-input-item_number']", "item_number")

    # Edit stacks the callee's editor over this one; its Close comes back.
    assert has_element?(
             view,
             "##{@card}-pipeline-edit[href='/pipelines/#{part.id}/edit'][data-return-to-current]"
           )

    # The editor is on the modal stack under its pipeline.
    assert has_element?(
             view,
             "#pipeline-editor-modal-stack[data-stack-key='pipeline:#{main.id}']" <>
               "[data-stack-title$='#{main.name}']"
           )

    assert has_element?(
             view,
             "label[for='#{@card}-input-skip_package_parts']",
             "skip_package_parts"
           )
  end

  test "Edit opens the callee on the exchange this editor previews", %{
    conn: conn,
    tenant: tenant
  } do
    part = callee(tenant)
    main = create_pipeline(tenant, "Main", %{})
    exchange = ListFixtures.create_http_exchange(tenant, %{url: "https://main.example.com/a"})

    {:ok, view, _html} = live(conn, "/pipelines/#{main.id}/edit?exchange=#{exchange.id}")
    add_step(view, "call")
    view |> element("##{@card}-pipeline") |> render_change(%{"#{@card}-pipeline" => part.id})

    assert has_element?(
             view,
             "##{@card}-pipeline-edit" <>
               "[href='/pipelines/#{part.id}/edit?exchange=#{exchange.id}']" <>
               "[data-workbench-open='pipeline:#{part.id}?exchange=#{exchange.id}']"
           )
  end

  test "the values typed are stored as inputs, beside the pipeline id", %{
    conn: conn,
    tenant: tenant
  } do
    part = callee(tenant)
    main = create_pipeline(tenant, "Main", %{})

    {:ok, view, _html} = live(conn, "/pipelines/#{main.id}/edit")
    add_step(view, "call")
    view |> element("##{@card}-pipeline") |> render_change(%{"#{@card}-pipeline" => part.id})

    type_into(view, "#{@card}-input-item_number", "${path}")
    type_into(view, "#{@card}-input-skip_package_parts", "true")
    save(view, main)

    assert [%{"plugin" => "call", "settings" => settings}] = request_steps(main, tenant)
    assert settings["pipeline_id"] == part.id

    assert Enum.sort_by(settings["inputs"], & &1["name"]) == [
             %{"name" => "item_number", "value" => "${path}"},
             %{"name" => "skip_package_parts", "value" => "true"}
           ]
  end

  test "an input field suggests the references this step can read", %{
    conn: conn,
    tenant: tenant
  } do
    part = callee(tenant)

    # A variable a step writes.
    main =
      create_pipeline(tenant, "Main", %{
        parameters: [%{"name" => "order_id", "type" => "text", "kind" => "input"}],
        after: [
          %{
            "id" => "total",
            "plugin" => "script",
            "settings" => %{
              "language" => "lua",
              "source" => "return 1",
              "target" => %{"in" => "vars", "name" => "order_total"}
            }
          }
        ]
      })

    {:ok, view, _html} = live(conn, "/pipelines/#{main.id}/edit")
    add_step(view, "call")
    view |> element("##{@card}-pipeline") |> render_change(%{"#{@card}-pipeline" => part.id})

    field =
      view
      |> render()
      |> LazyHTML.from_document()
      |> LazyHTML.query("##{@card}-input-item_number")

    assert LazyHTML.attribute(field, "data-suggest-mode") == ["template"]
    assert [json] = LazyHTML.attribute(field, "data-suggestions")
    values = json |> Jason.decode!() |> Enum.map(& &1["value"])
    assert "method" in values
    assert "input.order_id" in values
    assert "var.order_total" in values
  end

  test "a refused input shows at its field, and one with no field above the inputs",
       %{conn: conn, tenant: tenant} do
    part = callee(tenant)

    # A request step cannot read the response body; the second input
    # names nothing the callee reads, so it has no field of its own.
    call = %{
      "id" => "call",
      "plugin" => "call",
      "settings" => %{
        "pipeline_id" => part.id,
        "inputs" => [
          %{"name" => "item_number", "from" => %{"in" => "response_body"}},
          %{"value" => "x"}
        ]
      }
    }

    main = create_pipeline(tenant, "Main", %{})

    # Settings the resource refuses: written past it.
    {1, _} =
      from(p in "pipelines", where: p.id == type(^main.id, :binary_id))
      |> Repo.update_all(set: [before: [call]])

    {:ok, view, _html} = live(conn, "/pipelines/#{main.id}/edit")
    type_into(view, "#{@card}-input-skip_package_parts", "true")
    save(view, main)

    # `Call: input 1: item_number: a request step cannot read …`, at the
    # picker that shows where the input reads from.
    assert has_element?(
             view,
             "##{@card}-input-item_number-loc-source-error",
             "A request step cannot read the response body"
           )

    assert has_element?(view, "##{@card}-input-item_number-loc-source-in.alternera-input-error")
    refute has_element?(view, "##{@card}-errors", "input 1")

    # Fix it: the input with no name is refused next and shows above the
    # inputs, since no field is its. Made a template, item_number is
    # dropped until typed and then stored last, so that one is input 1.
    type_into(view, "#{@card}-input-item_number-loc-source-in", "value")
    type_into(view, "#{@card}-input-item_number", "${path}")
    save(view, main)

    refute has_element?(view, "##{@card}-input-item_number-loc-source-error")
    refute has_element?(view, "##{@card}-input-item_number-error")
    assert has_element?(view, "##{@card}-inputs-error-0", "Input 1: an input needs a name")
    refute has_element?(view, "##{@card}-errors", "input 1")
  end

  test "an input read from a place shows the place, which can be changed or made a template",
       %{conn: conn, tenant: tenant} do
    part = callee(tenant)

    call = %{
      "id" => "call",
      "plugin" => "call",
      "settings" => %{
        "pipeline_id" => part.id,
        "inputs" => [
          %{"name" => "item_number", "from" => %{"in" => "request_headers", "name" => "X-Part"}}
        ]
      }
    }

    main = create_pipeline(tenant, "Main", %{before: [call]})
    {:ok, view, _html} = live(conn, "/pipelines/#{main.id}/edit")

    # The place, not an empty text field with a placeholder.
    refute has_element?(view, "##{@card}-input-item_number")

    assert has_element?(
             view,
             "##{@card}-input-item_number-loc-source-in option[value=request_headers][selected]"
           )

    assert has_element?(view, "##{@card}-input-item_number-loc-source-address[value=X-Part]")

    type_into(view, "#{@card}-input-item_number-loc-source-address", "X-Order")
    save(view, main)

    assert [%{"settings" => %{"inputs" => [input]}}] = request_steps(main, tenant)

    assert input == %{
             "name" => "item_number",
             "from" => %{"in" => "request_headers", "name" => "X-Order"}
           }

    # Text or a template: nothing typed passes nothing, as an emptied field
    # does, and the field is a template field from then on.
    type_into(view, "#{@card}-input-item_number-loc-source-in", "value")
    refute has_element?(view, "##{@card}-input-item_number-loc-source-in")
    assert has_element?(view, "##{@card}-input-item_number[placeholder='(not passed)']")

    type_into(view, "#{@card}-input-item_number", "${path}")
    save(view, main)

    assert [%{"settings" => %{"inputs" => [input]}}] = request_steps(main, tenant)
    assert input == %{"name" => "item_number", "value" => "${path}"}
  end

  test "a For each step stores its array and its limits", %{conn: conn, tenant: tenant} do
    part = callee(tenant)
    card = "pipeline-step-before-1"

    orders = %{
      "id" => "orders",
      "plugin" => "script",
      "settings" => %{
        "source" => "return '[]'",
        "targets" => [%{"output" => "body", "to" => %{"in" => "vars", "name" => "orders"}}]
      }
    }

    main = create_pipeline(tenant, "Each", %{before: [orders]})

    {:ok, view, _html} = live(conn, "/pipelines/#{main.id}/edit")
    add_step(view, "for_each")
    view |> element("##{card}-pipeline") |> render_change(%{"#{card}-pipeline" => part.id})
    type_into(view, "#{card}-loc-source-address", "orders")
    type_into(view, "#{card}-on-item-error", "collect")
    type_into(view, "#{card}-on-empty", "skip")
    type_into(view, "#{card}-max-items", "50")
    save(view, main)

    assert [_orders, %{"type" => "for_each", "settings" => settings}] =
             request_steps(main, tenant)

    assert settings["pipeline_id"] == part.id
    assert settings["each"] == %{"in" => "vars", "name" => "orders"}
    assert settings["on_item_error"] == "collect"
    assert settings["on_empty"] == "skip"
    assert settings["max_items"] == 50

    # Fail is stored as itself; Return an empty list, the default, removes it.
    type_into(view, "#{card}-on-empty", "fail")
    save(view, main)
    assert [_orders, %{"settings" => %{"on_empty" => "fail"}}] = request_steps(main, tenant)

    type_into(view, "#{card}-on-empty", "run")
    save(view, main)
    assert [_orders, %{"settings" => settings}] = request_steps(main, tenant)
    refute Map.has_key?(settings, "on_empty")
  end

  test "a For each's array can be the request body, whole or by a path",
       %{conn: conn, tenant: tenant} do
    part = callee(tenant)
    card = "pipeline-step-before-0"
    main = create_pipeline(tenant, "EachBody", %{before: []})

    {:ok, view, _html} = live(conn, "/pipelines/#{main.id}/edit")
    add_step(view, "for_each")
    view |> element("##{card}-pipeline") |> render_change(%{"#{card}-pipeline" => part.id})

    type_into(view, "#{card}-loc-source-in", "request_body")
    assert has_element?(view, ~s|##{card}-loc-source-in option[value="request_body"][selected]|)

    type_into(view, "#{card}-loc-source-address", "$.items")
    save(view, main)

    assert [%{"settings" => %{"each" => each}}] = request_steps(main, tenant)
    assert each == %{"in" => "request_body", "path" => "$.items"}
  end

  test "a change keeps the settings it does not touch", %{conn: conn, tenant: tenant} do
    part = callee(tenant)

    main =
      create_pipeline(tenant, "Main", %{
        before: [
          %{
            "id" => "get",
            "plugin" => "call",
            "settings" => %{
              "pipeline_id" => part.id,
              "inputs" => [%{"name" => "item_number", "value" => "AB-12"}],
              "targets" => [%{"output" => "body", "to" => %{"in" => "vars", "name" => "part"}}]
            }
          }
        ]
      })

    {:ok, view, _html} = live(conn, "/pipelines/#{main.id}/edit")
    assert has_element?(view, "##{@card}-input-item_number[value='AB-12']")

    type_into(view, "#{@card}-input-skip_package_parts", "true")
    save(view, main)

    assert [%{"settings" => settings}] = request_steps(main, tenant)
    assert settings["pipeline_id"] == part.id

    assert settings["targets"] == [
             %{"output" => "body", "to" => %{"in" => "vars", "name" => "part"}}
           ]

    assert %{"name" => "item_number", "value" => "AB-12"} in settings["inputs"]
    assert %{"name" => "skip_package_parts", "value" => "true"} in settings["inputs"]
  end
end
