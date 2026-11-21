defmodule AlterneraProxy.PluginWasmFramework.LanguageContractTest do
  @moduledoc """
  The framework's step keeps the SDK's plugin contract and the kit's
  language contract, over the test guest. The guest picks a fixed
  behaviour by its source and is no interpreter, so the scenarios that
  need a program (read a value, two host calls in a row) are skipped
  here and covered against the guest's own behaviours in `LanguageTest`.
  """
  use ExUnit.Case, async: true
  use AlterneraProxy.Plugin.Test.Contract
  use AlterneraProxy.PluginWasmFramework.Test

  alias AlterneraProxy.PluginWasmFramework.TestLanguage

  @no_program "the test guest is no interpreter; LanguageTest covers it"

  plugin_contract(TestLanguage,
    settings: [
      %{"direction" => "request", "source" => "body request"},
      %{"direction" => "response", "source" => "return x", "reads_body" => false,
        "target" => %{"in" => "vars", "name" => "x"}},
      %{"direction" => "request", "source" => "nothing",
        "memory_limit" => %{"mode" => "body", "factor" => 8}}
    ]
  )

  language_contract(TestLanguage,
    sources: %{
      body_unchanged: "body request",
      body_changed: "return kit body changed",
      nothing: "nothing",
      content_type: ~s(typed application/json {"kit":true}),
      two_outputs: ~s(outputs {"a":1,"b":"two"}),
      pipeline_call_failure: ~s(host pipeline.call ["kit_missing",{}]),
      fail: "fail kit_failure 418 on purpose",
      syntax_error: "return x\n!bad",
      runtime_error: "error 3 boom",
      endless_loop: "loop",
      allocation_loop: "grow",
      allocation_loop_caught: "grow",
      global_fresh: "global"
    },
    skip: %{
      read_header: @no_program,
      read_query: @no_program,
      read_var: @no_program,
      read_input: @no_program,
      store_put_get: @no_program,
      secret_store_scrub: @no_program,
      tenant_var: @no_program,
      tenant_secret: @no_program,
      pipeline_call: @no_program
    }
  )
end
