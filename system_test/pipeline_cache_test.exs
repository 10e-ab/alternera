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

  Every request uses a path of its own as the key, so the matrix rows,
  which share the tenant's stores, never see each other's entries. Parts
  2 to 4 of FR-067 (cache containers, the response cache) arrive with
  spec 062 S2 to S4.

  Run with: ./system_test/run_system_test.sh system_test/pipeline_cache_test.exs
  """

  alias ReactiveProxy.SystemTest.PipelineMatrix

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

    {:ok, ctx}
  end

  defp store(settings), do: %{"plugin" => "store", "settings" => settings}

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
end

%{failures: failures} = ExUnit.run()
System.halt(min(failures, 1))
