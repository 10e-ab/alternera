defmodule AlterneraProxy.Plugins.SetContractTest do
  @moduledoc """
  The Set step keeps the plugin contract, checked with the SDK's own kit and
  no proxy around (`cd packages/alternera_plugin_set && mix test`). The
  proxy's suite runs the same checks over its registry, and holds the step's
  behavioural tests through the runner.
  """
  use ExUnit.Case, async: true
  use AlterneraProxy.Plugin.Test.Contract

  alias AlterneraProxy.Plugin.Location
  alias AlterneraProxy.Plugin.Test, as: PluginTest
  alias AlterneraProxy.Plugins.Set

  @request %{
    method: "GET",
    host: "example.com",
    url: "http://example.com/",
    headers: %{"X-User-Id" => "42"}
  }

  defp header(name), do: %{"in" => "request_headers", "name" => name}
  defp var(name), do: %{"in" => "vars", "name" => name}

  plugin_contract(Set,
    settings: [
      %{
        "direction" => "request",
        "values" => [
          %{
            "to" => %{"in" => "vars", "name" => "id"},
            "from" => %{"in" => "request_headers", "name" => "X-User-Id"}
          }
        ]
      },
      %{
        "direction" => "response",
        "values" => [
          %{"to" => %{"in" => "response_headers", "name" => "X-Env"}, "value" => "staging"}
        ]
      }
    ]
  )

  test "rows write in order, each seeing what the rows before it wrote" do
    step =
      PluginTest.step!(Set, %{
        "direction" => "request",
        "values" => [
          %{"to" => var("id"), "from" => header("X-User-Id")},
          %{"to" => header("X-Copy"), "from" => var("id")}
        ]
      })

    {:ok, id} = Location.parse(var("id"))
    {:ok, copy} = Location.parse(header("X-Copy"))

    assert {:cont, _request, %{writes: [{^id, "42"}, {^copy, "42"}]}} =
             PluginTest.run_step(step, :request, @request)
  end

  test "a row with nothing to read and no default fails missing_value" do
    step =
      PluginTest.step!(Set, %{
        "direction" => "request",
        "values" => [%{"to" => var("id"), "from" => header("X-Absent")}]
      })

    assert {:error, "missing_value", _message} = PluginTest.run_step(step, :request, @request)
  end
end
