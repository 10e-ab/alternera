defmodule AlterneraProxy.Plugins.ResponseCacheContractTest do
  @moduledoc """
  The Response cache step keeps the plugin contract, checked with the SDK's
  own kit and no proxy around
  (`cd packages/alternera_plugin_response_cache && mix test`): the step on
  the test host's response cache (`AlterneraProxy.Plugin.Test.Host`). The
  proxy's suite runs the step through the runner and the doors.
  """
  use ExUnit.Case, async: true
  use AlterneraProxy.Plugin.Test.Contract

  alias AlterneraProxy.Plugin.Test, as: PluginTest
  alias AlterneraProxy.Plugins.ResponseCache

  @request %{method: "GET", host: "example.com", url: "http://example.com/a", headers: %{}}
  @status_header %{in: :response_headers, name: "x-cache-status"}

  plugin_contract(ResponseCache,
    settings: [
      %{"ttl" => 60, "key" => "${method} ${path}", "on_miss" => "fail"},
      %{"response" => %{"status_header" => true}}
    ]
  )

  test "a miss holds its fill, the Close keeps the body as it leaves, and the next request hits" do
    step = PluginTest.step!(ResponseCache, %{"ttl" => 60})

    assert {:hold, held, %{cache: %{status: "miss"}}} =
             PluginTest.run_step(step, :request, @request)

    head = %{status: 200, headers: [{"Content-Type", "text/plain"}]}

    assert {:observe_body, {observer, state}, [], %{cache: %{status: "miss", kept: true}}} =
             PluginTest.release(step, held, {:response, 200, head.headers}, %{response: head})

    {:ok, state} = observer.open(head, state)
    {:ok, state} = observer.chunk("hello ", state)
    {:ok, state} = observer.chunk("world", state)
    observer.finish([], state)

    assert {:answer_below_close, answer, %{cache: %{status: "hit"}}} =
             PluginTest.run_step(step, :request, @request)

    assert %{status: 200, body: "hello world", headers: [{"Content-Type", "text/plain"}]} = answer
  end

  test "a response the cache does not keep is given up, and the Close says so with status_header" do
    step = PluginTest.step!(ResponseCache, %{"response" => %{"status_header" => true}})
    assert {:hold, held, _summary} = PluginTest.run_step(step, :request, @request)

    assert {:ok, [{@status_header, "bypass"}], %{cache: %{status: "bypass", reason: "status"}}} =
             PluginTest.release(step, held, {:response, 500, []}, %{
               response: %{status: 500, headers: []}
             })
  end

  test "a kept response says miss at the Close with status_header" do
    step = PluginTest.step!(ResponseCache, %{"response" => %{"status_header" => true}})
    assert {:hold, held, _summary} = PluginTest.run_step(step, :request, @request)

    assert {:observe_body, _observer, [{@status_header, "miss"}], _summary} =
             PluginTest.release(step, held, {:response, 200, []}, %{
               response: %{status: 200, headers: []}
             })
  end

  test "on_miss fail fails cache_miss with 504" do
    step = PluginTest.step!(ResponseCache, %{"on_miss" => "fail"})

    assert {:error, "cache_miss", "no response is cached for GET http://example.com/a",
            %{status: 504}} = PluginTest.run_step(step, :request, @request)
  end

  test "a dry run looks up and holds no fill; a method the cache does not keep passes quietly" do
    step = PluginTest.step!(ResponseCache, %{})
    context = PluginTest.context(%{phase: :request, dry_run?: true})

    assert {:hold, held, %{cache: %{status: "miss", skipped_write: "dry_run"}}} =
             PluginTest.run_step(step, :request, @request, context)

    assert {:ok, [], %{cache: %{status: "bypass", reason: "dry_run"}}} =
             PluginTest.release(step, held, {:response, 200, []}, %{
               response: %{status: 200, headers: []}
             })

    assert {:cont, _request, %{summary: %{cache: %{status: "bypass", reason: "method"}}}} =
             PluginTest.run_step(step, :request, %{@request | method: "POST"})
  end

  test "a fill given back without its Close is given up" do
    step = PluginTest.step!(ResponseCache, %{})
    assert {:hold, held, _summary} = PluginTest.run_step(step, :request, @request)
    assert :ok = PluginTest.release(step, held, :not_sent, %{})
  end

  test "its key reads the whole exchange, and it writes X-Cache-Status only with status_header" do
    assert ResponseCache.__signature__(%{}).reads_any
    assert ResponseCache.writes(%{}, :request) == []

    assert ResponseCache.writes(%{"response" => %{"status_header" => true}}, :request) ==
             [:response_headers]
  end

  test "init/1 refuses an unknown setting and an unknown on_miss" do
    assert {:error, ["unknown setting(s): nope"]} = ResponseCache.init(%{"nope" => 1})
    assert {:error, [_message]} = ResponseCache.init(%{"on_miss" => "later"})
  end

  test "its flow checks run on the test host" do
    step = %{
      "plugin" => "response_cache",
      "id" => "c",
      "on_error" => "continue",
      "settings" => %{"store_when" => [%{}], "skip_lookup_when" => "x"}
    }

    assert ResponseCache.flow_errors(step, %{section: :before, side: :request}) == [
             ~s(a Response cache step fails on a miss only with on_miss "fail"; it takes no other on_error),
             "skip_lookup_when must be a list of conditions",
             "store_when, condition 1: a condition needs a type"
           ]
  end

  test "its cache settings are the stored ones without on_miss" do
    assert ResponseCache.cache_settings(%{"key" => "k", "on_miss" => "fail"}) == %{"key" => "k"}
  end
end
