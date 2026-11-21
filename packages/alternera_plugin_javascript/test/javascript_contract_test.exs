defmodule AlterneraProxy.Plugins.JavascriptContractTest do
  @moduledoc """
  The JavaScript plugin keeps the SDK's plugin contract and the framework's
  language contract, with no proxy around
  (`cd packages/alternera_plugin_javascript && mix test`).
  """
  use ExUnit.Case, async: true
  use AlterneraProxy.Plugin.Test.Contract
  use AlterneraProxy.PluginWasmFramework.Test

  alias AlterneraProxy.Plugins.Javascript

  plugin_contract(Javascript,
    settings: [
      %{"direction" => "request", "source" => "return req.body"},
      %{
        "direction" => "response",
        "source" => "return res.headers[\"etag\"]",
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

  language_contract(Javascript,
    sources: %{
      body_unchanged: "return req.body",
      body_changed: ~s|return req.body + " changed"|,
      nothing: "const unused = 1",
      read_header: ~s|return req.headers["x-kit"]|,
      read_query: "return req.query.kit",
      read_var: "return vars.kit",
      read_input: "return input.kit",
      content_type:
        ~s|return { body: JSON.stringify({ kit: true }), contentType: "application/json" }|,
      two_outputs: ~s|outputs.a = 1\noutputs.b = "two"|,
      store_put_get: ~s|store.put("kit", "k", "stored")\nreturn store.get("kit", "k")|,
      secret_store_scrub: ~s|const v = store.get("kitsecret", "k")\nfail("kit_failure", "saw " + v)|,
      tenant_var: ~s|return tenant.var("kit_var")|,
      tenant_secret: ~s|return tenant.secret("kit_secret")|,
      pipeline_call: ~s|return pipeline.call("kit_callee", { n: 1 })|,
      pipeline_call_failure: ~s|pipeline.call("kit_missing")|,
      fail: ~s|fail("kit_failure", "on purpose", 418)|,
      syntax_error: "const a = 1\nconst = 2",
      runtime_error: "const a = 1\nconst b = 2\nnull.boom()",
      endless_loop: "for (;;) {}",
      allocation_loop: ~s|const held = []\nfor (;;) held.push("x".repeat(1 << 20) + held.length)|,
      allocation_loop_caught: """
      const held = []
      try {
        for (;;) held.push("x".repeat(1 << 20) + held.length)
      } catch (e) {}
      return "survived"
      """,
      global_fresh: """
      if (globalThis.kitSeen) return "reused"
      globalThis.kitSeen = true
      return "fresh"
      """
    }
  )

  test "the committed module is the one its checksum names" do
    path = Javascript.module_path()
    [sum | _] = path |> Kernel.<>(".sha256") |> File.read!() |> String.split()
    assert AlterneraProxy.PluginWasmFramework.Modules.digest(File.read!(path)) == sum
  end

  test "Body × starts at 12, the multiple a JavaScript run of a JSON body needs" do
    assert Javascript.language().body_factor == 12

    assert {:ok, %{memory: {:body, 12}}} =
             Javascript.init(%{
               "direction" => "request",
               "source" => "return req.body",
               "memory_limit" => %{"mode" => "body"}
             })
  end
end
