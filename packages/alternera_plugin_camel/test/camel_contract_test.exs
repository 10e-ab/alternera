defmodule AlterneraProxy.Plugins.CamelContractTest do
  @moduledoc """
  The Camel plugin keeps the SDK's contract, checked with the SDK's kit
  and no proxy around (`cd packages/alternera_plugin_camel && mix test`).
  The proxy's `plugin_contract_test` runs the same checks over its registry.
  Its message source (`Camel.Source`) keeps the source contract; what it does
  with a host is `test/alternera_proxy/plugin_hosts/camel_source_test.exs`.
  """
  use ExUnit.Case, async: true
  use AlterneraProxy.Plugin.Test.Contract

  alias AlterneraProxy.Plugins.Camel

  plugin_contract(Camel,
    settings: [
      %{"host" => "erp", "route" => "customer.lookup"},
      %{
        "host" => "erp",
        "route" => "customer.lookup",
        "inputs" => [%{"name" => "id", "value" => "${path.id}"}],
        "source" => %{"in" => "body"},
        "targets" => [%{"output" => "body", "to" => %{"in" => "vars", "name" => "customer"}}]
      }
    ]
  )

  source_contract(Camel.Source,
    plugin: Camel,
    settings: [
      %{"host" => "erp", "source" => "orders"},
      %{"host" => "erp", "source" => "orders", "delivery" => "push"},
      %{"host" => "erp", "source" => "orders", "delivery" => "pull"}
    ]
  )
end
