defmodule ReactiveProxyWeb.PipelinesLive.EditorStepDirectionTest do
  @moduledoc """
  A Rewrite or Transform step's direction in the pipeline editor: the step
  header names it after the plugin, and switching a Rewrite step to the
  response flags the rows the response does not take, with a notice whose
  "Remove them" drops them. Nothing is dropped without that click; saving
  with a flagged row is refused at the step; switching back clears the
  flags. Transform actions work on both sides and are never flagged.
  """

  use ReactiveProxyWeb.ConnCase, async: true
  import Phoenix.LiveViewTest
  import ReactiveProxy.TestHelpers
  import ExUnit.CaptureLog

  alias ReactiveProxy.Licensing
  alias ReactiveProxy.Pipelines.Pipeline

  setup %{conn: conn} do
    Licensing.put_test_override(:features, %{configuration_plugin: true})
    on_exit(fn -> Licensing.delete_test_override(:features) end)

    tenant = create_tenant(%{name: "Direction Tenant #{System.unique_integer([:positive])}"})

    user =
      create_user(%{
        email: "direction_#{System.unique_integer([:positive])}@example.com",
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
          name: "Direction Pipeline #{System.unique_integer([:positive])}",
          host_pattern: "direction.example.com",
          priority: 50
        },
        authorize?: false,
        tenant: tenant.id
      )
      |> Ash.create!(tenant: tenant.id)

    {:ok, conn: log_in_user(conn, user), tenant: tenant, pipeline: pipeline}
  end

  defp add_step(view, plugin) do
    view
    |> element("#pipeline-add-step-picker")
    |> render_change(%{"step_plugin" => plugin})
  end

  defp direction(view, index, side) do
    name = "pipeline-step-#{index}-direction"
    view |> element("##{name}") |> render_change(%{name => side})
  end

  defp add(view, index, side, type) do
    name = "pipeline-step-#{index}-add-#{side}"
    view |> element("##{name}") |> render_change(%{name => type})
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

  defp stored(pipeline, tenant),
    do: Ash.get!(Pipeline, pipeline.id, authorize?: false, tenant: tenant.id)

  # A request Rewrite step with a path rewrite (row 0) and a header row
  # (row 1).
  defp path_and_headers(view) do
    add_step(view, "rewrite")
    add(view, 0, "request", "path")
    type_into(view, "pipeline-step-0-request-0-new_path", "/v2")
    add(view, 0, "request", "headers")
  end

  describe "the step header" do
    test "names the direction of a Rewrite and a Transform step, not of Configuration", %{
      conn: conn,
      pipeline: pipeline
    } do
      {:ok, view, _html} = live(conn, "/pipelines/#{pipeline.id}/edit")

      add_step(view, "rewrite")
      add_step(view, "transform")
      add_step(view, "configuration")

      assert has_element?(view, "#pipeline-step-0-side[data-side='request']", "Request")
      assert has_element?(view, "#pipeline-step-1-side[data-side='request']", "Request")
      refute has_element?(view, "#pipeline-step-2-side")

      direction(view, 1, "response")
      assert has_element?(view, "#pipeline-step-1-side[data-side='response']", "Response")
      assert has_element?(view, "#pipeline-step-0-side[data-side='request']")
    end
  end

  describe "switching a Rewrite step to the response" do
    test "flags the rows the response does not take, keeps them, and leaves headers alone", %{
      conn: conn,
      pipeline: pipeline
    } do
      {:ok, view, _html} = live(conn, "/pipelines/#{pipeline.id}/edit")
      path_and_headers(view)

      refute has_element?(view, "#pipeline-step-0-disallowed-notice")
      refute has_element?(view, "#pipeline-step-0-request-0-disallowed")

      direction(view, 0, "response")

      assert has_element?(view, "#pipeline-step-0-disallowed-notice", "1 rewrite")
      assert has_element?(view, "#pipeline-step-0-remove-disallowed")
      assert has_element?(view, "#pipeline-step-0-response-0[data-disallowed]")
      assert has_element?(view, "#pipeline-step-0-response-0-disallowed", "headers only")
      assert has_element?(view, "#pipeline-step-0-response-0-new_path[value='/v2']")
      assert has_element?(view, "#pipeline-step-0-response-1")
      refute has_element?(view, "#pipeline-step-0-response-1[data-disallowed]")
      refute has_element?(view, "#pipeline-step-0-response-1-disallowed")
    end

    test "Remove them drops the flagged rows only", %{
      conn: conn,
      tenant: tenant,
      pipeline: pipeline
    } do
      {:ok, view, _html} = live(conn, "/pipelines/#{pipeline.id}/edit")
      path_and_headers(view)
      direction(view, 0, "response")

      view |> element("#pipeline-step-0-remove-disallowed") |> render_click()

      refute has_element?(view, "#pipeline-step-0-disallowed-notice")
      refute has_element?(view, "#pipeline-step-0-response-1")
      # The header row moved up to row 0.
      refute has_element?(view, "#pipeline-step-0-response-0[data-disallowed]")
      refute has_element?(view, "#pipeline-step-0-response-0-new_path")
      assert has_element?(view, "#pipeline-step-0-response-0-add-entries")

      save(view, pipeline)

      assert [
               %{
                 "plugin" => "rewrite",
                 "settings" => %{
                   "direction" => "response",
                   "rewrites" => [%{"type" => "headers"}]
                 }
               }
             ] = stored(pipeline, tenant).steps
    end

    test "saving with a flagged row is refused at the step and stores nothing", %{
      conn: conn,
      tenant: tenant,
      pipeline: pipeline
    } do
      {:ok, view, _html} = live(conn, "/pipelines/#{pipeline.id}/edit")
      path_and_headers(view)
      direction(view, 0, "response")

      capture_log(fn -> save(view, pipeline) end)

      assert has_element?(view, "#pipeline-step-0-errors", "headers only")
      assert has_element?(view, "#pipeline-step-0-disallowed-notice")
      assert stored(pipeline, tenant).steps == []
    end

    test "switching back to the request clears the flags and keeps the rows", %{
      conn: conn,
      pipeline: pipeline
    } do
      {:ok, view, _html} = live(conn, "/pipelines/#{pipeline.id}/edit")
      path_and_headers(view)
      direction(view, 0, "response")
      assert has_element?(view, "#pipeline-step-0-disallowed-notice")

      direction(view, 0, "request")

      refute has_element?(view, "#pipeline-step-0-disallowed-notice")
      refute has_element?(view, "[data-disallowed]")
      assert has_element?(view, "#pipeline-step-0-request-0-new_path[value='/v2']")
      assert has_element?(view, "#pipeline-step-0-request-1")
    end
  end

  test "a Transform step's actions are never flagged", %{conn: conn, pipeline: pipeline} do
    {:ok, view, _html} = live(conn, "/pipelines/#{pipeline.id}/edit")

    add_step(view, "transform")
    add(view, 0, "request", "append")
    direction(view, 0, "response")

    assert has_element?(view, "#pipeline-step-0-response-0")
    refute has_element?(view, "#pipeline-step-0-disallowed-notice")
    refute has_element?(view, "[data-disallowed]")
  end
end
