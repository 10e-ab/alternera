defmodule AlterneraProxy.Plugins.ServeApiContractTest do
  @moduledoc """
  The Serve API definition step keeps the plugin contract, checked with
  the SDK's own kit and no proxy around
  (`cd packages/alternera_plugin_serve_api && mix test`). The proxy's
  suite runs the step through the runner, with the document the host
  reads.
  """
  use ExUnit.Case, async: true
  use AlterneraProxy.Plugin.Test.Contract

  alias AlterneraProxy.Plugin.Location
  alias AlterneraProxy.Plugin.Test, as: PluginTest
  alias AlterneraProxy.Plugins.ServeApi

  @document %{
    "openapi" => "3.1.0",
    "info" => %{"title" => "Orders", "version" => "3"},
    "servers" => [%{"url" => "/v1"}],
    "paths" => %{"/orders" => %{"get" => %{"responses" => %{"200" => %{"description" => "ok"}}}}}
  }

  @definition %{
    "name" => "Orders",
    "revision" => 3,
    "version" => "1.2.0",
    "base_path" => "/v1",
    "document" => @document
  }

  plugin_contract(ServeApi,
    settings: [
      %{"api_definition" => @definition},
      %{"api_definition" => @definition, "format" => "yaml"},
      %{"api_definition" => "Orders"}
    ]
  )

  defp run(settings) do
    opts = PluginTest.prepare!(ServeApi, settings)
    request = %{method: "GET", path: "/v1/openapi.json", url: "http://api.test/v1/openapi.json"}
    view = Map.put(Location.empty_view(), :request, request)
    context = PluginTest.context(%{view: view, phase: :request, side: :request})
    PluginTest.run(ServeApi, :request, request, opts, context)
  end

  test "it is shown as Serve API definition, with its own id" do
    meta = ServeApi.__plugin__()
    assert meta.id == "serve_api"
    assert meta.name == "Serve API definition"
    assert ServeApi.sides() == [:request]
  end

  test "it answers with the document as JSON by default" do
    assert {:respond, answer, %{summary: summary, writes: []}} =
             run(%{"api_definition" => @definition})

    assert answer.status == 200
    assert answer.content_type == "application/json"
    assert Jason.decode!(answer.body) == @document
    assert answer.body =~ ~r/\A\{\s*"openapi": "3.1.0",\s*"info"/
    assert summary == %{served: "Orders", revision: 3, version: "1.2.0", format: "json"}
  end

  test "it answers with the host's YAML for format yaml" do
    assert {:respond, answer, %{summary: %{format: "yaml"}}} =
             run(%{"api_definition" => @definition, "format" => "yaml"})

    assert answer.content_type == "application/yaml"
    # The kit's stand-in host writes JSON, which is YAML.
    assert Jason.decode!(answer.body) == @document
  end

  test "it writes the named examples in the order the host hands them in" do
    # As the host hands them: an ordered object where the order was set.
    examples =
      Jason.OrderedObject.new([
        {"OK", %{"value" => 1}},
        {"Down", %{"value" => 2}},
        {"Also", %{"value" => 3}}
      ])

    with_examples = fn examples ->
      put_in(@document, ["paths", "/orders", "get", "parameters"], [
        %{"name" => "status", "in" => "query", "examples" => examples}
      ])
    end

    definition = Map.put(@definition, "document", with_examples.(examples))

    for format <- ~w(json yaml) do
      assert {:respond, answer, _result} =
               run(%{"api_definition" => definition, "format" => format})

      assert Jason.decode!(answer.body) == with_examples.(Map.new(examples.values))

      assert %Jason.OrderedObject{values: [{"OK", _}, {"Down", _}, {"Also", _}]} =
               answer.body
               |> Jason.decode!(objects: :ordered_objects)
               |> get_in(["paths", "/orders", "get", "parameters"])
               |> hd()
               |> Access.get("examples")
    end
  end

  test "a name the host did not read fails with 502" do
    assert {:error, "api_definition_unread", message, %{status: 502}} =
             run(%{"api_definition" => "Orders"})

    assert message =~ "API definition Orders was not read"
  end

  test "the settings are checked" do
    assert {:error, [message]} = ServeApi.init(%{"api_definition" => "Orders", "format" => "xml"})
    assert message =~ ~s(format "xml" is not one of json, yaml)

    assert {:error, [message]} = ServeApi.init(%{"api_definition" => "Orders", "extra" => 1})
    assert message =~ "unknown Serve API definition setting(s): extra"

    assert {:error, [message]} = ServeApi.init(%{})
    assert message =~ "needs an API definition"
  end
end
