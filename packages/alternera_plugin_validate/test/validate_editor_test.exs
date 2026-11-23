defmodule AlterneraProxy.Plugins.ValidateEditorTest do
  # The editor's Schema versions, without a LiveView around it: what it
  # shows from the schemas' `registry:` references and the
  # `api_definitions` prop (`render_component/2`), and what it stores
  # (`handle_event/3` on a bare socket, reading back its settings).
  use ExUnit.Case, async: true

  import Phoenix.LiveViewTest

  alias AlterneraProxy.Plugins.Validate.Editor

  @prefix "p"

  @definitions [
    %{
      name: "Common",
      namespace: "common",
      base_path: nil,
      operations: [],
      versions: ["1.1.0", "1.0.0"]
    },
    %{
      name: "Orders",
      namespace: "orders",
      base_path: "/v1",
      operations: [],
      versions: [],
      href: "/pipelines?pipelines_tab=apis",
      open_key: "api-definition:t:orders"
    }
  ]

  defp socket(settings) do
    %Phoenix.LiveView.Socket{
      assigns: %{
        __changed__: %{},
        prefix: @prefix,
        settings: settings,
        api_definitions: @definitions,
        notify: %Phoenix.LiveComponent.CID{cid: 1},
        node_key: "validate-1"
      }
    }
  end

  defp change(settings, field, value) do
    name = "#{@prefix}-#{field}"

    {:noreply, socket} =
      Editor.handle_event("change", %{"_target" => [name], name => value}, socket(settings))

    socket.assigns.settings
  end

  defp render_with(settings) do
    render_component(Editor,
      id: "validate",
      prefix: @prefix,
      settings: settings,
      api_definitions: @definitions
    )
  end

  defp ref(reference), do: %{"$ref" => "registry:" <> reference}

  @by_status %{
    "direction" => "response",
    "schemas" => %{
      "200" => %{
        "type" => "object",
        "properties" => %{
          "health" => %{"$ref" => "registry:common/Health"},
          "order" => %{"$ref" => "registry:orders/Order"}
        }
      },
      "503" => %{"$ref" => "registry:common/Health@^1.0.0"},
      "default" => %{"const" => %{"$ref" => "registry:common/Data"}}
    }
  }

  test "a row per namespace the references name, sorted, without data keywords" do
    html = render_with(%{"direction" => "request", "schema" => ref("orders/Order@^2.0")})

    assert html =~ ~s(id="p-schema-versions")
    assert html =~ ~s(id="p-namespace-0-version")
    assert html =~ ~s(value="^2.0")
    refute html =~ ~s(id="p-namespace-1")

    html = render_with(@by_status)
    assert html =~ ~s(id="p-namespace-0-mixed")
    assert html =~ ~s(id="p-namespace-1-versions-none")
    assert html =~ "Orders has no releases yet, so the step reads the draft."
    assert html =~ ~s(data-workbench-open="api-definition:t:orders")
  end

  test "no rows for a schema without registry references or without a namespace" do
    refute render_with(%{"direction" => "request", "schema" => %{"type" => "object"}}) =~
             "p-schema-versions"

    refute render_with(%{"direction" => "request", "schema" => ref("Order")}) =~
             "p-schema-versions"
  end

  test "suggests the namespace's releases and warns while it reads the draft" do
    html = render_with(%{"direction" => "request", "schema" => ref("common/Health")})

    assert html =~ "&quot;value&quot;:&quot;^1.1.0&quot;"
    assert html =~ ~s(id="p-namespace-0-version-draft")
    assert html =~ "Pick a release, such as ^1.1.0, to read that one."
  end

  test "names a namespace no definition has" do
    html = render_with(%{"direction" => "request", "schema" => ref("billing/Invoice")})
    assert html =~ "No API definition has the namespace billing."
  end

  test "a version is written into every reference of its namespace, a draft drops it" do
    settings = change(@by_status, "namespace-0-version", " ^1.1 ")

    assert %{
             "200" => %{
               "properties" => %{
                 "health" => %{"$ref" => "registry:common/Health@^1.1"},
                 "order" => %{"$ref" => "registry:orders/Order"}
               }
             },
             "503" => %{"$ref" => "registry:common/Health@^1.1"},
             "default" => %{"const" => %{"$ref" => "registry:common/Data"}}
           } = settings["schemas"]

    settings = change(settings, "namespace-0-version", "draft")
    assert settings["schemas"]["503"] == %{"$ref" => "registry:common/Health"}
    assert settings["schemas"]["200"]["properties"]["health"] == %{"$ref" => "registry:common/Health"}
  end

  test "keeps the rest of the schema as it was" do
    schema = %{"type" => "object", "$ref" => "registry:common/Health", "required" => ["status"]}

    assert %{"schema" => %{"type" => "object", "required" => ["status"]} = written} =
             change(%{"direction" => "request", "schema" => schema}, "namespace-0-version", "1.0.0")

    assert written["$ref"] == "registry:common/Health@1.0.0"
  end

  test "a property or definition named like a data keyword is still a schema" do
    schema = %{
      "properties" => %{"default" => %{"$ref" => "registry:common/Health"}},
      "$defs" => %{"enum" => %{"$ref" => "registry:common/Status"}},
      "default" => %{"$ref" => "registry:common/Data"}
    }

    html = render_with(%{"direction" => "request", "schema" => schema})
    assert html =~ ~s(id="p-namespace-0-version")

    assert %{"schema" => written} =
             change(%{"direction" => "request", "schema" => schema}, "namespace-0-version", "^1.0")

    assert written["properties"]["default"] == %{"$ref" => "registry:common/Health@^1.0"}
    assert written["$defs"]["enum"] == %{"$ref" => "registry:common/Status@^1.0"}
    assert written["default"] == %{"$ref" => "registry:common/Data"}
  end
end
