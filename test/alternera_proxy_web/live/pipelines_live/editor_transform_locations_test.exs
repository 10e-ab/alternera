defmodule AlterneraProxyWeb.PipelinesLive.EditorTransformLocationsTest do
  @moduledoc """
  A Transform step's From and To in the editor (`TransformEditor`'s
  location pickers): only a step with a stored location has them, and it
  keeps them while it is open. They show the section's side's whole body by
  default, offer only the kinds that side allows, store a picked location as
  `source` / `target`, drop one that is the default, and a save refuses a
  location the direction does not allow.
  """

  # async: false — the editor reads the body transformations setting from
  # the application-wide settings cache.
  use AlterneraProxyWeb.ConnCase, async: false
  import Phoenix.LiveViewTest
  import AlterneraProxy.TestHelpers

  alias AlterneraProxy.Pipelines.Pipeline

  setup %{conn: conn} do
    tenant = create_tenant(%{name: "Locations Tenant #{System.unique_integer([:positive])}"})

    user =
      create_user(%{
        email: "locations_#{System.unique_integer([:positive])}@example.com",
        password: "Password123!",
        password_confirmation: "Password123!",
        current_tenant_id: tenant.id
      })

    {:ok, conn: log_in_user(conn, user), tenant: tenant}
  end

  defp create_pipeline(tenant, settings) do
    Pipeline
    |> Ash.Changeset.for_create(
      :create,
      %{
        tenant_id: tenant.id,
        name: "Locations #{System.unique_integer([:positive])}",
        host_pattern: "api.example.com",
        priority: 50
      }
      |> Map.merge(
        AlterneraProxy.PipelineFactory.sections_from([
          %{"plugin" => "transform", "settings" => settings}
        ])
      )
      |> AlterneraProxy.PipelineFactory.to_flow(),
      authorize?: false,
      tenant: tenant.id
    )
    |> Ash.create!(tenant: tenant.id)
  end

  # A step with a location, as the only ones that show From and To: the
  # default, whole body, so that the pickers start as a step without one.
  defp stored_location(direction) do
    %{
      "direction" => direction,
      "actions" => [],
      "source" => %{"in" => "#{direction}_body"}
    }
  end

  defp stored(pipeline, tenant) do
    %{"settings" => settings} =
      Pipeline
      |> Ash.get!(pipeline.id, authorize?: false, tenant: tenant.id)
      |> then(&(&1.before ++ &1.after))
      |> Enum.find(&(&1["plugin"] == "transform"))

    settings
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

  defp pick(view, role, kind, address) do
    kind_name = "pipeline-step-before-0-loc-#{role}-in"
    address_name = "pipeline-step-before-0-loc-#{role}-address"

    view
    |> element("##{kind_name}")
    |> render_change(%{"_target" => [kind_name], kind_name => kind, address_name => ""})

    view
    |> element("##{address_name}")
    |> render_change(%{"_target" => [address_name], address_name => address})
  end

  defp kind_options(view, role, card \\ "pipeline-step-before-0") do
    view
    |> element("##{card}-loc-#{role}-in")
    |> render()
    |> LazyHTML.from_fragment()
    |> LazyHTML.query("option")
    |> Enum.map(&LazyHTML.attribute(&1, "value"))
    |> List.flatten()
  end

  test "a step with no location has no From or To; one with a target keeps them", %{
    conn: conn,
    tenant: tenant
  } do
    pipeline = create_pipeline(tenant, %{"direction" => "request", "actions" => []})
    {:ok, view, _html} = live(conn, "/pipelines/#{pipeline.id}/flow?pipeline_layout=parallel")

    refute has_element?(view, "#pipeline-step-before-0-locations")
    refute has_element?(view, "#pipeline-step-before-0-loc-source-in")
    assert has_element?(view, "#pipeline-step-before-0-content-type")

    stored =
      create_pipeline(tenant, %{
        "direction" => "request",
        "actions" => [],
        "target" => %{"in" => "vars", "name" => "id"}
      })

    {:ok, view, _html} = live(conn, "/pipelines/#{stored.id}/flow?pipeline_layout=parallel")
    assert has_element?(view, "#pipeline-step-before-0-locations")
    assert has_element?(view, "#pipeline-step-before-0-loc-target-address[value='id']")
  end

  test "From and To stay while the only location is picked back to the default", %{
    conn: conn,
    tenant: tenant
  } do
    pipeline =
      create_pipeline(tenant, %{
        "direction" => "request",
        "actions" => [],
        "target" => %{"in" => "request_headers", "name" => "X-Id"}
      })

    {:ok, view, _html} = live(conn, "/pipelines/#{pipeline.id}/flow?pipeline_layout=parallel")

    pick(view, "target", "request_body", "")
    assert has_element?(view, "#pipeline-step-before-0-locations")

    save(view, pipeline)
    refute Map.has_key?(stored(pipeline, tenant), "target")

    # Opened again, the step has no location left.
    {:ok, view, _html} = live(conn, "/pipelines/#{pipeline.id}/flow?pipeline_layout=parallel")
    refute has_element?(view, "#pipeline-step-before-0-locations")
  end

  test "a stored json_set still shows and edits, though it is not offered", %{
    conn: conn,
    tenant: tenant
  } do
    pipeline =
      create_pipeline(tenant, %{
        "direction" => "request",
        "actions" => [%{"action" => "json_set", "field" => "a", "value" => "1"}]
      })

    {:ok, view, _html} = live(conn, "/pipelines/#{pipeline.id}/flow?pipeline_layout=parallel")

    refute has_element?(view, "#pipeline-step-before-0-add-request option[value='json_set']")
    assert view |> element("#pipeline-step-before-0-request-0") |> render() =~ "JSON set"

    value = "pipeline-step-before-0-request-0-value"
    assert has_element?(view, "##{value}")

    view
    |> element("##{value}")
    |> render_change(%{"_target" => [value], value => "2"})

    save(view, pipeline)

    assert [%{"action" => "json_set", "field" => "a", "value" => "2"}] =
             stored(pipeline, tenant)["actions"]
  end

  test "From and To default to the whole body and offer the direction's kinds", %{
    conn: conn,
    tenant: tenant
  } do
    pipeline = create_pipeline(tenant, stored_location("request"))
    {:ok, view, _html} = live(conn, "/pipelines/#{pipeline.id}/flow?pipeline_layout=parallel")

    assert has_element?(
             view,
             "#pipeline-step-before-0-loc-source-in option[selected][value='request_body']"
           )

    assert has_element?(
             view,
             "#pipeline-step-before-0-loc-target-in option[selected][value='request_body']"
           )

    # A path parameter is read only (spec 056 S3); an inner parameter is
    # written only, on every side (spec 059 Q10); context is read on every
    # side and a To place only while the pipeline declares a name (spec 063).
    assert kind_options(view, "source") ==
             ~w(query request_headers request_body vars context path)

    assert kind_options(view, "target") == ~w(query request_headers request_body vars outer)
  end

  test "a picked source and target are stored; the default is not", %{
    conn: conn,
    tenant: tenant
  } do
    pipeline = create_pipeline(tenant, stored_location("request"))
    {:ok, view, _html} = live(conn, "/pipelines/#{pipeline.id}/flow?pipeline_layout=parallel")

    pick(view, "source", "request_headers", "X-User-Id")
    pick(view, "target", "request_body", "user.id")
    save(view, pipeline)

    assert %{
             "source" => %{"in" => "request_headers", "name" => "X-User-Id"},
             "target" => %{"in" => "request_body", "path" => "user.id"}
           } = stored(pipeline, tenant)

    {:ok, view, _html} = live(conn, "/pipelines/#{pipeline.id}/flow?pipeline_layout=parallel")
    assert has_element?(view, "#pipeline-step-before-0-loc-source-address[value='X-User-Id']")

    pick(view, "target", "request_body", "")
    save(view, pipeline)
    refute Map.has_key?(stored(pipeline, tenant), "target")
  end

  test "a variable as the source or the target takes a path inside it", %{
    conn: conn,
    tenant: tenant
  } do
    pipeline = create_pipeline(tenant, stored_location("request"))
    {:ok, view, _html} = live(conn, "/pipelines/#{pipeline.id}/flow?pipeline_layout=parallel")

    pick(view, "source", "vars", "order")
    path_name = "pipeline-step-before-0-loc-source-path"
    assert has_element?(view, "##{path_name}")

    view
    |> element("##{path_name}")
    |> render_change(%{"_target" => [path_name], path_name => "items.0"})

    pick(view, "target", "vars", "order")
    target_path = "pipeline-step-before-0-loc-target-path"

    view
    |> element("##{target_path}")
    |> render_change(%{"_target" => [target_path], target_path => "first"})

    save(view, pipeline)

    assert %{
             "source" => %{"in" => "vars", "name" => "order", "path" => "items.0"},
             "target" => %{"in" => "vars", "name" => "order", "path" => "first"}
           } = stored(pipeline, tenant)

    {:ok, view, _html} = live(conn, "/pipelines/#{pipeline.id}/flow?pipeline_layout=parallel")
    assert has_element?(view, "##{path_name}[value='items.0']")
    # Renaming the variable keeps its path (the step writes what it reads:
    # a pipeline's variables are its own, spec 063 S3).
    pick_address(view, "source", "items")
    pick_address(view, "target", "items")
    save(view, pipeline)
    assert %{"source" => %{"name" => "items", "path" => "items.0"}} = stored(pipeline, tenant)
  end

  defp pick_address(view, role, address) do
    address_name = "pipeline-step-before-0-loc-#{role}-address"

    view
    |> element("##{address_name}")
    |> render_change(%{"_target" => [address_name], address_name => address})
  end

  test "a response step offers every kind to read and the response to write", %{
    conn: conn,
    tenant: tenant
  } do
    pipeline = create_pipeline(tenant, stored_location("response"))
    {:ok, view, _html} = live(conn, "/pipelines/#{pipeline.id}/flow?pipeline_layout=parallel")

    # A step in After, on the response side.
    card = "pipeline-step-after-0"

    {outputs, places} =
      view |> kind_options("source", card) |> Enum.split_with(&String.starts_with?(&1, "steps:"))

    # Every kind but the inner parameter, which is written only.
    assert length(places) == 8
    # The pivot before it leaves its outputs to read (`Plugin.StepOutputs`).
    assert outputs != []

    assert kind_options(view, "target", card) ==
             ~w(response_headers response_body vars outer)
  end
end
