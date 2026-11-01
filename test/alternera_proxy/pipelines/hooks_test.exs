defmodule AlterneraProxy.Pipelines.HooksTest do
  @moduledoc """
  `Pipelines` calls `Testing` through `Pipelines.Hooks`. The callers are tested
  where they always were, by the variables a step resolves; this pins what moved
  with the inversion: that config names an implementation of the whole contract.
  """
  use ExUnit.Case, async: true

  alias AlterneraProxy.Application.PipelinesHooks
  alias AlterneraProxy.Pipelines.Hooks

  test "config names an implementation of every hook" do
    implementation = Application.fetch_env!(:alternera_proxy, :pipelines_hooks)
    assert implementation == PipelinesHooks
    assert Code.ensure_loaded?(implementation)

    for {name, arity} <- Hooks.behaviour_info(:callbacks) do
      assert function_exported?(implementation, name, arity), "#{name}/#{arity}"
    end
  end
end
