# Bootstrap system test environment
Code.require_file("system_test/support/system_test_bootstrap.ex")
ReactiveProxy.SystemTest.Bootstrap.start()
Code.require_file("system_test/support/pipeline_matrix.ex")

ExUnit.start(autorun: false)

defmodule ReactiveProxy.SystemTest.PipelineCacheTest do
  @moduledoc """
  The pipeline store through the live proxy (spec 062 S1, T027), in every
  door × evaluation mode × HTTP/1.1, h2c and HTTP/2:

    1. A Store step's increment counts every request, and concurrent
       increments add up exactly.
    2. A get of a missing key fails with `store_key_not_found`, which a try
       catches by name.
    3. A put with `if_absent` writes once; the second fails with
       `store_key_exists`, caught by a try.
    4. Lua `store.*`: a script writes a table and reads it back.

  The cache container around a Request step (spec 062 S2, T045):

    5. A miss calls the service, a hit replays its outputs without
       calling it again.
    6. An entry expires after its `ttl`.
    7. A failure inside is not stored: each exchange calls again.
    8. Ten concurrent misses of one key make one call; the others wait
       for its entry.
    9. With `wait_ms: 0` they do not wait: ten calls, and the entry
       is there after.

  Every request uses a path of its own as the key, so the matrix rows,
  which share the tenant's stores, never see each other's entries. The
  Request step's call carries `x-test-request-id: cache<path>`, so the
  upstream counts the calls of one key (`PipelineUpstream.seen/2`). The
  response cache (around the upstream call) arrives with S3 and S4.

  Run with: ./system_test/run_system_test.sh system_test/pipeline_cache_test.exs
  """

  alias ReactiveProxy.SystemTest.PipelineMatrix
  alias ReactiveProxy.SystemTest.PipelineUpstream

  use ExUnit.Case,
    async: false,
    parameterize: PipelineMatrix.rows(protocols: [:http1, :h2c, :http2])

  alias ReactiveProxy.SystemTest.PipelineScenarioHelper, as: H

  @moduletag :system_test

  setup_all ctx do
    ctx = PipelineMatrix.setup!(ctx, "ST062 Store")

    H.create_pipeline!(ctx, "count", "/store-count", %{
      on_receive: [
        store(%{
          "operation" => "update",
          "store" => "st062",
          "key" => "hits:${path}",
          "mode" => "increment",
          "by" => 1,
          "create_if_missing" => true,
          "target" => %{"in" => "vars", "name" => "hits"}
        }),
        H.set_header("X-Hits", "${var.hits}")
      ]
    })

    H.create_pipeline!(ctx, "missing", "/store-missing", %{
      on_receive: [
        H.try_catch([store(%{"operation" => "get", "store" => "st062", "key" => "never:${path}"})], [
          %{
            "errors" => ["store_key_not_found"],
            "then" => "continue",
            "steps" => [H.set_header("X-Caught", "${error.type}")]
          }
        ])
      ]
    })

    H.create_pipeline!(ctx, "once", "/store-once", %{
      on_receive: [
        H.try_catch(
          [store(%{"operation" => "put", "store" => "st062", "key" => "lock:${path}", "value" => "held", "if_absent" => true})],
          [
            %{
              "errors" => ["store_key_exists"],
              "then" => "continue",
              "steps" => [H.set_header("X-Caught", "${error.type}")]
            }
          ]
        )
      ]
    })

    H.create_pipeline!(ctx, "lua", "/store-lua", %{
      on_receive: [
        H.script(
          """
          store.put("st062", "lua:" .. req.path, {n = 41, tags = {"a", "b"}}, {ttl = 60})
          local got = store.get("st062", "lua:" .. req.path)
          return (got.n + 1) .. ":" .. got.tags[2]
          """,
          %{"targets" => [%{"output" => "body", "to" => %{"in" => "vars", "name" => "lua"}}]}
        ),
        H.set_header("X-Lua", "${var.lua}")
      ]
    })

    caller = H.caller!(ctx)
    service = "http://localhost:#{ctx.upstreams.plain.port}/service"
    # A slow answer (chunked, 600 ms after its first bytes), so concurrent
    # misses overlap the fill.
    slow = "#{service}/gen/200/7/binary?stall_after=10&stall_ms=600"

    cached = fn prefix, url, extra, inner ->
      H.create_pipeline!(ctx, prefix, prefix, %{
        on_receive: [
          Map.merge(
            %{
              "type" => "cache",
              "id" => "c",
              "key" => "${path}",
              "steps" =>
                [
                  H.request_as(caller, %{
                    "url" => url,
                    "headers" => [%{"name" => "x-test-request-id", "value" => "cache${path}"}],
                    "targets" => [%{"output" => "status", "to" => %{"in" => "vars", "name" => "st"}}]
                  })
                ] ++ inner
            },
            extra
          ),
          H.respond(200, "${steps.c.status} ${var.st}")
        ]
      })
    end

    cached.("/cache-hit", "#{service}/echo", %{"ttl" => 60}, [])
    cached.("/cache-ttl", "#{service}/echo", %{"ttl" => 1}, [])
    cached.("/cache-wait", slow, %{"ttl" => 60, "wait_ms" => 10_000}, [])
    cached.("/cache-nowait", slow, %{"ttl" => 60, "wait_ms" => 0}, [])

    H.create_pipeline!(ctx, "/cache-err", "/cache-err", %{
      on_receive: [
        H.try_catch(
          [
            %{
              "type" => "cache",
              "id" => "c",
              "key" => "${path}",
              "steps" => [
                H.request_as(caller, %{
                  "url" => "#{service}/echo",
                  "headers" => [%{"name" => "x-test-request-id", "value" => "cache${path}"}]
                }),
                H.fail("boom", "after the call")
              ]
            }
          ],
          [%{"errors" => ["boom"], "then" => "continue", "steps" => [H.respond(503, "caught")]}]
        )
      ]
    })

    {:ok, ctx}
  end

  defp store(settings), do: %{"plugin" => "store", "settings" => settings}

  # The calls the Request step inside a cache made for `path`.
  defp calls(ctx, path), do: ctx.upstreams |> PipelineUpstream.seen("cache" <> path) |> length()

  defp answer!(ctx, path) do
    response = PipelineMatrix.send!(ctx, path: path)
    assert response.status in [200, 503], "#{ctx.label}: #{response.status} #{inspect(response.error)}"
    response.body
  end

  defp burst(ctx, path) do
    1..10
    |> Task.async_stream(fn _n -> PipelineMatrix.send!(ctx, path: path) end,
      max_concurrency: 10,
      timeout: 30_000
    )
    |> Enum.map(fn {:ok, response} ->
      assert response.status == 200, "#{ctx.label}: #{response.status} #{inspect(response.error)}"
      response.body
    end)
  end

  defp unique(prefix), do: "#{prefix}/echo/#{System.unique_integer([:positive])}"

  defp upstream_saw(ctx, response, header) do
    assert response.status == 200, "#{ctx.label}: #{response.status} #{inspect(response.error)}"
    Jason.decode!(response.body)["headers"][header]
  end

  test "1. increments count every request, concurrent ones exactly", ctx do
    path = unique("/store-count")

    for n <- 1..3 do
      assert upstream_saw(ctx, PipelineMatrix.send!(ctx, path: path), "x-hits") == ["#{n}"]
    end

    concurrent = unique("/store-count")

    1..10
    |> Task.async_stream(fn _n -> PipelineMatrix.send!(ctx, path: concurrent) end,
      max_concurrency: 10,
      timeout: 30_000
    )
    |> Enum.each(fn {:ok, response} -> assert response.status == 200, "#{ctx.label}: #{response.status}" end)

    assert upstream_saw(ctx, PipelineMatrix.send!(ctx, path: concurrent), "x-hits") == ["11"]
  end

  test "2. a missing key is caught by name", ctx do
    response = PipelineMatrix.send!(ctx, path: unique("/store-missing"))
    assert upstream_saw(ctx, response, "x-caught") == ["store_key_not_found"]
  end

  test "3. if_absent writes once", ctx do
    path = unique("/store-once")
    assert upstream_saw(ctx, PipelineMatrix.send!(ctx, path: path), "x-caught") == nil
    assert upstream_saw(ctx, PipelineMatrix.send!(ctx, path: path), "x-caught") == ["store_key_exists"]
  end

  test "4. Lua writes a table and reads it back", ctx do
    response = PipelineMatrix.send!(ctx, path: unique("/store-lua"))
    assert upstream_saw(ctx, response, "x-lua") == ["42:b"]
  end

  test "5. a miss calls, a hit replays without calling", ctx do
    path = unique("/cache-hit")
    assert answer!(ctx, path) == "miss 200"
    assert answer!(ctx, path) == "hit 200"
    assert answer!(ctx, path) == "hit 200"
    assert calls(ctx, path) == 1
  end

  test "6. an entry expires after its ttl", ctx do
    path = unique("/cache-ttl")
    assert answer!(ctx, path) == "miss 200"
    Process.sleep(1_200)
    assert answer!(ctx, path) == "miss 200"
    assert calls(ctx, path) == 2
  end

  test "7. a failure is not stored", ctx do
    path = unique("/cache-err")
    assert answer!(ctx, path) == "caught"
    assert answer!(ctx, path) == "caught"
    assert calls(ctx, path) == 2
  end

  test "8. ten concurrent misses make one call", ctx do
    path = unique("/cache-wait")
    bodies = burst(ctx, path)
    assert calls(ctx, path) == 1, "#{ctx.label}: #{inspect(Enum.frequencies(bodies))}"
    assert Enum.count(bodies, &(&1 == "miss 200")) == 1
    assert Enum.all?(bodies, &(&1 in ["miss 200", "hit 200"]))
  end

  test "9. without a wait, each miss calls; the entry is there after", ctx do
    path = unique("/cache-nowait")
    bodies = burst(ctx, path)
    assert calls(ctx, path) == 10, "#{ctx.label}: #{inspect(Enum.frequencies(bodies))}"
    assert answer!(ctx, path) == "hit 200"
    assert calls(ctx, path) == 10
  end
end

%{failures: failures} = ExUnit.run()
System.halt(min(failures, 1))
