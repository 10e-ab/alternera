defmodule AlterneraProxy.PluginWasmFramework.Application do
  @moduledoc """
  Starts `Slots`, the node's limit on guests running at once,
  `UploadedModules`, the node's cache of uploaded modules, and
  `Runtime.Port.Pool`, the processes of the port runtime. The package is a
  dependency of every language plugin, so all three are up before a
  language step runs.

  The pool starts no process until it is used, unless `Runtime.Port` is the
  configured runtime: then it is warmed at once (`Pool.warm/0`), so the
  first requests find processes ready.
  """

  use Application

  alias AlterneraProxy.PluginWasmFramework.Runtime
  alias AlterneraProxy.PluginWasmFramework.Runtime.Port.Pool

  @impl true
  def start(_type, _args) do
    children = [
      AlterneraProxy.PluginWasmFramework.Slots,
      AlterneraProxy.PluginWasmFramework.UploadedModules,
      Pool
    ]

    with {:ok, pid} <-
           Supervisor.start_link(children, strategy: :one_for_one, name: __MODULE__) do
      if Runtime.impl() == Runtime.Port, do: Pool.warm()
      {:ok, pid}
    end
  end
end
