defmodule ReactiveProxyWeb.PipelinesLive.EditorBodyTransformationsTest do
  @moduledoc """
  Body transformations in a pipeline's Request Transform and Response
  Transform steps: both steps' pickers offer the type, a row's action select switches the inputs and the stored
  fields, an invalid one is refused without being saved, the note under the
  step follows the tenant's body transformations setting, and the pipeline
  detail panel names them.
  """

  # async: false — the editor reads the body transformations setting from
  # the application-wide settings cache. An async test gets a cache instance
  # of its own, which the LiveView process does not see.
  use ReactiveProxyWeb.ConnCase, async: false
  import Phoenix.LiveViewTest
  import ReactiveProxy.TestHelpers
  import ExUnit.CaptureLog

  alias ReactiveProxy.Pipelines.Pipeline

  @method %{"type" => "method", "value" => "POST"}
  @append %{"type" => "body", "action" => "append", "value" => "!"}

  setup %{conn: conn} do
    tenant =
      create_tenant(%{name: "Pipeline Body Tx Tenant #{System.unique_integer([:positive])}"})

    user =
      create_user(%{
        email: "pipeline_body_tx_#{System.unique_integer([:positive])}@example.com",
        password: "Password123!",
        password_confirmation: "Password123!",
        current_tenant_id: tenant.id
      })

    {:ok, conn: log_in_user(conn, user), tenant: tenant}
  end

  # A pipeline with a Request Transform step (step 0) and a Response
  # Transform step (step 1), holding the lists `by_side` names.
  defp create_pipeline(tenant, by_side) do
    Pipeline
    |> Ash.Changeset.for_create(
      :create,
      %{
        tenant_id: tenant.id,
        name: "Body Tx Pipeline #{System.unique_integer([:positive])}",
        host_pattern: "api.example.com",
        priority: 50,
        conditions: [@method],
        steps: [
          %{
            "plugin" => "request_transform",
            "settings" => %{"transformations" => Map.get(by_side, "request", [])}
          },
          %{
            "plugin" => "response_transform",
            "settings" => %{"transformations" => Map.get(by_side, "response", [])}
          }
        ]
      },
      authorize?: false,
      tenant: tenant.id
    )
    |> Ash.create!(tenant: tenant.id)
  end

  # The stored list of one side's step.
  defp stored(pipeline, tenant, side) do
    [
      %{"plugin" => "request_transform", "settings" => request},
      %{"plugin" => "response_transform", "settings" => response}
    ] = Ash.get!(Pipeline, pipeline.id, authorize?: false, tenant: tenant.id).steps

    settings = if side == "request", do: request, else: response
    Map.get(settings, "transformations", [])
  end

  # The step of each side in `create_pipeline/2`'s pipeline.
  defp step("request"), do: 0
  defp step("response"), do: 1

  # Adds a body transformation on `side` through its picker and returns the
  # row of the new transformation.
  defp add_body_transformation(view, side) do
    row = view |> render() |> rows(side) |> length()
    name = "pipeline-step-#{step(side)}-add-#{side}"

    view
    |> element("##{name}")
    |> render_change(%{name => "body"})

    assert length(rows(render(view), side)) == row + 1
    row
  end

  defp rows(html, side) do
    ~r/id="pipeline-step-#{step(side)}-#{side}-(\d+)"/
    |> Regex.scan(html, capture: :all_but_first)
    |> List.flatten()
    |> Enum.uniq()
  end

  defp choose_action(view, side, row, action) do
    name = "pipeline-step-#{step(side)}-#{side}-#{row}-action"

    view
    |> element("##{name}")
    |> render_change(%{"_target" => [name], name => action})
  end

  # A field as the browser reports it while it is typed: its own change
  # event, `_target` naming it.
  defp type_into(view, side, row, field, value) do
    name = "pipeline-step-#{step(side)}-#{side}-#{row}-#{field}"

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

  describe "adding and saving" do
    test "both pickers offer Body and say it holds the body", %{conn: conn, tenant: tenant} do
      pipeline = create_pipeline(tenant, %{})
      {:ok, view, _html} = live(conn, "/pipelines/#{pipeline.id}/edit")

      for side <- ~w(request response) do
        option =
          view
          |> element("#pipeline-step-#{step(side)}-add-#{side} option[value='body']")
          |> render()

        assert option =~ "Body (holds the body in memory)"

        option =
          view
          |> element("#pipeline-step-#{step(side)}-add-#{side} option[value='headers']")
          |> render()

        refute option =~ "holds the body in memory"
      end
    end

    test "a request body append saves its action and value", %{conn: conn, tenant: tenant} do
      pipeline = create_pipeline(tenant, %{})
      {:ok, view, _html} = live(conn, "/pipelines/#{pipeline.id}/edit")

      key = add_body_transformation(view, "request")
      choose_action(view, "request", key, "append")
      type_into(view, "request", key, "value", "!")

      save(view, pipeline)

      assert stored(pipeline, tenant, "request") == [@append]
      assert stored(pipeline, tenant, "response") == []
    end

    test "a response regex replace saves its pattern and replacement", %{
      conn: conn,
      tenant: tenant
    } do
      pipeline = create_pipeline(tenant, %{})
      {:ok, view, _html} = live(conn, "/pipelines/#{pipeline.id}/edit")

      key = add_body_transformation(view, "response")
      choose_action(view, "response", key, "regex_replace")
      type_into(view, "response", key, "pattern", "a+")
      type_into(view, "response", key, "replacement", "b")

      save(view, pipeline)

      assert stored(pipeline, tenant, "response") == [
               %{
                 "type" => "body",
                 "action" => "regex_replace",
                 "pattern" => "a+",
                 "replacement" => "b"
               }
             ]

      assert stored(pipeline, tenant, "request") == []
    end

    test "JSON set, remove and merge save the fields their action reads", %{
      conn: conn,
      tenant: tenant
    } do
      pipeline = create_pipeline(tenant, %{})
      {:ok, view, _html} = live(conn, "/pipelines/#{pipeline.id}/edit")

      set = add_body_transformation(view, "request")
      choose_action(view, "request", set, "json_set")
      type_into(view, "request", set, "field", "user.name")
      type_into(view, "request", set, "value", ~s("Ada"))

      remove = add_body_transformation(view, "response")
      choose_action(view, "response", remove, "json_remove")
      type_into(view, "response", remove, "field", "user.password")

      merge = add_body_transformation(view, "response")
      choose_action(view, "response", merge, "json_merge")
      type_into(view, "response", merge, "value", ~s({"debug": true}))

      save(view, pipeline)

      assert stored(pipeline, tenant, "request") == [
               %{
                 "type" => "body",
                 "action" => "json_set",
                 "field" => "user.name",
                 "value" => ~s("Ada")
               }
             ]

      # Rows keep the order they were added in.
      assert stored(pipeline, tenant, "response") == [
               %{"type" => "body", "action" => "json_remove", "field" => "user.password"},
               %{"type" => "body", "action" => "json_merge", "value" => ~s({"debug": true})}
             ]
    end

    test "switching the action switches the inputs and drops unused fields", %{
      conn: conn,
      tenant: tenant
    } do
      pipeline = create_pipeline(tenant, %{})
      {:ok, view, _html} = live(conn, "/pipelines/#{pipeline.id}/edit")

      key = add_body_transformation(view, "request")
      prefix = "#pipeline-step-0-request-#{key}"

      # A new row replaces the body: one value input.
      assert has_element?(view, "#{prefix}-value")
      refute has_element?(view, "#{prefix}-pattern")
      refute has_element?(view, "#{prefix}-field")

      choose_action(view, "request", key, "regex_replace")
      assert has_element?(view, "#{prefix}-pattern")
      assert has_element?(view, "#{prefix}-replacement")
      refute has_element?(view, "#{prefix}-value")
      assert has_element?(view, "#{prefix}-action option[value='regex_replace'][selected]")

      type_into(view, "request", key, "pattern", "x")

      choose_action(view, "request", key, "json_remove")
      assert has_element?(view, "#{prefix}-field")
      refute has_element?(view, "#{prefix}-pattern")
      refute has_element?(view, "#{prefix}-value")

      choose_action(view, "request", key, "json_set")
      assert has_element?(view, "#{prefix}-field")
      assert has_element?(view, "#{prefix}-value")

      type_into(view, "request", key, "field", "a")
      save(view, pipeline)

      # The pattern of the earlier action is not carried into the stored row.
      assert stored(pipeline, tenant, "request") == [
               %{"type" => "body", "action" => "json_set", "field" => "a", "value" => ""}
             ]
    end

    test "an invalid body transformation shows the save error and is not stored", %{
      conn: conn,
      tenant: tenant
    } do
      pipeline = create_pipeline(tenant, %{})
      {:ok, view, _html} = live(conn, "/pipelines/#{pipeline.id}/edit")

      key = add_body_transformation(view, "request")
      choose_action(view, "request", key, "regex_replace")
      type_into(view, "request", key, "pattern", "(")

      # The refusal is logged as an error; keep it out of the test output.
      capture_log(fn -> save(view, pipeline) end)

      assert render(view) =~ "does not compile"
      assert stored(pipeline, tenant, "request") == []
    end
  end

  describe "the note under the step" do
    test "renders nothing without a body transformation", %{conn: conn, tenant: tenant} do
      pipeline = create_pipeline(tenant, %{})
      {:ok, view, _html} = live(conn, "/pipelines/#{pipeline.id}/edit")

      for index <- [0, 1] do
        refute has_element?(view, "#pipeline-step-#{index}-body-transformation-off-note")
        refute has_element?(view, "#pipeline-step-#{index}-body-transformation-cost-note")
      end
    end

    test "with body transformations off, says they are skipped and links to the setting", %{
      conn: conn,
      tenant: tenant
    } do
      pipeline = create_pipeline(tenant, %{"response" => [@append]})
      {:ok, view, _html} = live(conn, "/pipelines/#{pipeline.id}/edit")

      # The response step has the body transformation; the request step not.
      refute has_element?(view, "#pipeline-step-0-body-transformation-off-note")

      note = view |> element("#pipeline-step-1-body-transformation-off-note") |> render()
      assert note =~ "Body transformations are off for this tenant"
      assert note =~ "skipped"
      assert note =~ "Allow body transformations"

      assert has_element?(
               view,
               "#pipeline-step-1-body-transformation-off-note a#pipeline-step-1-body-transformation-settings-link[href='/tenants/#{tenant.id}?tenants_tab=settings']"
             )

      refute has_element?(view, "#pipeline-step-1-body-transformation-cost-note")
    end

    test "appears as soon as a body transformation is added", %{conn: conn, tenant: tenant} do
      pipeline = create_pipeline(tenant, %{})
      {:ok, view, _html} = live(conn, "/pipelines/#{pipeline.id}/edit")

      add_body_transformation(view, "request")

      assert has_element?(view, "#pipeline-step-0-body-transformation-off-note")
    end

    test "with body transformations on, says what it costs, shows the cap and the exceptions", %{
      conn: conn,
      tenant: tenant
    } do
      pipeline = create_pipeline(tenant, %{"request" => [@append]})

      # The cache entry is what the editor reads; write it last, after every
      # other write of the setup.
      update_tenant_and_sync(tenant, %{
        body_transformations_enabled: true,
        body_inspect_max_bytes: 2_097_152
      })

      {:ok, view, _html} = live(conn, "/pipelines/#{pipeline.id}/edit")

      note = view |> element("#pipeline-step-0-body-transformation-cost-note") |> render()
      assert note =~ "2 MB"
      assert note =~ "re-compresses"
      assert note =~ "The upstream gets nothing until the whole body has arrived"
      assert note =~ "206"
      assert note =~ "text/event-stream"
      refute has_element?(view, "#pipeline-step-0-body-transformation-off-note")
    end
  end

  test "the pipeline detail panel names the body transformations", %{conn: conn, tenant: tenant} do
    pipeline =
      create_pipeline(tenant, %{
        "request" => [
          @append,
          %{
            "type" => "body",
            "action" => "json_set",
            "field" => "user.name",
            "value" => ~s("Ada")
          }
        ],
        "response" => [
          %{
            "type" => "body",
            "action" => "regex_replace",
            "pattern" => "a+",
            "replacement" => "b"
          },
          %{"type" => "body", "action" => "json_remove", "field" => "user.password"}
        ]
      })

    {:ok, view, _html} = live(conn, "/pipelines?pipelines_view=table")
    render_click(view, "toggle_expand", %{"id" => pipeline.id})
    html = render(view)

    assert html =~ "append &quot;!&quot;"
    assert html =~ "json_set user.name = &quot;Ada&quot;"
    assert html =~ "regex_replace /a+/ → b"
    assert html =~ "json_remove user.password"
  end
end
