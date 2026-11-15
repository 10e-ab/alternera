defmodule AlterneraProxyWeb.PipelinesLive.EditorFieldSuggestionsTest do
  @moduledoc """
  What the step editors' fields suggest in the pipeline editor: the `${…}`
  references of a template field (`TemplateSuggestions`, `${error.<field>}`
  only where an error is handled, `${caller.<field>}` always), a header's
  names and typical values, the tenant's store names, the names Throttle and
  Circuit breaker gates are shared under across the tenant's pipelines, and
  the Map step's body paths.
  """

  use AlterneraProxyWeb.ConnCase, async: true
  import Phoenix.LiveViewTest
  import AlterneraProxy.TestHelpers

  alias AlterneraProxy.Pipelines.Pipeline
  alias AlterneraProxy.Pipelines.StoreConfig
  alias AlterneraProxy.Plugin.Provisional.ResponseCache
  alias AlterneraProxy.Plugins.Map, as: MapPlugin

  setup %{conn: conn} do
    tenant = create_tenant(%{name: "Field Hints Tenant #{System.unique_integer([:positive])}"})

    user =
      create_user(%{
        email: "field_hints_#{System.unique_integer([:positive])}@example.com",
        password: "Password123!",
        password_confirmation: "Password123!",
        current_tenant_id: tenant.id
      })

    {:ok, _config} =
      StoreConfig.create(%{tenant_id: tenant.id, name: "orders-cache"},
        authorize?: false,
        tenant: tenant.id
      )

    # Guard containers: their names count for the step plugins of their kind.
    create_pipeline(tenant, "Partner", [
      %{
        "type" => "around",
        "plugin" => "throttle",
        "settings" => %{"name" => "partner-erp", "max_concurrent" => 2},
        "id" => "t",
        "steps" => [%{"id" => "r1", "plugin" => "rewrite", "settings" => %{"rewrites" => []}}]
      },
      %{
        "type" => "around",
        "plugin" => "circuit_breaker",
        "settings" => %{"name" => "payments"},
        "id" => "cb",
        "steps" => [%{"id" => "r2", "plugin" => "rewrite", "settings" => %{"rewrites" => []}}]
      }
    ])

    {:ok, conn: log_in_user(conn, user), pipeline: create_pipeline(tenant, "Main", [])}
  end

  defp create_pipeline(tenant, name, before) do
    Pipeline
    |> Ash.Changeset.for_create(
      :create,
      %{
        tenant_id: tenant.id,
        name: name,
        host_pattern:
          "#{String.downcase(name)}-#{System.unique_integer([:positive])}.example.com",
        priority: 50,
        before: before,
        implementation: [%{"id" => "upstream", "type" => "upstream"}]
      },
      authorize?: false,
      tenant: tenant.id
    )
    |> Ash.create!(tenant: tenant.id)
  end

  defp open(conn, pipeline) do
    {:ok, view, _html} = live(conn, "/pipelines/#{pipeline.id}/flow?pipeline_layout=parallel")
    view
  end

  defp add_step(view, plugin, list \\ "before") do
    view
    |> element("#pipeline-add-step-#{list}")
    |> render_change(%{"_target" => ["add_step", list], "add_step" => %{list => plugin}})
  end

  defp type_into(view, name, value) do
    view |> element("##{name}") |> render_change(%{"_target" => [name], name => value})
  end

  defp click(view, id), do: view |> element("##{id}") |> render_click()

  # The decoded entries a field suggests, or nil for a plain input.
  defp entries(html, id) do
    case html
         |> LazyHTML.from_fragment()
         |> LazyHTML.query("##{id}")
         |> LazyHTML.attribute("data-suggestions") do
      [json] -> Jason.decode!(json)
      [] -> nil
    end
  end

  defp suggested(view, id) do
    case entries(render(view), id) do
      nil -> nil
      list -> Enum.map(list, &if(is_map(&1), do: &1["value"], else: &1))
    end
  end

  defp mode(view, id) do
    view
    |> render()
    |> LazyHTML.from_fragment()
    |> LazyHTML.query("##{id}")
    |> LazyHTML.attribute("data-suggest-mode")
  end

  defp errors?(values), do: Enum.any?(values, &String.starts_with?(&1, "error."))

  describe "template fields" do
    test "Fail's message and error target offer the error only in On error", %{
      conn: conn,
      pipeline: pipeline
    } do
      view = open(conn, pipeline)
      add_step(view, "fail")
      add_step(view, "fail", "on_error")

      for card <- ["pipeline-step-before-0", "pipeline-step-on_error-0"],
          field <- ["message", "error-target"] do
        values = suggested(view, "#{card}-#{field}")
        assert "method" in values
        assert "caller.subject" in values
        assert mode(view, "#{card}-#{field}") == ["template"]
      end

      refute errors?(suggested(view, "pipeline-step-before-0-message"))
      assert "error.message" in suggested(view, "pipeline-step-on_error-0-message")
      assert "error.status" in suggested(view, "pipeline-step-on_error-0-error-target")
    end

    test "Rate limit's key", %{conn: conn, pipeline: pipeline} do
      view = open(conn, pipeline)
      add_step(view, "rate_limit")
      assert "client_ip" in suggested(view, "pipeline-step-before-0-key")
      assert mode(view, "pipeline-step-before-0-key") == ["template"]
    end

    test "Respond's status, content type, header values and body", %{
      conn: conn,
      pipeline: pipeline
    } do
      view = open(conn, pipeline)
      add_step(view, "respond", "on_error")
      card = "pipeline-step-on_error-0"
      click(view, "#{card}-header-add")

      assert "error.status" in suggested(view, "#{card}-status")

      # Content-Type's typical values first, as whole values, then references.
      [first | _] = entries = entries(render(view), "#{card}-content-type")
      assert first["literal"] == true
      assert Enum.any?(entries, &(&1["value"] == "application/json" and &1["literal"]))
      assert Enum.any?(entries, &(&1["value"] == "error.message"))

      assert "error.message" in suggested(view, "#{card}-header-0-value")
      assert "Retry-After" in suggested(view, "#{card}-header-0-name")

      [fields] =
        view
        |> render()
        |> LazyHTML.from_fragment()
        |> LazyHTML.query("##{card}-body")
        |> LazyHTML.attribute("data-fields")

      assert fields |> Jason.decode!() |> Enum.any?(&(&1["value"] == "error.type"))
    end

    test "Request's URL and header values", %{conn: conn, pipeline: pipeline} do
      view = open(conn, pipeline)
      add_step(view, "request")
      card = "pipeline-step-before-0"
      click(view, "#{card}-header-add")

      assert "path" in suggested(view, "#{card}-url")
      assert mode(view, "#{card}-url") == ["template"]
      assert "caller.key" in suggested(view, "#{card}-header-0-value")
    end

    test "Set's Value text and If missing", %{conn: conn, pipeline: pipeline} do
      view = open(conn, pipeline)
      add_step(view, "set")
      card = "pipeline-step-before-0"
      click(view, "#{card}-value-add")

      assert "method" in suggested(view, "#{card}-value-0-text")
      assert has_element?(view, "textarea##{card}-value-0-text[data-suggest-mode='template']")
      # A JSON value is a literal, not a template.
      type_into(view, "#{card}-value-0-mode", "json")
      assert suggested(view, "#{card}-value-0-text") == nil

      type_into(view, "#{card}-value-0-mode", "from")
      assert "method" in suggested(view, "#{card}-value-0-default")
    end
  end

  describe "the remaining step fields" do
    test "Store's key, prefix, default, value and inputs are templates", %{
      conn: conn,
      pipeline: pipeline
    } do
      view = open(conn, pipeline)
      add_step(view, "store")
      card = "pipeline-step-before-0"

      assert "method" in suggested(view, "#{card}-key")
      assert mode(view, "#{card}-key") == ["template"]

      type_into(view, "#{card}-operation", "get")
      assert "path" in suggested(view, "#{card}-default")

      type_into(view, "#{card}-operation", "list")
      assert "method" in suggested(view, "#{card}-prefix")

      type_into(view, "#{card}-operation", "put")
      assert "method" in suggested(view, "#{card}-value")
      assert has_element?(view, "textarea##{card}-value[data-suggest-mode='template']")
      # A JSON value is a literal, not a template.
      type_into(view, "#{card}-value-as", "json")
      assert suggested(view, "#{card}-value") == nil

      type_into(view, "#{card}-operation", "invalidate")
      assert "method" in suggested(view, "#{card}-inputs")
    end

    test "Return's value is a template", %{conn: conn, pipeline: pipeline} do
      view = open(conn, pipeline)
      add_step(view, "return")
      assert "method" in suggested(view, "pipeline-step-before-0-value")
      assert mode(view, "pipeline-step-before-0-value") == ["template"]
    end

    test "Fail's type suggests the proxy's error types", %{conn: conn, pipeline: pipeline} do
      view = open(conn, pipeline)
      add_step(view, "fail")
      assert "timeout" in suggested(view, "pipeline-step-before-0-type")
    end

    test "Request's success statuses and Response cache's statuses", %{
      conn: conn,
      pipeline: pipeline
    } do
      view = open(conn, pipeline)
      add_step(view, "request")
      add_step(view, "response_cache")

      success = suggested(view, "pipeline-step-before-0-success")
      assert ["2xx" | _] = success
      assert "201" in success
      assert mode(view, "pipeline-step-before-0-success") == ["list"]

      statuses = suggested(view, "pipeline-step-before-1-cache-statuses")
      assert "200" in statuses
      refute "2xx" in statuses
      assert mode(view, "pipeline-step-before-1-cache-statuses") == ["list"]
    end

    test "Configuration's redacted headers, one per line", %{conn: conn, pipeline: pipeline} do
      view = open(conn, pipeline)
      add_step(view, "configuration")
      id = "pipeline-step-before-0-redact-headers"

      names = suggested(view, id)
      assert "Authorization" in names
      assert "Set-Cookie" in names
      assert names == Enum.uniq_by(names, &String.downcase/1)
      assert has_element?(view, "textarea##{id}[data-suggest-mode='lines']")
    end

    test "a catch's Errors suggest the error types", %{conn: conn, pipeline: pipeline} do
      view = open(conn, pipeline)
      add_step(view, "container:try")
      id = "pipeline-step-before-0-catch-0-errors"

      values = suggested(view, id)
      assert "*" in values
      assert "timeout" in values
      assert mode(view, id) == ["list"]
    end
  end

  describe "names and paths" do
    test "Transform's content type suggests Content-Type values", %{
      conn: conn,
      pipeline: pipeline
    } do
      view = open(conn, pipeline)
      add_step(view, "transform")
      assert "application/json" in suggested(view, "pipeline-step-before-0-content-type")
    end

    test "Assert caller's header suggests the request headers it may write", %{
      conn: conn,
      pipeline: pipeline
    } do
      view = open(conn, pipeline)
      add_step(view, "assert_caller")
      names = suggested(view, "pipeline-step-before-0-header")
      assert "Accept" in names
      # The step refuses these on save, so they are not offered.
      refute "Authorization" in names
      refute "Host" in names
      refute Enum.any?(names, &String.starts_with?(String.downcase(&1), "x-forwarded-"))
    end

    test "Store and Response cache suggest the tenant's store names", %{
      conn: conn,
      pipeline: pipeline
    } do
      view = open(conn, pipeline)
      add_step(view, "store")
      add_step(view, "response_cache")

      assert "orders-cache" in suggested(view, "pipeline-step-before-0-store")
      assert suggested(view, "pipeline-step-before-1-cache-store") == ["orders-cache"]
      key = suggested(view, "pipeline-step-before-1-cache-key")
      assert hd(key) == ResponseCache.default_key()
      assert ~w(method path scheme host port query) -- key == []
      # A cache key refuses these, so they are not offered.
      refute "request_id" in key
      refute "caller.subject" in key

      assert has_element?(
               view,
               "#pipeline-step-before-1-cache-key-hint",
               "Left empty, the key is the method and the full URL"
             )
    end

    test "a cache container's key and store", %{conn: conn, pipeline: pipeline} do
      view = open(conn, pipeline)
      add_step(view, "container:cache")

      key = suggested(view, "pipeline-step-before-0-cache-key")
      assert hd(key) == ResponseCache.default_key()
      assert ~w(method path scheme host port query) -- key == []
      refute "timestamp" in key

      assert has_element?(
               view,
               "#pipeline-step-before-0-cache-key-hint",
               "Left empty, the key is the method and the full URL"
             )

      assert suggested(view, "pipeline-step-before-0-cache-store") == ["orders-cache"]
    end
  end

  describe "shared names" do
    test "a Throttle step is offered the names other pipelines use", %{
      conn: conn,
      pipeline: pipeline
    } do
      view = open(conn, pipeline)
      add_step(view, "throttle")

      assert [%{"value" => "partner-erp", "description" => "Used in Partner"}] =
               entries(render(view), "pipeline-step-before-0-guard-name")
    end

    test "a Circuit breaker container is offered the steps' names", %{
      conn: conn,
      pipeline: pipeline
    } do
      view = open(conn, pipeline)
      add_step(view, "container:circuit_breaker")

      assert suggested(view, "pipeline-step-before-0-guard-name") == ["payments"]
    end
  end

  describe "Map" do
    test "Each suggests the body's arrays, From the paths inside an element" do
      html =
        render_component(MapPlugin.editor(),
          id: "map-editor",
          prefix: "step",
          node_key: "k",
          notify: nil,
          settings: %{
            "direction" => "response",
            "each" => "items",
            "fields" => [%{"to" => "id", "from" => "id"}, %{"to" => "x", "value" => "1"}]
          },
          json_paths: %{response: ["$.items", "$.items.0", "$.items.0.id", "$.meta"]}
        )

      assert entries(html, "step-each") == ["items"]
      assert entries(html, "step-field-0-source") == ["id"]
      # A value is a JSON literal, not a path or a template.
      assert entries(html, "step-field-1-source") == nil
    end
  end
end
