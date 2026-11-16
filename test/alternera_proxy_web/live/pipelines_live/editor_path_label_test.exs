defmodule AlterneraProxyWeb.PipelinesLive.EditorPathLabelTest do
  @moduledoc """
  A new pipeline with an equals, template or starts_with path condition and
  no `path` label is offered that path as a label (`Pipelines.PathLabel`);
  a click adds it, and a saved pipeline is never offered one.
  """

  use AlterneraProxyWeb.ConnCase, async: true

  import Phoenix.LiveViewTest
  import AlterneraProxy.TestHelpers

  alias AlterneraProxy.Pipelines.Pipeline

  @suggestion "#pipeline-path-label-suggestion"

  setup %{conn: conn} do
    tenant = create_tenant(%{name: "T#{System.unique_integer([:positive])}"})

    user =
      create_user(%{
        email: "u#{System.unique_integer([:positive])}@example.com",
        password: "Password123!",
        password_confirmation: "Password123!",
        current_tenant_id: tenant.id,
        role: :tenant_admin
      })

    {:ok, conn: log_in_user(conn, user), tenant: tenant}
  end

  defp add_path_condition(view, operator, pattern) do
    before = condition_keys(render(view))

    view
    |> element("#pipeline-add-condition-picker")
    |> render_change(%{"condition_type" => "path"})

    [key] = condition_keys(render(view)) -- before

    view
    |> element("#pipeline-condition-#{key}-operator")
    |> render_change(%{"_target" => ["operator_#{key}"], "operator_#{key}" => operator})

    view
    |> element("#pipeline-condition-#{key}-pattern")
    |> render_blur(%{"value" => pattern})

    key
  end

  defp condition_keys(html) do
    ~r/id="pipeline-condition-(cond_\d+)-/
    |> Regex.scan(html, capture: :all_but_first)
    |> List.flatten()
    |> Enum.uniq()
  end

  test "a new pipeline is offered its template path, and a click adds it", %{conn: conn} do
    {:ok, view, _html} = live(conn, "/pipelines/new/flow?pipeline_layout=parallel")
    refute has_element?(view, @suggestion)

    add_path_condition(view, "template", "/erp-sapi/v1/items/{id}")

    assert view |> element(@suggestion) |> render() =~ "/erp-sapi/v1/items/{id}"

    # A browser sends a clicked button's own value too, empty here.
    view |> element("#{@suggestion} button") |> render_click(%{"value" => ""})

    assert view |> element("input[name='label_value_path']") |> render() =~
             ~s(value="/erp-sapi/v1/items/{id}")

    refute has_element?(view, @suggestion)
  end

  test "a regex path is not offered", %{conn: conn} do
    {:ok, view, _html} = live(conn, "/pipelines/new/flow?pipeline_layout=parallel")
    add_path_condition(view, "regex", "^/v1/.*")
    refute has_element?(view, @suggestion)
  end

  test "a saved pipeline without a path label is not offered one", %{conn: conn, tenant: tenant} do
    pipeline =
      Pipeline
      |> Ash.Changeset.for_create(
        :create,
        %{
          tenant_id: tenant.id,
          name: "Saved #{System.unique_integer([:positive])}",
          host_pattern: "labels.example.test",
          priority: 100,
          conditions: [%{"type" => "path", "operator" => "equals", "pattern" => "/v1/ping"}]
        },
        authorize?: false,
        tenant: tenant.id
      )
      |> Ash.create!(tenant: tenant.id)

    {:ok, view, _html} = live(conn, "/pipelines/#{pipeline.id}/flow?pipeline_layout=parallel")
    refute has_element?(view, @suggestion)
  end
end
