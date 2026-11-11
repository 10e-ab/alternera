defmodule AlterneraProxy.Pipelines.FlowCheckCacheTest do
  @moduledoc """
  The save-time rules of the `cache` container (spec 062 S2,
  contracts/cache-node.md): where it may stand, the keys it takes, its key
  template, and the warning for a key that reads a variable nothing
  before it writes (Q1).
  """
  use ExUnit.Case, async: true

  alias AlterneraProxy.Pipelines.FlowCheck

  defp step(id),
    do: %{
      "id" => id,
      "plugin" => "rewrite",
      "settings" => %{"rewrites" => [%{"type" => "headers", "set" => %{"x-#{id}" => "1"}}]}
    }

  defp upstream, do: %{"id" => "up", "type" => "upstream"}

  defp append(id),
    do: %{
      "id" => id,
      "plugin" => "transform",
      "settings" => %{"actions" => [%{"action" => "append", "value" => "!"}]}
    }

  defp cache(steps, settings \\ %{}),
    do: %{
      "type" => "around",
      "plugin" => "response_cache",
      "settings" => settings,
      "id" => "c1",
      "steps" => steps
    }

  defp check(sections), do: FlowCheck.check_with_warnings(sections, %{})

  defp messages({:error, errors}), do: Enum.map(errors, &elem(&1, 1))
  defp messages(_ok), do: []

  test "it stands anywhere a try may: Before, After, an Implementation of own steps, nested" do
    assert {:ok, normalized, _} =
             check(%{
               "before" => [cache([step("a")])],
               "implementation" => [upstream()],
               "after" => [Map.put(cache([step("b")]), "id", "c2")]
             })

    assert %{
             "type" => "around",
             "plugin" => "response_cache",
             "settings" => %{},
             "id" => "c1",
             "steps" => [%{"id" => "a"}]
           } =
             hd(normalized["before"])

    respond = %{"id" => "r", "plugin" => "respond", "settings" => %{"status" => 200}}
    assert {:ok, _, _} = check(%{"implementation" => [cache([respond])]})

    try_node = %{
      "type" => "try",
      "id" => "t",
      "steps" => [cache([step("a")])],
      "catches" => [%{"steps" => [], "then" => "continue"}]
    }

    assert {:ok, _, _} =
             check(%{
               "before" => [
                 try_node,
                 Map.put(cache([Map.put(cache([step("x")]), "id", "c3")]), "id", "c4")
               ]
             })
  end

  test "it needs steps" do
    assert messages(check(%{"before" => [cache([])]})) == [
             "before step c1: a cache needs at least one step"
           ]
  end

  test "unknown keys are refused" do
    assert [message] = messages(check(%{"before" => [cache([step("a")], %{"color" => "red"})]}))
    assert message =~ "color is not part of this node"
  end

  test "response is refused unless the container wraps the upstream call" do
    assert [message] =
             messages(check(%{"before" => [cache([step("a")], %{"response" => %{}})]}))

    assert message =~ "response"
  end

  test "a pivot in a cache stands only alone in Implementation" do
    assert [message] =
             messages(check(%{"before" => [cache([upstream()])], "implementation" => []}))

    assert message =~ "cache around Upstream"
  end

  test "the key, ttl, wait_ms and conditions are checked" do
    bad = [
      {%{"key" => ""}, "key"},
      {%{"key" => 5}, "key"},
      {%{"key" => "${nope.x}"}, "key"},
      {%{"key" => "${header.a}${header.b}"}, "key"},
      {%{"ttl" => -1}, "ttl"},
      {%{"wait_ms" => 60_001}, "wait_ms"},
      {%{"store" => "bad name!"}, "store"},
      {%{"skip_lookup_when" => [%{"type" => "nope"}]}, "skip_lookup_when"},
      {%{"store_when" => "yes"}, "store_when"},
      {%{"limits" => %{"max_entries" => 0}}, "limits"}
    ]

    for {extra, field} <- bad do
      assert [message] = messages(check(%{"before" => [cache([step("a")], extra)]})),
             "#{inspect(extra)} was accepted"

      assert message =~ field
    end

    good = %{
      "key" => "${method} ${path}?${query} ${header.Accept} ${var.tier}",
      "ttl" => 0,
      "wait_ms" => 0,
      "store" => "rates",
      "skip_lookup_when" => [
        %{"type" => "header", "name" => "x-no-cache", "operator" => "exists"}
      ],
      "store_when" => [%{"type" => "header", "name" => "x-store", "operator" => "exists"}],
      "limits" => %{"max_entries" => 10}
    }

    assert {:ok, _, _} = check(%{"before" => [cache([step("a")], good)]})
  end

  test "a key reading the body needs a container whose steps hold it" do
    assert [message] =
             messages(check(%{"before" => [cache([step("a")], %{"key" => "${body}"})]}))

    assert message =~ "body"
    assert {:ok, _, _} = check(%{"before" => [cache([append("a")], %{"key" => "${body}"})]})
  end

  test "disabled is not a setting: a container is switched off by its own enabled" do
    assert [message] =
             messages(check(%{"before" => [cache([step("a")], %{"disabled" => true})]}))

    assert message =~ "disabled"

    assert {:ok, %{"before" => [node]}, _} =
             check(%{"before" => [Map.put(cache([step("a")]), "enabled", false)]})

    assert node["enabled"] == false
  end

  test "a key reading a variable nothing before it writes is a warning (Q1)" do
    assert {:ok, _, [warning]} =
             check(%{"before" => [cache([step("a")], %{"key" => "${var.tier}"})]})

    assert warning =~ "tier"

    writes_tier = %{
      "id" => "w",
      "plugin" => "store",
      "settings" => %{
        "operation" => "get",
        "store" => "s",
        "key" => "k",
        "default" => "x",
        "target" => %{"in" => "vars", "name" => "tier"}
      }
    }

    assert {:ok, _, []} =
             check(%{"before" => [writes_tier, cache([step("a")], %{"key" => "${var.tier}"})]})
  end

  test "a later step may read the container's outputs; one inside it may not" do
    reads = fn id ->
      %{
        "id" => id,
        "plugin" => "rewrite",
        "settings" => %{
          "rewrites" => [%{"type" => "headers", "set" => %{"x-s" => "${steps.c1.status}"}}]
        }
      }
    end

    assert {:ok, _, _} = check(%{"before" => [cache([step("a")]), reads.("after")]})
    assert [message] = messages(check(%{"before" => [cache([reads.("inside")])]}))
    assert message =~ "c1"
  end
end
