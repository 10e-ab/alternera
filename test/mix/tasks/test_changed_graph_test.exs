defmodule Mix.Tasks.Test.Changed.GraphTest do
  use ExUnit.Case, async: true

  alias Mix.Tasks.Test.Changed.Graph

  # A miniature of the real shape: a LiveView embeds a template and a tab
  # component, the Router references every LiveView, every ConnCase test
  # references the Router, and one test references the LiveView directly.
  defp graph(opts \\ []) do
    live_count = Keyword.get(opts, :live_count, 3)
    lives = for i <- 1..live_count, do: Module.concat(Web, "Live#{i}")

    sources =
      %{
        "lib/web/tab.ex" => %{modules: [Web.Tab], refs: [Enum], external: []},
        "lib/web/live1.ex" => %{
          modules: [Web.Live1],
          refs: [Web.Tab, Web.Router],
          external: ["lib/web/live1.html.heex"]
        },
        "lib/web/router.ex" => %{modules: [Web.Router], refs: lives, external: []},
        "lib/web/endpoint.ex" => %{modules: [Web.Endpoint], refs: [Web.Router], external: []},
        "lib/core/decoder.ex" => %{modules: [Core.Decoder], refs: [], external: []}
      }
      |> Map.merge(
        for i <- 2..live_count, into: %{} do
          {"lib/web/live#{i}.ex",
           %{modules: [Module.concat(Web, "Live#{i}")], refs: [Web.Router], external: []}}
        end
      )

    tests =
      %{
        "test/web/live1_test.exs" => [Web.Live1, Web.Router],
        "test/core/decoder_test.exs" => [Core.Decoder]
      }
      |> Map.merge(
        for i <- 2..live_count, into: %{} do
          {"test/web/live#{i}_test.exs", [Module.concat(Web, "Live#{i}"), Web.Router]}
        end
      )

    Graph.new(sources, tests)
  end

  test "a source maps to the modules it defines and a template to its embedding source" do
    {modules, unmapped} =
      Graph.modules_for_paths(graph(), [
        "lib/web/live1.html.heex",
        "lib/core/decoder.ex",
        "config/test.exs"
      ])

    assert MapSet.equal?(modules, MapSet.new([Web.Live1, Core.Decoder]))
    assert unmapped == ["config/test.exs"]
  end

  test "hubs are the modules with at least the threshold of dependents" do
    # Router is referenced by the five LiveViews and the Endpoint.
    assert Graph.hubs(graph(live_count: 5), 6) == MapSet.new([Web.Router])
    assert Graph.hubs(graph(live_count: 5), 7) == MapSet.new()
  end

  test "one hop reaches a component's parent but never crosses a hub" do
    g = graph(live_count: 5)

    # Tab -> Live1 (one hop); Live1 -> Router is a hub and is not added.
    assert Graph.expand(g, [Web.Tab], 1, 5) == MapSet.new([Web.Tab, Web.Live1])
    assert Graph.expand(g, [Web.Tab], 0, 5) == MapSet.new([Web.Tab])

    # With the hub bound lifted, Router and everything behind it comes in.
    unbounded = Graph.expand(g, [Web.Tab], 10, 1_000)
    assert Web.Router in unbounded and Web.Endpoint in unbounded and Web.Live5 in unbounded
  end

  test "a changed hub is kept as a seed" do
    assert Web.Router in Graph.expand(graph(live_count: 5), [Web.Router], 1, 5)
  end

  test "selects the test files that reference a module in the set" do
    g = graph(live_count: 5)

    assert Graph.select_tests(g, Graph.expand(g, [Web.Tab], 1, 5)) == ["test/web/live1_test.exs"]
    assert Graph.select_tests(g, [Core.Decoder]) == ["test/core/decoder_test.exs"]
    assert Graph.select_tests(g, [Web.Router]) |> length() == 5
    assert Graph.select_tests(g, []) == []
  end
end
