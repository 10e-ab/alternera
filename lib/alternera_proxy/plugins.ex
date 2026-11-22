defmodule AlterneraProxy.Plugins do
  @moduledoc """
  The plugins built into the proxy. It holds no code of its own; the module is
  the root of the boundary below. The list of installed plugins is
  `Pipelines.PluginRegistry`, which sits under `Pipelines` because the runner
  reads it.
  """

  use Boundary,
    top_level?: true,
    deps: [
      AlterneraProxy,
      AlterneraProxy.{Pipelines, PluginFileCleanup, Proxy, Testing},
      AlterneraProxy.Proxy.Streaming.H1Grammar
    ],
    exports: :all
end
