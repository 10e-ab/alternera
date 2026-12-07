defmodule AlterneraWeb.PipelinesLive.EditorSetTest do
  @moduledoc """
  The Set step editor (`Alternera.Plugins.Set.Editor`) in the pipeline
  editor: no direction field, rows added, moved and removed, a row's mode,
  To and From through the pickers, If missing, Text and JSON with a parse
  problem under the field, the saved settings, a refusal shown at its row,
  and read-only (its controls disabled).
  """

  use AlterneraWeb.ConnCase, async: true
  import Phoenix.LiveViewTest
  import Alternera.TestHelpers

  alias Alternera.Pipelines.Flow
  alias Alternera.Pipelines.Pipeline
  alias Alternera.Plugins.Set.Editor

  @card "pipeline-step-before-0"

  setup %{conn: conn} do
    tenant = create_tenant(%{name: "Set Step Tenant #{System.unique_integer([:positive])}"})

    user =
      create_user(%{
        email: "set_step_#{System.unique_integer([:positive])}@example.com",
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
          name: "Set Pipeline #{System.unique_integer([:positive])}",
          host_pattern: "set.example.com",
          priority: 50,
          implementation: [%{"id" => "upstream", "type" => "upstream"}]
        },
        authorize?: false,
        tenant: tenant.id
      )
      |> Ash.create!(tenant: tenant.id)

    {:ok, conn: log_in_user(conn, user), tenant: tenant, pipeline: pipeline}
  end

  defp stored(pipeline, tenant, side \\ :request) do
    [%{"plugin" => "set", "settings" => settings}] =
      Pipeline
      |> Ash.get!(pipeline.id, authorize?: false, tenant: tenant.id)
      |> Flow.split()
      |> Map.fetch!(side)

    settings
  end

  defp open(conn, pipeline, list \\ "before") do
    {:ok, view, _html} = live(conn, "/pipelines/#{pipeline.id}/flow?pipeline_layout=parallel")

    view
    |> element("#pipeline-add-step-#{list}")
    |> render_change(%{"_target" => ["add_step", list], "add_step" => %{list => "set"}})

    view
  end

  defp type_into(view, name, value) do
    view
    |> element("##{name}")
    |> render_change(%{"_target" => [name], name => value})
  end

  defp click(view, id), do: view |> element("##{id}") |> render_click()

  defp add_row(view, card \\ @card), do: click(view, "#{card}-value-add")

  defp pick(view, row, role, kind, address, card \\ @card) do
    type_into(view, "#{card}-value-#{row}-loc-#{role}-in", kind)
    if address, do: type_into(view, "#{card}-value-#{row}-loc-#{role}-address", address)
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

  test "adding a Set step mounts its editor with no rows", %{conn: conn, pipeline: pipeline} do
    view = open(conn, pipeline)

    assert has_element?(view, "##{@card} [data-step-editor='set'][data-side='request']")
    assert has_element?(view, "##{@card}-values-empty")
    refute has_element?(view, "##{@card}-direction")
  end

  test "a new Set step starts with On failure: go on", %{
    conn: conn,
    tenant: tenant,
    pipeline: pipeline
  } do
    view = open(conn, pipeline)
    add_row(view)
    type_into(view, "#{@card}-value-0-loc-target-address", "X-Env")
    type_into(view, "#{@card}-value-0-text", "staging")
    save(view, pipeline)

    assert [%{"plugin" => "set"} = step] =
             Pipeline
             |> Ash.get!(pipeline.id, authorize?: false, tenant: tenant.id)
             |> Flow.split()
             |> Map.fetch!(:request)

    assert step["on_error"] == "continue"
    assert has_element?(view, "##{@card} option[value='continue'][selected]")
  end

  test "From, Text and JSON rows are saved with only the keys the plugin reads", %{
    conn: conn,
    tenant: tenant,
    pipeline: pipeline
  } do
    view = open(conn, pipeline)
    for _ <- 1..3, do: add_row(view)

    pick(view, 0, "target", "request_body", "user.id")
    type_into(view, "#{@card}-value-0-mode", "from")
    assert has_element?(view, "##{@card}-value-0[data-value-mode='from']")
    pick(view, 0, "source", "request_headers", "X-User-Id")
    type_into(view, "#{@card}-value-0-default", "anonymous")

    type_into(view, "#{@card}-value-1-loc-target-address", "X-Env")
    type_into(view, "#{@card}-value-1-text", "${method}")

    pick(view, 2, "target", "vars", "limits")
    type_into(view, "#{@card}-value-2-mode", "json")
    assert has_element?(view, "##{@card}-value-2[data-value-mode='json']")
    type_into(view, "#{@card}-value-2-text", ~s({"per_minute": 60}))

    save(view, pipeline)

    assert stored(pipeline, tenant) == %{
             "values" => [
               %{
                 "to" => %{"in" => "request_body", "path" => "user.id"},
                 "from" => %{"in" => "request_headers", "name" => "X-User-Id"},
                 "default" => "anonymous"
               },
               %{
                 "to" => %{"in" => "request_headers", "name" => "X-Env"},
                 "value" => "${method}"
               },
               %{"to" => %{"in" => "vars", "name" => "limits"}, "value" => %{"per_minute" => 60}}
             ]
           }

    # Read back, each row shows as what it is.
    {:ok, view, _html} = live(conn, "/pipelines/#{pipeline.id}/flow?pipeline_layout=parallel")
    assert has_element?(view, "##{@card}-value-0[data-value-mode='from']")
    assert has_element?(view, "##{@card}-value-0-default[value='anonymous']")
    assert has_element?(view, "##{@card}-value-1[data-value-mode='text']")
    assert has_element?(view, "##{@card}-value-2[data-value-mode='json']")
  end

  test "a later row may read the variable an earlier row of the step writes", %{
    conn: conn,
    tenant: tenant,
    pipeline: pipeline
  } do
    view = open(conn, pipeline)
    add_row(view)
    add_row(view)
    pick(view, 0, "target", "vars", "id")
    type_into(view, "#{@card}-value-0-text", "abc")
    type_into(view, "#{@card}-value-1-loc-target-address", "X-Id")
    type_into(view, "#{@card}-value-1-text", "${var.id}")
    save(view, pipeline)

    assert [_, %{"value" => "${var.id}"}] = stored(pipeline, tenant)["values"]
  end

  test "a whole body is kept explicit in a row, on both pickers", %{
    conn: conn,
    tenant: tenant,
    pipeline: pipeline
  } do
    view = open(conn, pipeline)
    add_row(view)
    type_into(view, "#{@card}-value-0-mode", "from")
    pick(view, 0, "target", "request_body", nil)
    pick(view, 0, "source", "vars", "id")
    pick(view, 0, "source", "request_body", nil)
    save(view, pipeline)

    assert [%{"to" => %{"in" => "request_body"}, "from" => %{"in" => "request_body"}}] =
             stored(pipeline, tenant)["values"]
  end

  test "leaving From drops the location and the default", %{
    conn: conn,
    tenant: tenant,
    pipeline: pipeline
  } do
    view = open(conn, pipeline)
    add_row(view)
    type_into(view, "#{@card}-value-0-loc-target-address", "X-A")
    type_into(view, "#{@card}-value-0-mode", "from")
    type_into(view, "#{@card}-value-0-default", "x")
    type_into(view, "#{@card}-value-0-mode", "text")
    refute has_element?(view, "##{@card}-value-0-default")
    type_into(view, "#{@card}-value-0-text", "plain")
    save(view, pipeline)

    assert [row] = stored(pipeline, tenant)["values"]
    assert row == %{"to" => %{"in" => "request_headers", "name" => "X-A"}, "value" => "plain"}
  end

  test "JSON that does not parse shows under the field and leaves the settings valid", %{
    conn: conn,
    tenant: tenant,
    pipeline: pipeline
  } do
    view = open(conn, pipeline)
    add_row(view)
    pick(view, 0, "target", "vars", "limits")
    type_into(view, "#{@card}-value-0-mode", "json")
    refute has_element?(view, "##{@card}-value-0-text-error")

    type_into(view, "#{@card}-value-0-text", ~s({"a": 1}))
    type_into(view, "#{@card}-value-0-text", ~s({"a": ))

    assert has_element?(view, "##{@card}-value-0-text-error")
    assert view |> element("##{@card}-value-0-text") |> render() =~ "{&quot;a&quot;: "

    # JSON null is no value to the plugin, so it is refused here.
    type_into(view, "#{@card}-value-0-text", "null")
    assert has_element?(view, "##{@card}-value-0-text-error")

    save(view, pipeline)
    assert [%{"value" => %{"a" => 1}}] = stored(pipeline, tenant)["values"]

    type_into(view, "#{@card}-value-0-text", "[1, 2]")
    refute has_element?(view, "##{@card}-value-0-text-error")
    save(view, pipeline)
    assert [%{"value" => [1, 2]}] = stored(pipeline, tenant)["values"]
  end

  test "a JSON string stays JSON in the field and survives the next edit", %{
    conn: conn,
    tenant: tenant,
    pipeline: pipeline
  } do
    view = open(conn, pipeline)
    add_row(view)
    pick(view, 0, "target", "vars", "name")
    type_into(view, "#{@card}-value-0-mode", "json")
    type_into(view, "#{@card}-value-0-text", ~s("Ada"))

    assert has_element?(view, "##{@card}-value-0[data-value-mode='json']")
    assert view |> element("##{@card}-value-0-text") |> render() =~ "&quot;Ada&quot;"

    # Back to Text it is the text itself.
    type_into(view, "#{@card}-value-0-mode", "text")
    assert view |> element("##{@card}-value-0-text") |> render() =~ ">Ada<"
    save(view, pipeline)
    assert [%{"value" => "Ada"}] = stored(pipeline, tenant)["values"]
  end

  test "rows move and are removed, a draft moving with its row", %{
    conn: conn,
    tenant: tenant,
    pipeline: pipeline
  } do
    view = open(conn, pipeline)
    for _ <- 1..3, do: add_row(view)

    for {name, row} <- Enum.with_index(~w(a b c)) do
      pick(view, row, "target", "vars", name)
    end

    assert has_element?(view, "##{@card}-value-0-move-up[disabled]")
    assert has_element?(view, "##{@card}-value-2-move-down[disabled]")

    type_into(view, "#{@card}-value-2-mode", "json")
    type_into(view, "#{@card}-value-2-text", "{")
    assert has_element?(view, "##{@card}-value-2-text-error")

    click(view, "#{@card}-value-2-move-up")
    assert has_element?(view, "##{@card}-value-1-text-error")
    refute has_element?(view, "##{@card}-value-2-text-error")

    click(view, "#{@card}-value-0-remove")
    assert has_element?(view, "##{@card}-value-0-text-error")

    save(view, pipeline)

    assert ["c", "b"] =
             Enum.map(stored(pipeline, tenant)["values"], & &1["to"]["name"])
  end

  test "a response step can write the response status, which takes no name", %{
    conn: conn,
    tenant: tenant,
    pipeline: pipeline
  } do
    view = open(conn, pipeline, "after")
    card = "pipeline-step-after-0"
    add_row(view, card)

    # The response status takes no name, and only the response side has it.
    pick(view, 0, "target", "response_status", nil, card)
    type_into(view, "#{card}-value-0-text", "201")
    refute has_element?(view, "##{card}-value-0-loc-target-address")
    save(view, pipeline)

    assert [%{"to" => %{"in" => "response_status"}, "value" => "201"}] =
             stored(pipeline, tenant, :response)["values"]
  end

  test "the request side offers no response status", %{conn: conn, pipeline: pipeline} do
    view = open(conn, pipeline)
    add_row(view)

    refute has_element?(view, "##{@card}-value-0-loc-target-in option[value='response_status']")
    assert has_element?(view, "##{@card}-value-0-loc-target-in option[value='request_headers']")
  end

  test "a refusal shows at its row and not in the step's box", %{
    conn: conn,
    pipeline: pipeline
  } do
    view = open(conn, pipeline)
    add_row(view)
    add_row(view)

    # No name on a header (row 1), which the plugin cannot write.
    type_into(view, "#{@card}-value-0-loc-target-address", "X-A")
    save(view, pipeline)

    assert has_element?(view, "##{@card}-value-1-loc-target-error")
    refute has_element?(view, "##{@card}-value-0-loc-target-error")
    refute has_element?(view, "##{@card}-errors")
  end

  test "a refusal shows under the picker its key names, whatever its words", %{
    conn: conn,
    pipeline: pipeline
  } do
    view = open(conn, pipeline)
    add_row(view)
    pick(view, 0, "target", "vars", nil)
    save(view, pipeline)

    assert has_element?(view, "##{@card}-value-0-loc-target-error")
    refute has_element?(view, "##{@card}-value-0-error")
    refute has_element?(view, "##{@card}-errors")
  end

  test "read-only disables every control" do
    html =
      render_component(Editor,
        id: "set-editor",
        prefix: "step",
        node_key: "k",
        notify: nil,
        read_only: true,
        settings: %{
          "direction" => "request",
          "values" => [
            %{"to" => %{"in" => "vars", "name" => "a"}, "from" => %{"in" => "request_body"}}
          ]
        }
      )

    document = LazyHTML.from_fragment(html)
    assert Enum.count(LazyHTML.query(document, "fieldset#step-values[disabled]")) == 1
    assert Enum.count(LazyHTML.query(document, "fieldset#step-values #step-value-add")) == 1

    assert Enum.count(
             LazyHTML.query(document, "fieldset#step-values #step-value-0-loc-source-in")
           ) == 1
  end
end
