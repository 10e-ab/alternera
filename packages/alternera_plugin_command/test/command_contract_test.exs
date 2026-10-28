defmodule AlterneraProxy.Plugins.CommandContractTest do
  @moduledoc """
  The Command plugin keeps the SDK's contract, checked with the SDK's kit
  and no proxy around (`cd packages/alternera_plugin_command && mix test`).
  The proxy's `plugin_contract_test` runs the same checks over its registry.
  """
  use ExUnit.Case, async: true
  use AlterneraProxy.Plugin.Test.Contract

  alias AlterneraProxy.Plugins.Command

  plugin_contract(Command,
    settings: [
      %{"host" => "erp", "operation" => "customer.lookup"},
      %{
        "host" => "erp",
        "operation" => "customer.lookup",
        "inputs" => [%{"name" => "id", "value" => "${path.id}"}],
        "source" => %{"in" => "body"},
        "targets" => [%{"output" => "body", "to" => %{"in" => "vars", "name" => "customer"}}]
      }
    ]
  )

  test "a command's inputs are one object: a row says nowhere else to go" do
    assert {:error, ["Command: input 1: unknown key(s) as"]} =
             Command.init(%{
               "host" => "erp",
               "operation" => "x",
               "inputs" => [%{"name" => "a", "value" => "v", "as" => "header"}]
             })
  end

  test "a command's answer is its body alone: there is no headers output" do
    assert Enum.map(Command.outputs(), & &1.name) == ["body"]

    assert {:error, ["Command: targets: " <> _]} =
             Command.init(%{
               "host" => "erp",
               "operation" => "x",
               "targets" => [%{"output" => "headers", "to" => %{"in" => "vars", "name" => "h"}}]
             })
  end

  test "a command reserves no input name, Camel's included" do
    assert {:ok, %{inputs: [%{name: "CamelSqlQuery"}]}} =
             Command.init(%{
               "host" => "erp",
               "operation" => "x",
               "inputs" => [%{"name" => "CamelSqlQuery", "value" => "v"}]
             })
  end
end
