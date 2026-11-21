defmodule AlterneraProxy.Plugins.TransformContractTest do
  @moduledoc """
  The Transform step keeps the plugin contract, checked with the SDK's own
  kit and no proxy around (`cd packages/alternera_plugin_transform && mix
  test`). The proxy's suite runs the same checks over its registry, and holds
  the step's behavioural tests through the runner and the codecs.
  """
  use ExUnit.Case, async: true
  use AlterneraProxy.Plugin.Test.Contract

  alias AlterneraProxy.Plugin
  alias AlterneraProxy.Plugin.CallAdapter
  alias AlterneraProxy.Plugin.Location
  alias AlterneraProxy.Plugin.Test, as: PluginTest
  alias AlterneraProxy.Plugins.Transform

  @request %{
    method: "GET",
    host: "example.com",
    url: "http://example.com/",
    headers: %{"X-User-Id" => "42"}
  }

  plugin_contract(Transform,
    settings: [
      %{"direction" => "request", "actions" => [%{"action" => "append", "value" => "!"}]},
      %{
        "direction" => "response",
        "actions" => [%{"action" => "json_remove", "field" => "password"}]
      },
      %{
        "direction" => "request",
        "source" => %{"in" => "request_headers", "name" => "X-User-Id"},
        "target" => %{"in" => "vars", "name" => "user"},
        "actions" => [%{"action" => "prepend", "value" => "u-"}]
      }
    ],
    stream_bodies: ["", "body", ~s({"a": 1})]
  )

  defp phase(settings) do
    {:ok, opts} = Transform.init(settings)
    CallAdapter.requirements(Transform, opts, CallAdapter.extras(Transform, settings))
  end

  test "the phase follows from the signature" do
    assert phase(%{"direction" => "request", "actions" => [%{"action" => "append"}]}) ==
             [:request_body]

    assert phase(%{
             "direction" => "response",
             "source" => %{"in" => "response_headers", "name" => "X-A"},
             "target" => %{"in" => "vars", "name" => "a"}
           }) == [:response]

    assert phase(%{"direction" => "request", "actions" => []}) == [:request]
  end

  test "a step on its own body runs its actions on the body held" do
    step =
      PluginTest.step!(Transform, %{
        "direction" => "response",
        "actions" => [
          %{"action" => "json_remove", "field" => "password"},
          %{"action" => "regex_replace", "pattern" => "a{2,}", "replacement" => "b"}
        ]
      })

    assert {:ok, ~s({"name": "b"}), %{skipped: []}} =
             PluginTest.run_step(step, :response_body, ~s({"name": "aaa", "password": "x"}))
  end

  test "append, prepend and replace stream: the body passes, the values go around it" do
    {:ok, opts} =
      Transform.init(%{
        "direction" => "response",
        "actions" => [
          %{"action" => "prepend", "value" => "["},
          %{"action" => "append", "value" => "]"}
        ]
      })

    assert Plugin.streams(Transform, opts) == true
    assert {:ok, "[body]"} = PluginTest.stream(Transform, opts, "body")
  end

  test "a header into a variable is the step's body output, which its To row writes" do
    step =
      PluginTest.step!(Transform, %{
        "direction" => "request",
        "source" => %{"in" => "request_headers", "name" => "X-User-Id"},
        "target" => %{"in" => "vars", "name" => "user"},
        "actions" => [%{"action" => "prepend", "value" => "u-"}]
      })

    {:ok, user} = Location.parse(%{"in" => "vars", "name" => "user"})

    assert {:cont, _request,
            %{writes: [{^user, "u-42"}], values: %{"body" => "u-42"}, summary: summary}} =
             PluginTest.run_step(step, :request, @request)

    assert summary.header_vars == %{"user" => "x-user-id"}
  end
end
