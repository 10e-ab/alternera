defmodule AlterneraProxy.Pipelines.RunnerStoreScopeTest do
  @moduledoc """
  Spec 067 (T004, research R4): a pipeline test run's request carries a
  scoped tenant (`:pipeline_store_scope`, `Store.Scope`). In that run's
  dry run, Store steps, Lua `store.*`, cache containers and the response
  cache read and write the scope, never the tenant's stores. Without a
  scope a dry run keeps skipping its writes (the preview, the match
  tester): `cache_container_test`, `response_cache_test`, `store_test` and
  `store_lua_test` cover that.

  Each test has a tenant of its own; the database is read only for the
  tenant's limits (none set: the defaults apply).
  """
  use AlterneraProxy.DataCase, async: true

  import ExUnit.CaptureLog

  alias AlterneraProxy.Pipelines.Runner
  alias AlterneraProxy.Pipelines.Store
  alias AlterneraProxy.Pipelines.Store.ResponseFill
  alias AlterneraProxy.Pipelines.Store.Scope

  @request %{
    id: "r1",
    method: "GET",
    host: "h",
    url: "http://h/rates",
    path: "/rates",
    headers: %{},
    query_string: ""
  }

  setup do
    tenant = Ecto.UUID.generate()
    scoped = Scope.new(tenant)
    on_exit(fn -> Store.drop_tenant(scoped) end)

    request =
      @request
      |> Map.put(:pipeline_dry_run, true)
      |> Map.put(:pipeline_store_scope, scoped)

    %{tenant: tenant, scoped: scoped, request: request}
  end

  # Prepared as a preview prepares, so every node is a dry run's.
  defp pipeline(tenant, sections) do
    %{id: "p", name: "p", tenant_id: tenant}
    |> Map.merge(Runner.prepare(sections, %{tenant_id: tenant, pipeline_id: "p", dry_run?: true}))
  end

  defp run(pipeline, request) do
    {result, _log} = with_log(fn -> Runner.run_request(pipeline, request) end)
    result
  end

  defp store_step(id, settings),
    do: %{"id" => id, "plugin" => "store", "settings" => Map.put_new(settings, "store", "s")}

  defp upstream, do: %{"id" => "up", "type" => "upstream"}

  defp outcome(result, id), do: Enum.find(result.outcomes, &(&1.id == id))

  defp cache_outcome(applied) when is_list(applied),
    do: applied |> List.last() |> Map.get(:step_outcomes) |> Enum.find(&(&1[:type] == :cache))

  defp cache_outcome(result), do: Enum.find(result.outcomes, &(&1[:type] == :cache))

  describe "Store steps" do
    test "put, update and delete write the scope, not the tenant",
         %{tenant: t, scoped: s, request: request} do
      :ok = Store.put(t, {:named, "s"}, "gone", "live")
      :ok = Store.put(s, {:named, "s"}, "gone", "seeded")

      p =
        pipeline(t, %{
          "before" => [
            store_step("put", %{"operation" => "put", "key" => "k", "value" => "v"}),
            store_step("inc", %{
              "operation" => "update",
              "key" => "n",
              "mode" => "increment",
              "by" => 1,
              "create_if_missing" => true
            }),
            store_step("del", %{"operation" => "delete", "key" => "gone"})
          ],
          "implementation" => [upstream()]
        })

      result = run(p, request)

      refute Map.has_key?(outcome(result, "put").summary, :skipped)
      refute Map.has_key?(outcome(result, "inc").summary, :skipped)
      assert outcome(result, "del").summary.deleted == true

      assert {:ok, "v", _meta} = Store.get(s, {:named, "s"}, "k")
      assert {:ok, 1, _meta} = Store.get(s, {:named, "s"}, "n")
      assert :miss = Store.get(s, {:named, "s"}, "gone")

      assert :miss = Store.get(t, {:named, "s"}, "k")
      assert :miss = Store.get(t, {:named, "s"}, "n")
      assert {:ok, "live", _meta} = Store.get(t, {:named, "s"}, "gone")
    end

    test "a later step reads what an earlier one wrote", %{tenant: t, request: request} do
      p =
        pipeline(t, %{
          "before" => [
            store_step("put", %{"operation" => "put", "key" => "k", "value" => "v"}),
            store_step("get", %{
              "operation" => "get",
              "key" => "k",
              "target" => %{"in" => "vars", "name" => "read"}
            })
          ],
          "implementation" => [upstream()]
        })

      result = run(p, request)
      assert result.message.pipeline_vars["read"] == "v"
    end

    test "a get does not read the tenant's store", %{tenant: t, request: request} do
      :ok = Store.put(t, {:named, "s"}, "k", "live")

      p =
        pipeline(t, %{
          "before" => [
            store_step("get", %{
              "operation" => "get",
              "key" => "k",
              "default" => "none",
              "target" => %{"in" => "vars", "name" => "read"}
            })
          ],
          "implementation" => [upstream()]
        })

      assert run(p, request).message.pipeline_vars["read"] == "none"
    end
  end

  test "Lua store.* writes the scope", %{tenant: t, scoped: s, request: request} do
    script = %{
      "id" => "script",
      "plugin" => "script",
      "settings" => %{
        "language" => "lua",
        "source" => """
        store.put("s", "k", "from lua")
        return store.get("s", "k")
        """,
        "targets" => [%{"output" => "body", "to" => %{"in" => "vars", "name" => "out"}}]
      }
    }

    result = run(pipeline(t, %{"before" => [script], "implementation" => [upstream()]}), request)

    assert result.message.pipeline_vars["out"] == "from lua"
    assert {:ok, "from lua", _meta} = Store.get(s, {:named, "s"}, "k")
    assert :miss = Store.get(t, {:named, "s"}, "k")
  end

  test "a cache container fills the scope on a miss and hits it after",
       %{tenant: t, scoped: s, request: request} do
    cache = %{
      "type" => "around",
      "plugin" => "response_cache",
      "settings" => %{"key" => "fixed", "store" => "cached"},
      "id" => "c1",
      "steps" => [
        %{
          "plugin" => "rewrite",
          "settings" => %{"rewrites" => [%{"type" => "headers", "set" => %{"X-Rate" => "1"}}]}
        }
      ]
    }

    p = pipeline(t, %{"before" => [cache], "implementation" => [upstream()]})

    assert cache_outcome(run(p, request)).outcome == :miss
    assert cache_outcome(run(p, request)).outcome == :hit

    assert Store.stats(s, {:named, "cached"}).entries == 1
    assert Store.stats(t, {:named, "cached"}).entries == 0
  end

  test "the response cache leaves a fill that is stored in the scope",
       %{tenant: t, scoped: s, request: request} do
    p =
      pipeline(t, %{
        "implementation" => [
          %{
            "type" => "around",
            "plugin" => "response_cache",
            "settings" => %{"store" => "responses"},
            "id" => "rc",
            "steps" => [%{"id" => "up", "type" => "upstream"}]
          }
        ]
      })

    {request, applied} =
      with_log(fn ->
        {message, applied, _continue?} = Runner.cascade_step(p, request)
        Runner.finish_cascade(message, [applied])
      end)
      |> elem(0)

    refute match?(%{cache: %{reason: "dry_run"}}, cache_outcome(applied))

    result =
      Runner.run_response(
        [p],
        %{status: 200, headers: %{"content-type" => "application/json"}, body: <<>>},
        Runner.exchange(request)
      )

    assert [fill] = Runner.response_fills(result.exchange)

    ResponseFill.store(fill, %{
      status: 200,
      headers: [{"Content-Type", "application/json"}],
      body: "{}",
      trailers: []
    })

    assert Store.stats(s, {:named, "responses"}).entries == 1
    assert Store.stats(t, {:named, "responses"}).entries == 0
  end
end
