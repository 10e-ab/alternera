defmodule ReactiveProxy.Pipelines.NestingTest do
  @moduledoc """
  A wrapper's inner pipelines, for the save checks of spec 059 part 2
  (FR-022, Q5, Q9): `Nesting.classify/2` decides what is cheap to decide
  (host patterns, methods, a literal or template path against a path
  condition) and calls the rest "may match"; a catch-all with no path
  condition inside a wrapper that has one is at most "may match".
  `endpoint?/1` tells the pipelines that make the response;
  `provides/1` the `provided` names a pipeline's To rows write;
  `inner/2` and `wrappers/2` put them together in cascade order.
  """
  use ExUnit.Case, async: true

  alias ReactiveProxy.Pipelines.Nesting

  @continue [%{"id" => "next", "plugin" => "continue"}]
  @upstream [%{"id" => "up", "plugin" => "upstream"}]

  defp path(operator, pattern),
    do: %{"type" => "path", "operator" => operator, "pattern" => pattern}

  defp method(value), do: %{"type" => "method", "operator" => "equals", "value" => value}

  defp pipeline(name, priority, conditions, implementation \\ @continue, extra \\ %{}) do
    Map.merge(
      %{
        id: name,
        name: name,
        enabled: true,
        host_pattern: "api.test",
        priority: priority,
        conditions: conditions,
        before: [],
        implementation: implementation,
        after: [],
        on_error: [],
        expects: []
      },
      extra
    )
  end

  defp respond(id),
    do: [%{"id" => id, "plugin" => "respond", "settings" => %{"status" => 200, "body" => "ok"}}]

  # A Script whose result goes to `provided.<name>`.
  defp provide(name),
    do: %{
      "id" => "provide-#{name}",
      "plugin" => "script",
      "settings" => %{
        "language" => "lua",
        "source" => "return {ok = true}",
        "targets" => [%{"output" => "body", "to" => %{"in" => "provided", "name" => name}}]
      }
    }

  # The wrapper of the health onion: GET and a path ending in /health.
  defp health_wrapper,
    do:
      pipeline("health", 50, [path("regex", "/health$"), method("GET")], @continue, %{
        expects: [%{"name" => "health", "required" => true, "type" => "json"}]
      })

  describe "classify/2" do
    test "a literal path the wrapper's regex takes, same method and host: matches" do
      endpoint = pipeline("e", 100, [method("GET"), path("equals", "/orders-api/v1/health")])
      assert Nesting.classify(health_wrapper(), endpoint) == :matches
    end

    test "a template without parameters is a literal path" do
      endpoint = pipeline("e", 100, [method("GET"), path("template", "/a/v1/health")])
      assert Nesting.classify(health_wrapper(), endpoint) == :matches
    end

    test "a literal path the wrapper's regex does not take: never" do
      endpoint = pipeline("e", 100, [method("GET"), path("equals", "/stock-api/v1/parts")])
      assert Nesting.classify(health_wrapper(), endpoint) == :never
    end

    test "a method outside the wrapper's: never" do
      endpoint = pipeline("e", 100, [method("POST"), path("equals", "/a/v1/health")])
      assert Nesting.classify(health_wrapper(), endpoint) == :never
    end

    test "another exact host: never; a host below the wrapper's suffix: decided" do
      endpoint = pipeline("e", 100, [method("GET"), path("equals", "/a/health")])

      assert Nesting.classify(health_wrapper(), %{endpoint | host_pattern: "other.test"}) ==
               :never

      wrapper = %{health_wrapper() | host_pattern: "*.test"}
      assert Nesting.classify(wrapper, endpoint) == :matches
    end

    test "two regexes, a template with parameters: may match" do
      for condition <- [path("regex", "^/stock.*/health$"), path("template", "/a/{x}/health")] do
        endpoint = pipeline("e", 100, [method("GET"), condition])
        assert Nesting.classify(health_wrapper(), endpoint) == :may_match, inspect(condition)
      end
    end

    test "a catch-all with no path condition inside a wrapper that has one: may match (Q9)" do
      not_found = pipeline("not found", 900, [], respond("nf"))
      assert Nesting.classify(health_wrapper(), not_found) == :may_match
    end

    test "a candidate with no method condition inside a wrapper with one: may match" do
      endpoint = pipeline("e", 100, [path("equals", "/a/health")])
      assert Nesting.classify(health_wrapper(), endpoint) == :may_match
    end

    test "a wrapper condition the classifier cannot decide (a header): may match" do
      wrapper = %{
        health_wrapper()
        | conditions: [
            path("regex", "/health$"),
            %{"type" => "header", "operator" => "exists", "pattern" => "X-Probe"}
          ]
      }

      endpoint = pipeline("e", 100, [path("equals", "/a/health")])
      assert Nesting.classify(wrapper, endpoint) == :may_match
    end

    test "a wrapper with no conditions on the same host takes every path" do
      wrapper = pipeline("all", 10, [])
      endpoint = pipeline("e", 100, [method("GET"), path("equals", "/a/health")])
      assert Nesting.classify(wrapper, endpoint) == :matches
    end
  end

  describe "endpoint?/1" do
    test "own steps and an Upstream make the response; a Continue does not" do
      assert Nesting.endpoint?(pipeline("own", 100, [], respond("r")))
      assert Nesting.endpoint?(pipeline("up", 100, [], @upstream))
      refute Nesting.endpoint?(pipeline("wrap", 100, [], @continue))
    end
  end

  describe "provides/1" do
    test "the provided names a pipeline's To rows write, in any section and depth" do
      choice = %{
        "id" => "only-sometimes",
        "type" => "choice",
        "branches" => [%{"when" => [], "steps" => [provide("health")]}],
        "otherwise" => []
      }

      endpoint = %{pipeline("e", 100, [], respond("r")) | before: [choice, provide("timing")]}
      assert Nesting.provides(endpoint) == ["health", "timing"]
      assert Nesting.provides(pipeline("none", 100, [], respond("r"))) == []
    end
  end

  describe "inner/2 and wrappers/2" do
    setup do
      orders =
        pipeline("orders-api · GET /health", 100, [
          method("GET"),
          path("equals", "/orders-api/v1/health")
        ])
        |> Map.put(:implementation, respond("g"))
        |> Map.put(:before, [provide("health")])

      stock =
        pipeline(
          "stock-api · health",
          100,
          [method("GET"), path("regex", "^/stock.*/health$")],
          respond("i")
        )

      parts =
        pipeline(
          "stock-api · parts",
          100,
          [method("GET"), path("equals", "/stock/parts")],
          respond("p")
        )

      not_found = pipeline("not found", 900, [], respond("nf"))
      outer = pipeline("context", 10, [])

      disabled = %{
        pipeline("off", 100, [method("GET"), path("equals", "/x/health")], respond("o"))
        | enabled: false
      }

      %{all: [health_wrapper(), orders, stock, parts, not_found, outer, disabled]}
    end

    test "inner/2: the endpoints after the wrapper that can reach it, classed, with what each provides",
         %{all: all} do
      inner = Nesting.inner(health_wrapper(), all)

      assert Enum.map(inner, &{&1.pipeline.name, &1.class, &1.endpoint?, &1.provides}) == [
               {"orders-api · GET /health", :matches, true, ["health"]},
               {"stock-api · health", :may_match, true, []},
               {"not found", :may_match, true, []}
             ]
    end

    test "wrappers/2: the pipelines before it with a Continue that can wrap it", %{all: all} do
      orders = Enum.find(all, &(&1.name == "orders-api · GET /health"))

      assert Enum.map(Nesting.wrappers(orders, all), &{&1.pipeline.name, &1.class}) == [
               {"context", :matches},
               {"health", :matches}
             ]
    end
  end
end
