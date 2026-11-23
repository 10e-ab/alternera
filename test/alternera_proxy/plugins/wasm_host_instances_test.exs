defmodule AlterneraProxy.Plugins.WasmHostInstancesTest do
  @moduledoc """
  The WebAssembly host program holds one instance per nested call in a
  process (`Runtime.Port.Binary.instances/0`). The framework package
  cannot read the runner, so its count is a constant; this pins it to
  the runner's depth limit plus the holder's own call.
  """
  use ExUnit.Case, async: true

  alias AlterneraProxy.Pipelines.Runner
  alias AlterneraProxy.PluginWasmFramework.Runtime.Port.Binary

  test "the host holds an instance for each nested call the runner allows, and the holder's" do
    assert Binary.instances() == Runner.max_call_depth() + 1
  end
end
