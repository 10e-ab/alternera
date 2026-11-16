defmodule AlterneraProxyWeb.PipelinesLive.EditorHeaderSuggestionsTest do
  @moduledoc """
  Header names and values suggested from the catalogue
  (`Editor.HeaderSuggestions`) with no source exchange: a Rewrite headers
  row, a Request step's and a Respond step's header rows, Respond's content
  type, the LocationPicker's header kinds and the condition editor's header
  conditions. A value field offers the values of the header its row names,
  on the request or the response side as the field writes.
  """

  use AlterneraProxyWeb.ConnCase, async: true
  import Phoenix.LiveViewTest
  import AlterneraProxy.TestHelpers

  alias AlterneraProxy.Pipelines.Pipeline
  alias AlterneraProxy.Plugin.Editor.LocationPicker
  alias AlterneraProxyWeb.Components.ConditionEditor

  setup %{conn: conn} do
    tenant = create_tenant(%{name: "Header Hints Tenant #{System.unique_integer([:positive])}"})

    user =
      create_user(%{
        email: "header_hints_#{System.unique_integer([:positive])}@example.com",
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
          name: "Header Hints #{System.unique_integer([:positive])}",
          host_pattern: "hints.example.com",
          priority: 50,
          before: [
            %{
              "id" => "headers",
              "plugin" => "rewrite",
              "settings" => %{
                "rewrites" => [
                  %{"type" => "headers", "set" => %{"Accept" => "", "X-Own" => ""}}
                ]
              }
            }
          ],
          implementation: [%{"id" => "upstream", "type" => "upstream"}]
        },
        authorize?: false,
        tenant: tenant.id
      )
      |> Ash.create!(tenant: tenant.id)

    {:ok, conn: log_in_user(conn, user), pipeline: pipeline}
  end

  # The values a field suggests, or nil for a plain input.
  defp suggested(html, id) do
    case html
         |> LazyHTML.from_fragment()
         |> LazyHTML.query("##{id}")
         |> LazyHTML.attribute("data-suggestions") do
      [json] -> json |> Jason.decode!() |> Enum.map(&(&1["value"] || &1))
      [] -> nil
    end
  end

  defp type_into(view, name, value) do
    view |> element("##{name}") |> render_change(%{"_target" => [name], name => value})
  end

  defp add_step(view, plugin) do
    view
    |> element("#pipeline-add-step-before")
    |> render_change(%{"_target" => ["add_step", "before"], "add_step" => %{"before" => plugin}})
  end

  @rewrite "pipeline-step-before-0-request-0"

  test "a Rewrite headers row suggests names, and the values of the header it names", %{
    conn: conn,
    pipeline: pipeline
  } do
    {:ok, view, html} = live(conn, "/pipelines/#{pipeline.id}/flow?pipeline_layout=parallel")

    names = suggested(html, "#{@rewrite}-set-0-name")
    assert "Content-Type" in names
    assert "Authorization" in names

    assert "application/json" in suggested(html, "#{@rewrite}-set-0-value")
    assert suggested(html, "#{@rewrite}-set-1-value") == nil

    html = type_into(view, "#{@rewrite}-set-1-name", "content-type")
    assert "multipart/form-data" in suggested(html, "#{@rewrite}-set-1-value")
  end

  test "Request and Respond header rows suggest their side's names and values", %{
    conn: conn,
    pipeline: pipeline
  } do
    {:ok, view, _html} = live(conn, "/pipelines/#{pipeline.id}/flow?pipeline_layout=parallel")

    add_step(view, "request")
    request = "pipeline-step-before-1"
    view |> element("##{request}-header-add") |> render_click()
    html = type_into(view, "#{request}-header-0-name", "Authorization")

    assert "Accept" in suggested(html, "#{request}-header-0-name")
    refute "Set-Cookie" in suggested(html, "#{request}-header-0-name")
    assert "Bearer " in suggested(html, "#{request}-header-0-value")

    add_step(view, "respond")
    respond = "pipeline-step-before-2"
    view |> element("##{respond}-header-add") |> render_click()
    html = type_into(view, "#{respond}-header-0-name", "Cache-Control")

    assert "Set-Cookie" in suggested(html, "#{respond}-header-0-name")
    assert "public" in suggested(html, "#{respond}-header-0-value")
    assert "application/json" in suggested(html, "#{respond}-content-type")
  end

  test "the LocationPicker's header kinds suggest the recorded names, then the catalogue" do
    hints = LocationPicker.hints(%{request_headers: [{"x-recorded", "v"}]}, %{})

    assert [%{"value" => "x-recorded"}, %{"value" => "Accept"} | _] =
             Jason.decode!(hints["request_headers"])

    assert "Set-Cookie" in (hints["response_headers"]
                            |> Jason.decode!()
                            |> Enum.map(& &1["value"]))

    assert hints["query"] == nil
  end

  describe "the condition editor" do
    defp render_rows(conditions, opts \\ []) do
      render_component(
        &ConditionEditor.rows/1,
        [conditions: conditions, target: nil, steps_before: []] ++ opts
      )
    end

    test "a header condition suggests names, recorded first, and its header's values" do
      html =
        render_rows(
          %{
            "k1" => %{
              "type" => "headers",
              "pattern" => "Accept",
              "operator" => "equals",
              "value" => ""
            }
          },
          name_suggestions: %{"headers" => ["x-seen"]}
        )

      assert ["x-seen", "Accept" | _] = suggested(html, "pipeline-condition-k1-pattern")
      assert "application/json" in suggested(html, "pipeline-condition-k1-value")
    end

    test "a query condition keeps the recorded names only" do
      html =
        render_rows(%{
          "k1" => %{"type" => "query", "pattern" => "", "operator" => "equals", "value" => ""}
        })

      assert suggested(html, "pipeline-condition-k1-pattern") == nil
    end

    test "a response header condition suggests the response side's" do
      html =
        render_rows(%{
          "k1" => %{
            "type" => "response_header",
            "name" => "Vary",
            "operator" => "equals",
            "value" => ""
          }
        })

      assert "Set-Cookie" in suggested(html, "pipeline-condition-k1-name")
      assert "Accept-Encoding" in suggested(html, "pipeline-condition-k1-value")
    end
  end
end
