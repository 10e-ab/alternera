defmodule ReactiveProxyWeb.PipelinesLive.EditorMapStepTest do
  @moduledoc """
  The Map step editor (`PipelinesLive.Plugins.MapEditor`) in the pipeline
  editor: the direction (shown, set by the section), each, output and
  missing, the field rows (add, type,
  switch between from and value, default, move, remove), "Paste rows", the
  saved settings, and a refusal of `Plugins.Map.Settings.init/1` shown at
  the step.
  """

  use ReactiveProxyWeb.ConnCase, async: true
  import Phoenix.LiveViewTest
  import ReactiveProxy.TestHelpers
  import ExUnit.CaptureLog

  alias ReactiveProxy.Pipelines.Pipeline

  setup %{conn: conn} do
    tenant = create_tenant(%{name: "Map Step Tenant #{System.unique_integer([:positive])}"})

    user =
      create_user(%{
        email: "map_step_#{System.unique_integer([:positive])}@example.com",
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
          name: "Map Pipeline #{System.unique_integer([:positive])}",
          host_pattern: "map.example.com",
          priority: 50
        },
        authorize?: false,
        tenant: tenant.id
      )
      |> Ash.create!(tenant: tenant.id)

    {:ok, conn: log_in_user(conn, user), tenant: tenant, pipeline: pipeline}
  end

  defp stored_steps(pipeline, tenant, section \\ :on_receive),
    do: Ash.get!(Pipeline, pipeline.id, authorize?: false, tenant: tenant.id) |> Map.fetch!(section)

  defp open(conn, pipeline, list \\ "on_receive") do
    {:ok, view, _html} = live(conn, "/pipelines/#{pipeline.id}/edit")

    view
    |> element("#pipeline-add-step-#{list}")
    |> render_change(%{"_target" => ["add_step", list], "add_step" => %{list => "map"}})

    view
  end

  # An input as the browser reports it: its own change event, `_target`
  # naming it.
  defp type_into(view, name, value) do
    view
    |> element("##{name}")
    |> render_change(%{"_target" => [name], name => value})
  end

  defp click(view, id), do: view |> element("##{id}") |> render_click()

  defp row_values(view) do
    view
    |> render()
    |> LazyHTML.from_fragment()
    |> LazyHTML.query("[id^='pipeline-step-on_receive-0-field-'][id$='-to']")
    |> LazyHTML.attribute("value")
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

  test "adding a Map step mounts its editor with no fields", %{conn: conn, pipeline: pipeline} do
    view = open(conn, pipeline)

    assert has_element?(view, "#pipeline-step-on_receive-0[data-plugin='map']")
    assert has_element?(view, "#pipeline-step-on_receive-0 [data-step-editor='map']")
    # Shown, not edited: the section gives the side.
    assert has_element?(view, "#pipeline-step-on_receive-0-direction[disabled]")
    assert has_element?(view, "#pipeline-step-on_receive-0-direction option[value='request'][selected]")
    assert has_element?(view, "#pipeline-step-on_receive-0-each")
    assert has_element?(view, "#pipeline-step-on_receive-0-missing")
    assert has_element?(view, "#pipeline-step-on_receive-0-fields-empty")
    # Output only means something with each.
    refute has_element?(view, "#pipeline-step-on_receive-0-output")
  end

  test "the form's settings and rows are saved as the plugin reads them", %{
    conn: conn,
    tenant: tenant,
    pipeline: pipeline
  } do
    view = open(conn, pipeline, "on_send")

    assert has_element?(view, "#pipeline-step-on_send-0-direction option[value='response'][selected]")
    type_into(view, "pipeline-step-on_send-0-each", "resultSet1")
    assert has_element?(view, "#pipeline-step-on_send-0-output")
    type_into(view, "pipeline-step-on_send-0-output", "in_place")
    type_into(view, "pipeline-step-on_send-0-missing", "omit")

    for _ <- 1..3, do: click(view, "pipeline-step-on_send-0-field-add")

    type_into(view, "pipeline-step-on_send-0-field-0-to", "company_code")
    type_into(view, "pipeline-step-on_send-0-field-0-source", "CompanyCode")
    type_into(view, "pipeline-step-on_send-0-field-1-to", "price.list")
    type_into(view, "pipeline-step-on_send-0-field-1-source", "ItemListPrice")
    type_into(view, "pipeline-step-on_send-0-field-1-default", "0")
    type_into(view, "pipeline-step-on_send-0-field-2-to", "source")
    type_into(view, "pipeline-step-on_send-0-field-2-mode", "value")
    assert has_element?(view, "#pipeline-step-on_send-0-field-2[data-field-mode='value']")
    refute has_element?(view, "#pipeline-step-on_send-0-field-2-default")
    type_into(view, "pipeline-step-on_send-0-field-2-source", ~s("erp"))

    save(view, pipeline)

    assert stored_steps(pipeline, tenant, :on_send) == [
             %{
               "id" => "map-1",
               "plugin" => "map",
               "settings" => %{
                 "each" => "resultSet1",
                 "output" => "in_place",
                 "missing" => "omit",
                 "fields" => [
                   %{"to" => "company_code", "from" => "CompanyCode"},
                   %{"to" => "price.list", "from" => "ItemListPrice", "default" => "0"},
                   %{"to" => "source", "value" => ~s("erp")}
                 ]
               }
             }
           ]
  end

  test "rows move up and down and are removed", %{
    conn: conn,
    tenant: tenant,
    pipeline: pipeline
  } do
    view = open(conn, pipeline)

    for {to, row} <- Enum.with_index(~w(a b c)) do
      click(view, "pipeline-step-on_receive-0-field-add")
      type_into(view, "pipeline-step-on_receive-0-field-#{row}-to", to)
      type_into(view, "pipeline-step-on_receive-0-field-#{row}-source", String.upcase(to))
    end

    assert row_values(view) == ~w(a b c)
    assert has_element?(view, "#pipeline-step-on_receive-0-field-0-move-up[disabled]")
    assert has_element?(view, "#pipeline-step-on_receive-0-field-2-move-down[disabled]")

    click(view, "pipeline-step-on_receive-0-field-2-move-up")
    assert row_values(view) == ~w(a c b)

    click(view, "pipeline-step-on_receive-0-field-0-move-down")
    assert row_values(view) == ~w(c a b)

    click(view, "pipeline-step-on_receive-0-field-1-remove")
    assert row_values(view) == ~w(c b)

    save(view, pipeline)

    assert [%{"settings" => %{"fields" => fields}}] = stored_steps(pipeline, tenant)
    assert fields == [%{"to" => "c", "from" => "C"}, %{"to" => "b", "from" => "B"}]
  end

  test "a blank each leaves the key out, with its output", %{
    conn: conn,
    tenant: tenant,
    pipeline: pipeline
  } do
    view = open(conn, pipeline)

    type_into(view, "pipeline-step-on_receive-0-each", "items")
    type_into(view, "pipeline-step-on_receive-0-output", "in_place")
    type_into(view, "pipeline-step-on_receive-0-each", "  ")
    refute has_element?(view, "#pipeline-step-on_receive-0-output")

    click(view, "pipeline-step-on_receive-0-field-add")
    type_into(view, "pipeline-step-on_receive-0-field-0-to", "id")
    type_into(view, "pipeline-step-on_receive-0-field-0-source", "Id")
    type_into(view, "pipeline-step-on_receive-0-field-0-default", "")

    save(view, pipeline)

    assert [%{"settings" => settings}] = stored_steps(pipeline, tenant)
    refute Map.has_key?(settings, "each")
    refute Map.has_key?(settings, "output")
    assert settings["fields"] == [%{"to" => "id", "from" => "Id"}]
  end

  test "pasted rows are appended; a line without to = from is reported", %{
    conn: conn,
    tenant: tenant,
    pipeline: pipeline
  } do
    view = open(conn, pipeline)

    click(view, "pipeline-step-on_receive-0-field-add")
    type_into(view, "pipeline-step-on_receive-0-field-0-to", "first")
    type_into(view, "pipeline-step-on_receive-0-field-0-source", "First")

    type_into(
      view,
      "pipeline-step-on_receive-0-paste",
      "  company_code =  CompanyCode \n\nnot a mapping\nprice.list = ItemListPrice\n"
    )

    capture_log(fn -> click(view, "pipeline-step-on_receive-0-paste-apply") end)

    assert row_values(view) == ~w(first company_code price.list)
    assert view |> element("#pipeline-step-on_receive-0-paste-note") |> render() =~ "3"

    save(view, pipeline)

    assert [%{"settings" => %{"fields" => fields}}] = stored_steps(pipeline, tenant)

    assert fields == [
             %{"to" => "first", "from" => "First"},
             %{"to" => "company_code", "from" => "CompanyCode"},
             %{"to" => "price.list", "from" => "ItemListPrice"}
           ]
  end

  test "a refused field is shown at the step and nothing is saved", %{
    conn: conn,
    tenant: tenant,
    pipeline: pipeline
  } do
    view = open(conn, pipeline)

    for row <- 0..1 do
      click(view, "pipeline-step-on_receive-0-field-add")
      type_into(view, "pipeline-step-on_receive-0-field-#{row}-to", "code")
      type_into(view, "pipeline-step-on_receive-0-field-#{row}-source", "Code#{row}")
    end

    capture_log(fn -> save(view, pipeline) end)

    assert view |> element("#pipeline-step-on_receive-0-errors") |> render() =~
             "field 2 (code): the same to as an earlier field"

    assert stored_steps(pipeline, tenant) == []
  end
end
