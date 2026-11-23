defmodule AlterneraProxy.Plugins.ValidateApiEditorTest do
  # The editor's Version field, without a LiveView around it: what it
  # shows from the `api_definitions` prop (`render_component/2`) and what
  # it stores (`handle_event/3` on a bare socket, reading back its settings).
  use ExUnit.Case, async: true

  import Phoenix.LiveViewTest

  alias AlterneraProxy.Plugins.ValidateApi
  alias AlterneraProxy.Plugins.ValidateApi.Editor

  @prefix "p"

  @definitions [
    %{
      name: "Orders",
      base_path: "/v1",
      operations: ["GET /orders/{id}"],
      versions: ["2.0.0", "1.4.2", "1.4.0", "1.3.0", "1.2.0", "1.1.0", "1.0.0"],
      active_version: "1.4.2"
    },
    %{
      name: "Stock",
      base_path: nil,
      operations: [],
      versions: [],
      active_version: nil,
      href: "/pipelines?pipelines_tab=apis",
      open_key: "api-definition:t:stock"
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
      settings: Map.put_new(settings, "direction", "request"),
      api_definitions: @definitions
    )
  end

  describe "picking a definition" do
    test "sets no version: the step follows the API's Active version" do
      for name <- ["Orders", "Stock"] do
        settings = change(%{}, "api-definition", name)
        assert settings["api_definition"] == name
        refute Map.has_key?(settings, "api_definition_version")
      end
    end

    test "keeps a version already there" do
      assert %{"api_definition_version" => "~1.4.0"} =
               change(%{"api_definition_version" => "~1.4.0"}, "api-definition", "Orders")
    end
  end

  test "a typed version is stored trimmed, a cleared one is dropped" do
    settings = %{"api_definition" => "Orders", "api_definition_version" => "^2.0.0"}

    assert %{"api_definition_version" => "1.x"} =
             change(settings, "api-definition-version", " 1.x ")

    refute Map.has_key?(change(settings, "api-definition-version", "  "), "api_definition_version")
  end

  test "shows the newest five releases and suggests draft, ^X.Y.Z and X.Y.Z" do
    html = render_with(%{"api_definition" => "Orders", "api_definition_version" => "^1.4.0"})

    assert html =~ ~s(id="p-api-definition-version")
    assert html =~ ~s(value="^1.4.0")
    assert html =~ "1.3.0, 1.2.0"
    refute html =~ "1.3.0, 1.2.0, 1.1.0"
    assert html =~ "and 2 older"
    assert html =~ "&quot;value&quot;:&quot;draft&quot;"
    assert html =~ "&quot;value&quot;:&quot;^1.4.2&quot;"
    assert html =~ "&quot;value&quot;:&quot;1.4.2&quot;"
    refute html =~ ~s(id="p-api-definition-version-draft")
  end

  test "warns while the step's own version is draft, and only then" do
    html = render_with(%{"api_definition" => "Orders", "api_definition_version" => "draft"})
    assert html =~ ~s(id="p-api-definition-version-draft")
    assert html =~ "a pipeline release refuses it"

    refute render_with(%{"api_definition" => "Orders"}) =~ ~s(id="p-api-definition-version-draft")
  end

  test "under the API's name: the draft while developing, the Active version in a release" do
    html = render_with(%{"api_definition" => "Orders"})

    assert html =~ ~s(id="p-api-definition-follows")
    assert html =~ "Checks against the draft while you develop."
    assert html =~ "A release uses the Active version,"
    assert html =~ ~s(<span class="font-mono">1.4.2</span>.)
  end

  test "says an API with no Active version needs one before a pipeline release, and links to it" do
    html = render_with(%{"api_definition" => "Stock"})

    assert html =~ "Checks against the draft while you develop."
    assert html =~ "This API has no Active version yet: release it and make a version active"
    assert html =~ ~s(id="p-api-definition-versions-open")
    assert html =~ ~s(data-workbench-open="api-definition:t:stock")
    assert html =~ ~s(href="/pipelines?pipelines_tab=apis")
    refute html =~ ~s(id="p-api-definition-version-draft")
    refute html =~ ~s(id="p-api-definition-versions")
  end

  test "a step with its own version says it replaces the Active version" do
    html = render_with(%{"api_definition" => "Orders", "api_definition_version" => "^2.0.0"})

    assert html =~ "replaces the API's Active version"
    refute html =~ "Checks against the draft while you develop."
  end

  test "labels the version an optional override" do
    html = render_with(%{"api_definition" => "Orders"})

    assert html =~ "Own version (rare)"
    assert html =~ "Leave empty to follow the API's Active version."
    assert html =~ ~s(placeholder="Active version")
  end

  test "has no Version field until a definition is picked" do
    refute render_with(%{}) =~ ~s(id="p-api-definition-version")
  end

  test "says on a response step only that a Configuration step may turn it off" do
    assert render_with(%{"direction" => "response"}) =~ "Response check set to skip"
    refute render_with(%{"direction" => "request"}) =~ "Response check"
    assert render_with(%{"direction" => "request"}) =~ "Request check set to skip"
  end

  test "the step's description names the Active version when it has no version of its own" do
    assert ValidateApi.describe(%{"direction" => "request", "api_definition" => "Orders"}) ==
             "Checks the request against API definition Orders (Active version)"

    assert ValidateApi.describe(%{
             "direction" => "request",
             "api_definition" => "Orders",
             "api_definition_version" => "^1.4"
           }) == "Checks the request against API definition Orders ^1.4"
  end
end
