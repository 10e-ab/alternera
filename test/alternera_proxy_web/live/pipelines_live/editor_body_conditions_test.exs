defmodule AlterneraProxyWeb.PipelinesLive.EditorBodyConditionsTest do
  @moduledoc """
  Body conditions in the pipeline editor: the picker offers the three
  types, each row writes the fields `Pipelines.Matcher` reads, the note
  under the conditions follows the tenant's body matching setting, and a
  pipeline whose conditions are body conditions only on a wildcard host is
  refused without being saved. The pipeline detail panel names them too.
  """

  # async: false — the editor reads the body matching setting from the
  # application-wide settings cache. An async test gets a cache instance of
  # its own, which the LiveView process does not see.
  use AlterneraProxyWeb.ConnCase, async: false
  import Phoenix.LiveViewTest
  import AlterneraProxy.TestHelpers
  import ExUnit.CaptureLog

  alias AlterneraProxy.Pipelines.Pipeline

  @method %{"type" => "method", "value" => "POST"}
  @body %{"type" => "request_body", "operator" => "contains", "value" => "order"}

  setup %{conn: conn} do
    tenant = create_tenant(%{name: "Pipeline Body Tenant #{System.unique_integer([:positive])}"})

    user =
      create_user(%{
        email: "pipeline_body_#{System.unique_integer([:positive])}@example.com",
        password: "Password123!",
        password_confirmation: "Password123!",
        current_tenant_id: tenant.id
      })

    {:ok, conn: log_in_user(conn, user), tenant: tenant}
  end

  defp create_pipeline(tenant, attrs) do
    Pipeline
    |> Ash.Changeset.for_create(
      :create,
      Map.merge(
        %{
          tenant_id: tenant.id,
          name: "Body Pipeline #{System.unique_integer([:positive])}",
          host_pattern: "api.example.com",
          priority: 50,
          conditions: [@method]
        },
        attrs
      ),
      authorize?: false,
      tenant: tenant.id
    )
    |> Ash.create!(tenant: tenant.id)
  end

  defp stored(pipeline, tenant),
    do: Ash.get!(Pipeline, pipeline.id, authorize?: false, tenant: tenant.id)

  # Adds a condition of `type` through the picker and returns the key of its
  # new row.
  defp add_condition(view, type) do
    before = condition_keys(render(view))

    view
    |> element("#pipeline-add-condition-picker")
    |> render_change(%{"condition_type" => type})

    [key] = condition_keys(render(view)) -- before
    key
  end

  defp condition_keys(html) do
    ~r/id="pipeline-condition-(cond_\d+)-/
    |> Regex.scan(html, capture: :all_but_first)
    |> List.flatten()
    |> Enum.uniq()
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
    test "the picker marks the three body types", %{conn: conn, tenant: tenant} do
      pipeline = create_pipeline(tenant, %{})
      {:ok, view, _html} = live(conn, "/pipelines/#{pipeline.id}/flow?pipeline_layout=parallel")

      for type <- ~w(request_body request_body_json request_body_xml) do
        option =
          view |> element("#pipeline-add-condition-picker option[value='#{type}']") |> render()

        assert option =~ "holds the body in memory"
      end

      option = view |> element("#pipeline-add-condition-picker option[value='path']") |> render()
      refute option =~ "holds the body in memory"
    end

    test "a request body condition saves its operator and value", %{conn: conn, tenant: tenant} do
      pipeline = create_pipeline(tenant, %{})
      {:ok, view, _html} = live(conn, "/pipelines/#{pipeline.id}/flow?pipeline_layout=parallel")

      key = add_condition(view, "request_body")

      view
      |> element("#pipeline-condition-#{key}-operator")
      |> render_change(%{"_target" => ["operator_#{key}"], "operator_#{key}" => "regex"})

      view
      |> element("#pipeline-condition-#{key}-value")
      |> render_blur(%{"value" => "order-\\d+"})

      save(view, pipeline)

      # Order is not significant: every condition must hold.
      assert [body] = stored(pipeline, tenant).conditions -- [@method]
      assert body == %{"type" => "request_body", "operator" => "regex", "value" => "order-\\d+"}
    end

    test "a JSON body condition saves its path and expected value", %{
      conn: conn,
      tenant: tenant
    } do
      pipeline = create_pipeline(tenant, %{})
      {:ok, view, _html} = live(conn, "/pipelines/#{pipeline.id}/flow?pipeline_layout=parallel")

      key = add_condition(view, "request_body_json")

      view
      |> element("#pipeline-condition-#{key}-json_path")
      |> render_blur(%{"value" => "$.kind"})

      view
      |> element("#pipeline-condition-#{key}-expected_value")
      |> render_blur(%{"value" => "order"})

      save(view, pipeline)

      # Order is not significant: every condition must hold.
      assert [json] = stored(pipeline, tenant).conditions -- [@method]

      assert json == %{
               "type" => "request_body_json",
               "json_path" => "$.kind",
               "expected_value" => "order"
             }
    end

    test "an XML body condition saves its XPath and expected value", %{
      conn: conn,
      tenant: tenant
    } do
      pipeline = create_pipeline(tenant, %{})
      {:ok, view, _html} = live(conn, "/pipelines/#{pipeline.id}/flow?pipeline_layout=parallel")

      key = add_condition(view, "request_body_xml")

      view |> element("#pipeline-condition-#{key}-xpath") |> render_blur(%{"value" => "//kind"})

      view
      |> element("#pipeline-condition-#{key}-expected_value")
      |> render_blur(%{"value" => "order"})

      save(view, pipeline)

      # Order is not significant: every condition must hold.
      assert [xml] = stored(pipeline, tenant).conditions -- [@method]

      assert xml == %{
               "type" => "request_body_xml",
               "xpath" => "//kind",
               "expected_value" => "order"
             }
    end

    test "body conditions only on a wildcard host are refused and nothing is saved", %{
      conn: conn,
      tenant: tenant
    } do
      pipeline = create_pipeline(tenant, %{host_pattern: "*.example.com", conditions: []})
      {:ok, view, _html} = live(conn, "/pipelines/#{pipeline.id}/flow?pipeline_layout=parallel")

      key = add_condition(view, "request_body")
      view |> element("#pipeline-condition-#{key}-value") |> render_blur(%{"value" => "order"})

      # The refusal is logged as an error; keep it out of the test output.
      capture_log(fn -> save(view, pipeline) end)

      assert render(view) =~ "a body condition needs another condition"
      assert stored(pipeline, tenant).conditions == []
    end
  end

  describe "the note under the conditions" do
    test "renders nothing without a body condition", %{conn: conn, tenant: tenant} do
      pipeline = create_pipeline(tenant, %{})
      {:ok, view, _html} = live(conn, "/pipelines/#{pipeline.id}/flow?pipeline_layout=parallel")

      refute has_element?(view, "#pipeline-body-matching-off-note")
      refute has_element?(view, "#pipeline-body-matching-cost-note")
    end

    test "with body matching off, says the condition never holds and links to the setting", %{
      conn: conn,
      tenant: tenant
    } do
      pipeline = create_pipeline(tenant, %{conditions: [@method, @body]})
      {:ok, view, _html} = live(conn, "/pipelines/#{pipeline.id}/flow?pipeline_layout=parallel")

      note = view |> element("#pipeline-body-matching-off-note") |> render()
      assert note =~ "Body matching is off for this tenant"
      assert note =~ "never holds"

      assert has_element?(
               view,
               "#pipeline-body-matching-off-note a#pipeline-body-matching-settings-link[href='/tenants/#{tenant.id}?tenants_tab=settings']"
             )

      refute has_element?(view, "#pipeline-body-matching-cost-note")
    end

    test "appears as soon as a body condition is added", %{conn: conn, tenant: tenant} do
      pipeline = create_pipeline(tenant, %{})
      {:ok, view, _html} = live(conn, "/pipelines/#{pipeline.id}/flow?pipeline_layout=parallel")

      add_condition(view, "request_body_json")

      assert has_element?(view, "#pipeline-body-matching-off-note")
    end

    test "with body matching on, says what it costs and shows the cap", %{
      conn: conn,
      tenant: tenant
    } do
      pipeline = create_pipeline(tenant, %{conditions: [@method, @body]})

      # The cache entry is what the editor reads; write it last, after every
      # other write of the setup.
      update_tenant_and_sync(tenant, %{body_matching_enabled: true, body_match_max_bytes: 131_072})

      {:ok, view, _html} = live(conn, "/pipelines/#{pipeline.id}/flow?pipeline_layout=parallel")

      note = view |> element("#pipeline-body-matching-cost-note") |> render()
      assert note =~ "128 KB"
      assert note =~ "before it applies pipelines"
      assert note =~ "until the client has sent the whole body"
      refute has_element?(view, "#pipeline-body-matching-off-note")
    end
  end

  test "the pipeline detail panel names the three body conditions", %{conn: conn, tenant: tenant} do
    pipeline =
      create_pipeline(tenant, %{
        conditions: [
          @method,
          @body,
          %{"type" => "request_body_json", "json_path" => "$.kind", "expected_value" => "order"},
          %{"type" => "request_body_xml", "xpath" => "//kind", "expected_value" => ""}
        ]
      })

    {:ok, view, _html} = live(conn, "/pipelines?pipelines_view=table")
    render_click(view, "toggle_expand", %{"id" => pipeline.id})
    html = render(view)

    assert html =~ "contains order"
    assert html =~ "$.kind = order"
    assert html =~ "exists //kind"
    assert html =~ "Body JSON"
    assert html =~ "Body XML"
  end
end
