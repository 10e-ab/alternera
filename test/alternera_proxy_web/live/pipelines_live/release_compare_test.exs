defmodule AlterneraProxyWeb.PipelinesLive.ReleaseCompareTest do
  @moduledoc """
  `ReleaseCompare.compare/2` on pipelines built in memory: the counts, the
  hosts' chains and what changed in each pipeline.
  """

  use ExUnit.Case, async: true

  alias AlterneraProxy.Pipelines.Pipeline
  alias AlterneraProxyWeb.PipelinesLive.ReleaseCompare

  defp rewrite(id, set),
    do: %{
      "id" => id,
      "plugin" => "rewrite",
      "settings" => %{"rewrites" => [%{"type" => "headers", "set" => set}]}
    }

  defp pipeline(id, attrs) do
    struct(
      Pipeline,
      Map.merge(
        %{
          id: id,
          name: id,
          revision: 1,
          host_pattern: "shop.example.com",
          priority: 100,
          enabled: true,
          private: false,
          conditions: [],
          before: [],
          implementation: [%{"id" => "upstream", "plugin" => "upstream"}],
          after: [],
          on_error: [],
          access_groups: [],
          access_proxy_users: [],
          access_scopes: []
        },
        attrs
      )
    )
  end

  test "the same sets differ in nothing" do
    set = [pipeline("auth", %{priority: 10}), pipeline("api", %{host_pattern: "api.example.com"})]
    result = ReleaseCompare.compare(set, set)

    assert result.counts == %{added: 0, changed: 0, removed: 0, same: 2}
    assert result.hosts == []
    assert result.unchanged_hosts == 2
    assert result.pipelines == []
  end

  test "a new, a changed and a leaving pipeline, on the host they run on" do
    auth = pipeline("auth", %{priority: 10})
    checkout = pipeline("checkout", %{before: [rewrite("keep", %{"X-A" => "1"})]})
    legacy = pipeline("legacy", %{priority: 200})
    api = pipeline("api", %{host_pattern: "api.example.com"})

    checkout_now = %{
      checkout
      | revision: 3,
        deadline_ms: 3000,
        before: [rewrite("keep", %{"X-A" => "2"}), rewrite("added", %{"X-C" => "1"})]
    }

    fraud = pipeline("fraud", %{priority: 20})

    result =
      ReleaseCompare.compare([auth, checkout, legacy, api], [auth, fraud, checkout_now, api])

    assert result.counts == %{added: 1, changed: 1, removed: 1, same: 2}
    assert result.unchanged_hosts == 1

    assert [%{host: "shop.example.com", before: before, after: after_, reordered?: false}] =
             result.hosts

    assert Enum.map(before, &{&1.name, &1.mark}) ==
             [{"auth", nil}, {"checkout", nil}, {"legacy", :removed}]

    assert Enum.map(after_, &{&1.name, &1.mark}) ==
             [{"auth", nil}, {"fraud", :added}, {"checkout", :changed}]

    assert Enum.map(result.pipelines, &{&1.name, &1.status}) ==
             [{"fraud", :added}, {"checkout", :changed}, {"legacy", :removed}]

    changed = Enum.find(result.pipelines, &(&1.status == :changed))
    assert {changed.from_revision, changed.to_revision} == {1, 3}
    assert Enum.map(changed.steps, &{&1.id, &1.mark}) == [{"keep", :changed}, {"added", :added}]
    assert [%{field: :deadline_ms, to: "3000"}] = changed.settings
    refute changed.same_content?
  end

  test "a step removed, a host moved and a pipeline made private" do
    old = pipeline("p", %{before: [rewrite("gone", %{"X" => "1"})]})
    new = %{old | revision: 2, before: [], host_pattern: "new.example.com", private: true}

    result = ReleaseCompare.compare([old], [new])
    [entry] = result.pipelines

    assert [%{id: "gone"}] = entry.removed_steps
    assert entry.host_change == {"shop.example.com", "new.example.com"}
    assert entry.private_change == {false, true}

    assert Enum.map(result.hosts, & &1.host) == ["shop.example.com", :called]
  end

  test "a priority change reorders the host's chain" do
    a = pipeline("a", %{priority: 10})
    b = pipeline("b", %{priority: 20})

    result = ReleaseCompare.compare([a, b], [a, %{b | revision: 2, priority: 5}])

    assert [%{reordered?: true, after: [%{name: "b", mark: :changed}, %{name: "a"}]}] =
             result.hosts
  end

  test "an opener and its Close are paired, added or removed" do
    throttle = %{"id" => "t", "plugin" => "throttle", "settings" => %{}}
    close = %{"id" => "t-close", "plugin" => "close", "settings" => %{"of" => "t"}}
    old_throttle = %{"id" => "o", "plugin" => "throttle", "settings" => %{}}
    old_close = %{"id" => "o-close", "plugin" => "close", "settings" => %{"of" => "o"}}

    old = pipeline("p", %{before: [old_throttle], after: [old_close]})
    new = %{old | revision: 2, before: [throttle], after: [close]}

    [entry] = ReleaseCompare.compare([old], [new]).pipelines

    assert entry.pairs["step:t"] == ["step:t-close"]
    assert entry.pairs["step:t-close"] == ["step:t"]
    assert entry.pairs["removed:o"] == ["removed:o-close"]
  end

  test "another revision with the same content says so" do
    old = pipeline("p", %{})
    [entry] = ReleaseCompare.compare([old], [%{old | revision: 4}]).pipelines

    assert entry.same_content?
  end

  test "a long chain keeps what changed with a neighbour each side" do
    set = for n <- 1..12, do: pipeline("p#{n}", %{priority: n})
    changed = Enum.map(set, &if(&1.id == "p6", do: %{&1 | revision: 2}, else: &1))

    [lane] = ReleaseCompare.compare(set, changed).hosts
    {items, true} = ReleaseCompare.condense(lane.after, lane)

    assert Enum.map(items, &(Map.get(&1, :name) || {:gap, &1.gap})) ==
             [{:gap, 4}, "p5", "p6", "p7", {:gap, 5}]

    short = Enum.take(set, 3)
    [short_lane] = ReleaseCompare.compare(short, [%{hd(short) | revision: 2} | tl(short)]).hosts
    assert {_all, false} = ReleaseCompare.condense(short_lane.after, short_lane)
  end
end
