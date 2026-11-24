defmodule AlterneraProxy.Plugins.ServeApiEditorTest do
  # The editor's API definition and Own version fields, without a LiveView
  # around it: what it shows from the `api_definitions` prop
  # (`render_component/2`) and what it stores (`handle_event/3` on a bare
  # socket, reading back its settings).
  use ExUnit.Case, async: true

  import Phoenix.LiveViewTest

  alias AlterneraProxy.Plugins.ServeApi.Editor

  @prefix "p"

  @definitions [
    %{
      name: "Orders",
      base_path: "/v1",
      operations: ["GET /orders/{id}"],
      versions: ["2.0.0", "1.4.2"],
      active_version: "1.4.2"
    },
    %{name: "Stock", base_path: nil, operations: [], versions: [], active_version: nil}
  ]

  defp socket(settings) do
    %Phoenix.LiveView.Socket{
      assigns: %{
        __changed__: %{},
        prefix: @prefix,
        settings: settings,
        api_definitions: @definitions,
        notify: %Phoenix.LiveComponent.CID{cid: 1},
        node_key: "serve-1"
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
      id: "serve",
      prefix: @prefix,
      settings: settings,
      api_definitions: @definitions
    )
  end

  test "picking a definition sets no version" do
    settings = change(%{}, "api-definition", "Orders")
    assert settings["api_definition"] == "Orders"
    refute Map.has_key?(settings, "api_definition_version")
  end

  test "under the API's name: the draft while developing, the Active version in a release" do
    html = render_with(%{"api_definition" => "Orders"})

    assert html =~ ~s(id="p-api-definition-follows")
    assert html =~ "Serves the draft while you develop."
    assert html =~ ~s(A release uses the Active version,)
    assert html =~ ~s(<span class="font-mono">1.4.2</span>.)
  end

  test "says an API with no Active version needs one before a pipeline release" do
    html = render_with(%{"api_definition" => "Stock"})

    assert html =~ "Serves the draft while you develop."
    assert html =~ "This API has no Active version yet"
  end

  test "the version is an optional override; draft warns" do
    html = render_with(%{"api_definition" => "Orders", "api_definition_version" => "draft"})

    assert html =~ "Own version (rare)"
    assert html =~ "Leave empty to follow the API's Active version."
    assert html =~ ~s(id="p-api-definition-version-draft")
    assert html =~ "replaces the API's Active version"
  end
end
