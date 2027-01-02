defmodule Alternera.Plugins.Script.StoreLuaTest do
  @moduledoc """
  Lua `store.*` (spec 062, contracts/lua-store.md): the same operations
  as the Store step, in Lua style (a miss is nil, a failed condition is
  `false, err`), real failures raised as step errors of the store's type,
  and writes skipped in a dry run.
  """
  use Alternera.DataCase, async: true

  import ExUnit.CaptureLog

  alias Alternera.Pipelines.Runner
  alias Alternera.Pipelines.Store

  @request %{
    method: "GET",
    host: "h",
    url: "http://h/p",
    path: "/p",
    headers: %{},
    query_string: ""
  }

  setup do
    %{tenant: Ecto.UUID.generate()}
  end

  defp script(source, var \\ "out"),
    do: %{
      "id" => "script",
      "plugin" => "script",
      "settings" => %{
        "language" => "lua",
        "source" => source,
        "targets" => [%{"output" => "body", "to" => %{"in" => "vars", "name" => var}}]
      }
    }

  defp run(tenant, steps, request \\ @request) do
    pipeline =
      %{id: "p", name: "p", tenant_id: tenant}
      |> Map.merge(Runner.prepare(%{on_receive: steps}, %{tenant_id: tenant, pipeline_id: "p"}))

    {result, _log} = with_log(fn -> Runner.run_request(pipeline, request) end)
    result
  end

  defp out(result), do: (result.message.pipeline_vars || %{})["out"]

  defp plain(value), do: value |> Jason.encode!() |> Jason.decode!()

  test "put then get round-trips a table", %{tenant: t} do
    result =
      run(t, [
        script("""
        assert(store.put("s", "k", {n = 1, tags = {"a", "b"}}, {ttl = 60}) == true)
        return store.get("s", "k")
        """)
      ])

    assert result.status == :cont
    assert plain(out(result)) == %{"n" => 1, "tags" => ["a", "b"]}
    assert {:ok, stored, _} = Store.get(t, {:named, "s"}, "k")
    assert plain(stored) == %{"n" => 1, "tags" => ["a", "b"]}
  end

  test "a name written without a value is stored as null, and is an option not given", %{
    tenant: t
  } do
    result =
      run(t, [
        script("""
        store.put("s", "k", { n = 1, gone = nil, o = { x = nil } }, { ttl = nil })
        store.update("s", "m", { mode = "merge", value = { a = 1, b = nil }, create_if_missing = true, ttl = nil })
        return tostring(blank(store.get("s", "k").gone))
        """)
      ])

    assert result.status == :cont
    assert out(result) == "true"
    assert {:ok, stored, _} = Store.get(t, {:named, "s"}, "k")
    assert plain(stored) == %{"n" => 1, "gone" => nil, "o" => %{"x" => nil}}
    assert {:ok, merged, _} = Store.get(t, {:named, "s"}, "m")
    assert plain(merged) == %{"a" => 1, "b" => nil}
  end

  test "a miss is nil, a default is returned and not written", %{tenant: t} do
    result =
      run(t, [
        script("""
        local missing = store.get("s", "nope")
        local defaulted = store.get("s", "nope", "none")
        return tostring(missing) .. "," .. defaulted
        """)
      ])

    assert out(result) == "nil,none"
    assert :miss = Store.get(t, {:named, "s"}, "nope")
  end

  test "if_absent returns false and the error name", %{tenant: t} do
    result =
      run(t, [
        script("""
        store.put("locks", "j", true, {if_absent = true})
        local ok, err = store.put("locks", "j", true, {if_absent = true})
        return tostring(ok) .. "," .. err
        """)
      ])

    assert out(result) == "false,store_key_exists"
  end

  test "update: replace on a missing key, increment and merge", %{tenant: t} do
    result =
      run(t, [
        script("""
        local ok, err = store.update("c", "x", {mode = "replace", value = 2})
        local n = store.update("c", "hits", {mode = "increment", by = 1, create_if_missing = true})
        n = store.update("c", "hits", {mode = "increment", by = 2})
        local m = store.update("c", "m", {mode = "merge", value = {a = 1}, create_if_missing = true})
        m = store.update("c", "m", {mode = "merge", value = {b = 2}})
        return tostring(ok) .. "," .. err .. "," .. n .. "," .. m.a .. m.b
        """)
      ])

    assert out(result) == "false,store_key_not_found,3,12"
  end

  test "delete returns whether the key was there", %{tenant: t} do
    result =
      run(t, [
        script("""
        store.put("s", "k", 1)
        return tostring(store.delete("s", "k")) .. "," .. tostring(store.delete("s", "k"))
        """)
      ])

    assert out(result) == "true,false"
  end

  test "a type mismatch is raised as a step error of that type", %{tenant: t} do
    result =
      run(t, [
        script("""
        store.put("c", "x", "text")
        store.update("c", "x", {mode = "increment", by = 1})
        return "unreached"
        """)
      ])

    assert result.status == :error
    assert result.error.type == "store_type_mismatch"
  end

  test "a put or an update of a key under $cache/ is refused", %{tenant: t} do
    for call <- [
          ~s|store.put("c", "$cache/rates/k", 1)|,
          ~s|store.update("c", "$cache/rates/k", {mode = "increment", by = 1, create_if_missing = true})|
        ] do
      result = run(t, [script(call <> "\nreturn \"unreached\"")])

      assert result.status == :error
      assert result.error.type == "store_invalid_value"
    end

    assert :miss = Store.get(t, {:named, "c"}, "$cache/rates/k")
  end

  test "a raised store error is caught by a try by name", %{tenant: t} do
    node = %{
      "id" => "try-1",
      "type" => "try",
      "steps" => [script(~s|store.put("bad name", "k", 1)|)],
      "catches" => [
        %{
          "errors" => ["store_invalid_value"],
          "then" => "continue",
          "steps" => [
            %{
              "plugin" => "rewrite",
              "settings" => %{
                "rewrites" => [%{"type" => "headers", "set" => %{"X-Caught" => "1"}}]
              }
            }
          ]
        }
      ]
    }

    result = run(t, [node])
    assert result.status == :cont
    assert result.message.headers["X-Caught"] == "1"
  end

  test "in a dry run writes return what they would and write nothing", %{tenant: t} do
    :ok = Store.put(t, {:named, "s"}, "k", "real", limits: Store.Limits.new(%{}))

    result =
      run(
        t,
        [
          script("""
          local ok = store.put("s", "new", 1)
          local deleted = store.delete("s", "k")
          return tostring(ok) .. "," .. tostring(deleted) .. "," .. store.get("s", "k")
          """)
        ],
        Map.put(@request, :pipeline_dry_run, true)
      )

    assert out(result) == "true,true,real"
    assert :miss = Store.get(t, {:named, "s"}, "new")
    assert {:ok, "real", _} = Store.get(t, {:named, "s"}, "k")
  end

  test "list returns the entries and whether more matched", %{tenant: t} do
    result =
      run(t, [
        script("""
        store.put("s", "u:1", {n = 1})
        store.put("s", "u:2", {n = 2})
        store.put("s", "x:1", {n = 9})
        local entries, more = store.list("s", {prefix = "u:", limit = 1})
        local all = store.list("s", {prefix = "u:"})
        return #entries .. "," .. entries[1].key .. "," .. entries[1].value.n .. "," .. tostring(more) .. "," .. #all
        """)
      ])

    assert out(result) == "1,u:1,1,true,2"
  end

  test "store.get and store.list read a cache container's $cache/ entry as plain data", %{
    tenant: t
  } do
    Alternera.CacheEntryFixtures.put_container_entry!(t, "s", "$cache/c/k")

    result =
      run(t, [
        script("""
        local v = store.get("s", "$cache/c/k")
        local listed = store.list("s", {prefix = "$cache/"})
        local last = v.phases.request.last_value
        return last[1] .. "," .. last[2].b .. "," .. v.result .. "," .. listed[1].value.result
        """)
      ])

    assert result.status == :cont
    assert out(result) == "set,1,cont,cont"
  end
end
