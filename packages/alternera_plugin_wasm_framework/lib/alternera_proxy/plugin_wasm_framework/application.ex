defmodule AlterneraProxy.PluginWasmFramework.Application do
  @moduledoc """
  Starts `Runtime.Wasmex.Slots`, the node's limit on guests running at
  once, and `UploadedModules`, the node's cache of uploaded modules. The package is a dependency of every language plugin, so the
  limit is up before a language step runs.
  """

  use Application

  @impl true
  def start(_type, _args) do
    children = [
      AlterneraProxy.PluginWasmFramework.Runtime.Wasmex.Slots,
      AlterneraProxy.PluginWasmFramework.UploadedModules
    ]

    Supervisor.start_link(children, strategy: :one_for_one, name: __MODULE__)
  end
end
