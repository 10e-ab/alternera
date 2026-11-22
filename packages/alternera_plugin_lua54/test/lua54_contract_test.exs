defmodule AlterneraProxy.Plugins.Lua54ContractTest do
  @moduledoc """
  The Lua 5.4 plugin keeps the SDK's plugin contract and the framework's
  language contract, with no proxy around
  (`cd packages/alternera_plugin_lua54 && mix test`).
  """
  use ExUnit.Case, async: true
  use AlterneraProxy.Plugin.Test.Contract
  use AlterneraProxy.PluginWasmFramework.Test

  alias AlterneraProxy.Plugins.Lua54

  plugin_contract(Lua54,
    settings: [
      %{"direction" => "request", "source" => "return req.body"},
      %{
        "direction" => "response",
        "source" => ~s|return res.headers["etag"]|,
        "reads_body" => false,
        "target" => %{"in" => "vars", "name" => "etag"}
      },
      %{
        "direction" => "request",
        "source" => "outputs.n = 1",
        "memory_limit" => %{"mode" => "body", "factor" => 8}
      }
    ]
  )

  language_contract(Lua54,
    sources: %{
      body_unchanged: "return req.body",
      body_changed: ~s|return req.body .. " changed"|,
      nothing: "local unused = 1",
      read_header: ~s|return req.headers["x-kit"]|,
      read_query: "return req.query.kit",
      read_var: "return vars.kit",
      read_input: "return input.kit",
      content_type: ~s|return json.encode(obj("kit", true)), "application/json"|,
      two_outputs: ~s|outputs.a = 1\noutputs.b = "two"|,
      store_put_get: ~s|store.put("kit", "k", "stored")\nreturn store.get("kit", "k")|,
      secret_store_scrub: ~s|local v = store.get("kitsecret", "k")\nfail("kit_failure", "saw " .. v)|,
      tenant_var: ~s|return tenant.var("kit_var")|,
      tenant_secret: ~s|return tenant.secret("kit_secret")|,
      pipeline_call: ~s|return pipeline.call("kit_callee", obj("n", 1))|,
      pipeline_call_failure: ~s|pipeline.call("kit_missing")|,
      fail: ~s|fail("kit_failure", "on purpose", 418)|,
      syntax_error: "local a = 1\nlocal = 2",
      runtime_error: "local a = 1\nlocal b = 2\nreturn nil .. b",
      endless_loop: "while true do end",
      allocation_loop: ~s|local held = {}\nwhile true do held[#held + 1] = string.rep("x", 1 << 20) .. #held end|,
      allocation_loop_caught: """
      local held = {}
      pcall(function()
        while true do held[#held + 1] = string.rep("x", 1 << 20) .. #held end
      end)
      return "survived"
      """,
      global_fresh: """
      if kit_seen then return "reused" end
      kit_seen = true
      return "fresh"
      """
    }
  )

  test "the committed module is the one its checksum names" do
    path = Lua54.module_path()
    [sum | _] = path |> Kernel.<>(".sha256") |> File.read!() |> String.split()
    assert AlterneraProxy.PluginWasmFramework.Modules.digest(File.read!(path)) == sum
  end

  test "Body × starts at 12, the multiple a Lua run of a JSON body needs" do
    assert Lua54.language().body_factor == 12

    assert {:ok, %{memory: {:body, 12}}} =
             Lua54.init(%{
               "direction" => "request",
               "source" => "return req.body",
               "memory_limit" => %{"mode" => "body"}
             })
  end
end
