defmodule AlterneraProxy.Pipelines.CacheContainerTest do
  @moduledoc """
  The `cache` container (spec 062 S2, contracts/cache-node.md) at the
  runner: a miss runs its steps and keeps what they did as per-phase
  deltas; a hit replays the deltas without running them. The steps count
  their runs in a store counter of their own, so a test sees whether they
  ran.

  Each test has a tenant of its own, so the shared store tables need no
  reset; the database is only read for the tenant's limits (none set:
  the defaults apply).
  """
  use AlterneraProxy.DataCase, async: true

  import ExUnit.CaptureLog

  alias AlterneraProxy.Pipelines.Runner
  alias AlterneraProxy.Pipelines.Store

  @request %{method: "GET", host: "h", url: "http://h/rates", path: "/rates", headers: %{}}

  setup do
    %{tenant: Ecto.UUID.generate()}
  end

  # ── building blocks ────────────────────────────────────────────────────

  defp pipeline(tenant, before, opts \\ []) do
    id = Keyword.get(opts, :id, "p")
    sections = %{"before" => before, "implementation" => [upstream()]}

    %{id: id, name: id, tenant_id: tenant}
    |> Map.merge(Runner.prepare(sections, %{tenant_id: tenant, pipeline_id: id}))
  end

  defp upstream, do: %{"id" => "up", "type" => "upstream"}

  defp run(pipeline, request \\ @request) do
    {result, _log} = with_log(fn -> Runner.run_request(pipeline, request) end)
    result
  end

  defp cache(steps, extra \\ %{}),
    do:
      Map.merge(
        %{
          "type" => "around",
          "plugin" => "response_cache",
          "settings" => %{},
          "id" => "c1",
          "steps" => steps
        },
        extra
      )

  # Counts its own runs in the tenant's store `runs`, and writes the count
  # to the variable `count`.
  defp counter(id \\ "count"),
    do: %{
      "id" => id,
      "plugin" => "store",
      "settings" => %{
        "operation" => "update",
        "store" => "runs",
        "key" => id,
        "mode" => "increment",
        "by" => 1,
        "create_if_missing" => true,
        "target" => %{"in" => "vars", "name" => id}
      }
    }

  defp runs(tenant, id \\ "count") do
    case Store.get(tenant, {:named, "runs"}, id) do
      {:ok, value, _meta} -> value
      :miss -> 0
    end
  end

  defp set_header(name, value, id \\ nil),
    do:
      %{
        "plugin" => "rewrite",
        "settings" => %{"rewrites" => [%{"type" => "headers", "set" => %{name => value}}]}
      }
      |> put_id(id)

  defp remove_header(name),
    do: %{
      "plugin" => "rewrite",
      "settings" => %{"rewrites" => [%{"type" => "headers", "remove" => [name]}]}
    }

  defp fail(type), do: %{"plugin" => "fail", "settings" => %{"type" => type, "message" => "no"}}

  defp respond(status, body),
    do: %{
      "plugin" => "respond",
      "settings" => %{
        "status" => status,
        "body" => body,
        "headers" => [%{"name" => "X-Made", "value" => "${var.count}"}]
      }
    }

  defp append(text),
    do: %{
      "plugin" => "transform",
      "settings" => %{"actions" => [%{"action" => "append", "value" => text}]}
    }

  defp put_id(node, nil), do: node
  defp put_id(node, id), do: Map.put(node, "id", id)

  defp vars(result), do: Map.get(result.message, :pipeline_vars) || %{}

  # The container's last outcome: a fill that stores nothing records its
  # bypass after the miss.
  defp cache_outcome(result, id \\ "c1"),
    do:
      result.outcomes
      |> List.flatten()
      |> Enum.filter(&(&1[:type] == :cache and &1[:id] == id))
      |> List.last()

  # Answers with what the steps before it left, so a test reads it.
  defp show(body), do: %{"plugin" => "respond", "settings" => %{"status" => 200, "body" => body}}

  defp header(name, value),
    do: %{"type" => "header", "name" => name, "operator" => "equals", "value" => value}

  # ── miss, then hit ─────────────────────────────────────────────────────

  test "a miss runs the steps; a hit replays them without running them", %{tenant: tenant} do
    p =
      pipeline(tenant, [
        cache([counter(), set_header("X-Rate", "${var.count}")]),
        show("${steps.c1.status}|${steps.c1.key}|${var.count}")
      ])

    miss = run(p)
    assert miss.status == :respond
    assert miss.message.headers["X-Rate"] == "1"
    assert miss.answer.body == "miss|GET http h 80 /rates?|1"

    assert %{outcome: :miss, cache: %{status: "miss", key: "GET http h 80 /rates?"}} =
             cache_outcome(miss)

    hit = run(p)
    assert runs(tenant) == 1
    assert hit.message.headers["X-Rate"] == "1"
    assert hit.answer.body == "hit|GET http h 80 /rates?|1"
    assert %{outcome: :hit, cache: %{status: "hit", age_s: age}} = cache_outcome(hit)
    assert is_integer(age)
    # The steps in it did not run: no outcome of theirs.
    refute Enum.any?(hit.outcomes, &(&1[:id] == "count"))
  end

  test "the inner steps' outputs are replayed", %{tenant: tenant} do
    p = pipeline(tenant, [cache([counter()]), show("${steps.count.value}")])

    assert run(p).answer.body == "1"
    assert run(p).answer.body == "1"
    assert runs(tenant) == 1
  end

  test "a different key misses", %{tenant: tenant} do
    p = pipeline(tenant, [cache([counter()])])

    run(p)
    other = run(p, %{@request | path: "/other", url: "http://h/other"})
    assert cache_outcome(other).outcome == :miss
    assert runs(tenant) == 2
  end

  test "an expired entry misses", %{tenant: tenant} do
    p = pipeline(tenant, [cache([counter()], %{"ttl" => 1})])

    run(p)
    assert cache_outcome(run(p)).outcome == :hit
    Process.sleep(1_100)
    assert cache_outcome(run(p)).outcome == :miss
    assert runs(tenant) == 2
  end

  # ── when not to look up, when not to store ─────────────────────────────

  test "skip_lookup_when bypasses the lookup and refreshes the entry", %{tenant: tenant} do
    p =
      pipeline(tenant, [
        cache([counter()], %{"skip_lookup_when" => [header("X-No-Cache", "1")]})
      ])

    run(p)
    skipped = run(p, %{@request | headers: %{"X-No-Cache" => "1"}})
    assert %{outcome: :bypass, cache: %{reason: "skip_lookup"}} = cache_outcome(skipped)
    assert vars(skipped)["count"] == 2

    # The refreshed entry is what the next request gets.
    hit = run(p)
    assert cache_outcome(hit).outcome == :hit
    assert vars(hit)["count"] == 2
  end

  test "store_when false keeps nothing", %{tenant: tenant} do
    p =
      pipeline(tenant, [
        cache([counter()], %{"store_when" => [header("X-Store", "yes")]})
      ])

    first = run(p)
    assert %{outcome: :bypass, cache: %{reason: "store_when_false"}} = cache_outcome(first)
    assert cache_outcome(run(p)).outcome == :bypass
    assert runs(tenant) == 2
  end

  test "an error is not stored and goes on to an outer try", %{tenant: tenant} do
    p =
      pipeline(tenant, [
        %{
          "type" => "try",
          "id" => "t1",
          "steps" => [cache([counter(), fail("quota")])],
          "catches" => [%{"steps" => [set_header("X-Caught", "1")], "then" => "continue"}]
        }
      ])

    first = run(p)
    assert first.status == :cont
    assert first.message.headers["X-Caught"] == "1"
    assert Enum.any?(first.outcomes, &match?(%{type: :cache, cache: %{reason: "error"}}, &1))

    second = run(p)
    assert second.message.headers["X-Caught"] == "1"
    assert runs(tenant) == 2
  end

  test "a key that does not resolve bypasses (Q1)", %{tenant: tenant} do
    p = pipeline(tenant, [cache([counter()], %{"key" => "${var.missing}"})])

    result = run(p)
    assert result.status == :cont
    assert %{outcome: :bypass, cache: %{reason: "key_unresolved"}} = cache_outcome(result)
    run(p)
    assert runs(tenant) == 2
  end

  test "a disabled container skips its steps (Q3)", %{tenant: tenant} do
    p = pipeline(tenant, [cache([counter()], %{"enabled" => false})])

    result = run(p)
    refute Map.has_key?(vars(result), "count")
    assert cache_outcome(result).outcome == :disabled
    assert runs(tenant) == 0
  end

  # ── answers ────────────────────────────────────────────────────────────

  test "a Respond inside is replayed with its status, headers and body", %{tenant: tenant} do
    p = pipeline(tenant, [cache([counter(), respond(203, "cached ${var.count}")])])

    miss = run(p)
    assert miss.status == :respond
    assert miss.answer.status == 203
    assert miss.answer.body == "cached 1"

    hit = run(p)
    assert hit.status == :respond
    assert hit.answer.status == 203
    assert hit.answer.body == "cached 1"
    assert {"X-Made", "1"} in hit.answer.headers
    assert runs(tenant) == 1
  end

  test "a Return inside is replayed (Q4)", %{tenant: tenant} do
    p =
      pipeline(tenant, [
        cache([counter(), %{"plugin" => "return", "settings" => %{"value" => "v${var.count}"}}]),
        set_header("X-After", "1")
      ])

    miss = run(p)
    assert miss.status == :cont
    refute Map.has_key?(miss.message.headers, "X-After")

    hit = run(p)
    assert hit.status == :cont
    refute Map.has_key?(hit.message.headers, "X-After")
    assert cache_outcome(hit).outcome == :hit
    assert runs(tenant) == 1
  end

  # ── nesting, header safety, choices ────────────────────────────────────

  test "caches nest", %{tenant: tenant} do
    inner = cache([counter("inner")], %{"id" => "c2", "key" => "inner"})
    p = pipeline(tenant, [cache([counter("outer"), inner], %{"key" => "${header.X-Outer}"})])

    run(p, %{@request | headers: %{"X-Outer" => "a"}})
    b = run(p, %{@request | headers: %{"X-Outer" => "b"}})

    # The outer one missed on b; the inner one hit.
    assert runs(tenant, "outer") == 2
    assert runs(tenant, "inner") == 1
    assert cache_outcome(b, "c2").outcome == :hit
    assert vars(b)["inner"] == 1

    run(p, %{@request | headers: %{"X-Outer" => "b"}})
    assert runs(tenant, "outer") == 2
  end

  test "header edits replay as edits: the next request keeps its own Authorization",
       %{tenant: tenant} do
    p =
      pipeline(tenant, [
        cache(
          [counter(), set_header("X-Rate", "${var.count}"), remove_header("X-Drop")],
          %{"key" => "fixed"}
        )
      ])

    first = run(p, %{@request | headers: %{"Authorization" => "Bearer alice", "X-Drop" => "1"}})
    assert first.message.headers["Authorization"] == "Bearer alice"

    second = run(p, %{@request | headers: %{"Authorization" => "Bearer bob", "X-Drop" => "2"}})
    assert cache_outcome(second).outcome == :hit
    assert second.message.headers["Authorization"] == "Bearer bob"
    assert second.message.headers["X-Rate"] == "1"
    refute Map.has_key?(second.message.headers, "X-Drop")
  end

  test "an inner choice's branch is replayed", %{tenant: tenant} do
    choice = %{
      "type" => "choice",
      "id" => "ch",
      "branches" => [
        %{"when" => [header("X-Plan", "gold")], "steps" => [set_header("X-Tier", "1")]}
      ],
      "otherwise" => [set_header("X-Tier", "2")]
    }

    p = pipeline(tenant, [cache([counter(), choice], %{"key" => "fixed"})])

    assert run(p, %{@request | headers: %{"X-Plan" => "gold"}}).message.headers["X-Tier"] == "1"
    # The hit replays what the gold branch did, whatever this request says.
    hit = run(p, %{@request | headers: %{"X-Plan" => "free"}})
    assert cache_outcome(hit).outcome == :hit
    assert hit.message.headers["X-Tier"] == "1"
  end

  # ── bodies ─────────────────────────────────────────────────────────────

  defp head_and_body(p, body, request \\ @request, opts \\ []) do
    {result, _log} =
      with_log(fn ->
        head = Runner.run_request(p, request)

        {head,
         Runner.run_body([p], :request_body, body, nil, Runner.exchange(head.message), opts)}
      end)

    result
  end

  test "a body-reading step inside: filled on the body phase, replayed on a hit",
       %{tenant: tenant} do
    p = pipeline(tenant, [cache([counter(), append("!")], %{"key" => "fixed"})])

    {miss_head, miss_body} = head_and_body(p, "a")
    assert cache_outcome(miss_head).outcome == :miss
    assert miss_body.body == "a!"

    # The hit replays the body the fill made, whatever this one sent.
    {hit_head, hit_body} = head_and_body(p, "b")
    assert cache_outcome(hit_head).outcome == :hit
    assert hit_body.body == "a!"
    assert runs(tenant) == 1
  end

  test "a body that is not held bypasses: body_unheld", %{tenant: tenant} do
    p = pipeline(tenant, [cache([counter(), append("!")], %{"key" => "fixed"})])

    {_head, body} = head_and_body(p, "", @request, unheld: "over the cap")

    assert %{cache: %{reason: "body_unheld"}} = cache_outcome(body)

    # Nothing was stored: the next exchange misses.
    {head, _body} = head_and_body(p, "a")
    assert cache_outcome(head).outcome == :miss
  end

  test "a container whose steps read the body makes the body phase hold", %{tenant: tenant} do
    p = pipeline(tenant, [cache([append("!")], %{"key" => "fixed"})])
    assert {:hold, _reason} = Runner.plan_body([p], :request_body, Runner.exchange(@request))
    assert Runner.runs_unheld?([p], :request_body)
  end

  # ── dry runs ───────────────────────────────────────────────────────────

  test "a dry run looks up but never writes", %{tenant: tenant} do
    p = pipeline(tenant, [cache([set_header("X-Rate", "1")], %{"key" => "fixed"})])

    dry = run(p, Map.put(@request, :pipeline_dry_run, true))

    assert %{outcome: :bypass, cache: %{reason: "dry_run", skipped_write: "dry_run"}} =
             cache_outcome(dry)

    assert cache_outcome(run(p)).outcome == :miss

    # A dry run after a real fill hits.
    assert cache_outcome(run(p, Map.put(@request, :pipeline_dry_run, true))).outcome == :hit
  end

  test "a dry run's lookup counts no hit or miss", %{tenant: tenant} do
    p = pipeline(tenant, [cache([set_header("X-Rate", "1")], %{"key" => "fixed"})])
    assert cache_outcome(run(p)).outcome == :miss

    [%{ref: ref}] =
      tenant |> Store.list_stores() |> Enum.filter(&match?(%{ref: {:private, _, _, _}}, &1))

    counters = Map.take(Store.stats(tenant, ref), [:hits, :misses])
    assert counters.misses == 1

    assert cache_outcome(run(p, Map.put(@request, :pipeline_dry_run, true))).outcome == :hit
    assert Map.take(Store.stats(tenant, ref), [:hits, :misses]) == counters
  end

  test "a pipeline prepared for a preview never writes, from its first node on",
       %{tenant: tenant} do
    sections = %{
      "before" => [cache([set_header("X-Rate", "1")], %{"key" => "fixed"})],
      "implementation" => [upstream()]
    }

    preview =
      %{id: "p", name: "p", tenant_id: tenant}
      |> Map.merge(
        Runner.prepare(sections, %{tenant_id: tenant, pipeline_id: "p", dry_run?: true})
      )

    assert %{cache: %{reason: "dry_run"}} = cache_outcome(run(preview))
    assert cache_outcome(run(pipeline(tenant, sections["before"]))).outcome == :miss
  end

  # ── the stores view sees it ────────────────────────────────────────────

  test "the entries live in the container's private store", %{tenant: tenant} do
    p = pipeline(tenant, [cache([counter()])])
    run(p)

    assert [%{ref: {:private, "p", version, "c1"}}] =
             tenant
             |> Store.list_stores()
             |> Enum.filter(&match?(%{ref: {:private, _, _, _}}, &1))

    assert is_binary(version)
  end

  test "a named store keeps the entries in it, under the container's id", %{tenant: tenant} do
    p = pipeline(tenant, [cache([counter()], %{"store" => "rates"})])
    run(p)

    assert %{keys: [%{key: "$cache/c1/GET http h 80 /rates?", kind: :cache}]} =
             Store.list_keys(tenant, {:named, "rates"})
  end

  # ── who shares an entry in a named store ───────────────────────────────

  test "in a named store the same container id in two pipelines shares the entry",
       %{tenant: tenant} do
    run(pipeline(tenant, [cache([counter()], %{"store" => "rates"})], id: "p1"))
    second = run(pipeline(tenant, [cache([counter()], %{"store" => "rates"})], id: "p2"))

    assert cache_outcome(second).outcome == :hit
    assert runs(tenant) == 1
  end

  test "in a named store another container with the same key keeps an entry of its own",
       %{tenant: tenant} do
    run(pipeline(tenant, [cache([counter()], %{"store" => "rates"})]))
    other = run(pipeline(tenant, [cache([counter()], %{"id" => "c2", "store" => "rates"})]))

    assert cache_outcome(other, "c2").outcome == :miss
    assert runs(tenant) == 2
  end

  test "a value written under the key's own text is neither read nor overwritten",
       %{tenant: tenant} do
    :ok = Store.put(tenant, {:named, "rates"}, "GET http h 80 /rates?", 41)

    run(pipeline(tenant, [cache([counter()], %{"store" => "rates"})]))
    again = run(pipeline(tenant, [cache([counter()], %{"store" => "rates"})]))

    assert cache_outcome(again).outcome == :hit
    assert {:ok, 41, _meta} = Store.get(tenant, {:named, "rates"}, "GET http h 80 /rates?")
  end
end
