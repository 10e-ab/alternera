defmodule Alternera.Plugins.RewriteContractTest do
  @moduledoc """
  The Rewrite step keeps the plugin contract, checked with the SDK's own kit
  and no proxy around (`cd packages/alternera_plugin_rewrite && mix test`).
  The proxy's suite runs the same checks over its registry, and holds the
  step's behavioural tests through the runner.
  """
  use ExUnit.Case, async: true
  use Alternera.Plugin.Test.Contract

  alias Alternera.Plugin.Test, as: PluginTest
  alias Alternera.Plugins.Rewrite

  @request %{
    method: "GET",
    host: "example.com",
    url: "http://example.com/api/items?page=2",
    path: "/api/items",
    headers: %{"X-Old" => "1"}
  }

  plugin_contract(Rewrite,
    settings: [
      %{
        "direction" => "request",
        "rewrites" => [
          %{"type" => "headers", "set" => %{"X-Env" => "staging"}, "remove" => ["X-Old"]},
          %{"type" => "path", "action" => "prefix", "value" => "/v2"},
          %{"type" => "query", "add" => %{"debug" => "1"}},
          %{"type" => "protocol", "target_protocol" => "https"}
        ]
      },
      %{
        "direction" => "response",
        "rewrites" => [%{"type" => "headers", "add" => %{"X-Served-By" => "proxy"}}]
      }
    ]
  )

  test "a header rewrite writes each header it names" do
    step =
      PluginTest.step!(Rewrite, %{
        "direction" => "request",
        "rewrites" => [
          %{"type" => "headers", "set" => %{"X-Env" => "staging"}, "remove" => ["X-Old"]}
        ]
      })

    assert {:cont, _request, %{writes: writes}} = PluginTest.run_step(step, :request, @request)
    # Each header location carries its lower-case name, worked out when
    # the step was prepared.
    assert {%{in: :request_headers, name: "X-Env", lower: "x-env"}, "staging"} in writes
    assert {%{in: :request_headers, name: "X-Old", lower: "x-old"}, :remove} in writes
  end

  test "a path rewrite writes the URL's path from the one it reads" do
    step =
      PluginTest.step!(Rewrite, %{
        "direction" => "request",
        "rewrites" => [%{"type" => "path", "action" => "prefix", "value" => "/v2"}]
      })

    assert {:cont, _request, %{writes: [{%{in: :url, name: "path"}, "/v2/api/items"}]}} =
             PluginTest.run_step(step, :request, @request)
  end

  test "a query parameter named like a framing header is written, not skipped" do
    step =
      PluginTest.step!(Rewrite, %{
        "direction" => "request",
        "rewrites" => [
          %{
            "type" => "query",
            "add" => %{"content-length" => "5"},
            "remove" => ["transfer-encoding"]
          }
        ]
      })

    assert {:cont, _request, %{writes: writes} = extras} =
             PluginTest.run_step(step, :request, @request)

    assert {%{in: :query, name: "content-length"}, "5"} in writes
    assert {%{in: :query, name: "transfer-encoding"}, :remove} in writes
    refute get_in(extras, [:summary, :skipped])
  end

  test "an atom-keyed rewrite is refused, not saved to do nothing" do
    assert {:error, [message]} =
             PluginTest.init(Rewrite, %{
               "direction" => "request",
               "rewrites" => [%{type: "headers", set: %{"X-Env" => "staging"}}]
             })

    # The cast reads text keys only: an atom-keyed rewrite has no type.
    assert message =~ "rewrite 1: type must be"
  end

  test "a header name that is not an RFC 9110 token is refused" do
    assert {:error, [message]} =
             PluginTest.init(Rewrite, %{
               "direction" => "request",
               "rewrites" => [%{"type" => "headers", "set" => %{"X Bad" => "1"}}]
             })

    assert message =~ ~s{"X Bad" is not a valid header name}

    assert {:error, [_message]} =
             PluginTest.init(Rewrite, %{
               "direction" => "request",
               "rewrites" => [%{"type" => "headers", "modify" => %{"Content-Length " => "0"}}]
             })
  end

  test "a response step takes header rewrites only" do
    assert {:error, [_message]} =
             PluginTest.init(Rewrite, %{
               "direction" => "response",
               "rewrites" => [%{"type" => "path", "action" => "prefix", "value" => "/v2"}]
             })
  end
end
